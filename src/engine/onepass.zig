//! One-pass DFA: anchored searches that report captures in one pass.
//!
//! Port of `regex-automata::dfa::onepass` (MIT/Apache-2.0).
//!
//! A regex is one-pass when, at every step of an anchored search, at most
//! one NFA thread can continue: for each NFA state reached by a byte, its
//! epsilon closure never reaches the same state twice, never reaches two
//! match states, and no two of its byte transitions overlap. Such an NFA
//! converts to a DFA with one DFA state per NFA "byte-target" state. Each
//! DFA transition also carries the epsilon work done on the way: the
//! capture slots to set and the look-around assertions that must hold.
//! Searching is then a plain DFA walk that writes captures as it goes, much
//! faster than the PikeVM or the backtracker.
//!
//! Limits, as in Rust:
//! - Anchored searches only. An unanchored search returns
//!   `error.UnsupportedAnchored` unless every pattern starts with `\A`.
//! - At most 16 explicit capture groups (32 slots) in total; implicit
//!   group 0 of every pattern is free.
//! - Only the ten classic assertions (`^ $ \A \z`, line anchors, `\b \B`
//!   in both flavours). The half/start/end word boundaries return
//!   `error.UnsupportedLook`: a transition has 10 bits for assertions.
//! - At most 2^21 states, optional `size_limit` on the table.
//!
//! `MatchKind.leftmost_first` stops at the first match whose priority beats
//! every remaining transition; `MatchKind.all` keeps going until the DFA
//! dies and reports the last match, like the PikeVM with `.all`.
//!
//! Deviation from Rust: Rust writes the start slot of every pattern before
//! the search. Here only the matching pattern's implicit slots are written,
//! so the slots are identical to the PikeVM's in multi-pattern searches.

const std = @import("std");
const core = @import("../core.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const hir = @import("../syntax/hir.zig");
const SparseSet = @import("../util/sparse_set.zig").SparseSet;
const LookMatcher = @import("../util/look.zig").LookMatcher;

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const ByteClasses = nfa_mod.ByteClasses;
const StateID = core.StateID;
const PatternID = core.PatternID;
const Input = core.Input;
const MatchKind = core.MatchKind;
const Look = hir.Look;

/// A capture slot: a haystack offset, or null if the group did not take part.
pub const Slot = ?usize;

/// Options for a one-pass DFA.
pub const Config = struct {
    match_kind: MatchKind = .leftmost_first,
    /// Also build a start state per pattern, for `Anchored.pattern`
    /// searches. Off by default since it can add states.
    starts_for_each_pattern: bool = false,
    /// Use the NFA's byte classes to shrink the table. Turning this off
    /// only helps debugging.
    byte_classes: bool = true,
    /// Maximum heap bytes for the transition table and start states.
    size_limit: ?usize = null,
};

/// The errors `DFA.build` can return. Each one means the caller should use
/// another engine.
pub const BuildError = error{
    /// The regex is not one-pass, or it has more than 16 explicit groups.
    NotOnePass,
    /// The NFA uses a word-boundary assertion with no room in a transition.
    UnsupportedLook,
    TooManyStates,
    TooManyPatterns,
    ExceededSizeLimit,
    OutOfMemory,
};

/// The errors a one-pass search can return.
pub const SearchError = error{
    /// One-pass DFAs only run anchored searches. `Anchored.pattern` needs
    /// `Config.starts_for_each_pattern`.
    UnsupportedAnchored,
};

/// A transition packs, from the high bit down: the next state (21 bits),
/// "match wins" (1 bit), the explicit slots to set (32 bits) and the looks
/// that must hold (10 bits). The zero value is the dead transition.
///
/// "Match wins" means the transition was found after a match state in
/// priority order. Under leftmost-first semantics a match in the current
/// state then ends the search.
const Transition = struct {
    const state_id_bits = 21;
    const state_id_shift = 64 - state_id_bits;
    const state_id_limit: u64 = 1 << state_id_bits;
    const match_wins_shift = 64 - (state_id_bits + 1);
    const info_mask: u64 = 0x000003FF_FFFFFFFF;

    fn new(match_wins: bool, sid: StateID, eps: Epsilons) u64 {
        return (@as(u64, sid) << state_id_shift) | (@as(u64, @intFromBool(match_wins)) << match_wins_shift) | eps.bits;
    }
    fn stateId(t: u64) StateID {
        return @intCast(t >> state_id_shift);
    }
    fn matchWins(t: u64) bool {
        return (t >> match_wins_shift) & 1 == 1;
    }
    fn epsilons(t: u64) Epsilons {
        return .{ .bits = t & info_mask };
    }
    fn setStateId(t: u64, sid: StateID) u64 {
        return new(matchWins(t), sid, epsilons(t));
    }
};

/// Stored in the slot a DFA would use for end-of-input: the pattern a
/// state matches (22 bits, all ones if none) and the epsilons on the way
/// to the match.
const PatternEpsilons = struct {
    const pattern_id_bits = 22;
    const pattern_id_shift = 64 - pattern_id_bits;
    const pattern_id_none: u64 = 0x00000000_003FFFFF;
    const pattern_id_limit: u64 = pattern_id_none;
    const epsilons_mask: u64 = 0x000003FF_FFFFFFFF;

    const empty: u64 = pattern_id_none << pattern_id_shift;

    fn make(pid: PatternID, eps: Epsilons) u64 {
        return (@as(u64, pid) << pattern_id_shift) | (eps.bits & epsilons_mask);
    }
    fn patternId(p: u64) ?PatternID {
        const pid = p >> pattern_id_shift;
        return if (pid == pattern_id_none) null else @intCast(pid);
    }
    fn epsilons(p: u64) Epsilons {
        return .{ .bits = p & epsilons_mask };
    }
};

/// Explicit slots (bits 10..42, relative to the first explicit slot) and
/// look-around assertions (bits 0..10, `Look` order).
const Epsilons = struct {
    bits: u64 = 0,

    const slot_shift = 10;
    const slot_mask: u64 = 0x000003FF_FFFFFC00;
    const look_mask: u64 = 0x00000000_000003FF;

    fn slots(e: Epsilons) u32 {
        return @truncate(e.bits >> slot_shift);
    }
    fn withSlot(e: Epsilons, slot: usize) Epsilons {
        return .{ .bits = e.bits | (@as(u64, 1) << @intCast(slot + slot_shift)) };
    }
    fn looks(e: Epsilons) u32 {
        return @truncate(e.bits & look_mask);
    }
    fn withLook(e: Epsilons, l: Look) Epsilons {
        return .{ .bits = e.bits | (@as(u64, l.bit()) & look_mask) };
    }
};

/// Explicit slots a transition can record: 16 groups.
const slots_limit = 32;

/// Set every slot in `set` (a bitset of explicit slot indices) to `at`.
fn applySlots(set: u32, at: usize, explicit: []Slot) void {
    var bits = set;
    while (bits != 0) {
        const i = @ctz(bits);
        if (i >= explicit.len) break;
        explicit[i] = at;
        bits &= bits - 1;
    }
}

fn looksHold(lm: LookMatcher, set: u32, hay: []const u8, at: usize) bool {
    var bits = set;
    while (bits != 0) {
        const i: u5 = @intCast(@ctz(bits));
        if (!lm.matches(@fromBackingInt(@intCast(i)), hay, at)) return false;
        bits &= bits - 1;
    }
    return true;
}

const dead: StateID = 0;

/// A one-pass DFA. It reports captures in one forward scan, but only for
/// anchored searches on regexes with no ambiguity. It is read-only after build;
/// each thread needs its own `Cache`.
pub const DFA = struct {
    gpa: Allocator,
    nfa: *const NFA,
    config: Config,
    /// `stateLen() << stride2` transitions; per state, `alphabet_len`
    /// transitions then the pattern epsilons at `alphabet_len`.
    table: []u64,
    /// starts[0] is the start for all patterns; starts[pid + 1] is the
    /// start for pattern `pid` if `starts_for_each_pattern`.
    starts: []StateID,
    /// States at or above this ID are match states.
    min_match_id: StateID,
    classes: ByteClasses,
    alphabet_len: usize,
    stride2: u6,
    explicit_slot_start: usize,

    /// Build a one-pass DFA from `nfa`, which must outlive it. Fails with
    /// `error.NotOnePass` if the regex is not one-pass.
    pub fn build(gpa: Allocator, nfa: *const NFA, config: Config) BuildError!DFA {
        var b = try Builder.init(gpa, nfa, config);
        defer b.deinit();
        return b.build();
    }

    /// Frees the memory of the DFA.
    pub fn deinit(self: *DFA) void {
        self.gpa.free(self.table);
        self.gpa.free(self.starts);
    }

    /// Makes a new cache for this DFA. The caller must call `deinit`.
    pub fn createCache(self: *const DFA, gpa: Allocator) Allocator.Error!Cache {
        return Cache.init(gpa, self);
    }

    /// The number of patterns in the DFA.
    pub fn patternLen(self: *const DFA) usize {
        return self.nfa.patternLen();
    }

    /// The number of DFA states.
    pub fn stateLen(self: *const DFA) usize {
        return self.table.len >> self.stride2;
    }

    /// The heap memory the DFA uses, in bytes.
    pub fn memoryUsage(self: *const DFA) usize {
        return self.table.len * @sizeOf(u64) + self.starts.len * @sizeOf(StateID);
    }

    /// Whether the input matches. An unanchored input is treated as
    /// anchored, as in Rust's `is_match`.
    pub fn isMatch(self: *const DFA, cache: *Cache, input: Input) SearchError!bool {
        var in = input.withEarliest(true);
        if (in.anchored == .no) in.anchored = .yes;
        return (try self.searchSlots(cache, in, &.{})) != null;
    }

    /// Run an anchored search and fill `slots` (any length; extra slots
    /// stay null). Returns the matching pattern.
    pub fn searchSlots(self: *const DFA, cache: *Cache, input: Input, slots: []Slot) SearchError!?PatternID {
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        if (!utf8empty) return self.searchSlotsImp(cache, input, slots);
        // Empty-match handling needs the match bounds, which live in the
        // implicit slots.
        const min = self.nfa.group_info.implicitSlotLen();
        if (slots.len >= min and min >= 2) return self.searchSlotsImp(cache, input, slots);
        const enough = cache.implicit_slots[0..min];
        const got = try self.searchSlotsImp(cache, input, enough);
        @memcpy(slots, enough[0..slots.len]);
        return got;
    }

    fn searchSlotsImp(self: *const DFA, cache: *Cache, input: Input, slots: []Slot) SearchError!?PatternID {
        const pid = (try self.searchImp(cache, input, slots)) orelse return null;
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        if (!utf8empty) return pid;
        const start = slots[2 * @as(usize, pid)].?;
        const end = slots[2 * @as(usize, pid) + 1].?;
        // The search is anchored, so there is no later start to try.
        if (start == end and !input.isCharBoundary(start)) return null;
        return pid;
    }

    fn startState(self: *const DFA, input: Input) SearchError!StateID {
        return switch (input.anchored) {
            .yes => self.starts[0],
            .pattern => |pid| blk: {
                if (!self.config.starts_for_each_pattern) return error.UnsupportedAnchored;
                const i = @as(usize, pid) + 1;
                break :blk if (i < self.starts.len) self.starts[i] else dead;
            },
            .no => blk: {
                // Fine if the regex anchors itself.
                if (!self.nfa.always_anchored) return error.UnsupportedAnchored;
                break :blk self.starts[0];
            },
        };
    }

    fn searchImp(self: *const DFA, cache: *Cache, input: Input, slots: []Slot) SearchError!?PatternID {
        if (input.isDone()) return null;
        var next_sid = try self.startState(input);
        // Slots of a group that did not take part must not keep a span
        // from an earlier search.
        @memset(slots, null);
        const explicit_len = @min(slots_limit, @min(slots.len -| self.explicit_slot_start, cache.explicit_slots.len));
        cache.explicit_len = explicit_len;
        @memset(cache.explicit_slots[0..explicit_len], null);

        const lm = self.nfa.look_matcher;
        const hay = input.haystack;
        const leftmost_first = self.config.match_kind == .leftmost_first;
        var pid: ?PatternID = null;
        var at = input.start();
        while (at < input.end()) : (at += 1) {
            const sid = next_sid;
            const trans = self.transition(sid, hay[at]);
            next_sid = Transition.stateId(trans);
            const eps = Transition.epsilons(trans);
            if (sid >= self.min_match_id) {
                if (self.findMatch(cache, input, at, sid, slots, &pid)) {
                    if (input.earliest or (leftmost_first and Transition.matchWins(trans))) return pid;
                }
            }
            if (sid == dead or (eps.looks() != 0 and !looksHold(lm, eps.looks(), hay, at))) return pid;
            applySlots(eps.slots(), at, cache.explicit_slots[0..cache.explicit_len]);
        }
        if (next_sid >= self.min_match_id) _ = self.findMatch(cache, input, input.end(), next_sid, slots, &pid);
        return pid;
    }

    /// Record a match in match state `sid` at `at` if its assertions hold.
    fn findMatch(self: *const DFA, cache: *Cache, input: Input, at: usize, sid: StateID, slots: []Slot, matched: *?PatternID) bool {
        const pe = self.table[(@as(usize, sid) << self.stride2) + self.alphabet_len];
        const eps = PatternEpsilons.epsilons(pe);
        if (eps.looks() != 0 and !looksHold(self.nfa.look_matcher, eps.looks(), input.haystack, at)) return false;
        const pid = PatternEpsilons.patternId(pe).?;
        // A later match of another pattern replaces the earlier one.
        if (matched.*) |old| if (old != pid) {
            const o = 2 * @as(usize, old);
            if (o < slots.len) slots[o] = null;
            if (o + 1 < slots.len) slots[o + 1] = null;
        };
        const s = 2 * @as(usize, pid);
        if (s < slots.len) slots[s] = input.start();
        if (s + 1 < slots.len) slots[s + 1] = at;
        if (self.explicit_slot_start < slots.len) {
            const cs = cache.explicit_slots[0..cache.explicit_len];
            const out = slots[self.explicit_slot_start..];
            @memcpy(out[0..cs.len], cs);
            applySlots(eps.slots(), at, out);
        }
        matched.* = pid;
        return true;
    }

    fn transition(self: *const DFA, sid: StateID, byte: u8) u64 {
        return self.table[(@as(usize, sid) << self.stride2) + self.classes.map[byte]];
    }
};

/// Mutable scratch: the explicit slots recorded so far on the current
/// path. Not shared between threads.
pub const Cache = struct {
    gpa: Allocator,
    explicit_slots: []Slot,
    explicit_len: usize = 0,
    /// Room for the match bounds when the caller passes too few slots
    /// for the UTF-8 empty-match check, so searches never allocate.
    implicit_slots: []Slot,

    /// Makes a cache sized for `dfa`. The caller must call `deinit`.
    pub fn init(gpa: Allocator, dfa: *const DFA) Allocator.Error!Cache {
        const n = dfa.nfa.group_info.slot_len - dfa.explicit_slot_start;
        const s = try gpa.alloc(Slot, n);
        errdefer gpa.free(s);
        @memset(s, null);
        const imp = try gpa.alloc(Slot, dfa.explicit_slot_start);
        return .{ .gpa = gpa, .explicit_slots = s, .implicit_slots = imp };
    }

    /// Frees the memory of the cache.
    pub fn deinit(self: *Cache) void {
        self.gpa.free(self.explicit_slots);
        self.gpa.free(self.implicit_slots);
    }
};

const Builder = struct {
    gpa: Allocator,
    nfa: *const NFA,
    config: Config,
    classes: ByteClasses,
    alphabet_len: usize,
    stride2: u6,
    table: std.ArrayList(u64) = .empty,
    starts: std.ArrayList(StateID) = .empty,
    /// NFA states that got a DFA state but whose transitions are not built.
    uncompiled: std.ArrayList(StateID) = .empty,
    nfa_to_dfa: []StateID,
    stack: std.ArrayList(struct { id: StateID, eps: Epsilons }) = .empty,
    seen: SparseSet,
    matched: bool = false,

    fn init(gpa: Allocator, nfa: *const NFA, config: Config) Allocator.Error!Builder {
        var classes: ByteClasses = undefined;
        if (config.byte_classes) {
            classes = nfa.byteClasses();
        } else {
            for (0..256) |b| classes.map[b] = @intCast(b);
            classes.len = 256;
        }
        // No end-of-input transition is needed (looks are checked
        // directly), so its column holds the pattern epsilons instead.
        const stride = std.math.ceilPowerOfTwoAssert(usize, classes.len + 1);
        const nfa_to_dfa = try gpa.alloc(StateID, nfa.states.len);
        errdefer gpa.free(nfa_to_dfa);
        @memset(nfa_to_dfa, dead);
        return .{
            .gpa = gpa,
            .nfa = nfa,
            .config = config,
            .classes = classes,
            .alphabet_len = classes.len,
            .stride2 = @intCast(std.math.log2_int(usize, stride)),
            .nfa_to_dfa = nfa_to_dfa,
            .seen = try SparseSet.init(gpa, nfa.states.len),
        };
    }

    fn deinit(self: *Builder) void {
        self.table.deinit(self.gpa);
        self.starts.deinit(self.gpa);
        self.uncompiled.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.gpa.free(self.nfa_to_dfa);
        self.seen.deinit(self.gpa);
    }

    fn build(self: *Builder) BuildError!DFA {
        const nfa = self.nfa;
        // Only the first ten assertions fit in a transition.
        const max_look = @backingInt(Look.word_unicode_negate);
        if (nfa.look_set_any.bits >> (max_look + 1) != 0) return error.UnsupportedLook;
        if (nfa.patternLen() > PatternEpsilons.pattern_id_limit) return error.TooManyPatterns;
        const explicit_slot_start = 2 * nfa.patternLen();
        if (nfa.group_info.slot_len - explicit_slot_start > slots_limit) return error.NotOnePass;

        std.debug.assert(try self.addEmptyState() == dead);
        try self.addStartState(nfa.start_anchored);
        if (self.config.starts_for_each_pattern) {
            for (nfa.start_pattern) |sid| try self.addStartState(sid);
        }
        while (self.uncompiled.pop()) |nfa_id| {
            const dfa_id = self.nfa_to_dfa[nfa_id];
            // After a match we keep exploring, adding no new behaviour
            // that beats it, to check the regex really is one-pass.
            self.matched = false;
            self.seen.clear();
            try self.stackPush(nfa_id, .{});
            while (self.stack.pop()) |item| {
                const eps = item.eps;
                switch (nfa.states[item.id]) {
                    .byte_range => |t| try self.compileTransition(dfa_id, t, eps),
                    .sparse => |ts| for (ts) |t| try self.compileTransition(dfa_id, t, eps),
                    .look => |l| try self.stackPush(l.next, eps.withLook(l.look)),
                    .@"union" => |alts| {
                        var j = alts.len;
                        while (j > 0) {
                            j -= 1;
                            try self.stackPush(alts[j], eps);
                        }
                    },
                    .binary_union => |bu| {
                        try self.stackPush(bu.alt2, eps);
                        try self.stackPush(bu.alt1, eps);
                    },
                    .capture => |cp| {
                        // Implicit slots are tracked by the search loop.
                        const e = if (cp.slot < explicit_slot_start) eps else eps.withSlot(cp.slot - explicit_slot_start);
                        try self.stackPush(cp.next, e);
                    },
                    .fail => {},
                    .match => |pid| {
                        // Two paths to a match: ambiguous.
                        if (self.matched) return error.NotOnePass;
                        self.matched = true;
                        self.setPatternEpsilons(dfa_id, PatternEpsilons.make(pid, eps));
                    },
                }
            }
        }
        const min_match_id = try self.shuffleStates();
        const table = try self.table.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(table);
        const starts = try self.starts.toOwnedSlice(self.gpa);
        return .{
            .gpa = self.gpa,
            .nfa = nfa,
            .config = self.config,
            .table = table,
            .starts = starts,
            .min_match_id = min_match_id,
            .classes = self.classes,
            .alphabet_len = self.alphabet_len,
            .stride2 = self.stride2,
            .explicit_slot_start = explicit_slot_start,
        };
    }

    /// Move match states to the end so the search tells them apart with
    /// one comparison. Returns the first match state ID.
    fn shuffleStates(self: *Builder) Allocator.Error!StateID {
        const n = self.table.items.len >> self.stride2;
        const stride = @as(usize, 1) << self.stride2;
        const map = try self.gpa.alloc(StateID, n);
        defer self.gpa.free(map);
        var next: StateID = 0;
        for (0..n) |i| {
            if (!self.isMatchState(@intCast(i))) {
                map[i] = next;
                next += 1;
            }
        }
        const min_match_id: StateID = if (next == n) std.math.maxInt(StateID) else next;
        for (0..n) |i| {
            if (self.isMatchState(@intCast(i))) {
                map[i] = next;
                next += 1;
            }
        }
        const old = try self.gpa.dupe(u64, self.table.items);
        defer self.gpa.free(old);
        for (0..n) |i| {
            const src = old[i * stride ..][0..stride];
            const dst = self.table.items[@as(usize, map[i]) * stride ..][0..stride];
            for (0..stride) |c| {
                dst[c] = if (c < self.alphabet_len) Transition.setStateId(src[c], map[Transition.stateId(src[c])]) else src[c];
            }
        }
        for (self.starts.items) |*s| s.* = map[s.*];
        return min_match_id;
    }

    fn isMatchState(self: *const Builder, sid: StateID) bool {
        const pe = self.table.items[(@as(usize, sid) << self.stride2) + self.alphabet_len];
        return PatternEpsilons.patternId(pe) != null;
    }

    fn compileTransition(self: *Builder, dfa_id: StateID, t: nfa_mod.Transition, eps: Epsilons) BuildError!void {
        const next_dfa_id = try self.addDfaStateForNfaState(t.next);
        const new = Transition.new(self.matched, next_dfa_id, eps);
        const row = @as(usize, dfa_id) << self.stride2;
        // One byte per class is enough: every byte of a class behaves the
        // same.
        var b: usize = t.start;
        while (b <= t.end) : (b += 1) {
            const class = self.classes.map[b];
            if (b != t.start and class == self.classes.map[b - 1]) continue;
            const old = &self.table.items[row + class];
            if (Transition.stateId(old.*) == dead) {
                old.* = new;
            } else if (old.* != new) {
                // Two different ways to go on the same byte: ambiguous.
                return error.NotOnePass;
            }
        }
    }

    fn addStartState(self: *Builder, nfa_id: StateID) BuildError!void {
        const dfa_id = try self.addDfaStateForNfaState(nfa_id);
        try self.starts.append(self.gpa, dfa_id);
    }

    fn addDfaStateForNfaState(self: *Builder, nfa_id: StateID) BuildError!StateID {
        const existing = self.nfa_to_dfa[nfa_id];
        if (existing != dead) return existing;
        const dfa_id = try self.addEmptyState();
        self.nfa_to_dfa[nfa_id] = dfa_id;
        try self.uncompiled.append(self.gpa, nfa_id);
        return dfa_id;
    }

    fn addEmptyState(self: *Builder) BuildError!StateID {
        const next_id = self.table.items.len >> self.stride2;
        if (next_id >= Transition.state_id_limit) return error.TooManyStates;
        try self.table.appendNTimes(self.gpa, 0, @as(usize, 1) << self.stride2);
        // "No pattern" is not all zeroes.
        self.setPatternEpsilons(@intCast(next_id), PatternEpsilons.empty);
        if (self.config.size_limit) |limit| {
            const usage = self.table.items.len * @sizeOf(u64) + self.starts.items.len * @sizeOf(StateID);
            if (usage > limit) return error.ExceededSizeLimit;
        }
        return @intCast(next_id);
    }

    fn setPatternEpsilons(self: *Builder, sid: StateID, pe: u64) void {
        self.table.items[(@as(usize, sid) << self.stride2) + self.alphabet_len] = pe;
    }

    fn stackPush(self: *Builder, nfa_id: StateID, eps: Epsilons) BuildError!void {
        // Two epsilon paths to the same state: ambiguous.
        if (!self.seen.insert(nfa_id)) return error.NotOnePass;
        try self.stack.append(self.gpa, .{ .id = nfa_id, .eps = eps });
    }
};

// ---- tests ---------------------------------------------------------------

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");
const PikeVM = @import("pikevm.zig").PikeVM;

fn compileMany(patterns: []const []const u8, sc: syntax.Config) !NFA {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const hirs = try arena.allocator().alloc(syntax.Hir, patterns.len);
    for (patterns, hirs) |p, *h| h.* = try syntax.parse(arena.allocator(), p, sc, null);
    return nfa_mod.compile(testing.allocator, hirs, .{ .utf8 = sc.utf8 });
}

fn buildResult(patterns: []const []const u8, sc: syntax.Config) anyerror!void {
    var nfa = try compileMany(patterns, sc);
    defer nfa.deinit();
    var dfa = try DFA.build(testing.allocator, &nfa, .{});
    dfa.deinit();
}

test "onepass: rejects non one-pass regexes (Rust tests)" {
    try testing.expectError(error.NotOnePass, buildResult(&.{"a*[ab]"}, .{}));
    try testing.expectError(error.NotOnePass, buildResult(&.{"(^|$)a"}, .{}));
    try testing.expectError(error.NotOnePass, buildResult(&.{ "^", "$" }, .{}));
    try testing.expectError(error.NotOnePass, buildResult(&.{"a*a"}, .{}));
    try testing.expectError(error.NotOnePass, buildResult(&.{"(?s:.)*?a"}, .{}));
    try testing.expectError(error.NotOnePass, buildResult(&.{"\\w*\\s"}, .{}));
}

test "onepass: accepts one-pass regexes (Rust tests)" {
    try buildResult(&.{"a*b"}, .{});
    try buildResult(&.{"\\w"}, .{});
    try buildResult(&.{"(?-u)\\w*\\s"}, .{});
    try buildResult(&.{"(?s:.)*?"}, .{});
    try buildResult(&.{"(?s-u:.)*?"}, .{ .utf8 = false, .unicode = false });
}

test "onepass: slot and look limits" {
    try testing.expectError(error.NotOnePass, buildResult(&.{"(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)(l)(m)(n)(o)(p)(q)"}, .{}));
    try buildResult(&.{"(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)(l)(m)(n)(o)(p)"}, .{});
    for ([_][]const u8{ "^", "$", "(?m)^", "(?m)$", "(?Rm)^", "(?Rm)$", "\\b", "\\B", "(?-u)\\b", "(?-u)\\B" }) |p| {
        try buildResult(&.{p}, .{});
    }
    try testing.expectError(error.UnsupportedLook, buildResult(&.{"\\b{start}a"}, .{}));
}

fn expectSearch(dfa: *const DFA, cache: *Cache, input: Input, want_pid: ?PatternID, want: []const Slot) !void {
    var slots: [16]Slot = undefined;
    const s = slots[0..dfa.nfa.group_info.slot_len];
    const pid = try dfa.searchSlots(cache, input, s);
    try testing.expectEqual(want_pid, pid);
    if (want_pid != null) try testing.expectEqualSlices(Slot, want, s);
}

test "onepass: captures in one pass" {
    var nfa = try compileMany(&.{"(\\w+)-(\\d+)?(x)?"}, .{});
    defer nfa.deinit();
    var dfa = try DFA.build(testing.allocator, &nfa, .{});
    defer dfa.deinit();
    var cache = try dfa.createCache(testing.allocator);
    defer cache.deinit();
    // \w+ includes digits and '-' is not a word char, so this is one-pass.
    try expectSearch(&dfa, &cache, Input.init("ab-12x!").withAnchored(.yes), 0, &.{ 0, 6, 0, 2, 3, 5, 5, 6 });
    try expectSearch(&dfa, &cache, Input.init("ab-!").withAnchored(.yes), 0, &.{ 0, 3, 0, 2, null, null, null, null });
    try expectSearch(&dfa, &cache, Input.init("-ab").withAnchored(.yes), null, &.{});
    try testing.expectError(error.UnsupportedAnchored, dfa.searchSlots(&cache, Input.init("ab-"), &.{}));
    try testing.expect(try dfa.isMatch(&cache, Input.init("ab-")));
}

test "onepass: leftmost-first, lazy and match kind all" {
    var nfa = try compileMany(&.{"a*?"}, .{});
    defer nfa.deinit();
    var dfa = try DFA.build(testing.allocator, &nfa, .{});
    defer dfa.deinit();
    var cache = try dfa.createCache(testing.allocator);
    defer cache.deinit();
    try expectSearch(&dfa, &cache, Input.init("aaa").withAnchored(.yes), 0, &.{ 0, 0 });
    var all = try DFA.build(testing.allocator, &nfa, .{ .match_kind = .all });
    defer all.deinit();
    try expectSearch(&all, &cache, Input.init("aaa").withAnchored(.yes), 0, &.{ 0, 3 });
    try expectSearch(&all, &cache, Input.init("aaa").withAnchored(.yes).withEarliest(true), 0, &.{ 0, 0 });
}

test "onepass: multiple patterns and per-pattern starts" {
    var nfa = try compileMany(&.{ "a(b)", "c" }, .{});
    defer nfa.deinit();
    var dfa = try DFA.build(testing.allocator, &nfa, .{ .starts_for_each_pattern = true });
    defer dfa.deinit();
    var cache = try dfa.createCache(testing.allocator);
    defer cache.deinit();
    try expectSearch(&dfa, &cache, Input.init("c").withAnchored(.yes), 1, &.{ null, null, 0, 1, null, null });
    try expectSearch(&dfa, &cache, Input.init("ab").withAnchored(.yes), 0, &.{ 0, 2, null, null, 1, 2 });
    try expectSearch(&dfa, &cache, Input.init("ab").withAnchored(.{ .pattern = 1 }), null, &.{});
    try expectSearch(&dfa, &cache, Input.init("ab").withAnchored(.{ .pattern = 0 }), 0, &.{ 0, 2, null, null, 1, 2 });
    try expectSearch(&dfa, &cache, Input.init("ab").withAnchored(.{ .pattern = 9 }), null, &.{});
    var plain = try DFA.build(testing.allocator, &nfa, .{});
    defer plain.deinit();
    try testing.expectError(error.UnsupportedAnchored, plain.searchSlots(&cache, Input.init("ab").withAnchored(.{ .pattern = 0 }), &.{}));
}

test "onepass: always-anchored regex allows unanchored input" {
    var nfa = try compileMany(&.{"^(a)$"}, .{});
    defer nfa.deinit();
    var dfa = try DFA.build(testing.allocator, &nfa, .{});
    defer dfa.deinit();
    var cache = try dfa.createCache(testing.allocator);
    defer cache.deinit();
    try expectSearch(&dfa, &cache, Input.init("a"), 0, &.{ 0, 1, 0, 1 });
    try expectSearch(&dfa, &cache, Input.init("ab"), null, &.{});
}

test "onepass: utf8 empty match inside a codepoint" {
    var nfa = try compileMany(&.{""}, .{});
    defer nfa.deinit();
    var dfa = try DFA.build(testing.allocator, &nfa, .{});
    defer dfa.deinit();
    var cache = try dfa.createCache(testing.allocator);
    defer cache.deinit();
    const in = Input.init("☃").withAnchored(.yes);
    try expectSearch(&dfa, &cache, in, 0, &.{ 0, 0 });
    try expectSearch(&dfa, &cache, in.withSpan(.{ .start = 1, .end = 3 }), null, &.{});
    try testing.expect(!try dfa.isMatch(&cache, in.withSpan(.{ .start = 1, .end = 3 })));
}

test "onepass: agrees with pikevm with assertions and size limit" {
    const pats = [_][]const u8{ "(\\w+)\\b", "(?m)^(\\w*)$", "\\B(o+)", "(?-u:\\b)(x)", "(?i)foo|bar" };
    const hay = "foo bar\nfoo\nxoo fooo ax";
    for (pats) |p| {
        var nfa = try compileMany(&.{p}, .{});
        defer nfa.deinit();
        var dfa = try DFA.build(testing.allocator, &nfa, .{});
        defer dfa.deinit();
        try testing.expectError(error.ExceededSizeLimit, DFA.build(testing.allocator, &nfa, .{ .size_limit = 16 }));
        const vm: PikeVM = .{ .nfa = &nfa };
        var dc = try dfa.createCache(testing.allocator);
        defer dc.deinit();
        var vc = try vm.createCache(testing.allocator);
        defer vc.deinit();
        var start: usize = 0;
        while (start <= hay.len) : (start += 1) {
            const in = Input.init(hay).withSpan(.{ .start = start, .end = hay.len }).withAnchored(.yes);
            var s1: [4]Slot = @splat(null);
            var s2: [4]Slot = @splat(null);
            const p1 = try dfa.searchSlots(&dc, in, &s1);
            const p2 = vm.searchSlots(&vc, in, &s2);
            try testing.expectEqual(p2, p1);
            try testing.expectEqualSlices(Slot, &s2, &s1);
        }
    }
}
