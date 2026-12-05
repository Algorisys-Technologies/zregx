//! Empty matches in UTF-8 mode must not split a codepoint.
//!
//! An engine finds a match; if the match is empty and its offset is inside
//! a UTF-8 sequence, the search is re-run from the next byte. Port of
//! `regex-automata::util::empty` (MIT/Apache-2.0).

const core = @import("../core.zig");

/// The result type of the `find` callback that `skipSplitsFwd` and
/// `skipSplitsRev` take: a value and the offset of the match.
pub fn Found(comptime T: type) type {
    return struct { value: T, offset: usize };
}

/// `find(ctx, input)` re-runs the search on the narrowed input.
pub fn skipSplitsFwd(input: core.Input, init_value: anytype, match_offset: usize, ctx: anytype, comptime find: anytype) ?@TypeOf(init_value) {
    return skipSplits(true, input, init_value, match_offset, ctx, find);
}

/// The reverse form of `skipSplitsFwd`. It narrows the end of the input instead
/// of the start. `find(ctx, input)` re-runs the search on the narrowed input.
pub fn skipSplitsRev(input: core.Input, init_value: anytype, match_offset: usize, ctx: anytype, comptime find: anytype) ?@TypeOf(init_value) {
    return skipSplits(false, input, init_value, match_offset, ctx, find);
}

fn skipSplits(comptime forward: bool, input: core.Input, init_value: anytype, match_offset_in: usize, ctx: anytype, comptime find: anytype) ?@TypeOf(init_value) {
    if (input.anchored.isAnchored()) {
        return if (input.isCharBoundary(match_offset_in)) init_value else null;
    }
    var value = init_value;
    var match_offset = match_offset_in;
    var in = input;
    while (!in.isCharBoundary(match_offset)) {
        if (forward) {
            in.span.start += 1;
        } else {
            if (in.span.end == 0) return null;
            in.span.end -= 1;
        }
        const f = find(ctx, in) orelse return null;
        value = f.value;
        match_offset = f.offset;
    }
    return value;
}
