//! Byte search: `memchr`, `memchr2`, `memchr3` and their reverse forms.
//!
//! The design follows the `memchr` crate by Andrew Gallant
//! (https://github.com/BurntSushi/memchr, MIT/Apache-2.0): compare whole
//! vectors against splatted needles, process four vectors per loop step in
//! the hot loop, and finish with one overlapping vector load that ends exactly
//! at the end of the slice. That last load re-reads bytes that were already
//! checked instead of reading past the slice, so no load ever leaves the
//! haystack.
//!
//! Vector width is chosen at comptime from the target features:
//! 32 bytes with AVX2, 16 bytes with SSE2 / NEON / WASM simd128, and a
//! scalar loop on every other target.

const std = @import("std");
const builtin = @import("builtin");

/// Vector width in bytes for the target, or 0 when the target has no
/// usable SIMD unit and every routine runs its scalar loop.
pub const vector_len: comptime_int = blk: {
    const cpu = builtin.cpu;
    if (cpu.has(.x86, .avx2)) break :blk 32;
    if (cpu.has(.x86, .sse2)) break :blk 16;
    if (cpu.has(.aarch64, .neon)) break :blk 16;
    if (cpu.has(.arm, .neon)) break :blk 16;
    if (cpu.has(.wasm, .simd128)) break :blk 16;
    break :blk 0;
};

/// True when the routines in this file use vector code on this target.
pub const has_simd = vector_len != 0;

const V = if (has_simd) @Vector(vector_len, u8) else void;
/// Integer with one bit per vector lane.
const Mask = if (has_simd) @Int(.unsigned, vector_len) else void;

/// Index of the first `n1` in `haystack`.
pub fn memchr(n1: u8, haystack: []const u8) ?usize {
    return findAny(1, .{n1}, haystack);
}

/// Index of the first byte in `haystack` equal to `n1` or `n2`.
pub fn memchr2(n1: u8, n2: u8, haystack: []const u8) ?usize {
    return findAny(2, .{ n1, n2 }, haystack);
}

/// Index of the first byte in `haystack` equal to `n1`, `n2` or `n3`.
pub fn memchr3(n1: u8, n2: u8, n3: u8, haystack: []const u8) ?usize {
    return findAny(3, .{ n1, n2, n3 }, haystack);
}

/// Index of the last `n1` in `haystack`.
pub fn memrchr(n1: u8, haystack: []const u8) ?usize {
    return rfindAny(1, .{n1}, haystack);
}

/// Index of the last byte in `haystack` equal to `n1` or `n2`.
pub fn memrchr2(n1: u8, n2: u8, haystack: []const u8) ?usize {
    return rfindAny(2, .{ n1, n2 }, haystack);
}

/// Index of the last byte in `haystack` equal to `n1`, `n2` or `n3`.
pub fn memrchr3(n1: u8, n2: u8, n3: u8, haystack: []const u8) ?usize {
    return rfindAny(3, .{ n1, n2, n3 }, haystack);
}

inline fn scalarHit(comptime k: usize, needles: [k]u8, b: u8) bool {
    inline for (needles) |n| {
        if (b == n) return true;
    }
    return false;
}

fn scalarFind(comptime k: usize, needles: [k]u8, haystack: []const u8) ?usize {
    for (haystack, 0..) |b, i| {
        if (scalarHit(k, needles, b)) return i;
    }
    return null;
}

fn scalarRFind(comptime k: usize, needles: [k]u8, haystack: []const u8) ?usize {
    var i = haystack.len;
    while (i > 0) {
        i -= 1;
        if (scalarHit(k, needles, haystack[i])) return i;
    }
    return null;
}

inline fn load(haystack: []const u8, at: usize) V {
    return haystack[at..][0..vector_len].*;
}

inline fn eqAny(comptime k: usize, splats: [k]V, chunk: V) @Vector(vector_len, bool) {
    var eq = chunk == splats[0];
    inline for (1..k) |j| eq = eq | (chunk == splats[j]);
    return eq;
}

inline fn toMask(eq: @Vector(vector_len, bool)) Mask {
    return @bitCast(eq);
}

fn findAny(comptime k: usize, needles: [k]u8, haystack: []const u8) ?usize {
    if (!has_simd or haystack.len < vector_len) return scalarFind(k, needles, haystack);
    var splats: [k]V = undefined;
    inline for (0..k) |j| splats[j] = @splat(needles[j]);

    const len = haystack.len;
    var i: usize = 0;
    // Hot loop: four vectors per step, one combined branch.
    while (i + 4 * vector_len <= len) : (i += 4 * vector_len) {
        const e0 = eqAny(k, splats, load(haystack, i));
        const e1 = eqAny(k, splats, load(haystack, i + vector_len));
        const e2 = eqAny(k, splats, load(haystack, i + 2 * vector_len));
        const e3 = eqAny(k, splats, load(haystack, i + 3 * vector_len));
        if (@reduce(.Or, (e0 | e1) | (e2 | e3))) {
            const m0 = toMask(e0);
            if (m0 != 0) return i + @ctz(m0);
            const m1 = toMask(e1);
            if (m1 != 0) return i + vector_len + @ctz(m1);
            const m2 = toMask(e2);
            if (m2 != 0) return i + 2 * vector_len + @ctz(m2);
            return i + 3 * vector_len + @ctz(toMask(e3));
        }
    }
    while (i + vector_len <= len) : (i += vector_len) {
        const m = toMask(eqAny(k, splats, load(haystack, i)));
        if (m != 0) return i + @ctz(m);
    }
    if (i < len) {
        // Overlapping final load. Lanes before `i` were already checked and
        // had no hit, so the first set bit is at or after `i`.
        const at = len - vector_len;
        const m = toMask(eqAny(k, splats, load(haystack, at)));
        if (m != 0) return at + @ctz(m);
    }
    return null;
}

fn rfindAny(comptime k: usize, needles: [k]u8, haystack: []const u8) ?usize {
    if (!has_simd or haystack.len < vector_len) return scalarRFind(k, needles, haystack);
    var splats: [k]V = undefined;
    inline for (0..k) |j| splats[j] = @splat(needles[j]);

    const top = vector_len - 1;
    // `end` is the exclusive end of the unchecked prefix.
    var end = haystack.len;
    while (end >= 4 * vector_len) : (end -= 4 * vector_len) {
        const b = end - 4 * vector_len;
        const e0 = eqAny(k, splats, load(haystack, b));
        const e1 = eqAny(k, splats, load(haystack, b + vector_len));
        const e2 = eqAny(k, splats, load(haystack, b + 2 * vector_len));
        const e3 = eqAny(k, splats, load(haystack, b + 3 * vector_len));
        if (@reduce(.Or, (e0 | e1) | (e2 | e3))) {
            const m3 = toMask(e3);
            if (m3 != 0) return b + 3 * vector_len + top - @clz(m3);
            const m2 = toMask(e2);
            if (m2 != 0) return b + 2 * vector_len + top - @clz(m2);
            const m1 = toMask(e1);
            if (m1 != 0) return b + vector_len + top - @clz(m1);
            return b + top - @clz(toMask(e0));
        }
    }
    while (end >= vector_len) : (end -= vector_len) {
        const b = end - vector_len;
        const m = toMask(eqAny(k, splats, load(haystack, b)));
        if (m != 0) return b + top - @clz(m);
    }
    if (end > 0) {
        // Overlapping first load: lanes at or after `end` had no hit.
        const m = toMask(eqAny(k, splats, load(haystack, 0)));
        if (m != 0) return top - @clz(m);
    }
    return null;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "memchr basics" {
    try testing.expectEqual(@as(?usize, null), memchr('a', ""));
    try testing.expectEqual(@as(?usize, 0), memchr('a', "a"));
    try testing.expectEqual(@as(?usize, 3), memchr('d', "abcd"));
    try testing.expectEqual(@as(?usize, null), memchr('z', "abcd"));
    try testing.expectEqual(@as(?usize, 1), memchr2('z', 'b', "abcb"));
    try testing.expectEqual(@as(?usize, 2), memchr3('x', 'y', 'c', "abcb"));
    try testing.expectEqual(@as(?usize, 3), memrchr('b', "abcb"));
    try testing.expectEqual(@as(?usize, 2), memrchr2('c', 'a', "abcb"));
    try testing.expectEqual(@as(?usize, 0), memrchr3('a', 'y', 'z', "abcb"));
    try testing.expectEqual(@as(?usize, null), memrchr('a', ""));
}

test "memchr long haystack, hit in every lane position" {
    var buf: [300]u8 = @splat('.');
    for (0..buf.len) |pos| {
        buf[pos] = 'x';
        try testing.expectEqual(@as(?usize, pos), memchr('x', &buf));
        try testing.expectEqual(@as(?usize, pos), memrchr('x', &buf));
        try testing.expectEqual(@as(?usize, pos), memchr3('q', 'x', 'r', &buf));
        try testing.expectEqual(@as(?usize, pos), memrchr2('x', 'r', &buf));
        buf[pos] = '.';
    }
    try testing.expectEqual(@as(?usize, null), memchr('x', &buf));
    try testing.expectEqual(@as(?usize, null), memrchr('x', &buf));
}

fn naiveFind(needles: []const u8, hay: []const u8) ?usize {
    for (hay, 0..) |b, i| if (std.mem.indexOfScalar(u8, needles, b) != null) return i;
    return null;
}

fn naiveRFind(needles: []const u8, hay: []const u8) ?usize {
    var i = hay.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.indexOfScalar(u8, needles, hay[i]) != null) return i;
    }
    return null;
}

test "memchr differential vs naive" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0001);
    const r = prng.random();
    var buf: [400]u8 = undefined;
    var iter: usize = 0;
    while (iter < 20000) : (iter += 1) {
        // Unaligned start and an alphabet from 2 to 256 symbols.
        const off = r.uintLessThan(usize, 33);
        const len = r.uintLessThan(usize, 301);
        const alpha: u16 = switch (r.uintLessThan(u8, 4)) {
            0 => 2,
            1 => 4,
            2 => 26,
            else => 256,
        };
        const hay = buf[off..][0..len];
        for (hay) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
        const n = [3]u8{
            @intCast(r.uintLessThan(u16, alpha)),
            @intCast(r.uintLessThan(u16, alpha)),
            @intCast(r.uintLessThan(u16, alpha)),
        };
        try testing.expectEqual(naiveFind(n[0..1], hay), memchr(n[0], hay));
        try testing.expectEqual(naiveFind(n[0..2], hay), memchr2(n[0], n[1], hay));
        try testing.expectEqual(naiveFind(n[0..3], hay), memchr3(n[0], n[1], n[2], hay));
        try testing.expectEqual(naiveRFind(n[0..1], hay), memrchr(n[0], hay));
        try testing.expectEqual(naiveRFind(n[0..2], hay), memrchr2(n[0], n[1], hay));
        try testing.expectEqual(naiveRFind(n[0..3], hay), memrchr3(n[0], n[1], n[2], hay));
        // Needle bytes that never occur (alphabet is below 0xff when < 256).
        if (alpha < 256) {
            try testing.expectEqual(@as(?usize, null), memchr(0xff, hay));
            try testing.expectEqual(@as(?usize, null), memrchr3(0xff, 0xfe, 0xfd, hay));
        }
    }
}
