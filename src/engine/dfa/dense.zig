//! Dense DFA: one full row of transitions per state.
//!
//! The transition table is a flat `[]u32`. State IDs are premultiplied by
//! the stride (a power of two at least the alphabet size plus the
//! end-of-input column), so the next state is `trans[sid + class(byte)]`.
//! States are ordered dead, quit, match states, then the rest, so the
//! search loop checks `sid <= max_special` once per byte.
//!
//! A dense DFA either owns its tables or borrows them from a serialized
//! byte slice (`fromBytes`), which copies nothing: the tables are used in
//! place. The serialized form uses native byte order.
//!
//! Port of `regex-automata::dfa::dense` (MIT/Apache-2.0), without
//! acceleration states, prefilters or start-state specialization.

const std = @import("std");
const core = @import("../../core.zig");
const dfa = @import("dfa.zig");
const determinize_mod = @import("determinize.zig");
const minimize_mod = @import("minimize.zig");
const search = @import("search.zig");
const NFA = @import("../../nfa/nfa.zig").NFA;

const Allocator = std.mem.Allocator;
const Input = core.Input;
const HalfMatch = core.HalfMatch;
const PatternID = core.PatternID;
const Start = dfa.Start;
const Raw = determinize_mod.Raw;
const SearchError = dfa.SearchError;
const DeserializeError = dfa.DeserializeError;

/// The first 8 bytes of a serialized dense DFA. `fromBytes` checks them.
pub const magic = "ZRXDENSE".*;
/// Byte size of the fixed part of the serialized form.
pub const header_len = 80 + 256 + 256;
const endian_marker: u32 = 0x01020304;

/// A dense DFA. It is read-only and needs no cache, so it is safe to share
/// between threads.
pub const DenseDFA = struct {
    /// Owns the tables; null when they borrow serialized bytes.
    owner: ?Allocator = null,
    alphabet: dfa.Alphabet,
    stride2: u5,
    flags: dfa.Flags,
    match_kind: core.MatchKind,
    start_kind: dfa.StartKind,
    pattern_len: u32,
    line_terminator: u8,
    /// `state_len << stride2` premultiplied state IDs.
    trans: []const u32,
    /// `[mode * Start.len + start]`, premultiplied. Modes: unanchored,
    /// anchored, then one per pattern if `flags.starts_for_each_pattern`.
    starts: []const u32,
    /// Match state `i` (counting from the first match state) reports
    /// `match_pids[match_offsets[i]..match_offsets[i + 1]]`.
    match_offsets: []const u32,
    match_pids: []const PatternID,
    quit_id: u32,
    min_match: u32,
    max_match: u32,
    max_special: u32,

    /// The ID of the dead state. A search stops when it enters this state.
    pub const dead_id: u32 = 0;

    /// Determinize `nfa` (and minimize, if configured).
    pub fn build(gpa: Allocator, nfa: *const NFA, config: dfa.Config) dfa.BuildError!DenseDFA {
        var raw = try determinize_mod.determinize(gpa, nfa, config);
        defer raw.deinit();
        if (config.minimize) try minimize_mod.minimize(gpa, &raw);
        return fromRaw(gpa, &raw);
    }

    /// Shuffle the states into dead, quit, match states, rest, and
    /// premultiply the IDs.
    pub fn fromRaw(gpa: Allocator, raw: *const Raw) Allocator.Error!DenseDFA {
        const n = raw.stateLen();
        const s2 = raw.stride2;
        const new_index = try gpa.alloc(u32, n);
        defer gpa.free(new_index);
        new_index[0] = 0;
        new_index[1] = 1;
        var next: u32 = 2;
        var match_len: u32 = 0;
        var pid_len: usize = 0;
        for (2..n) |s| {
            const mp = raw.matchPids(@intCast(s));
            if (mp.len == 0) continue;
            new_index[s] = next;
            next += 1;
            match_len += 1;
            pid_len += mp.len;
        }
        for (2..n) |s| {
            if (raw.matchPids(@intCast(s)).len != 0) continue;
            new_index[s] = next;
            next += 1;
        }

        const trans = try gpa.alloc(u32, n << s2);
        errdefer gpa.free(trans);
        for (0..n) |s| {
            const src = raw.trans.items[s << s2 ..][0 .. @as(usize, 1) << s2];
            const dst = trans[@as(usize, new_index[s]) << s2 ..][0 .. @as(usize, 1) << s2];
            for (src, dst) |t, *d| d.* = new_index[t] << s2;
        }
        const starts = try gpa.alloc(u32, raw.starts.len);
        errdefer gpa.free(starts);
        for (raw.starts, starts) |st, *o| o.* = new_index[st] << s2;

        const offsets = try gpa.alloc(u32, match_len + 1);
        errdefer gpa.free(offsets);
        const pids = try gpa.alloc(PatternID, pid_len);
        errdefer gpa.free(pids);
        // Match states keep their relative order, so walk them again.
        var mi: usize = 0;
        var pi: usize = 0;
        offsets[0] = 0;
        for (2..n) |s| {
            const mp = raw.matchPids(@intCast(s));
            if (mp.len == 0) continue;
            @memcpy(pids[pi..][0..mp.len], mp);
            pi += mp.len;
            mi += 1;
            offsets[mi] = @intCast(pi);
        }

        const quit_id = @as(u32, 1) << s2;
        return .{
            .owner = gpa,
            .alphabet = raw.alphabet,
            .stride2 = s2,
            .flags = raw.flags,
            .match_kind = raw.match_kind,
            .start_kind = raw.start_kind,
            .pattern_len = raw.pattern_len,
            .line_terminator = raw.line_terminator,
            .trans = trans,
            .starts = starts,
            .match_offsets = offsets,
            .match_pids = pids,
            .quit_id = quit_id,
            .min_match = if (match_len > 0) @as(u32, 2) << s2 else 1,
            .max_match = if (match_len > 0) (1 + match_len) << s2 else 0,
            .max_special = if (match_len > 0) (1 + match_len) << s2 else quit_id,
        };
    }

    /// Frees the tables if the DFA owns them. A DFA that borrows serialized
    /// bytes frees nothing.
    pub fn deinit(self: *DenseDFA) void {
        const gpa = self.owner orelse return;
        gpa.free(self.trans);
        gpa.free(self.starts);
        gpa.free(self.match_offsets);
        gpa.free(self.match_pids);
        self.* = undefined;
    }

    /// The number of DFA states.
    pub fn stateLen(self: *const DenseDFA) usize {
        return self.trans.len >> self.stride2;
    }

    /// The number of columns per state: a power of two, so state IDs can be
    /// premultiplied.
    pub fn stride(self: *const DenseDFA) usize {
        return @as(usize, 1) << self.stride2;
    }

    /// Heap memory of the tables (zero-copy DFAs use the same amount in
    /// their byte slice).
    pub fn memoryUsage(self: *const DenseDFA) usize {
        return (self.trans.len + self.starts.len + self.match_offsets.len + self.match_pids.len) * @sizeOf(u32);
    }

    // ---- search ----------------------------------------------------------

    /// The end of the leftmost match (forward DFA).
    pub fn findFwd(self: *const DenseDFA, input: Input) SearchError!?HalfMatch {
        return search.findFwd(self, input);
    }

    /// The start of the match ending at `input.end()` (reverse DFA).
    pub fn findRev(self: *const DenseDFA, input: Input) SearchError!?HalfMatch {
        return search.findRev(self, input);
    }

    /// Whether the input has a match. It stops at the first match state.
    pub fn isMatch(self: *const DenseDFA, input: Input) SearchError!bool {
        return (try search.findFwd(self, input.withEarliest(true))) != null;
    }

    /// Every pattern that matches anywhere (forward DFA, `MatchKind.all`).
    pub fn whichOverlapping(self: *const DenseDFA, input: Input, set: *core.PatternSet) SearchError!void {
        return search.whichOverlapping(self, input, set);
    }

    // ---- automaton interface (see search.zig) -----------------------------

    pub inline fn nextState(self: *const DenseDFA, sid: u32, b: u8) u32 {
        return self.trans[sid + self.alphabet.classes[b]];
    }
    pub inline fn nextEoiState(self: *const DenseDFA, sid: u32) u32 {
        return self.trans[sid + self.alphabet.class_len];
    }
    pub inline fn isSpecialState(self: *const DenseDFA, sid: u32) bool {
        return sid <= self.max_special;
    }
    pub inline fn isDeadState(_: *const DenseDFA, sid: u32) bool {
        return sid == dead_id;
    }
    pub inline fn isQuitState(self: *const DenseDFA, sid: u32) bool {
        return sid == self.quit_id;
    }
    pub inline fn isMatchState(self: *const DenseDFA, sid: u32) bool {
        return sid >= self.min_match and sid <= self.max_match;
    }
    /// The number of patterns that match in match state `sid`.
    pub fn matchLen(self: *const DenseDFA, sid: u32) usize {
        const i = (sid - self.min_match) >> self.stride2;
        return self.match_offsets[i + 1] - self.match_offsets[i];
    }
    /// The `i`-th pattern that matches in match state `sid`.
    pub fn matchPattern(self: *const DenseDFA, sid: u32, i: usize) PatternID {
        const m = (sid - self.min_match) >> self.stride2;
        return self.match_pids[self.match_offsets[m] + i];
    }
    pub inline fn isQuitByte(self: *const DenseDFA, b: u8) bool {
        return self.alphabet.quit[b];
    }
    pub inline fn lineTerminator(self: *const DenseDFA) u8 {
        return self.line_terminator;
    }
    pub inline fn getFlags(self: *const DenseDFA) dfa.Flags {
        return self.flags;
    }
    pub inline fn getMatchKind(self: *const DenseDFA) core.MatchKind {
        return self.match_kind;
    }
    /// The number of patterns in the DFA.
    pub fn patternLen(self: *const DenseDFA) usize {
        return self.pattern_len;
    }

    /// The start state for a search. Returns `UnsupportedAnchored` if the DFA
    /// was not built with that kind of start state.
    pub fn startState(self: *const DenseDFA, anchored: core.Anchored, kind: Start) SearchError!u32 {
        const mode: usize = switch (anchored) {
            .no => if (self.start_kind.hasUnanchored()) 0 else return error.UnsupportedAnchored,
            .yes => if (self.start_kind.hasAnchored()) 1 else return error.UnsupportedAnchored,
            .pattern => |pid| blk: {
                if (!self.flags.starts_for_each_pattern) return error.UnsupportedAnchored;
                // An unknown pattern matches nothing.
                if (pid >= self.pattern_len) return dead_id;
                break :blk 2 + @as(usize, pid);
            },
        };
        return self.starts[mode * Start.len + @backingInt(kind)];
    }

    // ---- serialization ----------------------------------------------------

    /// Bytes `writeTo` needs.
    pub fn writeLen(self: *const DenseDFA) usize {
        return header_len + self.memoryUsage();
    }

    /// Serialize into `buf` (at least `writeLen()` bytes) in native byte
    /// order. Returns the number of bytes written.
    pub fn writeTo(self: *const DenseDFA, buf: []u8) usize {
        const len = self.writeLen();
        std.debug.assert(buf.len >= len);
        @memset(buf[0..header_len], 0);
        @memcpy(buf[0..8], &magic);
        const fields = [_]u32{
            endian_marker,                            dfa.serialize_version,
            @bitCast(self.flags),                     @intFromEnum(self.match_kind),
            @intFromEnum(self.start_kind),            self.pattern_len,
            self.line_terminator,                     self.stride2,
            self.alphabet.class_len,                  @intCast(self.stateLen()),
            @intCast(self.starts.len),                @intCast(self.match_offsets.len - 1),
            @intCast(self.match_pids.len),            self.quit_id,
            self.min_match,                           self.max_match,
            self.max_special,                         @intCast(len),
        };
        for (fields, 0..) |v, i| std.mem.writeInt(u32, buf[8 + 4 * i ..][0..4], v, native);
        @memcpy(buf[80..336], &self.alphabet.classes);
        for (self.alphabet.quit, 0..) |q, i| buf[336 + i] = @intFromBool(q);
        var at: usize = header_len;
        inline for (.{ self.starts, self.match_offsets, self.match_pids, self.trans }) |sl| {
            @memcpy(buf[at..][0 .. sl.len * 4], std.mem.sliceAsBytes(sl));
            at += sl.len * 4;
        }
        return len;
    }

    /// Serialize to a new aligned buffer (native byte order).
    pub fn toBytes(self: *const DenseDFA, gpa: Allocator) Allocator.Error![]align(dfa.serialize_alignment) u8 {
        const buf = try gpa.alignedAlloc(u8, .fromByteUnits(dfa.serialize_alignment), self.writeLen());
        _ = self.writeTo(buf);
        return buf;
    }

    /// Load a DFA from `bytes` without copying its tables: the result
    /// borrows `bytes`, which must outlive it. Every field and transition
    /// is checked, so untrusted bytes give an error or a DFA that searches
    /// safely (though maybe meaninglessly), never a crash.
    pub fn fromBytes(bytes: []align(dfa.serialize_alignment) const u8) DeserializeError!DenseDFA {
        if (bytes.len < header_len) return error.Truncated;
        if (@intFromPtr(bytes.ptr) % dfa.serialize_alignment != 0) return error.Misaligned;
        const total = try serializedLen(bytes[0..header_len]);
        if (bytes.len < total) return error.Truncated;
        const p: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + header_len));
        return fromParts(bytes[0..header_len], p[0 .. (total - header_len) / 4]);
    }

    /// The length of the serialized DFA that starts with `header`.
    pub fn serializedLen(header: *const [header_len]u8) DeserializeError!usize {
        const f = try readFields(header);
        if (f[17] < header_len or f[17] % 4 != 0) return error.Invalid;
        return f[17];
    }

    fn readFields(header: *const [header_len]u8) DeserializeError![18]u32 {
        if (!std.mem.eql(u8, header[0..8], &magic)) return error.BadMagic;
        var f: [18]u32 = undefined;
        for (&f, 0..) |*v, i| v.* = std.mem.readInt(u32, header[8 + 4 * i ..][0..4], native);
        if (f[0] != endian_marker) return if (@byteSwap(f[0]) == endian_marker) error.WrongEndian else error.BadMagic;
        if (f[1] != dfa.serialize_version) return error.UnsupportedVersion;
        return f;
    }

    /// Load from the fixed header and the rest of the serialized form,
    /// viewed as u32s; the result borrows `body`. `fromBytes` passes a view
    /// of its slice. `ComptimeDFA` passes a decoded array, because reading
    /// bytes reinterpreted as u32s is very slow in the comptime evaluator.
    pub fn fromParts(header: *const [header_len]u8, body: []const u32) DeserializeError!DenseDFA {
        const bytes = header;
        const f = try readFields(header);
        if (f[2] >> 5 != 0) return error.Invalid;
        const flags: dfa.Flags = @bitCast(f[2]);
        if (f[3] > 1 or f[4] > 2 or f[6] > 255) return error.Invalid;
        const pattern_len = f[5];
        const stride2 = f[7];
        const class_len = f[8];
        const state_len = f[9];
        if (stride2 > 9 or class_len < 1 or class_len > 256 or class_len + 1 > (@as(u32, 1) << @intCast(stride2))) return error.Invalid;
        const s2: u5 = @intCast(stride2);
        if (state_len < 2 or state_len > (@as(u32, std.math.maxInt(u32)) >> s2)) return error.Invalid;
        const modes: u64 = 2 + if (flags.starts_for_each_pattern) @as(u64, pattern_len) else 0;
        if (f[10] != modes * Start.len) return error.Invalid;
        const match_len = f[11];
        if (match_len > state_len - 2) return error.Invalid;
        const pid_len = f[12];
        const trans_len = @as(u64, state_len) << s2;
        const total: u64 = header_len + 4 * (@as(u64, f[10]) + match_len + 1 + pid_len + trans_len);
        if (f[17] != total or body.len != (total - header_len) / 4) return error.Invalid;

        const quit_id = @as(u32, 1) << s2;
        const min_match: u32 = if (match_len > 0) @as(u32, 2) << s2 else 1;
        const max_match: u32 = if (match_len > 0) (1 + match_len) << s2 else 0;
        const max_special: u32 = if (match_len > 0) max_match else quit_id;
        if (f[13] != quit_id or f[14] != min_match or f[15] != max_match or f[16] != max_special) return error.Invalid;

        var alphabet: dfa.Alphabet = .{ .classes = bytes[80..336].*, .class_len = @intCast(class_len), .quit = undefined };
        // Classes are contiguous byte ranges numbered in order.
        if (alphabet.classes[0] != 0 or alphabet.classes[255] != class_len - 1) return error.Invalid;
        for (1..256) |b| {
            const d = alphabet.classes[b] -% alphabet.classes[b - 1];
            if (d > 1) return error.Invalid;
        }
        for (bytes[336..592], 0..) |q, i| {
            if (q > 1) return error.Invalid;
            alphabet.quit[i] = q == 1;
        }

        var at: usize = 0;
        const starts = take(body, &at, f[10]);
        const offsets = take(body, &at, match_len + 1);
        const pids = take(body, &at, pid_len);
        const trans = take(body, &at, @intCast(trans_len));

        const id_mask = (@as(u32, 1) << s2) - 1;
        const id_limit: u64 = trans_len;
        for (starts) |s| if (s & id_mask != 0 or s >= id_limit) return error.Invalid;
        for (trans) |t| if (t & id_mask != 0 or t >= id_limit) return error.Invalid;
        // The dead state must stay dead.
        for (trans[0..(@as(usize, 1) << s2)]) |t| if (t != dead_id) return error.Invalid;
        if (offsets[0] != 0 or offsets[match_len] != pid_len) return error.Invalid;
        for (0..match_len) |i| if (offsets[i + 1] <= offsets[i]) return error.Invalid;
        for (pids) |p| if (p >= pattern_len) return error.Invalid;

        return .{
            .owner = null,
            .alphabet = alphabet,
            .stride2 = s2,
            .flags = flags,
            .match_kind = @enumFromInt(f[3]),
            .start_kind = @enumFromInt(f[4]),
            .pattern_len = pattern_len,
            .line_terminator = @intCast(f[6]),
            .trans = trans,
            .starts = starts,
            .match_offsets = offsets,
            .match_pids = pids,
            .quit_id = quit_id,
            .min_match = min_match,
            .max_match = max_match,
            .max_special = max_special,
        };
    }
};

const native = @import("builtin").cpu.arch.endian();

/// The next `n` words of `body`. The caller has checked the length.
fn take(body: []const u32, at: *usize, n: usize) []const u32 {
    defer at.* += n;
    return body[at.*..][0..n];
}

const testing = std.testing;
const syntax = @import("../../syntax/syntax.zig");
const nfa_mod = @import("../../nfa/nfa.zig");

fn buildTest(pattern: []const u8, reverse: bool, config: dfa.Config) !DenseDFA {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const h = try syntax.parse(arena.allocator(), pattern, .{}, null);
    var nfa = try nfa_mod.compile(testing.allocator, &.{h}, .{ .reverse = reverse, .which_captures = .none });
    defer nfa.deinit();
    return DenseDFA.build(testing.allocator, &nfa, config);
}

test "dense dfa finds match ends" {
    var d = try buildTest("[a-z]+ing\\b", false, .{});
    defer d.deinit();
    const hm = (try d.findFwd(Input.init("we are singing loudly"))).?;
    try testing.expectEqual(@as(usize, 14), hm.offset);
    try testing.expect(try d.isMatch(Input.init("ping")));
    try testing.expect(!try d.isMatch(Input.init("pings")));
    try testing.expectError(error.Quit, d.isMatch(Input.init("\u{e9}ping")));
    // Special states come first.
    try testing.expect(d.quit_id < d.min_match and d.max_match == d.max_special);
}

test "dense dfa anchored modes" {
    var d = try buildTest("abc", false, .{ .start_kind = .anchored });
    defer d.deinit();
    try testing.expectError(error.UnsupportedAnchored, d.findFwd(Input.init("xabc")));
    try testing.expect((try d.findFwd(Input.init("xabc").withAnchored(.yes))) == null);
    try testing.expectEqual(@as(usize, 3), (try d.findFwd(Input.init("abcd").withAnchored(.yes))).?.offset);
    try testing.expectError(error.UnsupportedAnchored, d.findFwd(Input.init("abc").withAnchored(.{ .pattern = 0 })));
}

test "dense dfa round trips through bytes" {
    var d = try buildTest("(?i)hello|wor(ld)+", false, .{ .minimize = true });
    defer d.deinit();
    const bytes = try d.toBytes(testing.allocator);
    defer testing.allocator.free(bytes);
    var l = try DenseDFA.fromBytes(bytes);
    defer l.deinit(); // borrows: a no-op
    try testing.expectEqualSlices(u32, d.trans, l.trans);
    // Zero-copy: the table lives in `bytes`.
    try testing.expect(@intFromPtr(l.trans.ptr) >= @intFromPtr(bytes.ptr) and @intFromPtr(l.trans.ptr) < @intFromPtr(bytes.ptr) + bytes.len);
    try testing.expectEqual(@as(usize, 9), (try l.findFwd(Input.init("say HELLO, worldld"))).?.offset);
    try testing.expectEqual(@as(usize, 11), (try l.findFwd(Input.init("say worldld"))).?.offset);

    try testing.expectError(error.Truncated, DenseDFA.fromBytes(bytes[0 .. bytes.len - 4]));
    const bad = try testing.allocator.alignedAlloc(u8, .fromByteUnits(dfa.serialize_alignment), bytes.len);
    defer testing.allocator.free(bad);
    @memcpy(bad, bytes);
    bad[0] = 'X';
    try testing.expectError(error.BadMagic, DenseDFA.fromBytes(bad));
    bad[0] = bytes[0];
    std.mem.writeInt(u32, bad[8..12], @byteSwap(endian_marker), native);
    try testing.expectError(error.WrongEndian, DenseDFA.fromBytes(bad));
    @memcpy(bad, bytes);
    // A transition out of range.
    std.mem.writeInt(u32, bad[bad.len - 4 ..][0..4], 0xFFFF_FF00, native);
    try testing.expectError(error.Invalid, DenseDFA.fromBytes(bad));
}
