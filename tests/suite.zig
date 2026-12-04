//! Runs the Rust `regex` test suite (testdata/rust/suite.json, converted by
//! tools/toml2json.py) against zregx.
//!
//! Each test expands into up to three checks, as in `regex-test`:
//! `is_match`, `find` and `captures`. A test whose configuration an engine
//! does not support is skipped, never silently passed.

const std = @import("std");
const zregx = @import("zregx");
const options = @import("suite_options");

const suite_json = @embedFile("suite.json");

const JsonMatch = struct { id: u32, spans: []const ?[2]usize };

const Test = struct {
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
};

const Outcome = enum { pass, fail, skip };

const Stats = struct {
    pass: usize = 0,
    fail: usize = 0,
    skip: usize = 0,
    shown: usize = 0,
};

fn report(stats: *Stats, t: Test, check: []const u8, comptime fmt: []const u8, args: anytype) void {
    stats.fail += 1;
    if (stats.shown >= 40) return;
    stats.shown += 1;
    std.debug.print("FAIL {s}/{s}/{s}: regexes=", .{ t.group, t.name, check });
    for (t.regexes) |r| std.debug.print("{f} ", .{std.json.fmt(r, .{})});
    std.debug.print(" haystack(hex)={s}\n    " ++ fmt ++ "\n", .{t.haystack} ++ args);
}

/// The engine under test. Each engine provides `build` and the three checks.
const Engine = struct {
    name: []const u8,
    run: *const fn (gpa: std.mem.Allocator, t: Test, hay: []const u8, stats: *Stats) anyerror!void,
};

fn matchKind(t: Test) ?zregx.MatchKind {
    if (std.mem.eql(u8, t.match_kind, "leftmost-first")) return .leftmost_first;
    if (std.mem.eql(u8, t.match_kind, "all")) return .all;
    return null; // leftmost-longest is not supported
}

fn input(t: Test, hay: []const u8) zregx.Input {
    var in = zregx.Input.init(hay);
    if (t.bounds) |b| in.span = .{ .start = b[0], .end = b[1] };
    if (t.anchored) in.anchored = .yes;
    return in;
}

fn expectedIsMatch(t: Test) bool {
    return t.matches.len > 0;
}

/// Runs a test against the `Regex` API.
fn runRegex(gpa: std.mem.Allocator, t: Test, hay: []const u8, stats: *Stats) !void {
    const kind = matchKind(t) orelse {
        stats.skip += 3;
        return;
    };
    var diag: zregx.Diagnostic = .{};
    var re = zregx.Regex.compileMany(gpa, t.regexes, .{
        .case_insensitive = t.case_insensitive,
        .unicode = t.unicode,
        .utf8 = t.utf8,
        .line_terminator = t.line_terminator,
        .match_kind = kind,
        .diagnostic = &diag,
    }) catch |e| {
        if (!t.compiles) {
            stats.pass += 1;
            return;
        }
        report(stats, t, "compile", "unexpected error {s}: {s} at {d}..{d}", .{ @errorName(e), diag.message(), diag.span.start, diag.span.end });
        return;
    };
    defer re.deinit();
    if (!t.compiles) {
        report(stats, t, "compile", "expected a compile error", .{});
        return;
    }
    var cache = try re.createCache(gpa);
    defer cache.deinit();
    const in = input(t, hay);
    const limit = t.match_limit orelse std.math.maxInt(usize);

    // is_match
    {
        const got = re.isMatchInput(&cache, in);
        if (got == expectedIsMatch(t)) stats.pass += 1 else report(stats, t, "is_match", "got {}", .{got});
    }

    // find
    if (std.mem.eql(u8, t.search_kind, "overlapping")) {
        var set = try zregx.PatternSet.init(gpa, re.patternLen());
        defer set.deinit(gpa);
        re.whichMatches(&cache, in, &set);
        var ok = true;
        var want = try zregx.PatternSet.init(gpa, re.patternLen());
        defer want.deinit(gpa);
        for (t.matches) |m| want.insert(m.id);
        for (0..re.patternLen()) |p| {
            if (set.contains(@intCast(p)) != want.contains(@intCast(p))) ok = false;
        }
        if (ok) stats.pass += 1 else report(stats, t, "which", "pattern sets differ (got {d} patterns)", .{set.count});
        // No overlapping captures API.
        stats.skip += 1;
        return;
    }
    const earliest = std.mem.eql(u8, t.search_kind, "earliest");
    {
        var it = re.findIterInput(&cache, in.withEarliest(earliest));
        var got: std.ArrayList(zregx.Match) = .empty;
        defer got.deinit(gpa);
        while (got.items.len < limit) {
            const m = it.next() orelse break;
            try got.append(gpa, m);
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

    // captures
    {
        var caps = try re.createCaptures(gpa);
        defer caps.deinit();
        var it = re.capturesIterInput(&cache, in.withEarliest(earliest), &caps);
        var count: usize = 0;
        var ok = true;
        var detail: [512]u8 = undefined;
        var dw: std.Io.Writer = .fixed(&detail);
        while (count < limit and it.next()) : (count += 1) {
            if (count >= t.matches.len) {
                ok = false;
                dw.print("extra match {d}", .{count}) catch {};
                break;
            }
            const want = t.matches[count];
            if (caps.pattern.? != want.id or caps.groupLen() != want.spans.len) {
                ok = false;
                dw.print("match {d}: pattern {d} groups {d}, want pattern {d} groups {d}", .{ count, caps.pattern.?, caps.groupLen(), want.id, want.spans.len }) catch {};
                break;
            }
            for (want.spans, 0..) |ws, gi| {
                const g = caps.get(gi);
                const same = if (ws) |w| (g != null and g.?.start == w[0] and g.?.end == w[1]) else g == null;
                if (!same) {
                    ok = false;
                    if (g) |gg| dw.print("match {d} group {d}: got [{d},{d}]", .{ count, gi, gg.start, gg.end }) catch {} else dw.print("match {d} group {d}: got none", .{ count, gi }) catch {};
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

fn runSuite(engine: Engine) !void {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice([]const Test, gpa, suite_json, .{});
    defer parsed.deinit();
    var stats: Stats = .{};
    var name_buf: [256]u8 = undefined;
    for (parsed.value) |t| {
        if (options.filter) |f| {
            const full = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ t.group, t.name }) catch t.name;
            if (std.mem.indexOf(u8, full, f) == null) continue;
        }
        const hay = try gpa.alloc(u8, t.haystack.len / 2);
        defer gpa.free(hay);
        _ = try std.fmt.hexToBytes(hay, t.haystack);
        try engine.run(gpa, t, hay, &stats);
    }
    std.debug.print("\n[{s}] pass={d} fail={d} skip={d}\n", .{ engine.name, stats.pass, stats.fail, stats.skip });
    if (stats.fail > 0) return error.SuiteFailures;
}

test "rust regex suite: Regex (PikeVM)" {
    try runSuite(.{ .name = "regex", .run = runRegex });
}
