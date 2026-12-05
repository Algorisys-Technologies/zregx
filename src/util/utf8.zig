//! UTF-8 helpers: lenient decoding and codepoint range → byte sequences.

const std = @import("std");

/// True if `at` is not in the middle of a UTF-8 encoded codepoint. Bytes
/// that are not continuation bytes count as boundaries, even if invalid.
pub fn isBoundary(haystack: []const u8, at: usize) bool {
    if (at >= haystack.len) return at == haystack.len;
    return haystack[at] & 0xC0 != 0x80;
}

fn seqLen(b: u8) ?usize {
    return switch (b) {
        0x00...0x7F => 1,
        0xC0...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF7 => 4,
        else => null,
    };
}

/// The result of decoding one codepoint: the codepoint, or the first byte of an
/// invalid sequence.
pub const Decoded = union(enum) { ok: u21, invalid: u8 };

/// Decode the codepoint at the start of `bytes`.
pub fn decode(bytes: []const u8) ?Decoded {
    if (bytes.len == 0) return null;
    const n = seqLen(bytes[0]) orelse return .{ .invalid = bytes[0] };
    if (n > bytes.len) return .{ .invalid = bytes[0] };
    if (n == 1) return .{ .ok = bytes[0] };
    const c = std.unicode.utf8Decode(bytes[0..n]) catch return .{ .invalid = bytes[0] };
    return .{ .ok = c };
}

/// Decode the codepoint that ends at the end of `bytes`.
pub fn decodeLast(bytes: []const u8) ?Decoded {
    if (bytes.len == 0) return null;
    var start = bytes.len - 1;
    const limit = bytes.len -| 4;
    while (start > limit and !isLeadingOrInvalid(bytes[start])) start -= 1;
    return switch (decode(bytes[start..]) orelse return null) {
        .ok => |c| .{ .ok = c },
        .invalid => .{ .invalid = bytes[bytes.len - 1] },
    };
}

fn isLeadingOrInvalid(b: u8) bool {
    return b & 0xC0 != 0x80;
}

/// Whether `b` is an ASCII word byte: a letter, a digit or `_`.
pub fn isWordByte(b: u8) bool {
    return switch (b) {
        '0'...'9', 'A'...'Z', 'a'...'z', '_' => true,
        else => false,
    };
}

/// A sequence of 1 to 4 byte ranges. Each matching byte string encodes one
/// codepoint of the original range.
pub const Utf8Sequence = struct {
    ranges: [4]ByteRange,
    len: u8,

    /// The byte ranges of the sequence, one per byte.
    pub fn slice(self: *const Utf8Sequence) []const ByteRange {
        return self.ranges[0..self.len];
    }
};

/// An inclusive range of bytes.
pub const ByteRange = struct { start: u8, end: u8 };

/// Splits a codepoint range into UTF-8 byte-range sequences, skipping
/// surrogates. The sequences are sorted and do not overlap.
///
/// Port of `regex-syntax::utf8::Utf8Sequences` (MIT/Apache-2.0), which is
/// based on the algorithm in Russ Cox's RE2 / utf8-ranges.
pub const Utf8Sequences = struct {
    stack: [16]R = undefined,
    sp: usize = 0,

    const R = struct { start: u32, end: u32 };

    /// An iterator over the UTF-8 sequences for the codepoints `start` to
    /// `end`, both inclusive.
    pub fn init(start: u21, end: u21) Utf8Sequences {
        var it: Utf8Sequences = .{};
        it.push(start, end);
        return it;
    }

    fn push(self: *Utf8Sequences, start: u32, end: u32) void {
        self.stack[self.sp] = .{ .start = start, .end = end };
        self.sp += 1;
    }

    const max_scalar = [_]u32{ 0x7F, 0x7FF, 0xFFFF, 0x10FFFF };

    /// Returns the next sequence, or null when the range is done.
    pub fn next(self: *Utf8Sequences) ?Utf8Sequence {
        outer: while (self.sp > 0) {
            self.sp -= 1;
            var r = self.stack[self.sp];
            inner: while (true) {
                // Split around the surrogate gap.
                if (r.start < 0xE000 and r.end > 0xD7FF) {
                    self.push(0xE000, r.end);
                    r.end = 0xD7FF;
                    continue :inner;
                }
                if (r.start > r.end) continue :outer;
                // Split so both ends have the same encoded length.
                for (1..4) |i| {
                    const max = max_scalar[i - 1];
                    if (r.start <= max and max < r.end) {
                        self.push(max + 1, r.end);
                        r.end = max;
                        continue :inner;
                    }
                }
                if (r.end <= 0x7F) {
                    var seq: Utf8Sequence = .{ .ranges = undefined, .len = 1 };
                    seq.ranges[0] = .{ .start = @intCast(r.start), .end = @intCast(r.end) };
                    return seq;
                }
                // Split until every continuation byte spans its full range.
                for (1..4) |i| {
                    const m: u32 = (@as(u32, 1) << @intCast(6 * i)) - 1;
                    if (r.start & ~m != r.end & ~m) {
                        if (r.start & m != 0) {
                            self.push((r.start | m) + 1, r.end);
                            r.end = r.start | m;
                            continue :inner;
                        }
                        if (r.end & m != m) {
                            self.push(r.end & ~m, r.end);
                            r.end = (r.end & ~m) - 1;
                            continue :inner;
                        }
                    }
                }
                var a: [4]u8 = undefined;
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(r.start), &a) catch unreachable;
                const n2 = std.unicode.utf8Encode(@intCast(r.end), &b) catch unreachable;
                std.debug.assert(n == n2);
                var seq: Utf8Sequence = .{ .ranges = undefined, .len = @intCast(n) };
                for (0..n) |i| seq.ranges[i] = .{ .start = a[i], .end = b[i] };
                return seq;
            }
        }
        return null;
    }
};

const testing = std.testing;

test "utf8 sequences" {
    var it = Utf8Sequences.init(0, 0x10FFFF);
    var count: usize = 0;
    var last_end: [4]u8 = .{ 0, 0, 0, 0 };
    _ = &last_end;
    while (it.next()) |seq| : (count += 1) {
        // Every sequence must encode only valid scalar values.
        const s = seq.slice();
        var lo: [4]u8 = undefined;
        var hi: [4]u8 = undefined;
        for (s, 0..) |r, i| {
            lo[i] = r.start;
            hi[i] = r.end;
        }
        try testing.expect(std.unicode.utf8ValidateSlice(lo[0..s.len]));
        try testing.expect(std.unicode.utf8ValidateSlice(hi[0..s.len]));
    }
    try testing.expectEqual(@as(usize, 9), count);

    var one = Utf8Sequences.init('a', 'a');
    const s = one.next().?;
    try testing.expectEqual(@as(u8, 1), s.len);
    try testing.expect(one.next() == null);
}

test "decode" {
    try testing.expectEqual(Decoded{ .ok = 0x2603 }, decode("\u{2603}x").?);
    try testing.expectEqual(Decoded{ .invalid = 0xFF }, decode("\xFF").?);
    try testing.expectEqual(Decoded{ .ok = 0x2603 }, decodeLast("x\u{2603}").?);
    try testing.expectEqual(Decoded{ .invalid = 0x98 }, decodeLast("x\xE2\x98").?);
}
