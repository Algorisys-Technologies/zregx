//! Substring search: a forward `Finder` and a reverse `FinderRev`.
//!
//! Forward search runs in two stages:
//!
//! 1. A SIMD "packed pair" candidate filter. Two bytes of the needle that are
//!    rare in typical text are chosen with a static byte-frequency rank table.
//!    Each step compares a vector of haystack bytes at both offsets against
//!    the two bytes and only positions where both agree are verified with a
//!    full compare. This is the `generic::packedpair` design from the
//!    `memchr` crate (https://github.com/BurntSushi/memchr, MIT/Apache-2.0),
//!    itself based on Wojciech Muła's "SIMD-friendly algorithms for substring
//!    searching" (http://0x80.pl/articles/simd-strfind.html).
//! 2. Two-Way (Crochemore-Perrin), a worst-case linear algorithm with O(1)
//!    space. Ported closely from `memchr`'s `arch::all::twoway`.
//!
//! The packed-pair stage alone is O(n·m) in the worst case (every position a
//! candidate, every verify nearly succeeds, e.g. needle `aaa…ab` in a
//! haystack of `a`s). To keep the whole search linear, the finder counts the
//! bytes spent on verification. Once that exceeds a budget proportional to
//! the haystack consumed so far, it hands the rest of the haystack to
//! Two-Way. Total work is O(n + m) either way.
//!
//! A `Finder` borrows its needle. The needle must outlive the finder.

const std = @import("std");
const mc = @import("memchr.zig");

const vector_len = mc.vector_len;
const has_simd = mc.has_simd;
const V = if (has_simd) @Vector(vector_len, u8) else void;
const Mask = if (has_simd) @Int(.unsigned, vector_len) else void;

/// Forward substring searcher, built once per needle.
pub const Finder = struct {
    needle: []const u8,
    /// Offsets of the two rare bytes in the needle (distinct when len ≥ 2).
    index1: usize = 0,
    index2: usize = 0,
    twoway: TwoWay = .{},

    /// Builds a finder. O(m) time, no allocation. `needle` is borrowed.
    pub fn init(needle: []const u8) Finder {
        var f: Finder = .{ .needle = needle };
        if (needle.len >= 2) {
            const p = rarePair(needle);
            f.index1 = p[0];
            f.index2 = p[1];
            f.twoway = TwoWay.forward(needle);
        }
        return f;
    }

    /// Start of the first occurrence of the needle in `haystack`.
    /// An empty needle matches at 0.
    pub fn find(self: *const Finder, haystack: []const u8) ?usize {
        const n = self.needle;
        if (n.len == 0) return 0;
        if (n.len == 1) return mc.memchr(n[0], haystack);
        if (n.len > haystack.len) return null;
        if (has_simd) {
            const min_len = @max(n.len, @max(self.index1, self.index2) + vector_len);
            if (haystack.len >= min_len) return self.findPackedPair(haystack, min_len);
        }
        return self.twoway.find(haystack, n);
    }

    fn findPackedPair(self: *const Finder, haystack: []const u8, min_len: usize) ?usize {
        const n = self.needle;
        const v1: V = @splat(n[self.index1]);
        const v2: V = @splat(n[self.index2]);
        // Last start offset a full pair of vector loads may use.
        const max = haystack.len - min_len;
        // Verification budget: a few full verifies up front, then two bytes
        // per haystack byte consumed. Past it, Two-Way finishes the search.
        var spent: usize = 0;
        const base_budget = 4 * n.len + 256;

        var cur: usize = 0;
        var skip_below: usize = 0; // lanes already checked in the overlap chunk
        while (true) {
            const c1: V = haystack[cur + self.index1 ..][0..vector_len].*;
            const c2: V = haystack[cur + self.index2 ..][0..vector_len].*;
            var m: Mask = @bitCast((c1 == v1) & (c2 == v2));
            m &= ~@as(Mask, 0) << @intCast(skip_below);
            while (m != 0) {
                const pos = cur + @ctz(m);
                if (pos + n.len > haystack.len) return null;
                if (spent > base_budget + 2 * pos) {
                    // Stage 2: everything before `pos` is known to not match.
                    const rest = self.twoway.find(haystack[pos..], n) orelse return null;
                    return pos + rest;
                }
                spent += n.len;
                if (std.mem.eql(u8, haystack[pos..][0..n.len], n)) return pos;
                m &= m - 1;
            }
            if (cur == max) return null;
            if (cur + vector_len <= max) {
                cur += vector_len;
            } else {
                // Final chunk overlaps the previous one; mask out lanes that
                // were already checked.
                skip_below = cur + vector_len - max;
                cur = max;
            }
        }
    }
};

/// Reverse substring searcher (Two-Way, no SIMD stage). Worst-case linear.
/// The needle is borrowed.
pub const FinderRev = struct {
    needle: []const u8,
    twoway: TwoWay = .{},

    /// A reverse searcher for `needle`. The needle is borrowed and must outlive
    /// the finder.
    pub fn init(needle: []const u8) FinderRev {
        var f: FinderRev = .{ .needle = needle };
        if (needle.len >= 2) f.twoway = TwoWay.reverse(needle);
        return f;
    }

    /// Start of the last occurrence of the needle in `haystack`.
    /// An empty needle matches at `haystack.len`.
    pub fn rfind(self: *const FinderRev, haystack: []const u8) ?usize {
        const n = self.needle;
        if (n.len == 0) return haystack.len;
        if (n.len == 1) return mc.memrchr(n[0], haystack);
        if (n.len > haystack.len) return null;
        return self.twoway.rfind(haystack, n);
    }
};

/// One-shot forward search. Prefer `Finder` when the needle is reused.
pub fn find(haystack: []const u8, needle: []const u8) ?usize {
    return Finder.init(needle).find(haystack);
}

/// One-shot reverse search.
pub fn rfind(haystack: []const u8, needle: []const u8) ?usize {
    return FinderRev.init(needle).rfind(haystack);
}

// ------------------------------------------------------------ rare pair

/// Heuristic background frequency rank of each byte (higher = more common).
/// Copied from `memchr`'s `arch/all/packedpair/default_rank.rs`.
pub const byte_rank: [256]u8 = .{
    55,  52,  51,  50,  49,  48,  47,  46,  45,  103, 242, 66,  67,  229, 44,  43,
    42,  41,  40,  39,  38,  37,  36,  35,  34,  33,  56,  32,  31,  30,  29,  28,
    255, 148, 164, 149, 136, 160, 155, 173, 221, 222, 134, 122, 232, 202, 215, 224,
    208, 220, 204, 187, 183, 179, 177, 168, 178, 200, 226, 195, 154, 184, 174, 126,
    120, 191, 157, 194, 170, 189, 162, 161, 150, 193, 142, 137, 171, 176, 185, 167,
    186, 112, 175, 192, 188, 156, 140, 143, 123, 133, 128, 147, 138, 146, 114, 223,
    151, 249, 216, 238, 236, 253, 227, 218, 230, 247, 135, 180, 241, 233, 246, 244,
    231, 139, 245, 243, 251, 235, 201, 196, 240, 214, 152, 182, 205, 181, 127, 27,
    212, 211, 210, 213, 228, 197, 169, 159, 131, 172, 105, 80,  98,  96,  97,  81,
    207, 145, 116, 115, 144, 130, 153, 121, 107, 132, 109, 110, 124, 111, 82,  108,
    118, 141, 113, 129, 119, 125, 165, 117, 92,  106, 83,  72,  99,  93,  65,  79,
    166, 237, 163, 199, 190, 225, 209, 203, 198, 217, 219, 206, 234, 248, 158, 239,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
};

/// Offsets of the two rarest bytes among the first 256 needle bytes. The
/// offsets differ; the bytes may be equal in degenerate needles.
/// Same selection as `memchr`'s `packedpair::Pair::with_ranker`.
fn rarePair(needle: []const u8) [2]usize {
    std.debug.assert(needle.len >= 2);
    var rare1 = needle[0];
    var index1: usize = 0;
    var rare2 = needle[1];
    var index2: usize = 1;
    if (byte_rank[rare2] < byte_rank[rare1]) {
        std.mem.swap(u8, &rare1, &rare2);
        std.mem.swap(usize, &index1, &index2);
    }
    const lim = @min(needle.len, 256);
    for (needle[0..lim], 0..) |b, i| {
        if (i < 2) continue;
        if (byte_rank[b] < byte_rank[rare1]) {
            rare2 = rare1;
            index2 = index1;
            rare1 = b;
            index1 = i;
        } else if (b != rare1 and byte_rank[b] < byte_rank[rare2]) {
            rare2 = b;
            index2 = i;
        }
    }
    std.debug.assert(index1 != index2);
    return .{ index1, index2 };
}

// --------------------------------------------------------------- Two-Way
//
// Ported from `memchr`'s `arch/all/twoway.rs` (MIT/Apache-2.0).

const Shift = union(enum) {
    small: usize, // period
    large: usize, // shift
};

const TwoWay = struct {
    /// Bloom-ish set of `byte % 64` for every needle byte, for quick skips.
    byteset: u64 = 0,
    critical_pos: usize = 0,
    shift: Shift = .{ .large = 1 },

    fn byteSet(needle: []const u8) u64 {
        var bits: u64 = 0;
        for (needle) |b| bits |= @as(u64, 1) << @intCast(b % 64);
        return bits;
    }

    inline fn contains(self: TwoWay, b: u8) bool {
        return self.byteset & (@as(u64, 1) << @intCast(b % 64)) != 0;
    }

    fn forward(needle: []const u8) TwoWay {
        const min_s = Suffix.forward(needle, .minimal);
        const max_s = Suffix.forward(needle, .maximal);
        const period_lb, const crit = if (min_s.pos > max_s.pos)
            .{ min_s.period, min_s.pos }
        else
            .{ max_s.period, max_s.pos };
        const large = @max(crit, needle.len - crit);
        var shift: Shift = .{ .large = large };
        if (crit * 2 < needle.len) {
            const u = needle[0..crit];
            const v = needle[crit..];
            // Rust: is_suffix(&v[..period], u)
            if (period_lb <= v.len and std.mem.endsWith(u8, v[0..period_lb], u)) shift = .{ .small = period_lb };
        }
        return .{ .byteset = byteSet(needle), .critical_pos = crit, .shift = shift };
    }

    fn reverse(needle: []const u8) TwoWay {
        const min_s = Suffix.reverse(needle, .minimal);
        const max_s = Suffix.reverse(needle, .maximal);
        const period_lb, const crit = if (min_s.pos < max_s.pos)
            .{ min_s.period, min_s.pos }
        else
            .{ max_s.period, max_s.pos };
        const large = @max(crit, needle.len - crit);
        var shift: Shift = .{ .large = large };
        if ((needle.len - crit) * 2 < needle.len) {
            const v = needle[0..crit];
            const u = needle[crit..];
            // Rust: is_prefix(&v[v.len() - period..], u)
            if (period_lb <= v.len and std.mem.startsWith(u8, v[v.len - period_lb ..], u)) shift = .{ .small = period_lb };
        }
        return .{ .byteset = byteSet(needle), .critical_pos = crit, .shift = shift };
    }

    fn find(self: TwoWay, haystack: []const u8, needle: []const u8) ?usize {
        if (needle.len == 0) return 0;
        const last = needle.len - 1;
        const crit = self.critical_pos;
        var pos: usize = 0;
        switch (self.shift) {
            .small => |period| {
                var shift: usize = 0;
                while (pos + needle.len <= haystack.len) {
                    if (!self.contains(haystack[pos + last])) {
                        pos += needle.len;
                        shift = 0;
                        continue;
                    }
                    var i = @max(crit, shift);
                    while (i < needle.len and needle[i] == haystack[pos + i]) i += 1;
                    if (i < needle.len) {
                        pos += i - crit + 1;
                        shift = 0;
                    } else {
                        var j = crit;
                        while (j > shift and needle[j] == haystack[pos + j]) j -= 1;
                        if (j <= shift and needle[shift] == haystack[pos + shift]) return pos;
                        pos += period;
                        shift = needle.len - period;
                    }
                }
            },
            .large => |shift| {
                outer: while (pos + needle.len <= haystack.len) {
                    if (!self.contains(haystack[pos + last])) {
                        pos += needle.len;
                        continue;
                    }
                    var i = crit;
                    while (i < needle.len and needle[i] == haystack[pos + i]) i += 1;
                    if (i < needle.len) {
                        pos += i - crit + 1;
                    } else {
                        var j = crit;
                        while (j > 0) {
                            j -= 1;
                            if (needle[j] != haystack[pos + j]) {
                                pos += shift;
                                continue :outer;
                            }
                        }
                        return pos;
                    }
                }
            },
        }
        return null;
    }

    fn rfind(self: TwoWay, haystack: []const u8, needle: []const u8) ?usize {
        const nlen = needle.len;
        if (nlen == 0) return haystack.len;
        const crit = self.critical_pos;
        const first = needle[0];
        var pos = haystack.len;
        switch (self.shift) {
            .small => |period| {
                var shift = nlen;
                while (pos >= nlen) {
                    if (!self.contains(haystack[pos - nlen])) {
                        pos -= nlen;
                        shift = nlen;
                        continue;
                    }
                    var i = @min(crit, shift);
                    while (i > 0 and needle[i - 1] == haystack[pos - nlen + i - 1]) i -= 1;
                    if (i > 0 or first != haystack[pos - nlen]) {
                        pos -= crit - i + 1;
                        shift = nlen;
                    } else {
                        var j = crit;
                        while (j < shift and needle[j] == haystack[pos - nlen + j]) j += 1;
                        if (j >= shift) return pos - nlen;
                        pos -= period;
                        shift = period;
                    }
                }
            },
            .large => |shift| {
                while (pos >= nlen) {
                    if (!self.contains(haystack[pos - nlen])) {
                        pos -= nlen;
                        continue;
                    }
                    var i = crit;
                    while (i > 0 and needle[i - 1] == haystack[pos - nlen + i - 1]) i -= 1;
                    if (i > 0 or first != haystack[pos - nlen]) {
                        pos -= crit - i + 1;
                    } else {
                        var j = crit;
                        while (j < nlen and needle[j] == haystack[pos - nlen + j]) j += 1;
                        if (j == nlen) return pos - nlen;
                        pos -= shift;
                    }
                }
            },
        }
        return null;
    }
};

const SuffixKind = enum { minimal, maximal };
const SuffixOrdering = enum { accept, skip, push };

fn suffixCmp(kind: SuffixKind, current: u8, candidate: u8) SuffixOrdering {
    return switch (kind) {
        .minimal => if (candidate < current) .accept else if (candidate > current) .skip else .push,
        .maximal => if (candidate > current) .accept else if (candidate < current) .skip else .push,
    };
}

const Suffix = struct {
    pos: usize,
    period: usize,

    fn forward(needle: []const u8, kind: SuffixKind) Suffix {
        var s: Suffix = .{ .pos = 0, .period = 1 };
        var cand: usize = 1;
        var off: usize = 0;
        while (cand + off < needle.len) {
            const current = needle[s.pos + off];
            const candidate = needle[cand + off];
            switch (suffixCmp(kind, current, candidate)) {
                .accept => {
                    s = .{ .pos = cand, .period = 1 };
                    cand += 1;
                    off = 0;
                },
                .skip => {
                    cand += off + 1;
                    off = 0;
                    s.period = cand - s.pos;
                },
                .push => {
                    if (off + 1 == s.period) {
                        cand += s.period;
                        off = 0;
                    } else off += 1;
                },
            }
        }
        return s;
    }

    fn reverse(needle: []const u8, kind: SuffixKind) Suffix {
        var s: Suffix = .{ .pos = needle.len, .period = 1 };
        if (needle.len <= 1) return s;
        var cand: usize = needle.len - 1;
        var off: usize = 0;
        while (off < cand) {
            const current = needle[s.pos - off - 1];
            const candidate = needle[cand - off - 1];
            switch (suffixCmp(kind, current, candidate)) {
                .accept => {
                    s = .{ .pos = cand, .period = 1 };
                    cand -= 1;
                    off = 0;
                },
                .skip => {
                    cand -= off + 1;
                    off = 0;
                    s.period = s.pos - cand;
                },
                .push => {
                    if (off + 1 == s.period) {
                        cand -= s.period;
                        off = 0;
                    } else off += 1;
                },
            }
        }
        return s;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn naiveFind(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.mem.eql(u8, hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn naiveRFind(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len > hay.len) return null;
    var i = hay.len - needle.len + 1;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

test "memmem basics" {
    try testing.expectEqual(@as(?usize, 0), find("abc", ""));
    try testing.expectEqual(@as(?usize, 3), rfind("abc", ""));
    try testing.expectEqual(@as(?usize, null), find("", "a"));
    try testing.expectEqual(@as(?usize, 1), find("abc", "bc"));
    try testing.expectEqual(@as(?usize, null), find("abc", "abcd"));
    try testing.expectEqual(@as(?usize, 0), find("abc", "abc"));
    try testing.expectEqual(@as(?usize, 4), rfind("abcabc", "bc"));
    const hay = "the quick brown fox jumps over the lazy dog, the quick brown fox";
    try testing.expectEqual(@as(?usize, 4), find(hay, "quick brown"));
    try testing.expectEqual(@as(?usize, 49), rfind(hay, "quick brown"));
    try testing.expectEqual(@as(?usize, null), find(hay, "quick red"));
}

test "memmem pathological needles stay correct" {
    // `aaa…ab` against a long run of `a`: every position is a pair candidate.
    var hay: [5000]u8 = @splat('a');
    var needle: [100]u8 = @splat('a');
    needle[99] = 'b';
    const f = Finder.init(&needle);
    try testing.expectEqual(@as(?usize, null), f.find(&hay));
    hay[4999] = 'b';
    try testing.expectEqual(@as(?usize, 4900), f.find(&hay));
    try testing.expectEqual(@as(?usize, 4900), rfind(&hay, &needle));
    needle[99] = 'a';
    needle[0] = 'b';
    hay[4999] = 'a';
    hay[1234] = 'b';
    try testing.expectEqual(@as(?usize, 1234), find(&hay, &needle));
    try testing.expectEqual(@as(?usize, 1234), rfind(&hay, &needle));
}

test "memmem differential vs naive" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0002);
    const r = prng.random();
    var hbuf: [400]u8 = undefined;
    var nbuf: [320]u8 = undefined;
    var iter: usize = 0;
    while (iter < 30000) : (iter += 1) {
        const alpha: u16 = switch (r.uintLessThan(u8, 4)) {
            0 => 2,
            1 => 3,
            2 => 8,
            else => 256,
        };
        const off = r.uintLessThan(usize, 33);
        const hlen = r.uintLessThan(usize, 301);
        const hay = hbuf[off..][0..hlen];
        for (hay) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
        const nlen = switch (r.uintLessThan(u8, 4)) {
            0 => r.uintLessThan(usize, 4),
            1 => r.uintLessThan(usize, 12),
            2 => r.uintLessThan(usize, 40),
            else => r.uintLessThan(usize, 301),
        };
        const needle = nbuf[r.uintLessThan(usize, 8)..][0..nlen];
        // Half the time, take the needle from the haystack so it occurs.
        if (r.boolean() and nlen <= hlen) {
            const at = switch (r.uintLessThan(u8, 3)) {
                0 => 0,
                1 => hlen - nlen,
                else => r.uintLessThan(usize, hlen - nlen + 1),
            };
            @memcpy(needle, hay[at..][0..nlen]);
        } else {
            for (needle) |*b| b.* = @intCast(r.uintLessThan(u16, alpha));
        }
        const f = Finder.init(needle);
        const fr = FinderRev.init(needle);
        testing.expectEqual(naiveFind(hay, needle), f.find(hay)) catch |e| {
            std.debug.print("hay={any}\nneedle={any}\n", .{ hay, needle });
            return e;
        };
        try testing.expectEqual(naiveRFind(hay, needle), fr.rfind(hay));
        // Two-Way on its own, bypassing the SIMD stage.
        if (nlen >= 2 and nlen <= hlen) {
            try testing.expectEqual(naiveFind(hay, needle), f.twoway.find(hay, needle));
        }
    }
}

test "memmem budget fallback to Two-Way is exercised and correct" {
    // Needle `a^100`; haystack `(a^99 b)*`. Every `aa` is a pair candidate
    // and each verify runs up to 99 bytes before failing, so the packed-pair
    // stage exceeds its budget and Two-Way finishes the search.
    var hay: [20000]u8 = undefined;
    for (&hay, 0..) |*b, i| b.* = if (i % 100 == 99) 'b' else 'a';
    const needle: [100]u8 = @splat('a');
    const f = Finder.init(&needle);
    try testing.expectEqual(@as(?usize, null), f.find(&hay));
    // Plant one match late, and one near the end.
    hay[15099] = 'a';
    try testing.expectEqual(naiveFind(&hay, &needle), f.find(&hay));
    try testing.expectEqual(@as(?usize, 15000), f.find(&hay));
    hay[15099] = 'b';
    hay[19899] = 'a';
    try testing.expectEqual(@as(?usize, 19800), f.find(&hay));
    try testing.expectEqual(naiveRFind(&hay, &needle), rfind(&hay, &needle));
}
