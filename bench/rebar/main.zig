//! rebar runner for zregx: https://github.com/BurntSushi/rebar
//!
//!   zregx-rebar [meta | pikevm | lazy] [--quiet] [--version]
//!
//! Reads one benchmark in rebar's KLV format on stdin, runs its model until
//! `max-iters` or `max-time` is reached, and prints one `<nanoseconds>,<count>`
//! sample per line, the protocol of rebar's own runners (see `KLV.md` and
//! `engines/README.md` in the rebar repo). The models and the way each
//! counts mirror the Rust `regex` runner (`engines/rust/regex/main.rs`),
//! so counts are comparable: `rebar` checks them against the benchmark
//! definition.
//!
//! Engines:
//! * `meta` (default): `zregx.Regex`, every engine and prefilter on.
//! * `pikevm`: only the PikeVM, the engine that always works.
//! * `lazy`: the lazy DFA without prefilters or reverse strategies; groups
//!   still come from the NFA engines.
//!
//! Like the Rust runner, regexes are compiled with UTF-8 mode off, so
//! haystacks may be arbitrary bytes and empty matches may split a
//! codepoint; `unicode` and `case-insensitive` come from the benchmark.

const std = @import("std");
const zregx = @import("zregx");
const build_options = @import("build_options");

const Allocator = std.mem.Allocator;

const EngineKind = enum { meta, pikevm, lazy };

const Benchmark = struct {
    name: []const u8 = "",
    model: []const u8 = "",
    patterns: std.ArrayList([]const u8) = .empty,
    case_insensitive: bool = false,
    unicode: bool = false,
    haystack: []const u8 = "",
    max_iters: u64 = 0,
    max_warmup_iters: u64 = 0,
    max_time: u64 = 0,
    max_warmup_time: u64 = 0,
};

const Sample = struct { duration: u64, count: u64 };

fn now() u64 {
    var ts: std.posix.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zregx-rebar: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// Parse the KLV format: `key:len:value\n`, repeated.
fn parseKlv(gpa: Allocator, data: []const u8) !Benchmark {
    var b: Benchmark = .{};
    var rest = data;
    while (rest.len > 0) {
        const c1 = std.mem.indexOfScalar(u8, rest, ':') orelse fail("missing ':' after key", .{});
        const key = rest[0..c1];
        rest = rest[c1 + 1 ..];
        const c2 = std.mem.indexOfScalar(u8, rest, ':') orelse fail("missing ':' after length of '{s}'", .{key});
        const len = std.fmt.parseInt(usize, rest[0..c2], 10) catch fail("bad length for '{s}'", .{key});
        rest = rest[c2 + 1 ..];
        if (rest.len < len + 1 or rest[len] != '\n') fail("truncated value for '{s}'", .{key});
        const value = rest[0..len];
        rest = rest[len + 1 ..];

        if (std.mem.eql(u8, key, "name")) {
            b.name = value;
        } else if (std.mem.eql(u8, key, "model")) {
            b.model = value;
        } else if (std.mem.eql(u8, key, "pattern")) {
            try b.patterns.append(gpa, value);
        } else if (std.mem.eql(u8, key, "case-insensitive")) {
            b.case_insensitive = parseBool(key, value);
        } else if (std.mem.eql(u8, key, "unicode")) {
            b.unicode = parseBool(key, value);
        } else if (std.mem.eql(u8, key, "haystack")) {
            b.haystack = value;
        } else if (std.mem.eql(u8, key, "max-iters")) {
            b.max_iters = parseU64(key, value);
        } else if (std.mem.eql(u8, key, "max-warmup-iters")) {
            b.max_warmup_iters = parseU64(key, value);
        } else if (std.mem.eql(u8, key, "max-time")) {
            b.max_time = parseU64(key, value);
        } else if (std.mem.eql(u8, key, "max-warmup-time")) {
            b.max_warmup_time = parseU64(key, value);
        } else {
            fail("unrecognized KLV key '{s}'", .{key});
        }
    }
    return b;
}

fn parseBool(key: []const u8, v: []const u8) bool {
    if (std.mem.eql(u8, v, "true")) return true;
    if (std.mem.eql(u8, v, "false")) return false;
    fail("expected boolean for '{s}'", .{key});
}

fn parseU64(key: []const u8, v: []const u8) u64 {
    return std.fmt.parseInt(u64, v, 10) catch fail("expected integer for '{s}'", .{key});
}

/// Compile with the benchmark's options for the chosen engine. The
/// `pikevm` and `lazy` engines build a `meta.Meta` with some engines
/// switched off and wrap it in a `Regex`, so every model runs the same
/// search code for all three.
fn compile(gpa: Allocator, b: *const Benchmark, kind: EngineKind, patterns: []const []const u8) !zregx.Regex {
    const opts: zregx.Options = .{
        .case_insensitive = b.case_insensitive,
        .unicode = b.unicode,
        .utf8 = false,
        // As the Rust runner: room for the big Unicode benchmarks.
        .size_limit = 100 * (1 << 20),
    };
    if (kind == .meta) return zregx.Regex.compileMany(gpa, patterns, opts);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const hirs = try arena.allocator().alloc(zregx.syntax.Hir, patterns.len);
    for (patterns, hirs) |p, *h| {
        h.* = try zregx.syntax.parse(arena.allocator(), p, .{
            .case_insensitive = opts.case_insensitive,
            .unicode = opts.unicode,
            .utf8 = opts.utf8,
        }, null);
    }
    const lazy = kind == .lazy;
    const meta = try zregx.meta.Meta.create(gpa, hirs, .{
        .utf8 = opts.utf8,
        .nfa_size_limit = opts.size_limit,
        .use_prefilter = false,
        .use_lazy = lazy,
        .use_onepass = false,
        .use_backtrack = false,
        .use_reverse_anchored = false,
        .use_reverse_suffix = false,
        .use_reverse_inner = false,
    });
    return .{ .gpa = gpa, .meta = meta, .nfa = &meta.nfa, .utf8 = opts.utf8 };
}

/// rebar's `timer::run_and_count`: warm up, then sample until the first
/// limit is hit. `bench` returns the count for one iteration.
fn run(gpa: Allocator, b: *const Benchmark, ctx: anytype, comptime bench: fn (@TypeOf(ctx)) anyerror!u64) ![]Sample {
    const warm_start = now();
    var i: u64 = 0;
    while (i < b.max_warmup_iters) : (i += 1) {
        _ = try bench(ctx);
        if (now() - warm_start >= b.max_warmup_time) break;
    }
    var samples: std.ArrayList(Sample) = .empty;
    const run_start = now();
    i = 0;
    while (i < b.max_iters) : (i += 1) {
        const t0 = now();
        const count = try bench(ctx);
        try samples.append(gpa, .{ .duration = now() - t0, .count = count });
        if (now() - run_start >= b.max_time) break;
    }
    return samples.toOwnedSlice(gpa);
}

/// Search state shared by the models.
const Ctx = struct {
    gpa: Allocator,
    b: *const Benchmark,
    kind: EngineKind,
    re: *const zregx.Regex,
    cache: *zregx.Cache,
    caps: *zregx.Captures,
};

fn modelCount(c: *Ctx) anyerror!u64 {
    var it = c.re.findIter(c.cache, c.b.haystack);
    var n: u64 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn modelCountSpans(c: *Ctx) anyerror!u64 {
    var it = c.re.findIter(c.cache, c.b.haystack);
    var n: u64 = 0;
    while (it.next()) |m| n += m.span.len();
    return n;
}

/// Count the groups that took part in each match, searching from the end
/// of the previous match. The benchmark definitions promise no empty
/// matches, so this is how the Rust runner iterates too.
fn countCaptures(c: *Ctx, hay: []const u8) u64 {
    var input = zregx.Input.init(hay);
    var n: u64 = 0;
    while (c.re.searchCaptures(c.cache, input, c.caps)) {
        for (0..c.caps.groupLen()) |g| {
            if (c.caps.get(g) != null) n += 1;
        }
        input.span.start = c.caps.get(0).?.end;
    }
    return n;
}

fn modelCountCaptures(c: *Ctx) anyerror!u64 {
    return countCaptures(c, c.b.haystack);
}

/// Lines as Rust's `bstr::ByteSlice::lines`: split on `\n`, drop a
/// trailing `\r`, and no empty last line after a final `\n`.
const LineIter = struct {
    rest: []const u8,

    fn next(self: *LineIter) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var line: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, self.rest, '\n')) |i| {
            line = self.rest[0..i];
            self.rest = self.rest[i + 1 ..];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        } else {
            line = self.rest;
            self.rest = "";
        }
        return line;
    }
};

fn modelGrep(c: *Ctx) anyerror!u64 {
    var lines: LineIter = .{ .rest = c.b.haystack };
    var n: u64 = 0;
    while (lines.next()) |line| {
        if (c.re.isMatch(c.cache, line)) n += 1;
    }
    return n;
}

fn modelGrepCaptures(c: *Ctx) anyerror!u64 {
    var lines: LineIter = .{ .rest = c.b.haystack };
    var n: u64 = 0;
    while (lines.next()) |line| n += countCaptures(c, line);
    return n;
}

/// The `compile` model: time only the compile, as rebar's
/// `run_and_count` does; the count that proves the regex works is taken
/// outside the timed part.
fn runCompile(gpa: Allocator, c: *Ctx) ![]Sample {
    const b = c.b;
    const warm_start = now();
    var i: u64 = 0;
    while (i < b.max_warmup_iters) : (i += 1) {
        var re = try compile(gpa, b, c.kind, b.patterns.items);
        _ = try countAll(gpa, &re, b.haystack);
        re.deinit();
        if (now() - warm_start >= b.max_warmup_time) break;
    }
    var samples: std.ArrayList(Sample) = .empty;
    const run_start = now();
    i = 0;
    while (i < b.max_iters) : (i += 1) {
        const t0 = now();
        var re = try compile(gpa, b, c.kind, b.patterns.items);
        const duration = now() - t0;
        defer re.deinit();
        try samples.append(gpa, .{ .duration = duration, .count = try countAll(gpa, &re, b.haystack) });
        if (now() - run_start >= b.max_time) break;
    }
    return samples.toOwnedSlice(gpa);
}

fn countAll(gpa: Allocator, re: *const zregx.Regex, hay: []const u8) !u64 {
    var cache = try re.createCache(gpa);
    defer cache.deinit();
    var it = re.findIter(&cache, hay);
    var n: u64 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// regex-redux from the benchmarks game, ported from rebar's
/// `shared/regexredux`. Returns the length of the final text and checks
/// the intermediate output itself, as rebar's version does.
fn modelRegexRedux(c: *Ctx) anyerror!u64 {
    const gpa = c.gpa;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var seq = try gpa.dupe(u8, c.b.haystack);
    defer gpa.free(seq);
    const ilen = seq.len;

    seq = try reduxReplace(c, seq, ">[^\n]*\n|\n", "");
    const clen = seq.len;

    const variants = [_][]const u8{
        "agggtaaa|tttaccct",
        "[cgt]gggtaaa|tttaccc[acg]",
        "a[act]ggtaaa|tttacc[agt]t",
        "ag[act]gtaaa|tttac[agt]ct",
        "agg[act]taaa|ttta[agt]cct",
        "aggg[acg]aaa|ttt[cgt]ccct",
        "agggt[cgt]aa|tt[acg]accct",
        "agggta[cgt]a|t[acg]taccct",
        "agggtaa[cgt]|[acg]ttaccct",
    };
    for (variants) |v| {
        var re = try compile(gpa, c.b, c.kind, &.{v});
        defer re.deinit();
        var cache = try re.createCache(gpa);
        defer cache.deinit();
        var n: usize = 0;
        var input = zregx.Input.init(seq);
        while (re.search(&cache, input)) |m| {
            n += 1;
            input.span.start = m.end();
        }
        try out.print(gpa, "{s} {d}\n", .{ v, n });
    }

    const substs = [_][2][]const u8{
        .{ "tHa[Nt]", "<4>" },
        .{ "aND|caN|Ha[DS]|WaS", "<3>" },
        .{ "a[NSt]|BY", "<2>" },
        .{ "<[^>]*>", "|" },
        .{ "\\|[^|][^|]*\\|", "-" },
    };
    for (substs) |s| seq = try reduxReplace(c, seq, s[0], s[1]);
    try out.print(gpa, "\n{d}\n{d}\n{d}\n", .{ ilen, clen, seq.len });

    const expected =
        \\agggtaaa|tttaccct 6
        \\[cgt]gggtaaa|tttaccc[acg] 26
        \\a[act]ggtaaa|tttacc[agt]t 86
        \\ag[act]gtaaa|tttac[agt]ct 58
        \\agg[act]taaa|ttta[agt]cct 113
        \\aggg[acg]aaa|ttt[cgt]ccct 31
        \\agggt[cgt]aa|tt[acg]accct 31
        \\agggta[cgt]a|t[acg]taccct 32
        \\agggtaa[cgt]|[acg]ttaccct 43
        \\
        \\1016745
        \\1000000
        \\547899
        \\
    ;
    if (!std.mem.eql(u8, out.items, expected)) fail("regex-redux output did not match:\n{s}", .{out.items});
    return seq.len;
}

/// Replace every match of `pattern` in `seq` by a literal, taking
/// ownership of `seq`. Like the shared Rust code, each search starts on
/// the rest of the text (so `^`-free patterns behave the same).
fn reduxReplace(c: *Ctx, seq: []u8, pattern: []const u8, replacement: []const u8) ![]u8 {
    const gpa = c.gpa;
    defer gpa.free(seq);
    var re = try compile(gpa, c.b, c.kind, &.{pattern});
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();
    var new: std.ArrayList(u8) = try .initCapacity(gpa, seq.len);
    errdefer new.deinit(gpa);
    var rest: []const u8 = seq;
    while (re.find(&cache, rest)) |m| {
        try new.appendSlice(gpa, rest[0..m.start()]);
        try new.appendSlice(gpa, replacement);
        rest = rest[m.end()..];
    }
    try new.appendSlice(gpa, rest);
    return new.toOwnedSlice(gpa);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var kind: EngineKind = .meta;
    var quiet = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--version")) {
            var buf: [64]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(io, &buf);
            try w.interface.print("{s}\n", .{build_options.version});
            try w.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
        } else if (std.meta.stringToEnum(EngineKind, arg)) |k| {
            kind = k;
        } else {
            fail("usage: zregx-rebar [meta | pikevm | lazy] [--quiet] [--version]", .{});
        }
    }

    var in_buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buf);
    const data = try stdin.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(data);
    var b = try parseKlv(gpa, data);
    defer b.patterns.deinit(gpa);

    const Model = enum { compile, count, @"count-spans", @"count-captures", grep, @"grep-captures", @"regex-redux" };
    const model = std.meta.stringToEnum(Model, b.model) orelse fail("unrecognized benchmark model '{s}'", .{b.model});

    // regex-redux compiles its own patterns; every other model needs one
    // or more from the benchmark.
    const pats: []const []const u8 = if (model == .@"regex-redux") &.{"x"} else b.patterns.items;
    if (pats.len == 0) fail("benchmark has no pattern", .{});
    var re = compile(gpa, &b, kind, pats) catch |e| fail("failed to compile: {s}", .{@errorName(e)});
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();
    var caps = try re.createCaptures(gpa);
    defer caps.deinit();
    var ctx: Ctx = .{ .gpa = gpa, .b = &b, .kind = kind, .re = &re, .cache = &cache, .caps = &caps };

    const samples = switch (model) {
        .compile => try runCompile(gpa, &ctx),
        .count => try run(gpa, &b, &ctx, modelCount),
        .@"count-spans" => try run(gpa, &b, &ctx, modelCountSpans),
        .@"count-captures" => try run(gpa, &b, &ctx, modelCountCaptures),
        .grep => try run(gpa, &b, &ctx, modelGrep),
        .@"grep-captures" => try run(gpa, &b, &ctx, modelGrepCaptures),
        .@"regex-redux" => try run(gpa, &b, &ctx, modelRegexRedux),
    };
    defer gpa.free(samples);
    if (quiet) return;

    var out_buf: [64 * 1024]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    for (samples) |s| try w.interface.print("{d},{d}\n", .{ s.duration, s.count });
    try w.interface.flush();
}
