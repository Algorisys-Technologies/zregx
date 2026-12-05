//! Sparse DFA: each state lists only its non-dead transitions, as byte
//! ranges.
//!
//! A dense DFA spends a full row per state even when most bytes lead to
//! the dead state. The sparse form stores, per state, sorted byte ranges
//! and their targets, and finds the transition by a linear scan. It is
//! usually several times smaller and somewhat slower to search. It needs
//! no byte classes: ranges are over raw bytes.
//!
//! State IDs are byte offsets into one buffer, so a transition is still a
//! direct jump. States keep the dense DFA's order (dead, quit, match
//! states, rest), so the same `max_special` test applies.
//!
//! State layout (native-endian u32 words, offsets in bytes):
//!
//!     u32                 n: number of ranges
//!     [n](u8, u8)         ranges (start, end), padded to 4 bytes
//!     [n]u32              next state for each range
//!     u32                 next state on end-of-input
//!     match states only:  u32 count, [count]u32 pattern IDs
//!
//! Port of `regex-automata::dfa::sparse` (MIT/Apache-2.0), without
//! acceleration.

const std = @import("std");
const core = @import("../../core.zig");
const dfa = @import("dfa.zig");
const search = @import("search.zig");
const DenseDFA = @import("dense.zig").DenseDFA;

const Allocator = std.mem.Allocator;
const Input = core.Input;
const HalfMatch = core.HalfMatch;
const PatternID = core.PatternID;
const Start = dfa.Start;
const SearchError = dfa.SearchError;
const DeserializeError = dfa.DeserializeError;

/// The first 8 bytes of a serialized sparse DFA. `fromBytes` checks them.
pub const magic = "ZRXSPRSE".*;
/// Fixed part of the serialized form: magic, 16 u32 fields, quit bytes.
pub const header_len = 8 + 4 * 16 + 256;
const endian_marker: u32 = 0x01020304;
const native = @import("builtin").cpu.arch.endian();

fn pad4(x: usize) usize {
    return (x + 3) & ~@as(usize, 3);
}

/// A sparse DFA. It is read-only and needs no cache, so it is safe to share
/// between threads.
pub const SparseDFA = struct {
    /// Owns `words` and `starts`; null when they borrow serialized bytes.
    owner: ?Allocator = null,
    quit: [256]bool,
    flags: dfa.Flags,
    match_kind: core.MatchKind,
    start_kind: dfa.StartKind,
    pattern_len: u32,
    line_terminator: u8,
    /// Start state IDs, laid out as in `DenseDFA.starts`.
    starts: []const u32,
    /// All states; a state ID is a byte offset into this.
    words: []const u32,
    state_len: u32,
    quit_id: u32,
    min_match: u32,
    max_match: u32,
    max_special: u32,

    /// The ID of the dead state. A search stops when it enters this state.
    pub const dead_id: u32 = 0;

    /// Convert a dense DFA. Searches give the same results.
    pub fn fromDense(gpa: Allocator, d: *const DenseDFA) Allocator.Error!SparseDFA {
        const n = d.stateLen();
        // Pass 1: the size of each state, hence its offset.
        const offsets = try gpa.alloc(u32, n);
        defer gpa.free(offsets);
        var total: usize = 0;
        for (0..n) |i| {
            if (total > std.math.maxInt(u32)) return error.OutOfMemory;
            offsets[i] = @intCast(total);
            const sid: u32 = @intCast(i << d.stride2);
            const nr = rangeCount(d, sid);
            total += 4 + pad4(2 * nr) + 4 * nr + 4;
            if (d.isMatchState(sid)) total += 4 + 4 * d.matchLen(sid);
        }
        if (total > std.math.maxInt(u32)) return error.OutOfMemory;
        const words = try gpa.alloc(u32, total / 4);
        errdefer gpa.free(words);
        @memset(words, 0);
        const bytes = std.mem.sliceAsBytes(words);
        const map = struct {
            fn f(o: []const u32, dd: *const DenseDFA, sid: u32) u32 {
                return o[sid >> dd.stride2];
            }
        }.f;

        // Pass 2: fill.
        for (0..n) |i| {
            const sid: u32 = @intCast(i << d.stride2);
            const base: usize = offsets[i];
            const nr = rangeCount(d, sid);
            words[base / 4] = @intCast(nr);
            const next_base = (base + 4 + pad4(2 * nr)) / 4;
            var r: usize = 0;
            var b: usize = 0;
            while (b < 256) {
                const t = d.nextState(sid, @intCast(b));
                var e = b;
                while (e + 1 < 256 and d.nextState(sid, @intCast(e + 1)) == t) e += 1;
                if (t != DenseDFA.dead_id) {
                    bytes[base + 4 + 2 * r] = @intCast(b);
                    bytes[base + 4 + 2 * r + 1] = @intCast(e);
                    words[next_base + r] = map(offsets, d, t);
                    r += 1;
                }
                b = e + 1;
            }
            words[next_base + nr] = map(offsets, d, d.nextEoiState(sid));
            if (d.isMatchState(sid)) {
                const ml = d.matchLen(sid);
                words[next_base + nr + 1] = @intCast(ml);
                for (0..ml) |j| words[next_base + nr + 2 + j] = d.matchPattern(sid, j);
            }
        }

        const starts = try gpa.alloc(u32, d.starts.len);
        errdefer gpa.free(starts);
        for (d.starts, starts) |s, *o| o.* = map(offsets, d, s);

        var last_match: u32 = 0;
        for (0..n) |i| {
            if (d.isMatchState(@intCast(i << d.stride2))) last_match = offsets[i];
        }
        const has_match = d.max_match >= d.min_match;
        return .{
            .owner = gpa,
            .quit = d.alphabet.quit,
            .flags = d.flags,
            .match_kind = d.match_kind,
            .start_kind = d.start_kind,
            .pattern_len = d.pattern_len,
            .line_terminator = d.line_terminator,
            .starts = starts,
            .words = words,
            .state_len = @intCast(n),
            .quit_id = offsets[1],
            .min_match = if (has_match) offsets[2] else 1,
            .max_match = if (has_match) last_match else 0,
            .max_special = if (has_match) last_match else offsets[1],
        };
    }

    /// Ranges of bytes with one non-dead target.
    fn rangeCount(d: *const DenseDFA, sid: u32) usize {
        var count: usize = 0;
        var b: usize = 0;
        while (b < 256) {
            const t = d.nextState(sid, @intCast(b));
            var e = b;
            while (e + 1 < 256 and d.nextState(sid, @intCast(e + 1)) == t) e += 1;
            if (t != DenseDFA.dead_id) count += 1;
            b = e + 1;
        }
        return count;
    }

    /// Frees the tables if the DFA owns them. A DFA that borrows serialized
    /// bytes frees nothing.
    pub fn deinit(self: *SparseDFA) void {
        const gpa = self.owner orelse return;
        gpa.free(self.words);
        gpa.free(self.starts);
        self.* = undefined;
    }

    /// Heap memory of the tables, in bytes. A zero-copy DFA uses the same
    /// amount in its byte slice.
    pub fn memoryUsage(self: *const SparseDFA) usize {
        return (self.words.len + self.starts.len) * @sizeOf(u32);
    }

    /// The number of DFA states.
    pub fn stateLen(self: *const SparseDFA) usize {
        return self.state_len;
    }

    // ---- search ----------------------------------------------------------

    /// The end of the leftmost match (forward DFA).
    pub fn findFwd(self: *const SparseDFA, input: Input) SearchError!?HalfMatch {
        return search.findFwd(self, input);
    }
    /// The start of the match ending at `input.end()` (reverse DFA).
    pub fn findRev(self: *const SparseDFA, input: Input) SearchError!?HalfMatch {
        return search.findRev(self, input);
    }
    /// Whether the input has a match. It stops at the first match state.
    pub fn isMatch(self: *const SparseDFA, input: Input) SearchError!bool {
        return (try search.findFwd(self, input.withEarliest(true))) != null;
    }
    /// Every pattern that matches anywhere (forward DFA, `MatchKind.all`).
    pub fn whichOverlapping(self: *const SparseDFA, input: Input, set: *core.PatternSet) SearchError!void {
        return search.whichOverlapping(self, input, set);
    }

    // ---- automaton interface (see search.zig) -----------------------------

    pub inline fn nextState(self: *const SparseDFA, sid: u32, b: u8) u32 {
        const w = sid / 4;
        const n = self.words[w];
        const ranges = std.mem.sliceAsBytes(self.words[w + 1 ..]);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (b < ranges[2 * i]) break;
            if (b <= ranges[2 * i + 1]) return self.words[w + 1 + pad4(2 * n) / 4 + i];
        }
        return dead_id;
    }
    pub inline fn nextEoiState(self: *const SparseDFA, sid: u32) u32 {
        const w = sid / 4;
        const n = self.words[w];
        return self.words[w + 1 + pad4(2 * n) / 4 + n];
    }
    pub inline fn isSpecialState(self: *const SparseDFA, sid: u32) bool {
        return sid <= self.max_special;
    }
    pub inline fn isDeadState(_: *const SparseDFA, sid: u32) bool {
        return sid == dead_id;
    }
    pub inline fn isQuitState(self: *const SparseDFA, sid: u32) bool {
        return sid == self.quit_id;
    }
    pub inline fn isMatchState(self: *const SparseDFA, sid: u32) bool {
        return sid >= self.min_match and sid <= self.max_match;
    }
    fn pidBase(self: *const SparseDFA, sid: u32) usize {
        const w = sid / 4;
        const n = self.words[w];
        return w + 1 + pad4(2 * n) / 4 + n + 1;
    }
    /// The number of patterns that match in match state `sid`.
    pub fn matchLen(self: *const SparseDFA, sid: u32) usize {
        return self.words[self.pidBase(sid)];
    }
    /// The `i`-th pattern that matches in match state `sid`.
    pub fn matchPattern(self: *const SparseDFA, sid: u32, i: usize) PatternID {
        return self.words[self.pidBase(sid) + 1 + i];
    }
    pub inline fn isQuitByte(self: *const SparseDFA, b: u8) bool {
        return self.quit[b];
    }
    pub inline fn lineTerminator(self: *const SparseDFA) u8 {
        return self.line_terminator;
    }
    pub inline fn getFlags(self: *const SparseDFA) dfa.Flags {
        return self.flags;
    }
    pub inline fn getMatchKind(self: *const SparseDFA) core.MatchKind {
        return self.match_kind;
    }
    /// The number of patterns in the DFA.
    pub fn patternLen(self: *const SparseDFA) usize {
        return self.pattern_len;
    }

    /// The start state for a search. Returns `UnsupportedAnchored` if the DFA
    /// was not built with that kind of start state.
    pub fn startState(self: *const SparseDFA, anchored: core.Anchored, kind: Start) SearchError!u32 {
        const mode: usize = switch (anchored) {
            .no => if (self.start_kind.hasUnanchored()) 0 else return error.UnsupportedAnchored,
            .yes => if (self.start_kind.hasAnchored()) 1 else return error.UnsupportedAnchored,
            .pattern => |pid| blk: {
                if (!self.flags.starts_for_each_pattern) return error.UnsupportedAnchored;
                if (pid >= self.pattern_len) return dead_id;
                break :blk 2 + @as(usize, pid);
            },
        };
        return self.starts[mode * Start.len + @backingInt(kind)];
    }

    // ---- serialization ----------------------------------------------------

    /// The size in bytes of the serialized form. Use it to size the buffer for
    /// `writeTo`.
    pub fn writeLen(self: *const SparseDFA) usize {
        return header_len + self.memoryUsage();
    }

    /// Serialize into `buf` (at least `writeLen()` bytes), native byte
    /// order. Returns the number of bytes written.
    pub fn writeTo(self: *const SparseDFA, buf: []u8) usize {
        const len = self.writeLen();
        std.debug.assert(buf.len >= len);
        @memcpy(buf[0..8], &magic);
        const fields = [16]u32{
            endian_marker,                 dfa.serialize_version,
            @bitCast(self.flags),          @intFromEnum(self.match_kind),
            @intFromEnum(self.start_kind), self.pattern_len,
            self.line_terminator,          @intCast(self.starts.len),
            @intCast(self.words.len * 4),  self.state_len,
            self.quit_id,                  self.min_match,
            self.max_match,                self.max_special,
            @intCast(len),                 0,
        };
        for (fields, 0..) |v, i| std.mem.writeInt(u32, buf[8 + 4 * i ..][0..4], v, native);
        for (self.quit, 0..) |q, i| buf[72 + i] = @intFromBool(q);
        var at: usize = header_len;
        @memcpy(buf[at..][0 .. self.starts.len * 4], std.mem.sliceAsBytes(self.starts));
        at += self.starts.len * 4;
        @memcpy(buf[at..][0 .. self.words.len * 4], std.mem.sliceAsBytes(self.words));
        return len;
    }

    /// Serializes into a new, aligned buffer. The caller owns it.
    pub fn toBytes(self: *const SparseDFA, gpa: Allocator) Allocator.Error![]align(dfa.serialize_alignment) u8 {
        const buf = try gpa.alignedAlloc(u8, .fromByteUnits(dfa.serialize_alignment), self.writeLen());
        _ = self.writeTo(buf);
        return buf;
    }

    /// Load a sparse DFA from `bytes` without copying: the result borrows
    /// `bytes`. Every state is decoded and every transition checked to land
    /// on a state, so untrusted bytes give an error or a DFA that searches
    /// safely. `scratch` holds a bitset of valid state IDs during the check
    /// and is freed before returning.
    pub fn fromBytes(scratch: Allocator, bytes: []align(dfa.serialize_alignment) const u8) (DeserializeError || Allocator.Error)!SparseDFA {
        if (bytes.len < header_len) return error.Truncated;
        if (@intFromPtr(bytes.ptr) % dfa.serialize_alignment != 0) return error.Misaligned;
        if (!std.mem.eql(u8, bytes[0..8], &magic)) return error.BadMagic;
        var f: [16]u32 = undefined;
        for (&f, 0..) |*v, i| v.* = std.mem.readInt(u32, bytes[8 + 4 * i ..][0..4], native);
        if (f[0] != endian_marker) return if (@byteSwap(f[0]) == endian_marker) error.WrongEndian else error.BadMagic;
        if (f[1] != dfa.serialize_version) return error.UnsupportedVersion;
        if (f[2] >> 5 != 0 or f[3] > 1 or f[4] > 2 or f[6] > 255 or f[15] != 0) return error.Invalid;
        const flags: dfa.Flags = @bitCast(f[2]);
        const pattern_len = f[5];
        const modes: u64 = 2 + if (flags.starts_for_each_pattern) @as(u64, pattern_len) else 0;
        if (f[7] != modes * Start.len) return error.Invalid;
        const words_bytes = f[8];
        if (words_bytes % 4 != 0) return error.Invalid;
        const total: u64 = header_len + 4 * @as(u64, f[7]) + words_bytes;
        if (f[14] != total) return error.Invalid;
        if (bytes.len < total) return error.Truncated;

        var quit: [256]bool = undefined;
        for (bytes[72..header_len], 0..) |q, i| {
            if (q > 1) return error.Invalid;
            quit[i] = q == 1;
        }
        const sp: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + header_len));
        const starts = sp[0..f[7]];
        const words = sp[f[7]..][0 .. words_bytes / 4];

        var self: SparseDFA = .{
            .quit = quit,
            .flags = flags,
            .match_kind = @enumFromInt(f[3]),
            .start_kind = @enumFromInt(f[4]),
            .pattern_len = pattern_len,
            .line_terminator = @intCast(f[6]),
            .starts = starts,
            .words = words,
            .state_len = f[9],
            .quit_id = f[10],
            .min_match = f[11],
            .max_match = f[12],
            .max_special = f[13],
        };
        try self.validate(scratch);
        return self;
    }

    fn validate(self: *const SparseDFA, scratch: Allocator) (DeserializeError || Allocator.Error)!void {
        const words = self.words;
        const bytes = std.mem.sliceAsBytes(words);
        var valid = try std.DynamicBitSetUnmanaged.initEmpty(scratch, words.len);
        defer valid.deinit(scratch);

        // Pass 1: decode every state in order, checking each one's extent.
        // Match states are exactly those between min_match and max_match.
        const has_match = self.max_match >= self.min_match;
        var count: u32 = 0;
        var w: usize = 0;
        var saw_min = !has_match;
        var saw_max = !has_match;
        while (w < words.len) {
            const sid: u32 = @intCast(w * 4);
            if (count == 1 and sid != self.quit_id) return error.Invalid;
            if (count == 2 and has_match and sid != self.min_match) return error.Invalid;
            if (sid == self.max_match) saw_max = true;
            if (sid == self.min_match) saw_min = true;
            const n = words[w];
            if (n > 256) return error.Invalid;
            // count word, ranges, next IDs, end-of-input next
            const len = 1 + pad4(2 * n) / 4 + n + 1;
            if (len > words.len - w) return error.Truncated;
            const ranges = bytes[4 * (w + 1) ..][0 .. 2 * n];
            for (0..n) |i| {
                if (ranges[2 * i] > ranges[2 * i + 1]) return error.Invalid;
                if (i > 0 and ranges[2 * i] <= ranges[2 * i - 1]) return error.Invalid;
            }
            var size = len;
            if (has_match and sid >= self.min_match and sid <= self.max_match) {
                if (w + len >= words.len) return error.Truncated;
                const np = words[w + len];
                if (np == 0 or np > words.len - (w + len + 1)) return error.Invalid;
                for (words[w + len + 1 ..][0..np]) |p| if (p >= self.pattern_len) return error.Invalid;
                size += 1 + np;
            }
            // The dead state has no transitions and stays dead at the end.
            if (count == 0 and (n != 0 or words[w + 1] != dead_id)) return error.Invalid;
            valid.set(w);
            w += size;
            count += 1;
        }
        if (count != self.state_len or count < 2 or !saw_min or !saw_max) return error.Invalid;
        const want_special = if (has_match) self.max_match else self.quit_id;
        if (self.max_special != want_special) return error.Invalid;

        // Pass 2: every transition and start lands on a state.
        const isValid = struct {
            fn f(v: *const std.DynamicBitSetUnmanaged, id: u32) bool {
                return id % 4 == 0 and id / 4 < v.bit_length and v.isSet(id / 4);
            }
        }.f;
        w = 0;
        while (w < words.len) {
            const sid: u32 = @intCast(w * 4);
            const n = words[w];
            const len = 1 + pad4(2 * n) / 4 + n + 1;
            for (words[w + 1 + pad4(2 * n) / 4 ..][0 .. n + 1]) |t| if (!isValid(&valid, t)) return error.Invalid;
            w += len;
            if (has_match and sid >= self.min_match and sid <= self.max_match) w += 1 + words[w];
        }
        for (self.starts) |s| if (!isValid(&valid, s)) return error.Invalid;
    }
};

const testing = std.testing;
const syntax = @import("../../syntax/syntax.zig");
const nfa_mod = @import("../../nfa/nfa.zig");

test "sparse dfa matches like dense and is smaller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const h = try syntax.parse(arena.allocator(), "[a-z]+ing\\b|\\d{3}-\\d{4}", .{}, null);
    var nfa = try nfa_mod.compile(testing.allocator, &.{h}, .{ .which_captures = .none });
    defer nfa.deinit();
    var d = try DenseDFA.build(testing.allocator, &nfa, .{ .minimize = true });
    defer d.deinit();
    var s = try SparseDFA.fromDense(testing.allocator, &d);
    defer s.deinit();
    try testing.expect(s.memoryUsage() < d.memoryUsage());
    try testing.expectEqual(d.stateLen(), s.stateLen());
    for ([_][]const u8{ "we are singing", "call 555-1234 now", "pings", "", "123-12" }) |hay| {
        try testing.expectEqual(try d.findFwd(Input.init(hay)), try s.findFwd(Input.init(hay)));
    }
    try testing.expectError(error.Quit, s.findFwd(Input.init("\u{e9}ping")));

    const bytes = try s.toBytes(testing.allocator);
    defer testing.allocator.free(bytes);
    const l = try SparseDFA.fromBytes(testing.allocator, bytes);
    try testing.expectEqual(@as(usize, 14), (try l.findFwd(Input.init("we are singing"))).?.offset);
    try testing.expect(@intFromPtr(l.words.ptr) > @intFromPtr(bytes.ptr));
    try testing.expectError(error.Truncated, SparseDFA.fromBytes(testing.allocator, bytes[0 .. bytes.len - 4]));
}
