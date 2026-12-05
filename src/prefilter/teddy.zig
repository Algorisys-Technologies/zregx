//! Teddy: SIMD search for a small set of literals (1 to 64 of them).
//!
//! Teddy was designed by Geoffrey Langdale for Hyperscan (BSD). This file
//! follows the "slim Teddy" of the `aho-corasick` crate by Andrew Gallant
//! (https://github.com/BurntSushi/aho-corasick, `src/packed/teddy`,
//! MIT/Apache-2.0).
//!
//! How it works. Literals are put into 8 buckets. For each of the first
//! `mask_len` bytes of the literals (1 to 3, capped by the shortest literal)
//! there are two 16-entry tables, one indexed by the low nibble of a byte and
//! one by the high nibble. Entry `x` holds the set of buckets (one bit each)
//! that have a literal whose byte at that offset has nibble `x`. One byte
//! shuffle (`pshufb` / `tbl`) looks up a whole vector of haystack bytes at
//! once. ANDing the low/high lookups for every offset gives, for each
//! haystack position, the buckets that may have a literal starting there.
//! Only those positions are verified with a full compare.
//!
//! Match semantics are leftmost-first: the earliest start wins, and among
//! literals that start there, the lowest literal index wins. Positions are
//! verified in ascending order, so the earliest start is found first. For
//! the tie-break, literals that share the same low-nibble prefix of length
//! `mask_len` always go into the same bucket. Two literals that match at the
//! same position share their first `mask_len` bytes, so they are in one
//! bucket, and each bucket lists its literals in index order. This is the
//! same argument as in `aho-corasick`'s `Teddy::new`.
//!
//! Cost: O(n) vector steps plus verification. Verification of one candidate
//! is at most the total length of the literals in its bucket, so the worst
//! case is O(n · Σ|literal|) for adversarial input. With ≤ 64 literals that
//! is a constant factor per byte, not a dependence on n.
//!
//! The byte shuffle has no portable `@Vector` form, so Teddy needs SSSE3 or
//! AVX2 on x86 and NEON on aarch64. On other targets `init` returns null and
//! the caller uses Aho-Corasick instead.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");

/// Vector width used by Teddy on this target, or 0 when Teddy is not
/// available.
pub const vector_len: comptime_int = blk: {
    const cpu = builtin.cpu;
    if (cpu.has(.x86, .avx2)) break :blk 32;
    if (cpu.has(.x86, .ssse3)) break :blk 16;
    if (cpu.has(.aarch64, .neon)) break :blk 16;
    break :blk 0;
};

/// True when `Teddy.init` can succeed on this target.
pub const available = vector_len != 0;

/// The most literals one Teddy searcher accepts.
pub const max_literals = 64;
const num_buckets = 8;
const max_mask_len = 3;

const TV = if (available) @Vector(vector_len, u8) else void;
const Mask = if (available) @Int(.unsigned, vector_len) else void;

/// Per-lane table lookup: `out[i] = table[idx[i] & 15]` within each 16-byte
/// lane. `idx` values are always < 16 here.
inline fn shuffle(table: TV, idx: TV) TV {
    const cpu = builtin.cpu;
    if (comptime cpu.has(.x86, .avx)) {
        return asm ("vpshufb %[idx], %[t], %[r]"
            : [r] "=x" (-> TV),
            : [t] "x" (table),
              [idx] "x" (idx),
        );
    } else if (comptime cpu.arch.isX86()) {
        var r = table;
        asm ("pshufb %[idx], %[r]"
            : [r] "+x" (r),
            : [idx] "x" (idx),
        );
        return r;
    } else if (comptime cpu.arch.isAarch64()) {
        return asm ("tbl %[r].16b, {%[t].16b}, %[idx].16b"
            : [r] "=w" (-> TV),
            : [t] "w" (table),
              [idx] "w" (idx),
        );
    } else {
        @compileError("Teddy shuffle not available on this target");
    }
}

/// A Teddy searcher. Borrows its literals; they must outlive it.
pub const Teddy = struct {
    literals: []const []const u8,
    min_len: usize,
    mask_len: usize,
    /// Low/high nibble tables per fingerprint byte.
    lo: [max_mask_len][16]u8,
    hi: [max_mask_len][16]u8,
    /// Literal indices grouped by bucket: bucket `b` is
    /// `bucket_ids[bucket_start[b]..bucket_start[b + 1]]`, in index order.
    bucket_ids: []u32,
    bucket_start: [num_buckets + 1]u32,

    /// Builds a Teddy searcher, or returns null when Teddy does not apply:
    /// no SIMD shuffle on this target, no literals, more than 64 literals,
    /// or an empty literal.
    pub fn init(gpa: std.mem.Allocator, literals: []const []const u8) !?Teddy {
        if (!available) return null;
        if (literals.len == 0 or literals.len > max_literals) return null;
        var min_len: usize = std.math.maxInt(usize);
        for (literals) |lit| min_len = @min(min_len, lit.len);
        if (min_len == 0) return null;
        const mask_len = @min(min_len, max_mask_len);

        // Group by low-nibble prefix (needed for leftmost-first, see the
        // file comment), then spread groups over buckets as aho-corasick
        // does: bucket = 7 - (first literal index of the group % 8).
        var bucket_of: [max_literals]u8 = undefined;
        var group_key: [max_literals]u16 = undefined;
        var group_bucket: [max_literals]u8 = undefined;
        var ngroups: usize = 0;
        for (literals, 0..) |lit, id| {
            var key: u16 = 0;
            for (lit[0..mask_len]) |b| key = (key << 4) | (b & 0x0f);
            const g = std.mem.indexOfScalar(u16, group_key[0..ngroups], key) orelse g: {
                group_key[ngroups] = key;
                group_bucket[ngroups] = @intCast(num_buckets - 1 - (id % num_buckets));
                ngroups += 1;
                break :g ngroups - 1;
            };
            bucket_of[id] = group_bucket[g];
        }

        var t: Teddy = .{
            .literals = literals,
            .min_len = min_len,
            .mask_len = mask_len,
            .lo = @splat(@splat(0)),
            .hi = @splat(@splat(0)),
            .bucket_ids = try gpa.alloc(u32, literals.len),
            .bucket_start = @splat(0),
        };
        // Counting sort by bucket keeps index order inside each bucket.
        for (bucket_of[0..literals.len]) |b| t.bucket_start[b + 1] += 1;
        for (1..num_buckets + 1) |b| t.bucket_start[b] += t.bucket_start[b - 1];
        var fill = t.bucket_start;
        for (literals, 0..) |lit, id| {
            const b = bucket_of[id];
            t.bucket_ids[fill[b]] = @intCast(id);
            fill[b] += 1;
            const bit = @as(u8, 1) << @intCast(b);
            for (0..mask_len) |k| {
                t.lo[k][lit[k] & 0x0f] |= bit;
                t.hi[k][lit[k] >> 4] |= bit;
            }
        }
        return t;
    }

    /// Frees the memory of the searcher.
    pub fn deinit(self: *Teddy, gpa: std.mem.Allocator) void {
        gpa.free(self.bucket_ids);
        self.* = undefined;
    }

    /// Leftmost-first match in `haystack[span.start..span.end]`. Spans are
    /// absolute offsets. Literals must fit inside the span.
    pub fn find(self: *const Teddy, haystack: []const u8, span: core.Span) ?core.Match {
        if (span.start > span.end or span.end - span.start < self.min_len) return null;
        if (available) {
            if (span.end - span.start >= vector_len + self.mask_len - 1) {
                return switch (self.mask_len) {
                    1 => self.findSimd(1, haystack, span),
                    2 => self.findSimd(2, haystack, span),
                    else => self.findSimd(3, haystack, span),
                };
            }
        }
        return self.findScalar(haystack, span);
    }

    /// The lowest-index literal that matches exactly at `span.start`.
    pub fn prefix(self: *const Teddy, haystack: []const u8, span: core.Span) ?core.Match {
        if (span.start > span.end) return null;
        const hay = haystack[span.start..span.end];
        for (self.literals, 0..) |lit, id| {
            if (std.mem.startsWith(u8, hay, lit)) return .{
                .pattern = @intCast(id),
                .span = .{ .start = span.start, .end = span.start + lit.len },
            };
        }
        return null;
    }

    /// Checks every literal of the buckets in `bits` at `pos`.
    inline fn verify(self: *const Teddy, haystack: []const u8, end: usize, pos: usize, bits: u8) ?core.Match {
        var b = bits;
        const hay = haystack[pos..end];
        while (b != 0) : (b &= b - 1) {
            const bucket = @ctz(b);
            for (self.bucket_ids[self.bucket_start[bucket]..self.bucket_start[bucket + 1]]) |id| {
                const lit = self.literals[id];
                if (std.mem.startsWith(u8, hay, lit)) return .{
                    .pattern = id,
                    .span = .{ .start = pos, .end = pos + lit.len },
                };
            }
        }
        return null;
    }

    fn findScalar(self: *const Teddy, haystack: []const u8, span: core.Span) ?core.Match {
        var pos = span.start;
        const last = span.end - self.min_len;
        while (pos <= last) : (pos += 1) {
            var bits: u8 = 0xff;
            for (0..self.mask_len) |k| {
                const c = haystack[pos + k];
                bits &= self.lo[k][c & 0x0f] & self.hi[k][c >> 4];
            }
            if (bits != 0) {
                if (self.verify(haystack, span.end, pos, bits)) |m| return m;
            }
        }
        return null;
    }

    fn findSimd(self: *const Teddy, comptime mask_len: usize, haystack: []const u8, span: core.Span) ?core.Match {
        var lo: [mask_len]TV = undefined;
        var hi: [mask_len]TV = undefined;
        inline for (0..mask_len) |k| {
            lo[k] = splatTable(self.lo[k]);
            hi[k] = splatTable(self.hi[k]);
        }
        const nib: TV = @splat(0x0f);
        const zero: TV = @splat(0);
        // Last chunk start whose loads stay inside the span.
        const max = span.end - (vector_len + mask_len - 1);
        var cur = span.start;
        var skip_below: usize = 0;
        while (true) {
            var res: TV = @splat(0xff);
            inline for (0..mask_len) |k| {
                const chunk: TV = haystack[cur + k ..][0..vector_len].*;
                res &= shuffle(lo[k], chunk & nib) & shuffle(hi[k], chunk >> @splat(4));
            }
            var m: Mask = @bitCast(res != zero);
            m &= ~@as(Mask, 0) << @intCast(skip_below);
            if (m != 0) {
                const arr: [vector_len]u8 = res;
                while (m != 0) : (m &= m - 1) {
                    const lane = @ctz(m);
                    if (self.verify(haystack, span.end, cur + lane, arr[lane])) |found| return found;
                }
            }
            if (cur == max) return null;
            if (cur + vector_len <= max) {
                cur += vector_len;
            } else {
                skip_below = cur + vector_len - max;
                cur = max;
            }
        }
    }

    inline fn splatTable(t: [16]u8) TV {
        var a: [vector_len]u8 = undefined;
        inline for (0..vector_len / 16) |i| @memcpy(a[i * 16 ..][0..16], &t);
        return a;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Naive leftmost-first reference.
fn naive(lits: []const []const u8, hay: []const u8, span: core.Span) ?core.Match {
    var pos = span.start;
    while (pos <= span.end) : (pos += 1) {
        for (lits, 0..) |lit, id| {
            if (std.mem.startsWith(u8, hay[pos..span.end], lit)) return .{
                .pattern = @intCast(id),
                .span = .{ .start = pos, .end = pos + lit.len },
            };
        }
    }
    return null;
}

test "teddy basics and leftmost-first ties" {
    if (!available) return error.SkipZigTest;
    const gpa = testing.allocator;
    const lits = [_][]const u8{ "samwise", "sam", "frodo", "pippin", "merry" };
    var t = (try Teddy.init(gpa, &lits)).?;
    defer t.deinit(gpa);
    const hay = "the hobbits: pippin, merry, samwise and frodo ...................";
    const m = t.find(hay, .{ .start = 0, .end = hay.len }).?;
    try testing.expectEqual(@as(core.PatternID, 3), m.pattern);
    try testing.expectEqual(@as(usize, 13), m.span.start);
    const m2 = t.find(hay, .{ .start = 22, .end = hay.len }).?;
    // "samwise" (index 0) beats "sam" (index 1) at the same start.
    try testing.expectEqual(@as(core.PatternID, 0), m2.pattern);
    try testing.expectEqual(core.Span{ .start = 28, .end = 35 }, m2.span);
    // Reversed order: "sam" wins.
    const lits2 = [_][]const u8{ "sam", "samwise" };
    var t2 = (try Teddy.init(gpa, &lits2)).?;
    defer t2.deinit(gpa);
    try testing.expectEqual(core.Span{ .start = 28, .end = 31 }, t2.find(hay, .{ .start = 0, .end = hay.len }).?.span);
    try testing.expectEqual(@as(?core.Match, null), t2.find(hay, .{ .start = 29, .end = hay.len }));
    try testing.expectEqual(core.Span{ .start = 28, .end = 31 }, t2.prefix(hay, .{ .start = 28, .end = hay.len }).?.span);
}

test "teddy rejects unsuitable sets" {
    const gpa = testing.allocator;
    try testing.expectEqual(@as(?Teddy, null), try Teddy.init(gpa, &.{}));
    try testing.expectEqual(@as(?Teddy, null), try Teddy.init(gpa, &.{ "a", "" }));
    var many: [65][]const u8 = @splat("x");
    try testing.expectEqual(@as(?Teddy, null), try Teddy.init(gpa, &many));
}

test "teddy differential vs naive" {
    if (!available) return error.SkipZigTest;
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_0003);
    const r = prng.random();
    var hbuf: [400]u8 = undefined;
    var lbuf: [64][12]u8 = undefined;
    var lits: [64][]const u8 = undefined;
    var iter: usize = 0;
    while (iter < 6000) : (iter += 1) {
        const alpha: u16 = switch (r.uintLessThan(u8, 4)) {
            0 => 2,
            1 => 4,
            2 => 20,
            else => 256,
        };
        const hlen = r.uintLessThan(usize, 301);
        const hay = hbuf[r.uintLessThan(usize, 33)..][0..hlen];
        for (hay) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
        const nlits = 1 + r.uintLessThan(usize, 64);
        const maxl = 1 + r.uintLessThan(usize, 12);
        for (0..nlits) |i| {
            const l = 1 + r.uintLessThan(usize, maxl);
            if (r.uintLessThan(u8, 3) == 0 and hlen >= l) {
                const at = r.uintLessThan(usize, hlen - l + 1);
                @memcpy(lbuf[i][0..l], hay[at..][0..l]);
            } else {
                for (lbuf[i][0..l]) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
            }
            lits[i] = lbuf[i][0..l];
        }
        var t = (try Teddy.init(gpa, lits[0..nlits])).?;
        defer t.deinit(gpa);
        var s = r.uintLessThan(usize, hlen + 1);
        var e = r.uintLessThan(usize, hlen + 1);
        if (r.boolean()) {
            s = 0;
            e = hlen;
        } else if (s > e) std.mem.swap(usize, &s, &e);
        const span: core.Span = .{ .start = s, .end = e };
        testing.expectEqual(naive(lits[0..nlits], hay, span), t.find(hay, span)) catch |err| {
            std.debug.print("hay={any} span={any}\nlits={any}\n", .{ hay, span, lits[0..nlits] });
            return err;
        };
        // prefix() is "naive at span.start only".
        const want_prefix = blk: {
            for (lits[0..nlits], 0..) |lit, id| {
                if (std.mem.startsWith(u8, hay[s..e], lit))
                    break :blk core.Match{ .pattern = @intCast(id), .span = .{ .start = s, .end = s + lit.len } };
            }
            break :blk null;
        };
        try testing.expectEqual(want_prefix, t.prefix(hay, span));
    }
}
