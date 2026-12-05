//! Regexes compiled ahead of time and embedded as constant tables.
//!
//! `ComptimeRegex(bytes)` takes a serialized dense regex (see
//! `DenseRegex.toBytes`) known at compile time, typically from
//! `@embedFile` of a file the build step `addDfaRegex` (build.zig)
//! generates. At compile time it validates the bytes, views the tables in
//! place and makes every scalar (stride, special-state bounds, class map)
//! a constant. The result is a type with no state: searching needs no
//! allocation, no cache and no runtime compilation, and the optimizer sees
//! the constant tables.
//!
//! Why the pattern is not compiled by the Zig compiler itself: the parser,
//! NFA compiler and determinizer allocate through `std.mem.Allocator`,
//! which cannot run at comptime (allocators hand out raw bytes that
//! comptime cannot reinterpret as tagged unions such as `Ast` or
//! `nfa.State`, and `FixedBufferAllocator` needs `@intFromPtr`). So the
//! pipeline runs in a build step, and only the zero-copy load runs at
//! comptime. A comptime reinterpretation of an aligned `[N]u8` as `[]u32`
//! is allowed, which is what makes that load work.

const std = @import("std");
const core = @import("../../core.zig");
const dfa = @import("dfa.zig");
const DenseDFA = @import("dense.zig").DenseDFA;
const regex = @import("regex.zig");

/// A dense DFA whose tables and parameters are compile-time constants.
/// `bytes` must be a serialized `DenseDFA` (native byte order).
pub fn ComptimeDFA(comptime bytes: []const u8) type {
    @setEvalBranchQuota(evalQuota(bytes.len));
    const header_len = @import("dense.zig").header_len;
    if (bytes.len < header_len) @compileError("invalid serialized DFA: Truncated");
    const header = bytes[0..header_len];
    const total = DenseDFA.serializedLen(header) catch |e| @compileError("invalid serialized DFA: " ++ @errorName(e));
    if (bytes.len < total) @compileError("invalid serialized DFA: Truncated");
    // Convert the tables to a typed array in one `@bitCast` (native byte
    // order, as serialized). Viewing the bytes as u32s through a pointer
    // works at comptime too, but every read through such a view costs time
    // proportional to the whole buffer, and a readInt loop is slow too.
    const body: [(total - header_len) / 4]u32 = @bitCast(bytes[header_len..total].*);
    const d = DenseDFA.fromParts(header, &body) catch |e| @compileError("invalid serialized DFA: " ++ @errorName(e));
    return struct {
        const Self = @This();
        /// The DFA as a runtime value, for APIs that want a `DenseDFA`.
        pub const dense: DenseDFA = d;
        const trans = d.trans;
        const classes = d.alphabet.classes;
        const quit = d.alphabet.quit;
        const starts = d.starts;
        const eoi = d.alphabet.class_len;

        pub inline fn nextState(_: Self, sid: u32, b: u8) u32 {
            return trans[sid + classes[b]];
        }
        pub inline fn nextEoiState(_: Self, sid: u32) u32 {
            return trans[sid + eoi];
        }
        pub inline fn isSpecialState(_: Self, sid: u32) bool {
            return sid <= d.max_special;
        }
        pub inline fn isDeadState(_: Self, sid: u32) bool {
            return sid == DenseDFA.dead_id;
        }
        pub inline fn isQuitState(_: Self, sid: u32) bool {
            return sid == d.quit_id;
        }
        pub inline fn isMatchState(_: Self, sid: u32) bool {
            return sid >= d.min_match and sid <= d.max_match;
        }
        /// How many patterns match in match state `sid`.
        pub fn matchLen(_: Self, sid: u32) usize {
            return dense.matchLen(sid);
        }
        /// The `i`th pattern of match state `sid`.
        pub fn matchPattern(_: Self, sid: u32, i: usize) core.PatternID {
            return dense.matchPattern(sid, i);
        }
        pub inline fn isQuitByte(_: Self, b: u8) bool {
            return quit[b];
        }
        pub inline fn lineTerminator(_: Self) u8 {
            return d.line_terminator;
        }
        pub inline fn getFlags(_: Self) dfa.Flags {
            return d.flags;
        }
        pub inline fn getMatchKind(_: Self) core.MatchKind {
            return d.match_kind;
        }
        /// How many patterns the DFA was built from.
        pub fn patternLen(_: Self) usize {
            return d.pattern_len;
        }
        /// The start state for this anchoring and what precedes the search.
        pub fn startState(_: Self, anchored: core.Anchored, kind: dfa.Start) dfa.SearchError!u32 {
            return dense.startState(anchored, kind);
        }
    };
}

/// The type of a regex embedded from `bytes`, a serialized `DenseRegex`.
pub fn ComptimeRegex(comptime bytes: []const u8) type {
    @setEvalBranchQuota(evalQuota(bytes.len));
    const o = regex.splitOffsets(bytes) catch |e| @compileError("invalid serialized regex: " ++ @errorName(e));
    const F = ComptimeDFA(bytes[o[0]..o[1]]);
    const R = ComptimeDFA(bytes[o[1]..o[2]]);
    if (F.dense.flags.reverse or !R.dense.flags.reverse or F.dense.pattern_len != R.dense.pattern_len) {
        @compileError("serialized regex halves do not fit together");
    }
    return regex.RegexOf(F, R);
}

/// A regex embedded from `bytes` (a serialized `DenseRegex`, for example
/// `@embedFile` of a file made by the `addDfaRegex` build step). Searches
/// need no allocator and no cache:
///
///     const re = zregx.engine.dfa.comptimeRegex(@embedFile("word.dfa"));
///     const m = try re.find("hello world");
pub fn comptimeRegex(comptime bytes: []const u8) ComptimeRegex(bytes) {
    return .{ .fwd = .{}, .rev = .{} };
}

/// Validation touches every table entry a few times.
fn evalQuota(len: usize) u32 {
    return @intCast(@min(std.math.maxInt(u32), 20 * len + 100_000));
}
