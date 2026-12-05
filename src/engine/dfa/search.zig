//! Search loops shared by every full-DFA representation (dense, sparse,
//! comptime). Each is generic over the automaton so the transition
//! function inlines into the loop.
//!
//! An automaton `a` provides:
//!
//!     a.nextState(sid: u32, byte: u8) u32
//!     a.nextEoiState(sid: u32) u32
//!     a.startState(anchored: Anchored, kind: Start) SearchError!u32
//!     a.isSpecialState(sid) bool   // dead, quit or match: one compare
//!     a.isDeadState(sid) bool, a.isQuitState(sid) bool, a.isMatchState(sid) bool
//!     a.matchLen(sid) usize, a.matchPattern(sid, i: usize) PatternID
//!     a.isQuitByte(byte) bool
//!     a.lineTerminator() u8
//!     a.getFlags() Flags
//!     a.getMatchKind() MatchKind
//!
//! Port of `regex-automata::dfa::search` (MIT/Apache-2.0), without
//! acceleration or prefilters.

const std = @import("std");
const core = @import("../../core.zig");
const dfa = @import("dfa.zig");

const Input = core.Input;
const HalfMatch = core.HalfMatch;
const Start = dfa.Start;
pub const Error = dfa.SearchError;

/// The end of the leftmost match (or of the first match seen, with
/// `input.earliest`). The automaton must be a forward DFA.
pub fn findFwd(a: anytype, input: Input) Error!?HalfMatch {
    std.debug.assert(!a.getFlags().reverse);
    const hm = (try findFwdImp(a, input)) orelse return null;
    const f = a.getFlags();
    if (!(f.has_empty and f.utf8)) return hm;
    return skipSplits(a, input, hm, true);
}

/// The start of the match ending at `input.end()`, scanning backwards. The
/// automaton must be a reverse DFA.
pub fn findRev(a: anytype, input: Input) Error!?HalfMatch {
    std.debug.assert(a.getFlags().reverse);
    const hm = (try findRevImp(a, input)) orelse return null;
    const f = a.getFlags();
    if (!(f.has_empty and f.utf8)) return hm;
    return skipSplits(a, input, hm, false);
}

/// Add every pattern that matches anywhere in the span to `set`
/// (overlapping semantics). Meant for DFAs built with `MatchKind.all`;
/// with leftmost-first it stops at the first match, like the PikeVM.
pub fn whichOverlapping(a: anytype, input: Input, set: *core.PatternSet) Error!void {
    std.debug.assert(!a.getFlags().reverse);
    if (input.isDone()) return;
    const f = a.getFlags();
    const utf8empty = f.has_empty and f.utf8;
    const all = a.getMatchKind() == .all;
    const hay = input.haystack;
    var sid = try startFwd(a, input);
    var at = input.start();
    const end = input.end();
    while (at <= end) : (at += 1) {
        sid = if (at < end) a.nextState(sid, hay[at]) else blk: {
            break :blk if (end < hay.len) a.nextState(sid, hay[end]) else a.nextEoiState(sid);
        };
        if (!a.isSpecialState(sid)) continue;
        if (a.isMatchState(sid)) {
            if (utf8empty and !input.isCharBoundary(at)) continue;
            for (0..a.matchLen(sid)) |i| set.insert(a.matchPattern(sid, i));
            if (!all or set.isFull() or input.earliest) return;
        } else if (a.isDeadState(sid)) {
            return;
        } else if (a.isQuitState(sid)) {
            return error.Quit;
        }
    }
}

fn startFwd(a: anytype, input: Input) Error!u32 {
    const at = input.start();
    const kind: Start = if (at == 0) .text else blk: {
        const b = input.haystack[at - 1];
        // The look-behind byte picks the start state, so a quit byte there
        // makes the search quit too.
        if (a.isQuitByte(b)) return error.Quit;
        break :blk Start.fromByte(b, a.lineTerminator());
    };
    return a.startState(input.anchored, kind);
}

fn startRev(a: anytype, input: Input) Error!u32 {
    const hay = input.haystack;
    const kind: Start = if (input.end() == hay.len) .text else blk: {
        const b = hay[input.end()];
        if (a.isQuitByte(b)) return error.Quit;
        break :blk Start.fromByte(b, a.lineTerminator());
    };
    return a.startState(input.anchored, kind);
}

fn findFwdImp(a: anytype, input: Input) Error!?HalfMatch {
    if (input.isDone()) return null;
    const hay = input.haystack;
    var sid = try startFwd(a, input);
    if (a.isDeadState(sid)) return null;
    var mat: ?HalfMatch = null;
    var at = input.start();
    const end = input.end();
    while (at < end) : (at += 1) {
        sid = a.nextState(sid, hay[at]);
        if (a.isSpecialState(sid)) {
            if (a.isMatchState(sid)) {
                mat = .{ .pattern = a.matchPattern(sid, 0), .offset = at };
                if (input.earliest) return mat;
            } else if (a.isDeadState(sid)) {
                return mat;
            } else if (a.isQuitState(sid)) {
                return error.Quit;
            }
        }
    }
    // The delayed match at the end: transition on the byte after the
    // span, or on end-of-input.
    sid = if (end < hay.len) a.nextState(sid, hay[end]) else a.nextEoiState(sid);
    if (a.isMatchState(sid)) {
        mat = .{ .pattern = a.matchPattern(sid, 0), .offset = end };
    } else if (a.isQuitState(sid)) {
        return error.Quit;
    }
    return mat;
}

fn findRevImp(a: anytype, input: Input) Error!?HalfMatch {
    if (input.isDone()) return null;
    const hay = input.haystack;
    var sid = try startRev(a, input);
    if (a.isDeadState(sid)) return null;
    var mat: ?HalfMatch = null;
    var at = input.end();
    const start = input.start();
    while (at > start) {
        at -= 1;
        sid = a.nextState(sid, hay[at]);
        if (a.isSpecialState(sid)) {
            if (a.isMatchState(sid)) {
                mat = .{ .pattern = a.matchPattern(sid, 0), .offset = at + 1 };
                if (input.earliest) return mat;
            } else if (a.isDeadState(sid)) {
                return mat;
            } else if (a.isQuitState(sid)) {
                return error.Quit;
            }
        }
    }
    sid = if (start > 0) a.nextState(sid, hay[start - 1]) else a.nextEoiState(sid);
    if (a.isMatchState(sid)) {
        mat = .{ .pattern = a.matchPattern(sid, 0), .offset = start };
    } else if (a.isQuitState(sid)) {
        return error.Quit;
    }
    return mat;
}

/// Empty matches must not split a codepoint; re-run past the split. Same
/// rules as `util/empty.zig` and the lazy DFA.
fn skipSplits(a: anytype, input: Input, first: HalfMatch, forward: bool) Error!?HalfMatch {
    if (input.anchored.isAnchored()) {
        return if (input.isCharBoundary(first.offset)) first else null;
    }
    var hm = first;
    var in = input;
    while (!in.isCharBoundary(hm.offset)) {
        if (forward) {
            in.span.start += 1;
            if (in.span.start > in.span.end) return null;
            hm = (try findFwdImp(a, in)) orelse return null;
        } else {
            if (in.span.end == 0 or in.span.end - 1 < in.span.start) return null;
            in.span.end -= 1;
            hm = (try findRevImp(a, in)) orelse return null;
        }
    }
    return hm;
}
