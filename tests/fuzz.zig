//! Fuzz targets. `zig build test` runs each once per corpus entry;
//! `zig build test --fuzz` explores further.
//!
//! - parser: any byte string must give a regex or a clean error. No panic,
//!   no leak, no hang.
//! - engines: for any pattern and haystack, the full meta engine (lazy DFA,
//!   one-pass, backtracker, literals) must agree with the PikeVM alone.

const std = @import("std");
const zregx = @import("zregx");
const Smith = std.testing.Smith;

const pattern_corpus = [_][]const u8{
    "",                      "a",                    "(a|b)*c",                "[[:alpha:]&&[^aeiou]]",
    "(?i)Σ\\b",
    "\\p{Greek}+\\d{2,5}?",  "(?x) a # comment\n b", "(?P<n>x)(?<m>y)\\k",     "a{1000}{1000}",
    "((((((((((a))))))))))", "[a-\\d]",              "\\b{start}\\w+\\b{end}", "(?m)^$",
    "(?s).*?\\z",            "[\\x00-\\xff]",        "(?-u:\\xff)",            "\\u{10FFFF}",
    "[^\\x{0}-\\x{10FFFF}]", "x{2,1}",               "(?",
};

test "fuzz: parser and compiler never crash" {
    try std.testing.fuzz({}, fuzzParse, .{ .corpus = &pattern_corpus });
}

fn fuzzParse(_: void, smith: *Smith) anyerror!void {
    const gpa = std.testing.allocator;
    var buf: [256]u8 = undefined;
    const pattern = buf[0..smith.slice(&buf)];
    const unicode = smith.value(bool);
    var diag: zregx.Diagnostic = .{};
    var re = zregx.Regex.compile(gpa, pattern, .{
        .unicode = unicode,
        .utf8 = unicode or smith.value(bool),
        .case_insensitive = smith.value(bool),
        .ignore_whitespace = smith.value(bool),
        // Keep each case fast.
        .size_limit = 1 << 20,
        .diagnostic = &diag,
    }) catch |e| switch (e) {
        error.InvalidPattern => {
            // The span must point into the pattern.
            try std.testing.expect(diag.span.start <= diag.span.end and diag.span.end <= pattern.len);
            return;
        },
        error.PatternTooBig => return,
        error.OutOfMemory => return e,
    };
    re.deinit();
}

const engine_corpus = [_][]const u8{
    "a\x00abcabc",               "(a|ab)(c|bcd)(d*)\x00abcd", "\\bfoo\\b\x00 foo foobar",
    "[a-z]+ing\x00singing ring", "(?m)^\\w+$\x00ab\ncd\n",    "\\w+\\s+Holmes\x00Mr Holmes",
    "(?i)k\x00\xe2\x84\xaa",     "\x00\xce\xb2",              "a*?\x00aaa",
};

test "fuzz: meta engine agrees with the PikeVM" {
    try std.testing.fuzz({}, fuzzEngines, .{ .corpus = &engine_corpus });
}

/// Input: pattern, a NUL byte, then the haystack.
fn fuzzEngines(_: void, smith: *Smith) anyerror!void {
    const gpa = std.testing.allocator;
    var buf: [320]u8 = undefined;
    const data = buf[0..smith.slice(&buf)];
    const split = std.mem.indexOfScalar(u8, data, 0) orelse return;
    const pattern = data[0..split];
    const hay = data[split + 1 ..];
    if (pattern.len > 64) return;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const hir = zregx.syntax.parse(arena.allocator(), pattern, .{}, null) catch return;
    const limits: zregx.meta.Config = .{ .nfa_size_limit = 1 << 20 };
    const fast = zregx.meta.Meta.create(gpa, &.{hir}, limits) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return,
    };
    defer fast.destroy();
    var slow_config = limits;
    slow_config.use_prefilter = false;
    slow_config.use_lazy = false;
    slow_config.use_onepass = false;
    slow_config.use_backtrack = false;
    const slow = try zregx.meta.Meta.create(gpa, &.{hir}, slow_config);
    defer slow.destroy();

    var fc = try fast.createCache(gpa);
    defer fc.deinit();
    var sc = try slow.createCache(gpa);
    defer sc.deinit();
    const n = fast.groupInfo().slot_len;
    const fs = try gpa.alloc(?usize, n);
    defer gpa.free(fs);
    const ss = try gpa.alloc(?usize, n);
    defer gpa.free(ss);

    for ([_]bool{ false, true }) |anchored| {
        var in = zregx.Input.init(hay);
        if (anchored) in.anchored = .yes;
        try std.testing.expectEqual(slow.search(&sc, in), fast.search(&fc, in));
        try std.testing.expectEqual(slow.isMatch(&sc, in), fast.isMatch(&fc, in));
        @memset(fs, null);
        @memset(ss, null);
        try std.testing.expectEqual(slow.searchSlots(&sc, in, ss), fast.searchSlots(&fc, in, fs));
        try std.testing.expectEqualSlices(?usize, ss, fs);
    }
}
