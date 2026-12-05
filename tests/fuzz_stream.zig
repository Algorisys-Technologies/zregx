//! Fuzz target: streaming vs. block. For any patterns, haystack and
//! chunking, a stream must report exactly what a brute-force scan of the
//! whole haystack finds. `zig build test` runs it once per corpus entry;
//! `zig build test --fuzz` explores further.
//!
//! Also holds the brute-force oracle that suite_stream.zig uses, so this
//! file builds on its own (with only the zregx module) for fuzzing.

const std = @import("std");
const zregx = @import("zregx");
const stream = zregx.stream;
const Smith = std.testing.Smith;

const testing = std.testing;
const Allocator = std.mem.Allocator;

pub const Report = struct {
    end: u64,
    pattern: u32,
    start: ?u64,

    pub fn lessThan(_: void, a: Report, b: Report) bool {
        if (a.end != b.end) return a.end < b.end;
        return a.pattern < b.pattern;
    }
};

/// Every (pattern, end) with the leftmost start of a match ending there
/// (start only with `opts.som_leftmost`). A plain NFA simulation from every
/// start offset, judging assertions on the whole haystack: it knows nothing
/// of chunks, DFAs or look-ahead windows. O(n² · m).
pub fn oracle(gpa: Allocator, patterns: []const []const u8, opts: stream.Options, hay: []const u8) ![]Report {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hirs = try a.alloc(zregx.syntax.Hir, patterns.len);
    for (patterns, 0..) |p, i| hirs[i] = try zregx.syntax.parse(a, p, .{
        .utf8 = opts.utf8,
        .unicode = opts.unicode,
        .case_insensitive = opts.case_insensitive,
        .multi_line = opts.multi_line,
        .dot_matches_new_line = opts.dot_matches_new_line,
        .crlf = opts.crlf,
        .line_terminator = opts.line_terminator,
    }, null);
    var nfa = try zregx.nfa.compile(gpa, hirs, .{ .utf8 = opts.utf8, .line_terminator = opts.line_terminator, .which_captures = .none, .size_limit = opts.size_limit });
    defer nfa.deinit();

    const seen = try a.alloc(bool, nfa.states.len);
    var curr: std.ArrayList(u32) = .empty;
    var live: std.ArrayList(u32) = .empty;
    var stack: std.ArrayList(u32) = .empty;
    const P = nfa.patternLen();
    // best[end * P + pid]: the leftmost start of a match ending at end.
    const best = try a.alloc(?u64, (hay.len + 1) * P);
    @memset(best, null);

    for (0..hay.len + 1) |s| {
        curr.clearRetainingCapacity();
        try curr.append(a, nfa.start_anchored);
        var at = s;
        while (true) {
            @memset(seen, false);
            live.clearRetainingCapacity();
            stack.clearRetainingCapacity();
            try stack.appendSlice(a, curr.items);
            while (stack.pop()) |id| {
                if (seen[id]) continue;
                seen[id] = true;
                switch (nfa.states[id]) {
                    .byte_range, .sparse => try live.append(a, id),
                    .match => |pid| {
                        if (best[at * P + pid] == null) best[at * P + pid] = s;
                    },
                    .fail => {},
                    .look => |l| if (nfa.look_matcher.matches(l.look, hay, at)) try stack.append(a, l.next),
                    .@"union" => |alts| try stack.appendSlice(a, alts),
                    .binary_union => |u| {
                        try stack.append(a, u.alt1);
                        try stack.append(a, u.alt2);
                    },
                    .capture => |c| try stack.append(a, c.next),
                }
            }
            if (at == hay.len) break;
            curr.clearRetainingCapacity();
            for (live.items) |id| {
                if (nfa.states[id].nextOnByte(hay[at])) |t| try curr.append(a, t);
            }
            if (curr.items.len == 0) break;
            at += 1;
        }
    }
    var out: std.ArrayList(Report) = .empty;
    errdefer out.deinit(gpa);
    for (0..hay.len + 1) |end| for (0..P) |pid| {
        if (best[end * P + pid]) |s| try out.append(gpa, .{ .end = end, .pattern = @intCast(pid), .start = if (opts.som_leftmost) s else null });
    };
    return out.toOwnedSlice(gpa);
}

/// Collects reports from a stream callback.
pub const Collector = struct {
    gpa: Allocator,
    got: std.ArrayList(Report) = .empty,
    /// Stop after this many reports.
    limit: usize = std.math.maxInt(usize),
    out_of_order: bool = false,
    oom: bool = false,

    pub fn deinit(c: *Collector) void {
        c.got.deinit(c.gpa);
    }

    pub fn onMatch(c: *Collector, m: stream.Match) stream.Action {
        if (c.got.items.len > 0 and c.got.items[c.got.items.len - 1].end > m.end) c.out_of_order = true;
        c.got.append(c.gpa, .{ .end = m.end, .pattern = m.pattern, .start = m.start }) catch {
            c.oom = true;
            return .stop;
        };
        return if (c.got.items.len >= c.limit) .stop else .@"continue";
    }

    /// Reports sorted by (end, pattern), to compare with the oracle. The
    /// order of reports with the same end is unspecified.
    pub fn sorted(c: *Collector) []Report {
        std.mem.sort(Report, c.got.items, {}, Report.lessThan);
        return c.got.items;
    }
};

pub fn expectReports(want: []const Report, got: []const Report) !void {
    if (want.len == got.len) {
        for (want, got) |w, g| {
            if (w.end != g.end or w.pattern != g.pattern or w.start != g.start) break;
        } else return;
    }
    std.debug.print("want:", .{});
    for (want) |w| std.debug.print(" {d}@{d}[{?d}]", .{ w.pattern, w.end, w.start });
    std.debug.print("\n got:", .{});
    for (got) |g| std.debug.print(" {d}@{d}[{?d}]", .{ g.pattern, g.end, g.start });
    std.debug.print("\n", .{});
    return error.TestExpectedEqual;
}

const corpus = [_][]const u8{
    "\\bfoo\\b\x00 foo foobar",
    "(?m)^\\w+$\x01b$\x00ab\ncd\n",
    "\\b\\w\\b\x00\xce\xb2 x \xc3\xa9",
    "a|\x01\\Ab\x00bab",
    "[ab]*a[ab]{4}\x00abababbbaab",
    "(?-u:\\b)\x01\\B\x00a\xffb",
    "(?Rm:^)x\x00\r\nx\rx",
    "\\b{end-half}\x00\xe2\x84\xaa a",
};

test "fuzz: stream results equal block results" {
    try testing.fuzz({}, fuzzStream, .{ .corpus = &corpus });
}

/// Input: patterns separated by 0x01, a NUL byte, then the haystack. The
/// options and chunk sizes come from further smith values.
fn fuzzStream(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [200]u8 = undefined;
    const data = buf[0..smith.slice(&buf)];
    const split = std.mem.indexOfScalar(u8, data, 0) orelse return;
    const pats_text = data[0..split];
    const hay = data[split + 1 ..];
    if (pats_text.len > 64 or hay.len > 96) return;
    var pats: [4][]const u8 = undefined;
    var npat: usize = 0;
    var it = std.mem.splitScalar(u8, pats_text, 1);
    while (it.next()) |p| {
        if (npat == pats.len) return;
        pats[npat] = p;
        npat += 1;
    }
    const unicode = smith.value(bool);
    const opts: stream.Options = .{
        .unicode = unicode,
        .utf8 = unicode or smith.value(bool),
        .case_insensitive = smith.value(bool),
        .multi_line = smith.value(bool),
        .crlf = smith.value(bool),
        .som_leftmost = smith.value(bool),
        .use_dfa = !smith.value(bool),
        .dfa_cache_capacity = if (smith.value(bool)) 1 else 1 << 20,
        // Keep each case fast.
        .size_limit = 1 << 18,
    };
    const db = stream.StreamDatabase.compileMany(gpa, pats[0..npat], opts) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return,
    };
    defer db.destroy();
    var scratch = try db.createScratch(gpa);
    defer scratch.deinit();

    const want = try oracle(gpa, pats[0..npat], opts, hay);
    defer gpa.free(want);

    var c: Collector = .{ .gpa = gpa };
    defer c.deinit();
    var s = db.openStream(gpa);
    defer s.deinit();
    var i: usize = 0;
    while (i < hay.len) {
        var n: usize = smith.valueRangeAtMost(u8, 0, 12);
        if (n == 0) {
            // Empty chunks are legal; then move on, since a smith that ran
            // out of input keeps returning zero.
            _ = try s.scan(&scratch, "", &c, Collector.onMatch);
            n = 1;
        }
        n = @min(hay.len - i, n);
        _ = try s.scan(&scratch, hay[i .. i + n], &c, Collector.onMatch);
        i += n;
    }
    _ = try s.finish(&scratch, &c, Collector.onMatch);
    try testing.expect(!c.out_of_order);
    try expectReports(want, c.sorted());

    // Vectored and block mode agree too.
    var v: Collector = .{ .gpa = gpa };
    defer v.deinit();
    const cut = @min(hay.len, smith.valueRangeAtMost(u8, 0, 96));
    _ = try db.scanVector(&scratch, &.{ hay[0..cut], hay[cut..] }, &v, Collector.onMatch);
    try expectReports(want, v.sorted());
}
