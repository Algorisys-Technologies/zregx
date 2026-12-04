//! Throughput benchmark: `zig build bench` (always ReleaseFast).
//! `zig build bench -- <substring>` runs only patterns containing it.
//!
//! The corpus is generated (deterministic seed): English-like words, some
//! names and numbers, and a little non-ASCII text. Each benchmark runs a few
//! times and reports the best run, since shared machines are noisy.

const std = @import("std");
const zregx = @import("zregx");

const corpus_len = 8 << 20;
const runs = 5;

const Kind = enum { count, captures, is_match };

const Bench = struct {
    name: []const u8,
    pattern: []const u8,
    kind: Kind = .count,
};

const benches = [_]Bench{
    .{ .name = "literal, rare", .pattern = "Sherlock Holmes" },
    .{ .name = "literal, absent", .pattern = "zebra" },
    .{ .name = "literal alternation", .pattern = "Sherlock|Holmes|Watson|Irene|Adler" },
    .{ .name = "case-insensitive literal", .pattern = "(?i)sherlock holmes" },
    .{ .name = "prefix literal + class", .pattern = "Lon[a-z]+" },
    .{ .name = "suffix literal", .pattern = "[a-z]+ing" },
    .{ .name = "inner literal", .pattern = "\\w+\\s+Holmes\\s+\\w+" },
    .{ .name = "word class run", .pattern = "\\w{12,}" },
    .{ .name = "unicode word boundary", .pattern = "\\bcaf\\w\\b" },
    .{ .name = "date, captures", .pattern = "(\\d{4})-(\\d{2})-(\\d{2})", .kind = .captures },
    .{ .name = "email-ish, captures", .pattern = "([a-z]+)@([a-z]+)\\.com", .kind = .captures },
    .{ .name = "is_match, end of text", .pattern = "THE END\\z", .kind = .is_match },
};

fn now() i128 {
    var ts: std.posix.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn makeCorpus(gpa: std.mem.Allocator) ![]u8 {
    const words = [_][]const u8{
        "the ",        "of ",     "and ",      "to ",     "a ",        "in ",              "that ",    "it ",
        "was ",        "his ",    "he ",       "I ",      "you ",      "with ",            "had ",     "for ",
        "said ",       "upon ",   "which ",    "there ",  "London ",   "Baker ",           "street, ", "morning. ",
        "going ",      "seeing ", "thinking ",
        "café ",
        "naïve ",
        "Москва ",
        "2024-05-17 ", "1887 ",   "Watson, ",  "Holmes ", "remarked ", "bob@example.com ", "\n",
    };
    const hay = try gpa.alloc(u8, corpus_len);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var i: usize = 0;
    while (i < hay.len) {
        // A rare phrase every ~200 KiB.
        const w = if (r.uintLessThan(u32, 40000) == 0) "Sherlock Holmes said " else words[r.uintLessThan(usize, words.len)];
        const k = @min(w.len, hay.len - i);
        @memcpy(hay[i..][0..k], w[0..k]);
        i += k;
    }
    // Keep the corpus valid UTF-8 at the cut, then mark the end.
    const tail = "\nTHE END";
    @memcpy(hay[hay.len - tail.len ..], tail);
    var end = hay.len - tail.len;
    while (end > 0 and hay[end - 1] & 0xC0 == 0x80) end -= 1;
    if (end > 0 and hay[end - 1] >= 0xC0) hay[end - 1] = ' ';
    return hay;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const filter: ?[]const u8 = if (args.len > 1) args[1] else null;

    const hay = try makeCorpus(gpa);
    defer gpa.free(hay);
    const mb = @as(f64, @floatFromInt(hay.len)) / (1 << 20);
    std.debug.print("corpus: {d:.1} MiB, best of {d} runs\n\n", .{ mb, runs });
    std.debug.print("{s:<28} {s:<38} {s:>9} {s:>11}\n", .{ "benchmark", "pattern", "matches", "MB/s" });

    for (benches) |b| {
        if (filter) |f| {
            if (std.mem.indexOf(u8, b.name, f) == null and std.mem.indexOf(u8, b.pattern, f) == null) continue;
        }
        var re = try zregx.Regex.compile(gpa, b.pattern, .{});
        defer re.deinit();
        var cache = try re.createCache(gpa);
        defer cache.deinit();
        var caps = try re.createCaptures(gpa);
        defer caps.deinit();

        var best: i128 = std.math.maxInt(i128);
        var count: usize = 0;
        for (0..runs) |_| {
            const t0 = now();
            count = 0;
            switch (b.kind) {
                .count => {
                    var it = re.findIter(&cache, hay);
                    while (it.next()) |_| count += 1;
                },
                .captures => {
                    var it = re.capturesIter(&cache, hay, &caps);
                    while (it.next()) count += 1;
                },
                .is_match => count = @intFromBool(re.isMatch(&cache, hay)),
            }
            best = @min(best, now() - t0);
        }
        const secs = @as(f64, @floatFromInt(best)) / 1e9;
        std.debug.print("{s:<28} {s:<38} {d:>9} {d:>11.1}\n", .{ b.name, b.pattern, count, mb / secs });
    }
}
