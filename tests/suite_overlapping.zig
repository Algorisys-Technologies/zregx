//! Randomized checks for overlapping searches, per-pattern searches,
//! callback scans and prefilter effectiveness tracking.
//!
//! The oracle is the PikeVM: with `MatchKind.all`, pattern `p` has a match
//! ending at `e` exactly when, for some start `s`, an anchored all-matches
//! PikeVM search of `[s, e)` for `p` reports a match ending at `e`.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");
const meta = zregx.meta;

const Allocator = std.mem.Allocator;
const HalfMatch = zregx.HalfMatch;
const Match = zregx.Match;

fn randomPattern(r: std.Random, buf: *std.ArrayList(u8), gpa: Allocator, depth: u32) !void {
    const atoms = [_][]const u8{ "a", "b", "ab", "ba", "c", "[ab]", "[^c]", "\\w", "\\s", "\\b", "\\B", "^", "$", "(?m:^)", "(?m:$)", ".", "", "é", "\\pL", "(?-u:\\b)", "a*?", "(?i)a" };
    const n = r.intRangeAtMost(u32, 1, 3);
    for (0..n) |_| {
        switch (r.uintLessThan(u32, if (depth < 2) 10 else 6)) {
            0...5 => try buf.appendSlice(gpa, atoms[r.uintLessThan(usize, atoms.len)]),
            6, 7 => {
                try buf.append(gpa, '(');
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, '|');
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, ')');
            },
            else => {
                try buf.appendSlice(gpa, "(?:");
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, ')');
                const reps = [_][]const u8{ "*", "+", "?", "{2}", "{0,2}", "+?", "*?" };
                try buf.appendSlice(gpa, reps[r.uintLessThan(usize, reps.len)]);
            },
        }
    }
}

const Built = struct {
    arena: std.heap.ArenaAllocator,
    hirs: []zregx.syntax.Hir,

    fn deinit(self: *Built) void {
        self.arena.deinit();
    }
};

/// 1 to 3 random patterns, or null if one does not parse.
fn randomHirs(gpa: Allocator, r: std.Random, pat: *std.ArrayList(u8), names: *[3][64]u8, name_lens: *[3]usize) !?Built {
    var b: Built = .{ .arena = .init(gpa), .hirs = undefined };
    errdefer b.arena.deinit();
    const n = r.intRangeAtMost(usize, 1, 3);
    b.hirs = try b.arena.allocator().alloc(zregx.syntax.Hir, n);
    for (0..n) |i| {
        pat.clearRetainingCapacity();
        try randomPattern(r, pat, gpa, 0);
        if (pat.items.len > 64) {
            b.arena.deinit();
            return null;
        }
        @memcpy(names[i][0..pat.items.len], pat.items);
        name_lens[i] = pat.items.len;
        b.hirs[i] = zregx.syntax.parse(b.arena.allocator(), pat.items, .{}, null) catch {
            b.arena.deinit();
            return null;
        };
    }
    return b;
}

fn randomHaystack(r: std.Random, buf: []u8) []u8 {
    const pieces = [_][]const u8{ "a", "b", "c", " ", "ab", "\n", "é", "x", "\xff" };
    var len: usize = 0;
    const want = r.uintAtMost(usize, 10);
    while (len < want) {
        const p = pieces[r.uintLessThan(usize, pieces.len)];
        if (len + p.len > buf.len) break;
        @memcpy(buf[len..][0..p.len], p);
        len += p.len;
    }
    return buf[0..len];
}

fn printPatterns(names: *const [3][64]u8, lens: *const [3]usize, n: usize) void {
    for (0..n) |i| std.debug.print("  pattern {d}: {s}\n", .{ i, names[i][0..lens[i]] });
}

/// Whether pattern `pid` matches `[s, e)` (context around it visible).
fn spanMatches(vm: *const zregx.PikeVM, cache: *zregx.engine.pikevm.Cache, slots: []?usize, in: h.Input, pid: u32, s: usize, e: usize) bool {
    @memset(slots, null);
    const got = vm.searchSlots(cache, in.withSpan(.{ .start = s, .end = e }).withAnchored(.{ .pattern = pid }).withEarliest(false), slots) orelse return false;
    return got == pid and slots[2 * pid + 1] == e;
}

test "overlapping ends: lazy DFA, NFA simulation and brute force agree" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x0e1a_77ed);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var names: [3][64]u8 = undefined;
    var name_lens: [3]usize = undefined;
    var hay_buf: [24]u8 = undefined;
    var dfa_answered: usize = 0;
    var ends_checked: usize = 0;
    var got_fast: std.ArrayList(Match) = .empty;
    defer got_fast.deinit(gpa);
    var got_slow: std.ArrayList(Match) = .empty;
    defer got_slow.deinit(gpa);
    var got_starved: std.ArrayList(Match) = .empty;
    defer got_starved.deinit(gpa);

    for (0..2500) |iter| {
        var b = (try randomHirs(gpa, r, &pat, &names, &name_lens)) orelse continue;
        defer b.deinit();
        const kind: zregx.MatchKind = if (iter % 3 == 0) .leftmost_first else .all;
        const fast = try meta.Meta.create(gpa, b.hirs, .{ .match_kind = kind });
        defer fast.destroy();
        const slow = try meta.Meta.create(gpa, b.hirs, .{ .match_kind = kind, .use_lazy = false });
        defer slow.destroy();
        const starved = try meta.Meta.create(gpa, b.hirs, .{ .match_kind = kind, .lazy_cache_capacity = 0, .lazy_skip_cache_capacity_check = true });
        defer starved.destroy();
        var fc = try fast.createCache(gpa);
        defer fc.deinit();
        var sc = try slow.createCache(gpa);
        defer sc.deinit();
        var tc = try starved.createCache(gpa);
        defer tc.deinit();
        const vm: zregx.PikeVM = .{ .nfa = &slow.nfa, .match_kind = .all };
        var vmc = try vm.createCache(gpa);
        defer vmc.deinit();
        const slots = try gpa.alloc(?usize, slow.nfa.group_info.implicitSlotLen());
        defer gpa.free(slots);
        const npat = b.hirs.len;

        for (0..4) |_| {
            const hay = randomHaystack(r, &hay_buf);
            const s0 = if (r.boolean()) 0 else r.uintAtMost(usize, hay.len);
            const e0 = if (r.boolean()) hay.len else r.intRangeAtMost(usize, s0, hay.len);
            var in = h.Input.init(hay).withSpan(.{ .start = s0, .end = e0 });
            if (r.uintLessThan(u32, 6) == 0) in.anchored = .yes;

            // Every span (ends and all starts) from each configuration.
            got_fast.clearRetainingCapacity();
            got_slow.clearRetainingCapacity();
            got_starved.clearRetainingCapacity();
            var st1: meta.OverlappingSpanState = .{};
            while (fast.searchOverlappingSpan(&fc, in, &st1)) |m| {
                if (fc.last_engine == .lazy) dfa_answered += 1;
                try got_fast.append(gpa, m);
            }
            var st2: meta.OverlappingSpanState = .{};
            while (slow.searchOverlappingSpan(&sc, in, &st2)) |m| try got_slow.append(gpa, m);
            var st3: meta.OverlappingSpanState = .{};
            while (starved.searchOverlappingSpan(&tc, in, &st3)) |m| try got_starved.append(gpa, m);
            const same = std.mem.eql(u8, std.mem.sliceAsBytes(got_fast.items), std.mem.sliceAsBytes(got_slow.items)) and
                std.mem.eql(u8, std.mem.sliceAsBytes(got_fast.items), std.mem.sliceAsBytes(got_starved.items));
            if (!same) {
                std.debug.print("overlapping mismatch kind={s} hay={f} span={d}..{d} anchored={}\n", .{ @tagName(kind), std.zig.fmtString(hay), s0, e0, in.anchored.isAnchored() });
                printPatterns(&names, &name_lens, npat);
                std.debug.print("  lazy    {any}\n  nfa     {any}\n  starved {any}\n", .{ got_fast.items, got_slow.items, got_starved.items });
                return error.Mismatch;
            }

            // Brute force (MatchKind.all, unanchored): (p, e) is reported
            // iff some [s, e) matches p, minus ends inside a codepoint when
            // the regex can match empty; and the starts reported for an end
            // are exactly the matching s, right to left.
            if (kind != .all or in.anchored.isAnchored()) continue;
            const utf8empty = slow.nfa.has_empty and slow.nfa.utf8;
            var idx: usize = 0;
            var e = s0;
            while (e <= e0) : (e += 1) {
                for (0..npat) |pi| {
                    const pid: u32 = @intCast(pi);
                    var s = e + 1;
                    while (s > s0) {
                        s -= 1;
                        if (!spanMatches(&vm, &vmc, slots, in, pid, s, e)) continue;
                        if (utf8empty and !in.isCharBoundary(e)) continue;
                        ends_checked += 1;
                        const want: Match = .{ .pattern = pid, .span = .{ .start = s, .end = e } };
                        // Patterns at one end come in priority order, which
                        // is pattern order unless one is cut: compare as a
                        // set per end.
                        const found = for (got_fast.items) |g| {
                            if (std.meta.eql(g, want)) break true;
                        } else false;
                        if (!found) {
                            std.debug.print("missing {any} hay={f} span={d}..{d}\n", .{ want, std.zig.fmtString(hay), s0, e0 });
                            printPatterns(&names, &name_lens, npat);
                            std.debug.print("  got {any}\n", .{got_fast.items});
                            return error.Missing;
                        }
                        idx += 1;
                    }
                }
            }
            if (idx != got_fast.items.len) {
                std.debug.print("extra matches: got {d} want {d} hay={f} span={d}..{d}\n  got {any}\n", .{ got_fast.items.len, idx, std.zig.fmtString(hay), s0, e0, got_fast.items });
                printPatterns(&names, &name_lens, npat);
                return error.Extra;
            }
            // Ends never go backwards.
            for (got_fast.items[0..got_fast.items.len -| 1], got_fast.items[@min(1, got_fast.items.len)..]) |a, c| {
                try std.testing.expect(a.span.end <= c.span.end);
            }
        }
    }
    if (@import("suite_options").filter != null) {
        std.debug.print("[overlapping-random] spans answered by lazy DFA={d}, brute-force-checked spans={d}\n", .{ dfa_answered, ends_checked });
    }
    try std.testing.expect(dfa_answered > 1000);
    try std.testing.expect(ends_checked > 1000);
}

test "which-overlapping via the lazy DFA agrees with the PikeVM" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xa11);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var names: [3][64]u8 = undefined;
    var name_lens: [3]usize = undefined;
    var hay_buf: [24]u8 = undefined;
    for (0..1500) |iter| {
        var b = (try randomHirs(gpa, r, &pat, &names, &name_lens)) orelse continue;
        defer b.deinit();
        const kind: zregx.MatchKind = if (iter % 2 == 0) .leftmost_first else .all;
        const m = try meta.Meta.create(gpa, b.hirs, .{ .match_kind = kind });
        defer m.destroy();
        var c = try m.createCache(gpa);
        defer c.deinit();
        const vm: zregx.PikeVM = .{ .nfa = &m.nfa, .match_kind = kind };
        var vmc = try vm.createCache(gpa);
        defer vmc.deinit();
        var s1 = try zregx.PatternSet.init(gpa, b.hirs.len);
        defer s1.deinit(gpa);
        var s2 = try zregx.PatternSet.init(gpa, b.hirs.len);
        defer s2.deinit(gpa);
        for (0..4) |_| {
            const hay = randomHaystack(r, &hay_buf);
            var in = h.Input.init(hay);
            if (r.uintLessThan(u32, 5) == 0) in.anchored = .yes;
            s1.clear();
            s2.clear();
            m.whichOverlappingMatches(&c, in, &s1);
            vm.whichOverlappingMatches(&vmc, in, &s2);
            for (0..b.hirs.len) |p| {
                if (s1.contains(@intCast(p)) != s2.contains(@intCast(p))) {
                    std.debug.print("which mismatch kind={s} hay={f}\n", .{ @tagName(kind), std.zig.fmtString(hay) });
                    printPatterns(&names, &name_lens, b.hirs.len);
                    return error.Mismatch;
                }
            }
        }
    }
}

test "leftmost start of every overlapping match end" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x50f);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var names: [3][64]u8 = undefined;
    var name_lens: [3]usize = undefined;
    var hay_buf: [24]u8 = undefined;
    var checked: usize = 0;
    for (0..1500) |iter| {
        var b = (try randomHirs(gpa, r, &pat, &names, &name_lens)) orelse continue;
        defer b.deinit();
        const kind: zregx.MatchKind = if (iter % 3 == 0) .leftmost_first else .all;
        const configs = [_]meta.Config{
            .{ .match_kind = kind },
            .{ .match_kind = kind, .use_lazy = false },
            .{ .match_kind = kind, .lazy_cache_capacity = 0, .lazy_skip_cache_capacity_check = true },
        };
        var metas: [configs.len]*meta.Meta = undefined;
        var caches: [configs.len]meta.Cache = undefined;
        for (configs, 0..) |cfg, i| {
            metas[i] = try meta.Meta.create(gpa, b.hirs, cfg);
            caches[i] = try metas[i].createCache(gpa);
        }
        defer for (&metas, &caches) |m, *c| {
            c.deinit();
            m.destroy();
        };
        const vm: zregx.PikeVM = .{ .nfa = &metas[0].nfa, .match_kind = .all };
        var vmc = try vm.createCache(gpa);
        defer vmc.deinit();
        const slots = try gpa.alloc(?usize, metas[0].nfa.group_info.implicitSlotLen());
        defer gpa.free(slots);
        for (0..3) |_| {
            const hay = randomHaystack(r, &hay_buf);
            const in = h.Input.init(hay);
            var states: [configs.len]meta.OverlappingState = @splat(.{});
            while (true) {
                const hm0 = metas[0].searchOverlapping(&caches[0], in, &states[0]);
                const st0 = if (hm0) |x| metas[0].overlappingStart(&caches[0], in, x, &states[0]) else 0;
                for (1..configs.len) |i| {
                    const hm = metas[i].searchOverlapping(&caches[i], in, &states[i]);
                    const st = if (hm) |x| metas[i].overlappingStart(&caches[i], in, x, &states[i]) else 0;
                    if (!std.meta.eql(hm0, hm) or st0 != st) {
                        std.debug.print("start mismatch config {d} kind={s} hay={f}: {any}@{d} vs {any}@{d}\n", .{ i, @tagName(kind), std.zig.fmtString(hay), hm0, st0, hm, st });
                        printPatterns(&names, &name_lens, b.hirs.len);
                        return error.Mismatch;
                    }
                }
                const x = hm0 orelse break;
                // The smallest s with [s, end) a match of the pattern.
                var want: ?usize = null;
                var s: usize = 0;
                while (s <= x.offset) : (s += 1) {
                    if (spanMatches(&vm, &vmc, slots, in, x.pattern, s, x.offset)) {
                        want = s;
                        break;
                    }
                }
                try std.testing.expectEqual(want, @as(?usize, st0));
                checked += 1;
            }
        }
    }
    try std.testing.expect(checked > 1000);
}

test "per-pattern leftmost-first matches equal separately compiled regexes" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xeac4);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var names: [3][64]u8 = undefined;
    var name_lens: [3]usize = undefined;
    var hay_buf: [24]u8 = undefined;
    var found: usize = 0;
    for (0..1500) |iter| {
        var b = (try randomHirs(gpa, r, &pat, &names, &name_lens)) orelse continue;
        defer b.deinit();
        const n = b.hirs.len;
        const kind: zregx.MatchKind = if (iter % 2 == 0) .leftmost_first else .all;
        const cfg: meta.Config = switch (iter % 3) {
            0 => .{ .match_kind = kind },
            1 => .{ .match_kind = kind, .use_lazy = false },
            else => .{ .match_kind = kind, .lazy_cache_capacity = 0, .lazy_skip_cache_capacity_check = true },
        };
        const multi = try meta.Meta.create(gpa, b.hirs, cfg);
        defer multi.destroy();
        var mc = try multi.createCache(gpa);
        defer mc.deinit();
        var singles: [3]*meta.Meta = undefined;
        var scs: [3]meta.Cache = undefined;
        for (0..n) |i| {
            singles[i] = try meta.Meta.create(gpa, b.hirs[i .. i + 1], .{});
            scs[i] = try singles[i].createCache(gpa);
        }
        defer for (singles[0..n], scs[0..n]) |m, *c| {
            c.deinit();
            m.destroy();
        };
        const mslots = try gpa.alloc(?usize, multi.nfa.group_info.slot_len);
        defer gpa.free(mslots);
        var out: [3]?Match = undefined;
        for (0..4) |_| {
            const hay = randomHaystack(r, &hay_buf);
            const s0 = if (r.boolean()) 0 else r.uintAtMost(usize, hay.len);
            var in = h.Input.init(hay).withSpan(.{ .start = s0, .end = hay.len });
            if (r.uintLessThan(u32, 6) == 0) in.anchored = .yes;
            multi.searchEachPattern(&mc, in, out[0..n]);
            for (0..n) |i| {
                const pid: u32 = @intCast(i);
                const want = singles[i].search(&scs[i], in);
                const want_m: ?Match = if (want) |w| .{ .pattern = pid, .span = w.span } else null;
                const one = multi.searchPattern(&mc, in, pid);
                if (!std.meta.eql(want_m, out[i]) or !std.meta.eql(want_m, one)) {
                    std.debug.print("per-pattern mismatch kind={s} cfg={d} pid={d} hay={f} start={d} anchored={}: each={any} one={any} want={any}\n", .{ @tagName(kind), iter % 3, i, std.zig.fmtString(hay), s0, in.anchored.isAnchored(), out[i], one, want_m });
                    printPatterns(&names, &name_lens, n);
                    return error.Mismatch;
                }
                if (want != null) found += 1;
                // Groups: same spans as the pattern compiled alone.
                const sslots = try gpa.alloc(?usize, singles[i].nfa.group_info.slot_len);
                defer gpa.free(sslots);
                @memset(sslots, null);
                const sp = singles[i].searchSlots(&scs[i], in, sslots);
                const mp = multi.searchPatternSlots(&mc, in, pid, mslots);
                try std.testing.expectEqual(sp != null, mp);
                if (!mp) continue;
                const sg = singles[i].nfa.group_info;
                const mg = multi.nfa.group_info;
                for (0..sg.group_len[0]) |g| {
                    const a = sg.slot(0, @intCast(g), false).?;
                    const c = mg.slot(pid, @intCast(g), false).?;
                    try std.testing.expectEqual(sslots[a], mslots[c]);
                    try std.testing.expectEqual(sslots[a + 1], mslots[c + 1]);
                }
            }
        }
    }
    try std.testing.expect(found > 1000);
}

test "regex set: overlapping ends, scan with early stop, per-pattern captures" {
    const gpa = std.testing.allocator;
    var set = try zregx.RegexSet.compile(gpa, &.{ "foo", "oo", "f(o+)", "\\w+" }, .{});
    defer set.deinit();
    var cache = try set.createCache(gpa);
    defer cache.deinit();
    const in = zregx.Input.init("foo");

    // Every end, every pattern, left to right. Patterns at one end come
    // in NFA priority order: threads that started earlier first, so `oo`
    // (started at 1) follows the patterns that started at 0.
    var it = set.overlappingEnds(&cache, in);
    var ends: [16]HalfMatch = undefined;
    var starts: [16]usize = undefined;
    var n: usize = 0;
    while (it.next()) |hm| : (n += 1) {
        ends[n] = hm;
        starts[n] = it.start(hm);
    }
    const want_ends = [_]HalfMatch{
        .{ .pattern = 3, .offset = 1 },
        .{ .pattern = 2, .offset = 2 },
        .{ .pattern = 3, .offset = 2 },
        .{ .pattern = 0, .offset = 3 },
        .{ .pattern = 2, .offset = 3 },
        .{ .pattern = 3, .offset = 3 },
        .{ .pattern = 1, .offset = 3 },
    };
    try std.testing.expectEqualSlices(HalfMatch, &want_ends, ends[0..n]);
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 0, 0, 1 }, starts[0..n]);

    // Callback scan: count, then stop at the first match of pattern 1.
    const Ctx = struct {
        seen: std.ArrayList(zregx.ScanMatch) = .empty,
        gpa: Allocator,
        stop_at: ?u32,
        fn cb(self: *@This(), m: zregx.ScanMatch) zregx.ScanAction {
            self.seen.append(self.gpa, m) catch return .stop;
            return if (self.stop_at == m.pattern) .stop else .@"continue";
        }
    };
    var all: Ctx = .{ .gpa = gpa, .stop_at = null };
    defer all.seen.deinit(gpa);
    try std.testing.expect(!set.scan(&cache, in, .leftmost, &all, Ctx.cb));
    try std.testing.expectEqual(@as(usize, 7), all.seen.items.len);
    for (all.seen.items, want_ends, starts[0..n]) |m, w, s| {
        try std.testing.expectEqual(w.pattern, m.pattern);
        try std.testing.expectEqual(w.offset, m.end);
        try std.testing.expectEqual(@as(?usize, s), m.start);
    }
    var early: Ctx = .{ .gpa = gpa, .stop_at = 1 };
    defer early.seen.deinit(gpa);
    try std.testing.expect(set.scan(&cache, in, .none, &early, Ctx.cb));
    // Pattern 1 is the last match, so stopping there still sees all 7.
    try std.testing.expectEqual(@as(usize, 7), early.seen.items.len);
    try std.testing.expectEqual(@as(?usize, null), early.seen.items[6].start);

    // Per pattern: what each pattern would find on its own.
    var out: [4]?Match = undefined;
    set.findEachPattern(&cache, zregx.Input.init("xfoo foooo"), &out);
    try std.testing.expectEqual(zregx.Span{ .start = 1, .end = 4 }, out[0].?.span);
    try std.testing.expectEqual(zregx.Span{ .start = 2, .end = 4 }, out[1].?.span);
    try std.testing.expectEqual(zregx.Span{ .start = 1, .end = 4 }, out[2].?.span);
    try std.testing.expectEqual(zregx.Span{ .start = 0, .end = 4 }, out[3].?.span);
    var caps = try set.createCaptures(gpa);
    defer caps.deinit();
    const in2 = zregx.Input.init("xfoo foooo").withSpan(.{ .start = 4, .end = 10 });
    try std.testing.expect(set.capturesPattern(&cache, in2, 2, &caps));
    try std.testing.expectEqual(zregx.Span{ .start = 5, .end = 10 }, caps.get(0).?);
    try std.testing.expectEqual(zregx.Span{ .start = 6, .end = 10 }, caps.get(1).?);
    try std.testing.expect(!set.capturesPattern(&cache, zregx.Input.init("bar"), 2, &caps));
    try std.testing.expectEqual(@as(?zregx.Span, null), caps.get(0));
    try std.testing.expectEqual(@as(?Match, null), set.findPattern(&cache, zregx.Input.init("bar"), 0));
}

test "overlapping iteration on a long haystack switches to the NFA for starts" {
    // `.*` has a match ending everywhere; finding each leftmost start with a
    // reverse scan is quadratic, so the scan moves to the NFA simulation,
    // which tracks starts in one pass. Same answers either way.
    const gpa = std.testing.allocator;
    var re = try zregx.Regex.compile(gpa, "[a-z]+", .{ .match_kind = .all });
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();
    const hay = try gpa.alloc(u8, 40_000);
    defer gpa.free(hay);
    for (hay, 0..) |*c, i| c.* = if (i % 1000 == 999) ' ' else 'a' + @as(u8, @intCast(i % 26));
    const Ctx = struct {
        hay: []const u8,
        count: usize = 0,
        fn cb(self: *@This(), m: zregx.ScanMatch) zregx.ScanAction {
            self.count += 1;
            // Leftmost start: just after the previous space.
            var s = m.end - 1;
            while (s > 0 and self.hay[s - 1] != ' ') s -= 1;
            if (m.start != s) return .stop;
            return .@"continue";
        }
    };
    var ctx: Ctx = .{ .hay = hay };
    try std.testing.expect(!re.scan(&cache, zregx.Input.init(hay), .leftmost, &ctx, Ctx.cb));
    try std.testing.expectEqual(@as(usize, 40_000 - 40), ctx.count);
    try std.testing.expectEqual(meta.EngineKind.nfa_sim, cache.meta.last_engine);
}

test "prefilter effectiveness: dense literals turn the prefilter off, answers unchanged" {
    const gpa = std.testing.allocator;
    // English-like text where `e` is everywhere and `q` is rare.
    const words = [_][]const u8{ "the", "these", "were", "never", "here", "seven", "eleven", "queue", "tree", "be" };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    while (text.items.len < 20_000) {
        try text.appendSlice(gpa, words[r.uintLessThan(usize, words.len)]);
        try text.append(gpa, if (r.uintLessThan(u32, 50) == 0) '7' else ' ');
    }
    const Case = struct { pattern: []const u8, inert: bool };
    const cases = [_]Case{
        // Prefixes `en`, `er`, `ev` (Teddy): candidates every few bytes,
        // the prefilter costs more than it skips.
        .{ .pattern = "e[nrv][a-z]+", .inert = true },
        // Prefix `q`: rare, stays on.
        .{ .pattern = "qu[a-z]+", .inert = false },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hir = try zregx.syntax.parse(arena.allocator(), c.pattern, .{}, null);
        // The core strategy, so the lazy DFA's prefix prefilter does the
        // work (reverse strategies are the next test).
        const core_only: meta.Config = .{ .use_reverse_suffix = false, .use_reverse_inner = false };
        const fast = try meta.Meta.create(gpa, &.{hir}, core_only);
        defer fast.destroy();
        try std.testing.expectEqual(meta.StrategyKind.core, fast.strategyKind());
        const slow = try meta.Meta.create(gpa, &.{hir}, .{ .use_prefilter = false });
        defer slow.destroy();
        try std.testing.expect(fast.prefilter != null);
        var fc = try fast.createCache(gpa);
        defer fc.deinit();
        var sc = try slow.createCache(gpa);
        defer sc.deinit();
        // Iterate every match: one "search" for the prefilter state.
        var in = h.Input.init(text.items);
        var count: usize = 0;
        while (fast.search(&fc, in)) |m| : (count += 1) {
            const want = slow.search(&sc, in).?;
            try std.testing.expectEqual(want, m);
            in.span.start = if (m.span.isEmpty()) m.span.end + 1 else m.span.end;
            if (in.span.start > in.span.end) break;
        }
        try std.testing.expectEqual(@as(?Match, null), slow.search(&sc, in));
        try std.testing.expectEqual(c.inert, !fc.prefixPrefilterActive());
        // A new search on the same haystack starts with the prefilter on.
        _ = fast.search(&fc, h.Input.init(text.items));
        try std.testing.expect(fc.prefixPrefilterActive());
    }
}

test "prefilter effectiveness: reverse strategies hand dense literals to the core" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xde45e);
    const r = prng.random();
    // `\w+\s+e` uses the reverse suffix strategy; `\w+ e\w+` reverse
    // inner. On text full of ` e` candidates that rarely confirm, their
    // literal searches stop paying.
    const patterns = [_][]const u8{ "\\w+\\s+ex", "\\w+\\s+ex\\w+" };
    const kinds = [_]meta.StrategyKind{ .reverse_suffix, .reverse_inner };
    var hay: std.ArrayList(u8) = .empty;
    defer hay.deinit(gpa);
    var retries: usize = 0;
    for (patterns, kinds) |p, k| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hir = try zregx.syntax.parse(arena.allocator(), p, .{}, null);
        const fast = try meta.Meta.create(gpa, &.{hir}, .{});
        defer fast.destroy();
        try std.testing.expectEqual(k, fast.strategyKind());
        const slow = try meta.Meta.create(gpa, &.{hir}, .{ .use_prefilter = false, .use_lazy = false });
        defer slow.destroy();
        var fc = try fast.createCache(gpa);
        defer fc.deinit();
        var sc = try slow.createCache(gpa);
        defer sc.deinit();
        for (0..10) |_| {
            hay.clearRetainingCapacity();
            const toks = [_][]const u8{ "ex", "xex", "a", " ", "ex1", "b\n", "xx" };
            for (0..r.uintAtMost(usize, 800)) |_| try hay.appendSlice(gpa, toks[r.uintLessThan(usize, toks.len)]);
            var in = h.Input.init(hay.items);
            while (true) {
                const fm = fast.search(&fc, in);
                const sm = slow.search(&sc, in);
                try std.testing.expectEqual(sm, fm);
                try std.testing.expectEqual(sm != null, fast.isMatch(&fc, in));
                const m = fm orelse break;
                in.span.start = if (m.span.isEmpty()) m.span.end + 1 else m.span.end;
                if (in.span.start > in.span.end) break;
            }
        }
        retries += fc.prefilter_retries;
    }
    try std.testing.expect(retries > 0);
}
