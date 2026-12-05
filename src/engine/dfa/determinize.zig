//! Determinization: build every DFA state from the Thompson NFA up front.
//!
//! This is the powerset construction that the lazy DFA runs on demand,
//! run to completion with a worklist instead. A DFA state is identified by
//! the NFA states it holds plus the look-around facts that matter (see
//! `Builder`); states with the same identity are shared through a hash map.
//!
//! The per-transition logic (epsilon closures that resolve assertions,
//! delayed match states, start states per look-behind byte) is the same as
//! `engine/lazy.zig`, so both DFAs agree on every search.
//!
//! The result is a `Raw` DFA: unshuffled, with state indices rather than
//! premultiplied IDs. `minimize` works on it, and `DenseDFA.fromRaw` turns
//! it into a searchable DFA.
//!
//! Port of `regex-automata::dfa::determinize` and `util::determinize`
//! (MIT/Apache-2.0).

const std = @import("std");
const core = @import("../../core.zig");
const nfa_mod = @import("../../nfa/nfa.zig");
const hir = @import("../../syntax/hir.zig");
const utf8 = @import("../../util/utf8.zig");
const SparseSet = @import("../../util/sparse_set.zig").SparseSet;
const dfa = @import("dfa.zig");

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const StateID = core.StateID;
const PatternID = core.PatternID;
const LookSet = hir.LookSet;
const Start = dfa.Start;
const Config = dfa.Config;
const BuildError = dfa.BuildError;

/// The index of the dead state in a `Raw` DFA.
pub const dead_index: u32 = 0;
/// The index of the quit state in a `Raw` DFA.
pub const quit_index: u32 = 1;

/// A range of `Raw.pids`.
pub const PidRange = struct { start: u32 = 0, len: u32 = 0 };

/// A DFA straight out of determinization (or minimization): state indices,
/// no special-state ordering. State 0 is dead and state 1 is quit.
pub const Raw = struct {
    gpa: Allocator,
    alphabet: dfa.Alphabet,
    stride2: u5,
    flags: dfa.Flags,
    match_kind: core.MatchKind,
    start_kind: dfa.StartKind,
    pattern_len: u32,
    line_terminator: u8,
    /// Row `s` starts at `s << stride2`; entries are state indices.
    trans: std.ArrayList(u32) = .empty,
    /// Per state: the patterns that matched (just before entering it).
    match_ranges: std.ArrayList(PidRange) = .empty,
    pids: std.ArrayList(PatternID) = .empty,
    /// `[mode * Start.len + start]`: modes are unanchored, anchored, then
    /// one per pattern if `flags.starts_for_each_pattern`.
    starts: []u32 = &.{},

    /// Frees the memory of the DFA.
    pub fn deinit(self: *Raw) void {
        self.trans.deinit(self.gpa);
        self.match_ranges.deinit(self.gpa);
        self.pids.deinit(self.gpa);
        self.gpa.free(self.starts);
    }

    /// The number of columns per state, a power of two.
    pub fn stride(self: *const Raw) usize {
        return @as(usize, 1) << self.stride2;
    }

    /// The number of states.
    pub fn stateLen(self: *const Raw) usize {
        return self.match_ranges.items.len;
    }

    /// The state that state `s` goes to on `column` (a byte class, or the
    /// end-of-input column).
    pub fn next(self: *const Raw, s: u32, column: usize) u32 {
        return self.trans.items[(@as(usize, s) << self.stride2) + column];
    }

    /// The patterns that match in state `s`. Empty for a non-match state.
    pub fn matchPids(self: *const Raw, s: u32) []const PatternID {
        const r = self.match_ranges.items[s];
        return self.pids.items[r.start..][0..r.len];
    }

    /// Bytes the finished dense DFA will take: what `dfa_size_limit` caps.
    pub fn memoryUsage(self: *const Raw) usize {
        return self.trans.items.len * @sizeOf(u32) + self.pids.items.len * @sizeOf(u32) +
            self.match_ranges.items.len * @sizeOf(u32) + self.starts.len * @sizeOf(u32);
    }

    /// Append a state whose transitions all lead to `fill`.
    pub fn addEmptyState(self: *Raw, fill: u32) BuildError!u32 {
        const index = self.stateLen();
        // Premultiplied IDs must fit in a u32.
        if ((index + 1) << self.stride2 > std.math.maxInt(u32)) return error.TooManyStates;
        try self.trans.appendNTimes(self.gpa, fill, self.stride());
        try self.match_ranges.append(self.gpa, .{});
        return @intCast(index);
    }

    /// The number of start-state sets: unanchored, anchored, then one per
    /// pattern if `starts_for_each_pattern` is set.
    pub fn numStartModes(self: *const Raw) usize {
        return 2 + if (self.flags.starts_for_each_pattern) @as(usize, self.pattern_len) else 0;
    }
};

/// Byte classes for a DFA over `nfa`: the NFA's classes, refined so that
/// look-around bytes and quit bytes get classes of their own. Same rules
/// as `LazyDFA.init`.
pub fn alphabetFor(nfa: *const NFA, quit_bytes: []const u8) dfa.Alphabet {
    var bounds = nfa.byte_class_boundaries;
    const looks = nfa.look_set_any;
    const lt = nfa.look_matcher.line_terminator;
    const mark = struct {
        fn f(b: *[256]bool, start: u8, end: u8) void {
            if (start > 0) b[start - 1] = true;
            b[end] = true;
        }
    }.f;
    if (looks.contains(.start_lf) or looks.contains(.end_lf)) mark(&bounds, lt, lt);
    if (looks.contains(.start_crlf) or looks.contains(.end_crlf)) {
        mark(&bounds, '\r', '\r');
        mark(&bounds, '\n', '\n');
    }
    if (looks.containsWord()) {
        var b: usize = 0;
        while (b < 255) : (b += 1) {
            if (utf8.isWordByte(@intCast(b)) != utf8.isWordByte(@intCast(b + 1))) bounds[b] = true;
        }
    }
    var quit: [256]bool = @splat(false);
    if (looks.containsWordUnicode()) {
        mark(&bounds, 0x80, 0xFF);
        for (0x80..0x100) |b| quit[b] = true;
    }
    for (quit_bytes) |b| {
        mark(&bounds, b, b);
        quit[b] = true;
    }
    var a: dfa.Alphabet = .{ .classes = undefined, .class_len = 0, .quit = quit };
    var class: u16 = 0;
    for (0..256) |b| {
        a.classes[b] = @intCast(class);
        if (b < 255 and bounds[b]) class += 1;
    }
    a.class_len = class + 1;
    return a;
}

/// Build the full DFA for `nfa`. Any pattern set works; errors only come
/// from the size limits.
pub fn determinize(gpa: Allocator, nfa: *const NFA, config: Config) BuildError!Raw {
    const alphabet = alphabetFor(nfa, config.quit_bytes);
    var raw: Raw = .{
        .gpa = gpa,
        .alphabet = alphabet,
        .stride2 = @intCast(std.math.log2_int_ceil(usize, alphabet.len())),
        .flags = .{
            .reverse = nfa.reverse,
            .has_empty = nfa.has_empty,
            .utf8 = nfa.utf8,
            .always_anchored = nfa.always_anchored,
            .starts_for_each_pattern = config.starts_for_each_pattern,
        },
        .match_kind = config.match_kind,
        .start_kind = config.start_kind,
        .pattern_len = @intCast(nfa.patternLen()),
        .line_terminator = nfa.look_matcher.line_terminator,
    };
    errdefer raw.deinit();
    raw.starts = try gpa.alloc(u32, raw.numStartModes() * Start.len);
    @memset(raw.starts, dead_index);
    // Dead: every transition stays dead. Quit: absorbing too.
    _ = try raw.addEmptyState(dead_index);
    _ = try raw.addEmptyState(quit_index);

    var d = try Det.init(gpa, nfa, config, &raw);
    defer d.deinit();
    try d.run();
    return raw;
}

/// A byte of input or the end-of-input marker.
const Unit = union(enum) {
    byte: u8,
    eoi,

    fn isByte(u: Unit, b: u8) bool {
        return switch (u) {
            .byte => |x| x == b,
            .eoi => false,
        };
    }
    fn isWordByte(u: Unit) bool {
        return switch (u) {
            .byte => |x| utf8.isWordByte(x),
            .eoi => false,
        };
    }
};

/// A DFA state under construction.
const Builder = struct {
    look_have: LookSet = .empty,
    look_need: LookSet = .empty,
    from_word: bool = false,
    half_crlf: bool = false,
};

// State representation (the hash-map key), as in lazy.zig:
//   [0]      flags: 1 = match, 2 = from_word, 4 = half_crlf
//   [1..5]   look_have (u32 LE)
//   [5..9]   look_need (u32 LE)
//   [9..13]  number of match pattern IDs
//   pattern IDs (u32 LE each), then NFA state IDs (u32 LE each)
const header_len = 13;

const StateView = struct {
    from_word: bool,
    half_crlf: bool,
    look_have: LookSet,
    look_need: LookSet,
    pids: []const u8,
    ids: []const u8,

    fn init(repr: []const u8) StateView {
        const npids = std.mem.readInt(u32, repr[9..13], .little);
        const pid_end = header_len + 4 * @as(usize, npids);
        return .{
            .from_word = repr[0] & 2 != 0,
            .half_crlf = repr[0] & 4 != 0,
            .look_have = .{ .bits = std.mem.readInt(u32, repr[1..5], .little) },
            .look_need = .{ .bits = std.mem.readInt(u32, repr[5..9], .little) },
            .pids = repr[header_len..pid_end],
            .ids = repr[pid_end..],
        };
    }
};

fn readU32s(bytes: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, bytes[4 * i ..][0..4], .little);
}

const Det = struct {
    gpa: Allocator,
    nfa: *const NFA,
    config: Config,
    raw: *Raw,
    quit_class: [256]bool,
    set1: SparseSet,
    set2: SparseSet,
    stack: std.ArrayList(StateID) = .empty,
    buf: std.ArrayList(u8) = .empty,
    pids: std.ArrayList(PatternID) = .empty,
    ids: std.ArrayList(StateID) = .empty,
    map: std.StringHashMapUnmanaged(u32) = .empty,
    /// Representation of each state, by index ("" for dead and quit).
    reprs: std.ArrayList([]const u8) = .empty,
    arena: std.heap.ArenaAllocator,
    repr_bytes: usize = 0,
    uncompiled: std.ArrayList(u32) = .empty,

    fn init(gpa: Allocator, nfa: *const NFA, config: Config, raw: *Raw) BuildError!Det {
        var set1 = try SparseSet.init(gpa, nfa.states.len);
        errdefer set1.deinit(gpa);
        var set2 = try SparseSet.init(gpa, nfa.states.len);
        errdefer set2.deinit(gpa);
        var reprs: std.ArrayList([]const u8) = .empty;
        try reprs.appendSlice(gpa, &.{ "", "" });
        var d: Det = .{
            .gpa = gpa,
            .nfa = nfa,
            .config = config,
            .raw = raw,
            .quit_class = @splat(false),
            .set1 = set1,
            .set2 = set2,
            .reprs = reprs,
            .arena = .init(gpa),
        };
        for (0..256) |b| {
            if (raw.alphabet.quit[b]) d.quit_class[raw.alphabet.classes[b]] = true;
        }
        return d;
    }

    fn deinit(self: *Det) void {
        const gpa = self.gpa;
        self.set1.deinit(gpa);
        self.set2.deinit(gpa);
        self.stack.deinit(gpa);
        self.buf.deinit(gpa);
        self.pids.deinit(gpa);
        self.ids.deinit(gpa);
        self.map.deinit(gpa);
        self.reprs.deinit(gpa);
        self.uncompiled.deinit(gpa);
        self.arena.deinit();
    }

    fn run(self: *Det) BuildError!void {
        try self.addAllStarts();
        const raw = self.raw;
        var reps_buf: [256]u8 = undefined;
        const reps = raw.alphabet.representatives(&reps_buf);
        const eoi = raw.alphabet.eoi();
        while (self.uncompiled.pop()) |s| {
            const repr = self.reprs.items[s];
            for (reps) |b| {
                const class = raw.alphabet.classes[b];
                // Quit transitions were set when the state was added.
                if (self.quit_class[class]) continue;
                try self.determinizeNext(repr, .{ .byte = b });
                const nx = try self.addBuilderState();
                raw.trans.items[(@as(usize, s) << raw.stride2) + class] = nx;
            }
            try self.determinizeNext(repr, .eoi);
            const nx = try self.addBuilderState();
            raw.trans.items[(@as(usize, s) << raw.stride2) + eoi] = nx;
        }
    }

    fn addAllStarts(self: *Det) BuildError!void {
        const raw = self.raw;
        if (raw.start_kind.hasUnanchored()) try self.addStartGroup(0, self.nfa.start_unanchored);
        if (raw.start_kind.hasAnchored()) try self.addStartGroup(1, self.nfa.start_anchored);
        if (raw.flags.starts_for_each_pattern) {
            for (self.nfa.start_pattern, 0..) |st, pid| try self.addStartGroup(2 + pid, st);
        }
    }

    fn addStartGroup(self: *Det, mode: usize, nfa_start: StateID) BuildError!void {
        for (0..Start.len) |k| {
            var b: Builder = .{};
            self.setLookbehindFromStart(@enumFromInt(k), &b);
            self.set1.clear();
            try self.epsilonClosure(nfa_start, b.look_have, &self.set1);
            try self.addNfaStates(&self.set1, &b);
            try self.serialize(&b);
            self.raw.starts[mode * Start.len + k] = try self.addBuilderState();
        }
    }

    fn setLookbehindFromStart(self: *const Det, kind: Start, b: *Builder) void {
        const rev = self.nfa.reverse;
        const lt = self.nfa.look_matcher.line_terminator;
        const ls = self.nfa.look_set_any;
        const anchor_line = ls.containsAnchorLine();
        const anchor_crlf = ls.contains(.start_crlf) or ls.contains(.end_crlf);
        const word = ls.containsWord();
        const half_starts = LookSet.singleton(.word_start_half_ascii).insert(.word_start_half_unicode);
        switch (kind) {
            .non_word_byte => if (word) {
                b.look_have = b.look_have.unionWith(half_starts);
            },
            .word_byte => if (word) {
                b.from_word = true;
            },
            .text => {
                if (ls.contains(.start) or ls.contains(.end)) b.look_have = b.look_have.insert(.start);
                if (anchor_line) b.look_have = b.look_have.insert(.start_lf).insert(.start_crlf);
                if (word) b.look_have = b.look_have.unionWith(half_starts);
            },
            .line_lf => {
                if (rev) {
                    if (anchor_crlf) b.half_crlf = true;
                    if (anchor_line) b.look_have = b.look_have.insert(.start_lf);
                } else if (anchor_line) {
                    b.look_have = b.look_have.insert(.start_crlf);
                }
                if (anchor_line and lt == '\n') b.look_have = b.look_have.insert(.start_lf);
                if (word) b.look_have = b.look_have.unionWith(half_starts);
            },
            .line_cr => {
                if (anchor_crlf) {
                    if (rev) b.look_have = b.look_have.insert(.start_crlf) else b.half_crlf = true;
                }
                if (anchor_line and lt == '\r') b.look_have = b.look_have.insert(.start_lf);
                if (word) b.look_have = b.look_have.unionWith(half_starts);
            },
            .custom_line_terminator => {
                if (anchor_line) b.look_have = b.look_have.insert(.start_lf);
                if (word) {
                    if (utf8.isWordByte(lt)) b.from_word = true else b.look_have = b.look_have.unionWith(half_starts);
                }
            },
        }
    }

    /// Compute the NFA state set reached from the state `repr` on `unit`
    /// and leave its serialized form in `self.buf`.
    fn determinizeNext(self: *Det, repr: []const u8, unit: Unit) BuildError!void {
        const nfa = self.nfa;
        const rev = nfa.reverse;
        const st = StateView.init(repr);
        self.set1.clear();
        self.set2.clear();
        for (0..st.ids.len / 4) |i| _ = self.set1.insert(readU32s(st.ids, i));

        if (!st.look_need.isEmpty()) {
            var have = st.look_have;
            switch (unit) {
                .byte => |x| {
                    if (x == '\r' and (!rev or !st.half_crlf)) have = have.insert(.end_crlf);
                    if (x == '\n' and (rev or !st.half_crlf)) have = have.insert(.end_crlf);
                },
                .eoi => have = have.insert(.end).insert(.end_lf).insert(.end_crlf),
            }
            if (unit.isByte(nfa.look_matcher.line_terminator)) have = have.insert(.end_lf);
            if (st.half_crlf and ((rev and !unit.isByte('\r')) or (!rev and !unit.isByte('\n')))) {
                have = have.insert(.start_crlf);
            }
            const uw = unit.isWordByte();
            if (st.from_word == uw) {
                have = have.insert(.word_ascii_negate).insert(.word_unicode_negate);
            } else {
                have = have.insert(.word_ascii).insert(.word_unicode);
            }
            if (!uw) have = have.insert(.word_end_half_ascii).insert(.word_end_half_unicode);
            if (st.from_word and !uw) {
                have = have.insert(.word_end_ascii).insert(.word_end_unicode);
            } else if (!st.from_word and uw) {
                have = have.insert(.word_start_ascii).insert(.word_start_unicode);
            }
            const new_bits = have.bits & ~st.look_have.bits & st.look_need.bits;
            if (new_bits != 0) {
                for (self.set1.items()) |id| try self.epsilonClosure(id, have, &self.set2);
                std.mem.swap(SparseSet, &self.set1, &self.set2);
                self.set2.clear();
            }
        }

        var b: Builder = .{};
        self.pids.clearRetainingCapacity();
        const ls = nfa.look_set_any;
        const anchor_crlf = ls.contains(.start_crlf) or ls.contains(.end_crlf);
        if (ls.containsAnchorLine() and unit.isByte(nfa.look_matcher.line_terminator)) b.look_have = b.look_have.insert(.start_lf);
        if (anchor_crlf and ((rev and unit.isByte('\r')) or (!rev and unit.isByte('\n')))) b.look_have = b.look_have.insert(.start_crlf);
        if (ls.containsWord() and !unit.isWordByte()) b.look_have = b.look_have.insert(.word_start_half_ascii).insert(.word_start_half_unicode);

        for (self.set1.items()) |id| {
            switch (nfa.states[id]) {
                .match => |pid| {
                    try self.pids.append(self.gpa, pid);
                    if (self.config.match_kind == .leftmost_first) break;
                },
                .byte_range => |t| switch (unit) {
                    .byte => |x| if (t.matches(x)) try self.epsilonClosure(t.next, b.look_have, &self.set2),
                    .eoi => {},
                },
                .sparse => |ts| switch (unit) {
                    .byte => |x| for (ts) |t| {
                        if (x < t.start) break;
                        if (x <= t.end) {
                            try self.epsilonClosure(t.next, b.look_have, &self.set2);
                            break;
                        }
                    },
                    .eoi => {},
                },
                else => {},
            }
        }
        if (self.set2.len() > 0) {
            if (ls.containsWord() and unit.isWordByte()) b.from_word = true;
            if (anchor_crlf and ((rev and unit.isByte('\n')) or (!rev and unit.isByte('\r')))) b.half_crlf = true;
        }
        try self.addNfaStates(&self.set2, &b);
        try self.serialize(&b);
    }

    fn epsilonClosure(self: *Det, start: StateID, have: LookSet, set: *SparseSet) Allocator.Error!void {
        const states = self.nfa.states;
        switch (states[start]) {
            .byte_range, .sparse, .fail, .match => {
                _ = set.insert(start);
                return;
            },
            else => {},
        }
        const stack = &self.stack;
        std.debug.assert(stack.items.len == 0);
        try stack.append(self.gpa, start);
        while (stack.pop()) |top| {
            var id = top;
            while (set.insert(id)) {
                switch (states[id]) {
                    .byte_range, .sparse, .fail, .match => break,
                    .look => |l| {
                        if (!have.contains(l.look)) break;
                        id = l.next;
                    },
                    .@"union" => |alts| {
                        if (alts.len == 0) break;
                        id = alts[0];
                        var i = alts.len;
                        while (i > 1) {
                            i -= 1;
                            try stack.append(self.gpa, alts[i]);
                        }
                    },
                    .binary_union => |u| {
                        id = u.alt1;
                        try stack.append(self.gpa, u.alt2);
                    },
                    .capture => |c| id = c.next,
                }
            }
        }
    }

    /// Keep the states of `set` that matter for future transitions.
    fn addNfaStates(self: *Det, set: *const SparseSet, b: *Builder) Allocator.Error!void {
        self.ids.clearRetainingCapacity();
        for (set.items()) |id| {
            switch (self.nfa.states[id]) {
                .capture => {},
                .look => |l| {
                    try self.ids.append(self.gpa, id);
                    b.look_need = b.look_need.insert(l.look);
                },
                else => try self.ids.append(self.gpa, id),
            }
        }
        // Without pending assertions, look-behind facts are irrelevant;
        // dropping them lets more states be shared.
        if (b.look_need.isEmpty()) b.look_have = .empty;
    }

    fn serialize(self: *Det, b: *const Builder) Allocator.Error!void {
        const buf = &self.buf;
        buf.clearRetainingCapacity();
        const flags: u8 = (if (self.pids.items.len > 0) @as(u8, 1) else 0) |
            (if (b.from_word) @as(u8, 2) else 0) |
            (if (b.half_crlf) @as(u8, 4) else 0);
        try buf.ensureTotalCapacity(self.gpa, header_len + 4 * (self.pids.items.len + self.ids.items.len));
        buf.appendAssumeCapacity(flags);
        var w: [4]u8 = undefined;
        std.mem.writeInt(u32, &w, b.look_have.bits, .little);
        buf.appendSliceAssumeCapacity(&w);
        std.mem.writeInt(u32, &w, b.look_need.bits, .little);
        buf.appendSliceAssumeCapacity(&w);
        std.mem.writeInt(u32, &w, @intCast(self.pids.items.len), .little);
        buf.appendSliceAssumeCapacity(&w);
        for (self.pids.items) |p| {
            std.mem.writeInt(u32, &w, p, .little);
            buf.appendSliceAssumeCapacity(&w);
        }
        for (self.ids.items) |id| {
            std.mem.writeInt(u32, &w, id, .little);
            buf.appendSliceAssumeCapacity(&w);
        }
        self.pids.clearRetainingCapacity();
        self.ids.clearRetainingCapacity();
    }

    /// The state in `self.buf`: an existing one, or a new one queued for
    /// determinization.
    fn addBuilderState(self: *Det) BuildError!u32 {
        const buf = self.buf.items;
        // No NFA states and no match: nothing can happen from here.
        if (buf.len == header_len and buf[0] & 1 == 0) return dead_index;
        if (self.map.get(buf)) |id| return id;

        const raw = self.raw;
        const id = try raw.addEmptyState(dead_index);
        const row = @as(usize, id) << raw.stride2;
        for (0..raw.alphabet.class_len) |c| {
            if (self.quit_class[c]) raw.trans.items[row + c] = quit_index;
        }
        const view = StateView.init(buf);
        const npids = view.pids.len / 4;
        if (npids > 0) {
            raw.match_ranges.items[id] = .{ .start = @intCast(raw.pids.items.len), .len = @intCast(npids) };
            for (0..npids) |i| try raw.pids.append(self.gpa, readU32s(view.pids, i));
        }
        const owned = try self.arena.allocator().dupe(u8, buf);
        try self.reprs.append(self.gpa, owned);
        try self.map.put(self.gpa, owned, id);
        try self.uncompiled.append(self.gpa, id);
        self.repr_bytes += owned.len;

        if (self.config.dfa_size_limit) |lim| {
            if (raw.memoryUsage() > lim) return error.DfaTooBig;
        }
        if (self.config.determinize_size_limit) |lim| {
            if (self.memoryUsage() > lim) return error.DeterminizeTooBig;
        }
        return id;
    }

    fn memoryUsage(self: *const Det) usize {
        const per_state = @sizeOf([]const u8) * 2 + @sizeOf(u32) * 2;
        return self.repr_bytes + self.reprs.items.len * per_state +
            (self.set1.dense.len + self.set2.dense.len) * 2 * @sizeOf(StateID) +
            self.stack.capacity * @sizeOf(StateID);
    }
};

const testing = std.testing;
const syntax = @import("../../syntax/syntax.zig");

fn testNfa(pattern: []const u8, reverse: bool) !NFA {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const h = try syntax.parse(arena.allocator(), pattern, .{}, null);
    return nfa_mod.compile(testing.allocator, &.{h}, .{ .reverse = reverse, .which_captures = .none });
}

test "determinize builds every state" {
    var nfa = try testNfa("(?-u:a[bc]+)", false);
    defer nfa.deinit();
    var raw = try determinize(testing.allocator, &nfa, .{ .start_kind = .anchored });
    defer raw.deinit();
    // dead, quit, start, after a, after a[bc]+ (match pending), and the
    // delayed match states it leads to.
    try testing.expect(raw.stateLen() >= 4);
    try testing.expect(raw.stateLen() < 10);
    // Every transition goes to an existing state.
    for (raw.trans.items) |t| try testing.expect(t < raw.stateLen());
    // Start states only for the anchored mode.
    try testing.expectEqual(dead_index, raw.starts[0]);
    try testing.expect(raw.starts[Start.len] != dead_index);
}

test "determinize respects size limits" {
    var nfa = try testNfa("(?-u)[ab]*a[ab]{10}", false);
    defer nfa.deinit();
    try testing.expectError(error.DfaTooBig, determinize(testing.allocator, &nfa, .{ .dfa_size_limit = 4096 }));
    try testing.expectError(error.DeterminizeTooBig, determinize(testing.allocator, &nfa, .{ .determinize_size_limit = 4096 }));
    var raw = try determinize(testing.allocator, &nfa, .{});
    defer raw.deinit();
    try testing.expect(raw.stateLen() > 1000);
}

test "unicode word boundary makes non-ascii bytes quit" {
    var nfa = try testNfa("\\bx\\b", false);
    defer nfa.deinit();
    var raw = try determinize(testing.allocator, &nfa, .{});
    defer raw.deinit();
    try testing.expect(raw.alphabet.quit[0x80] and raw.alphabet.quit[0xFF] and !raw.alphabet.quit['x']);
    const start = raw.starts[0];
    try testing.expectEqual(quit_index, raw.next(start, raw.alphabet.classes[0xC3]));
}
