//! Engine-independent runner for the Rust `regex` test suite
//! (testdata/rust/suite.json, converted by tools/toml2json.py).
//!
//! Each test expands into up to three checks, as in `regex-test`:
//! `is_match`, `find` and `captures`. An engine that does not support a
//! test's configuration skips it; it is never silently passed.
//!
//! To test an engine, write an adapter type `E` with:
//!
//!     pub const name: []const u8;
//!     /// Build for this test, or return null to skip it. `nfa` is compiled
//!     /// from the test's patterns with the test's configuration.
//!     pub fn build(gpa: Allocator, t: *const Test, nfa: *const NFA) !?E;
//!     pub fn deinit(self: *E) void;
//!     /// Leftmost search. Fill `slots` (implicit-first layout, any length)
//!     /// and return the matching pattern. Return error.Unsupported to skip
//!     /// the check (e.g. a DFA asked for captures it cannot report).
//!     pub fn search(self: *E, input: Input, slots: []?usize) error{Unsupported}!?PatternID;
//!     /// Optional: which patterns match anywhere (overlapping semantics).
//!     pub fn which(self: *E, input: Input, set: *PatternSet) error{Unsupported}!void;
//!     /// Optional: every overlapping match span, in the order of Rust's
//!     /// `try_search_overlapping` test helper (overlapping tests only).
//!     pub fn overlapping(self: *E, gpa: Allocator, input: Input, out: *std.ArrayList(zregx.Match)) error{ Unsupported, OutOfMemory }!void;
//!
//! and call `runSuite(E)` from a test.

const std = @import("std");
const zregx = @import("zregx");
const options = @import("suite_options");

const suite_json = @embedFile("suite.json");

pub const NFA = zregx.nfa.NFA;
pub const Input = zregx.Input;
pub const PatternID = zregx.PatternID;
pub const PatternSet = zregx.PatternSet;
pub const Allocator = std.mem.Allocator;

pub const JsonMatch = struct { id: u32, spans: []const ?[2]usize };

pub const Test = struct {
    group: []const u8,
    name: []const u8,
    regexes: []const []const u8,
    haystack: []const u8, // hex
    bounds: ?[2]usize,
    matches: []const JsonMatch,
    match_limit: ?usize,
    compiles: bool,
    anchored: bool,
    case_insensitive: bool,
    unicode: bool,
    utf8: bool,
    line_terminator: u8,
    match_kind: []const u8,
    search_kind: []const u8,

    pub fn matchKind(t: *const Test) ?zregx.MatchKind {
        if (std.mem.eql(u8, t.match_kind, "leftmost-first")) return .leftmost_first;
        if (std.mem.eql(u8, t.match_kind, "all")) return .all;
        return null; // leftmost-longest is not supported
    }

    pub fn isOverlapping(t: *const Test) bool {
        return std.mem.eql(u8, t.search_kind, "overlapping");
    }

    pub fn isEarliest(t: *const Test) bool {
        return std.mem.eql(u8, t.search_kind, "earliest");
    }

    pub fn syntaxConfig(t: *const Test) zregx.syntax.Config {
        return .{
            .case_insensitive = t.case_insensitive,
            .unicode = t.unicode,
            .utf8 = t.utf8,
            .line_terminator = t.line_terminator,
        };
    }
};

pub const Stats = struct {
    pass: usize = 0,
    fail: usize = 0,
    skip: usize = 0,
    shown: usize = 0,
};

pub fn report(stats: *Stats, t: *const Test, check: []const u8, comptime fmt: []const u8, args: anytype) void {
    stats.fail += 1;
    if (stats.shown >= 40) return;
    stats.shown += 1;
    std.debug.print("FAIL {s}/{s}/{s}: regexes=", .{ t.group, t.name, check });
    for (t.regexes) |r| std.debug.print("{f} ", .{std.json.fmt(r, .{})});
    std.debug.print(" haystack(hex)={s}\n    " ++ fmt ++ "\n", .{t.haystack} ++ args);
}

pub fn input(t: *const Test, hay: []const u8) Input {
    var in = Input.init(hay);
    if (t.bounds) |b| in.span = .{ .start = b[0], .end = b[1] };
    if (t.anchored) in.anchored = .yes;
    return in;
}

/// The iteration rules of `regex-automata::util::iter::Searcher`: never
/// report an empty match where the previous match ended.
fn Iter(comptime E: type) type {
    return struct {
        e: *E,
        input: Input,
        slots: []?usize,
        last_match_end: ?usize = null,

        fn next(self: *@This()) error{Unsupported}!?PatternID {
            if (self.input.span.start > self.input.span.end) return null;
            @memset(self.slots, null);
            var pid = (try self.e.search(self.input, self.slots)) orelse return null;
            var s = self.slots[2 * pid].?;
            var end = self.slots[2 * pid + 1].?;
            if (s == end and self.last_match_end == end) {
                if (self.input.span.start >= self.input.span.end) return null;
                self.input.span.start += 1;
                @memset(self.slots, null);
                pid = (try self.e.search(self.input, self.slots)) orelse return null;
                s = self.slots[2 * pid].?;
                end = self.slots[2 * pid + 1].?;
            }
            self.input.span.start = end;
            self.last_match_end = end;
            return pid;
        }
    };
}

fn runOne(comptime E: type, gpa: Allocator, t: *const Test, hay: []const u8, stats: *Stats) !void {
    if (t.matchKind() == null) {
        stats.skip += 3;
        return;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const hirs = try arena.allocator().alloc(zregx.syntax.Hir, t.regexes.len);
    var compile_err: ?[]const u8 = null;
    var diag: zregx.Diagnostic = .{};
    for (t.regexes, 0..) |p, i| {
        hirs[i] = zregx.syntax.parse(arena.allocator(), p, t.syntaxConfig(), &diag) catch |e| {
            compile_err = @errorName(e);
            break;
        };
    }
    var nfa: NFA = undefined;
    if (compile_err == null) {
        nfa = zregx.nfa.compile(gpa, hirs, .{ .utf8 = t.utf8, .line_terminator = t.line_terminator }) catch |e| blk: {
            compile_err = @errorName(e);
            break :blk undefined;
        };
    }
    if (compile_err) |name| {
        if (!t.compiles) stats.pass += 1 else report(stats, t, "compile", "unexpected error {s}: {s}", .{ name, diag.message() });
        return;
    }
    defer nfa.deinit();
    if (!t.compiles) {
        report(stats, t, "compile", "expected a compile error", .{});
        return;
    }
    var engine = (try E.build(gpa, t, &nfa)) orelse {
        stats.skip += 3;
        return;
    };
    defer engine.deinit();

    const in = input(t, hay);
    const limit = t.match_limit orelse std.math.maxInt(usize);
    const slot_len = nfa.group_info.slot_len;
    const slots = try gpa.alloc(?usize, slot_len);
    defer gpa.free(slots);

    // is_match
    {
        if (engine.search(in.withEarliest(true), slots[0..0])) |got_pid| {
            const got = got_pid != null;
            if (got == (t.matches.len > 0)) stats.pass += 1 else report(stats, t, "is_match", "got {}", .{got});
        } else |_| stats.skip += 1;
    }

    if (t.isOverlapping()) {
        if (@hasDecl(E, "which")) {
            var set = try PatternSet.init(gpa, nfa.patternLen());
            defer set.deinit(gpa);
            if (engine.which(in, &set)) {
                var want = try PatternSet.init(gpa, nfa.patternLen());
                defer want.deinit(gpa);
                for (t.matches) |m| want.insert(m.id);
                var ok = true;
                for (0..nfa.patternLen()) |p| {
                    if (set.contains(@intCast(p)) != want.contains(@intCast(p))) ok = false;
                }
                if (ok) stats.pass += 1 else report(stats, t, "which", "pattern sets differ (got {d} patterns)", .{set.count});
            } else |_| stats.skip += 1;
        } else stats.skip += 1;
        // find: every overlapping span, in order (end left to right, then
        // start right to left), as Rust's hybrid DFA tests check it.
        if (@hasDecl(E, "overlapping")) {
            var got: std.ArrayList(zregx.Match) = .empty;
            defer got.deinit(gpa);
            if (engine.overlapping(gpa, in, &got)) {
                var ok = got.items.len == t.matches.len;
                if (ok) for (got.items, t.matches) |g, w| {
                    const ws = w.spans[0].?;
                    if (g.pattern != w.id or g.span.start != ws[0] or g.span.end != ws[1]) ok = false;
                };
                if (ok) stats.pass += 1 else {
                    var buf: [512]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&buf);
                    for (got.items) |g| w.print("{d}:[{d},{d}] ", .{ g.pattern, g.span.start, g.span.end }) catch break;
                    w.writeAll("| want ") catch {};
                    for (t.matches) |m| w.print("{d}:[{d},{d}] ", .{ m.id, m.spans[0].?[0], m.spans[0].?[1] }) catch break;
                    report(stats, t, "overlapping", "got {s}", .{w.buffered()});
                }
            } else |e| switch (e) {
                error.Unsupported => stats.skip += 1,
                error.OutOfMemory => return error.OutOfMemory,
            }
        } else stats.skip += 1;
        stats.skip += 1; // no overlapping captures
        return;
    }

    // find: only the implicit slots.
    find: {
        var it: Iter(E) = .{ .e = &engine, .input = in.withEarliest(t.isEarliest()), .slots = slots[0..nfa.group_info.implicitSlotLen()] };
        var got: std.ArrayList(zregx.Match) = .empty;
        defer got.deinit(gpa);
        while (got.items.len < limit) {
            const pid = (it.next() catch {
                stats.skip += 1;
                break :find;
            }) orelse break;
            try got.append(gpa, .{ .pattern = pid, .span = .{ .start = it.slots[2 * pid].?, .end = it.slots[2 * pid + 1].? } });
        }
        var ok = got.items.len == t.matches.len;
        if (ok) for (got.items, t.matches) |g, w| {
            const ws = w.spans[0].?;
            if (g.pattern != w.id or g.span.start != ws[0] or g.span.end != ws[1]) ok = false;
        };
        if (ok) stats.pass += 1 else {
            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            for (got.items) |g| w.print("{d}:[{d},{d}] ", .{ g.pattern, g.span.start, g.span.end }) catch break;
            w.writeAll("| want ") catch {};
            for (t.matches) |m| w.print("{d}:[{d},{d}] ", .{ m.id, m.spans[0].?[0], m.spans[0].?[1] }) catch break;
            report(stats, t, "find", "got {s}", .{w.buffered()});
        }
    }

    // captures: all slots.
    caps: {
        var it: Iter(E) = .{ .e = &engine, .input = in.withEarliest(t.isEarliest()), .slots = slots };
        var count: usize = 0;
        var ok = true;
        var detail: [512]u8 = undefined;
        var dw: std.Io.Writer = .fixed(&detail);
        const gi = nfa.group_info;
        while (count < limit) : (count += 1) {
            const pid = (it.next() catch {
                stats.skip += 1;
                break :caps;
            }) orelse break;
            if (count >= t.matches.len) {
                ok = false;
                dw.print("extra match {d}", .{count}) catch {};
                break;
            }
            const want = t.matches[count];
            if (pid != want.id or gi.group_len[pid] != want.spans.len) {
                ok = false;
                dw.print("match {d}: pattern {d} groups {d}, want pattern {d} groups {d}", .{ count, pid, gi.group_len[pid], want.id, want.spans.len }) catch {};
                break;
            }
            for (want.spans, 0..) |ws, g| {
                const si = gi.slot(pid, @intCast(g), false).?;
                const gs = slots[si];
                const ge = slots[si + 1];
                const same = if (ws) |w| (gs == w[0] and ge == w[1]) else (gs == null or ge == null);
                if (!same) {
                    ok = false;
                    dw.print("match {d} group {d}: got [{?d},{?d}]", .{ count, g, gs, ge }) catch {};
                    break;
                }
            }
            if (!ok) break;
        }
        if (ok and count != t.matches.len) {
            ok = false;
            dw.print("got {d} matches, want {d}", .{ count, t.matches.len }) catch {};
        }
        if (ok) stats.pass += 1 else report(stats, t, "captures", "{s}", .{dw.buffered()});
    }
}

/// Run every test in the suite against engine `E`. Fails if any check fails.
pub fn runSuite(comptime E: type) !void {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice([]const Test, gpa, suite_json, .{});
    defer parsed.deinit();
    var stats: Stats = .{};
    var name_buf: [256]u8 = undefined;
    for (parsed.value) |*t| {
        if (options.filter) |f| {
            const full = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ t.group, t.name }) catch t.name;
            if (std.mem.indexOf(u8, full, f) == null) continue;
        }
        const hay = try gpa.alloc(u8, t.haystack.len / 2);
        defer gpa.free(hay);
        _ = try std.fmt.hexToBytes(hay, t.haystack);
        try runOne(E, gpa, t, hay, &stats);
    }
    if (stats.fail > 0 or options.filter != null) {
        std.debug.print("\n[{s}] pass={d} fail={d} skip={d}\n", .{ E.name, stats.pass, stats.fail, stats.skip });
    }
    if (stats.fail > 0) return error.SuiteFailures;
}
