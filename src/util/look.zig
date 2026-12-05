//! Evaluates zero-width assertions at a haystack position.
//!
//! Follows `regex-automata::util::look::LookMatcher` (MIT/Apache-2.0).
//! Unicode word boundaries treat invalid UTF-8 as non-word, and `\B`
//! never matches next to invalid UTF-8.

const std = @import("std");
const Look = @import("../syntax/hir.zig").Look;
const utf8 = @import("utf8.zig");
const unicode = @import("../unicode/unicode.zig");

/// Evaluates assertions. It holds the line terminator, since `(?m:^)` and
/// `(?m:$)` depend on it.
pub const LookMatcher = struct {
    /// The byte used by `(?m:^)` and `(?m:$)`.
    line_terminator: u8 = '\n',

    /// Whether assertion `look` holds at offset `at` of haystack `h`.
    pub fn matches(self: LookMatcher, look: Look, h: []const u8, at: usize) bool {
        return switch (look) {
            .start => at == 0,
            .end => at == h.len,
            .start_lf => at == 0 or h[at - 1] == self.line_terminator,
            .end_lf => at == h.len or h[at] == self.line_terminator,
            .start_crlf => at == 0 or h[at - 1] == '\n' or (h[at - 1] == '\r' and (at >= h.len or h[at] != '\n')),
            .end_crlf => at == h.len or h[at] == '\r' or (h[at] == '\n' and (at == 0 or h[at - 1] != '\r')),
            .word_ascii => wordBeforeAscii(h, at) != wordAfterAscii(h, at),
            .word_ascii_negate => wordBeforeAscii(h, at) == wordAfterAscii(h, at),
            .word_unicode => wordBeforeUnicode(h, at) != wordAfterUnicode(h, at),
            .word_unicode_negate => blk: {
                // Next to invalid UTF-8, \B never matches.
                const before = if (at > 0) switch (utf8.decodeLast(h[0..at]).?) {
                    .ok => |c| unicode.isWordChar(c),
                    .invalid => break :blk false,
                } else false;
                const after = if (at < h.len) switch (utf8.decode(h[at..]).?) {
                    .ok => |c| unicode.isWordChar(c),
                    .invalid => break :blk false,
                } else false;
                break :blk before == after;
            },
            .word_start_ascii => !wordBeforeAscii(h, at) and wordAfterAscii(h, at),
            .word_end_ascii => wordBeforeAscii(h, at) and !wordAfterAscii(h, at),
            .word_start_unicode => !wordBeforeUnicode(h, at) and wordAfterUnicode(h, at),
            .word_end_unicode => wordBeforeUnicode(h, at) and !wordAfterUnicode(h, at),
            .word_start_half_ascii => !wordBeforeAscii(h, at),
            .word_end_half_ascii => !wordAfterAscii(h, at),
            .word_start_half_unicode => blk: {
                if (at == 0) break :blk true;
                break :blk switch (utf8.decodeLast(h[0..at]).?) {
                    .ok => |c| !unicode.isWordChar(c),
                    .invalid => false,
                };
            },
            .word_end_half_unicode => blk: {
                if (at >= h.len) break :blk true;
                break :blk switch (utf8.decode(h[at..]).?) {
                    .ok => |c| !unicode.isWordChar(c),
                    .invalid => false,
                };
            },
        };
    }
};

fn wordBeforeAscii(h: []const u8, at: usize) bool {
    return at > 0 and utf8.isWordByte(h[at - 1]);
}

fn wordAfterAscii(h: []const u8, at: usize) bool {
    return at < h.len and utf8.isWordByte(h[at]);
}

fn wordBeforeUnicode(h: []const u8, at: usize) bool {
    if (at == 0) return false;
    return switch (utf8.decodeLast(h[0..at]).?) {
        .ok => |c| unicode.isWordChar(c),
        .invalid => false,
    };
}

fn wordAfterUnicode(h: []const u8, at: usize) bool {
    if (at >= h.len) return false;
    return switch (utf8.decode(h[at..]).?) {
        .ok => |c| unicode.isWordChar(c),
        .invalid => false,
    };
}
