//! Thompson NFA over bytes, and the compiler that builds it from HIR.
//!
//! Every engine runs on this NFA (directly or by determinizing it). The
//! design follows `regex-automata::nfa::thompson` (MIT/Apache-2.0):
//!
//! - States work on bytes; Unicode classes become UTF-8 byte automata.
//! - Every pattern gets an implicit capture group 0 and its own match state,
//!   so multi-pattern NFAs need no special casing.
//! - Slots are laid out implicit-first: slots `2p` and `2p+1` hold the match
//!   bounds of pattern `p`. Engines that only need match bounds can ask for
//!   `2 * pattern_len` slots and ignore the rest.

const std = @import("std");
const core = @import("../core.zig");
const hir_mod = @import("../syntax/hir.zig");
const utf8 = @import("../util/utf8.zig");
const LookMatcher = @import("../util/look.zig").LookMatcher;

const Allocator = std.mem.Allocator;
const Hir = hir_mod.Hir;
const Look = hir_mod.Look;
const LookSet = hir_mod.LookSet;
pub const StateID = core.StateID;
pub const PatternID = core.PatternID;

/// A transition on one byte range. Both ends are inclusive.
pub const Transition = struct {
    start: u8,
    end: u8,
    next: StateID,

    /// Whether byte `b` is in the range.
    pub fn matches(self: Transition, b: u8) bool {
        return self.start <= b and b <= self.end;
    }
};

/// One state of the NFA.
pub const State = union(enum) {
    /// Consume one byte in [start, end].
    byte_range: Transition,
    /// Consume one byte from one of several sorted, non-overlapping ranges.
    sparse: []const Transition,
    /// Zero-width assertion.
    look: struct { look: Look, next: StateID },
    /// Epsilon fork; earlier alternates have higher priority.
    @"union": []const StateID,
    binary_union: struct { alt1: StateID, alt2: StateID },
    /// Record the current position in `slot`.
    capture: struct { next: StateID, pattern_id: PatternID, group_index: u32, slot: u32 },
    fail,
    match: PatternID,

    /// Follow a byte transition. Null if `b` does not match.
    pub fn nextOnByte(self: State, b: u8) ?StateID {
        switch (self) {
            .byte_range => |t| return if (t.matches(b)) t.next else null,
            .sparse => |ts| {
                for (ts) |t| {
                    if (b < t.start) return null;
                    if (b <= t.end) return t.next;
                }
                return null;
            },
            else => return null,
        }
    }
};

/// Capture group layout for every pattern.
pub const GroupInfo = struct {
    /// Per pattern: index of its first explicit slot (group 1 start).
    explicit_slot_start: []const u32,
    /// Per pattern: number of groups including the implicit group 0.
    group_len: []const u32,
    /// Per pattern, per group: the group's name, if any.
    names: []const []const ?[]const u8,
    slot_len: u32,

    /// The number of patterns.
    pub fn patternLen(self: GroupInfo) usize {
        return self.group_len.len;
    }

    /// The number of implicit slots: a start and an end for group 0 of each
    /// pattern.
    pub fn implicitSlotLen(self: GroupInfo) usize {
        return 2 * self.group_len.len;
    }

    /// The slot holding the start (or end) of `group` in pattern `pid`.
    pub fn slot(self: GroupInfo, pid: PatternID, group: u32, is_end: bool) ?usize {
        if (group >= self.group_len[pid]) return null;
        const e: usize = @intFromBool(is_end);
        if (group == 0) return 2 * @as(usize, pid) + e;
        return self.explicit_slot_start[pid] + 2 * @as(usize, group - 1) + e;
    }

    /// The index of the group called `name` in pattern `pid`. Returns null if
    /// no group has that name.
    pub fn groupIndex(self: GroupInfo, pid: PatternID, name: []const u8) ?u32 {
        for (self.names[pid], 0..) |n, i| {
            if (n) |nn| if (std.mem.eql(u8, nn, name)) return @intCast(i);
        }
        return null;
    }
};

/// A compiled Thompson NFA. It is read-only after compile, so engines can share
/// it. All its memory lives in one arena.
pub const NFA = struct {
    arena: std.heap.ArenaAllocator,
    states: []const State,
    /// Start for anchored searches over all patterns.
    start_anchored: StateID,
    /// Start with a `(?s-u:.)*?` prefix, for unanchored searches.
    start_unanchored: StateID,
    /// Per-pattern anchored starts.
    start_pattern: []const StateID,
    group_info: GroupInfo,
    look_set_any: LookSet,
    look_matcher: LookMatcher,
    /// Matches must be valid UTF-8 and empty matches must not split a
    /// codepoint. Engines enforce the empty-match part.
    utf8: bool,
    /// Some pattern can match the empty string.
    has_empty: bool,
    reverse: bool,
    /// Every pattern starts with `\A`.
    always_anchored: bool,
    /// Every byte that ends up on a class boundary; used by DFAs.
    byte_class_boundaries: [256]bool,
    memory_usage: usize,

    /// Frees all memory of the NFA.
    pub fn deinit(self: *NFA) void {
        self.arena.deinit();
    }

    /// The number of patterns compiled into the NFA.
    pub fn patternLen(self: *const NFA) usize {
        return self.start_pattern.len;
    }

    /// The state with ID `id`.
    pub fn state(self: *const NFA, id: StateID) State {
        return self.states[id];
    }

    /// Bytes are in the same class when no state distinguishes them. The
    /// result maps each byte to a class index; also returns the class count.
    pub fn byteClasses(self: *const NFA) ByteClasses {
        var bc: ByteClasses = .{ .map = undefined, .len = 0 };
        var class: u8 = 0;
        for (0..256) |b| {
            bc.map[b] = class;
            if (b < 255 and self.byte_class_boundaries[b]) class += 1;
        }
        bc.len = @as(usize, class) + 1;
        return bc;
    }
};

/// A map from each byte to its equivalence class. DFAs use one transition per
/// class instead of one per byte.
pub const ByteClasses = struct {
    map: [256]u8,
    len: usize,

    /// The class of byte `b`.
    pub fn get(self: *const ByteClasses, b: u8) u8 {
        return self.map[b];
    }
};

/// Options for the NFA compiler.
pub const Config = struct {
    /// Compile a reverse NFA: it matches the reversed strings.
    reverse: bool = false,
    /// Do not add an unanchored prefix; all searches are anchored.
    anchored: bool = false,
    utf8: bool = true,
    line_terminator: u8 = '\n',
    /// Approximate limit on heap memory used by the NFA.
    size_limit: ?usize = 10 * (1 << 20),
    /// Which capture groups get capture states.
    which_captures: enum { all, implicit, none } = .all,
};

/// The errors `compile` can return. `NfaTooBig` means the NFA went over
/// `size_limit`.
pub const Error = error{ OutOfMemory, NfaTooBig, TooManyPatterns };

/// Compile one or more HIRs into one NFA.
pub fn compile(gpa: Allocator, hirs: []const Hir, config: Config) Error!NFA {
    var c: Compiler = .{
        .config = config,
        .arena = std.heap.ArenaAllocator.init(gpa),
        .scratch = std.heap.ArenaAllocator.init(gpa),
    };
    defer c.scratch.deinit();
    errdefer c.arena.deinit();
    return c.compileMany(hirs);
}

/// A sub-automaton being built: enter at `start`; `end` still needs its
/// outgoing transition patched.
const ThompsonRef = struct { start: StateID, end: StateID };

const BState = union(enum) {
    empty: StateID,
    byte_range: Transition,
    sparse: []const Transition,
    look: struct { look: Look, next: StateID },
    @"union": std.ArrayList(StateID),
    union_reverse: std.ArrayList(StateID),
    capture: struct { next: StateID, pattern_id: PatternID, group_index: u32, slot: u32 },
    fail,
    match: PatternID,
};

const Compiler = struct {
    config: Config,
    arena: std.heap.ArenaAllocator,
    /// Builder state; discarded after `build`.
    scratch: std.heap.ArenaAllocator,
    states: std.ArrayList(BState) = .empty,
    memory: usize = 0,
    pattern_id: PatternID = 0,
    /// Per pattern: number of explicit groups seen, and names.
    group_names: std.ArrayList(std.ArrayList(?[]const u8)) = .empty,
    boundaries: [256]bool = @splat(false),
    utf8_cache: std.StringHashMapUnmanaged(StateID) = .empty,
    suffix_cache: std.AutoHashMapUnmanaged(SuffixKey, StateID) = .empty,

    const SuffixKey = struct { from: StateID, start: u8, end: u8 };

    fn s(self: *Compiler) Allocator {
        return self.scratch.allocator();
    }

    fn add(self: *Compiler, st: BState) Error!StateID {
        const id = self.states.items.len;
        if (id >= std.math.maxInt(StateID)) return error.NfaTooBig;
        self.memory += @sizeOf(State) + switch (st) {
            .sparse => |t| t.len * @sizeOf(Transition),
            else => 0,
        };
        if (self.config.size_limit) |lim| if (self.memory > lim) return error.NfaTooBig;
        try self.states.append(self.s(), st);
        return @intCast(id);
    }

    fn addEmpty(self: *Compiler) Error!StateID {
        return self.add(.{ .empty = 0 });
    }

    fn addUnion(self: *Compiler, greedy: bool) Error!StateID {
        return self.add(if (greedy) .{ .@"union" = .empty } else .{ .union_reverse = .empty });
    }

    fn markRange(self: *Compiler, start: u8, end: u8) void {
        if (start > 0) self.boundaries[start - 1] = true;
        self.boundaries[end] = true;
    }

    fn addRange(self: *Compiler, start: u8, end: u8) Error!StateID {
        self.markRange(start, end);
        return self.add(.{ .byte_range = .{ .start = start, .end = end, .next = 0 } });
    }

    fn addSparse(self: *Compiler, trans: []const Transition) Error!StateID {
        for (trans) |t| self.markRange(t.start, t.end);
        if (trans.len == 1) return self.add(.{ .byte_range = trans[0] });
        return self.add(.{ .sparse = try self.s().dupe(Transition, trans) });
    }

    fn patch(self: *Compiler, from: StateID, to: StateID) Error!void {
        self.memory += @sizeOf(StateID);
        if (self.config.size_limit) |lim| if (self.memory > lim) return error.NfaTooBig;
        switch (self.states.items[from]) {
            .empty => |*n| n.* = to,
            .byte_range => |*t| t.next = to,
            .look => |*l| l.next = to,
            .capture => |*cp| cp.next = to,
            .@"union", .union_reverse => |*alts| try alts.append(self.s(), to),
            .sparse => unreachable,
            .fail, .match => {},
        }
    }

    // ---- HIR → states ----------------------------------------------------

    fn c(self: *Compiler, h: *const Hir) Error!ThompsonRef {
        switch (h.kind) {
            .empty => return self.cEmpty(),
            .literal => |bytes| {
                if (bytes.len == 0) return self.cEmpty();
                var refs = try self.s().alloc(ThompsonRef, bytes.len);
                for (bytes, 0..) |b, i| {
                    const id = try self.addRange(b, b);
                    refs[i] = .{ .start = id, .end = id };
                }
                return self.concatRefs(refs);
            },
            .class => |cls| switch (cls) {
                .bytes => |rs| return self.cByteClass(rs),
                .unicode => |rs| return self.cUnicodeClass(rs),
            },
            .look => |l| {
                const look = if (self.config.reverse) l.reversed() else l;
                const id = try self.add(.{ .look = .{ .look = look, .next = 0 } });
                return .{ .start = id, .end = id };
            },
            .repetition => |rep| {
                if (rep.min == 0 and rep.max == @as(?u32, 1)) return self.cZeroOrOne(rep.sub, rep.greedy);
                if (rep.max) |max| return self.cBounded(rep.sub, rep.greedy, rep.min, max);
                return self.cAtLeast(rep.sub, rep.greedy, rep.min);
            },
            .capture => |cap| return self.cCap(cap.index, cap.name, cap.sub),
            .concat => |subs| {
                var refs = try self.s().alloc(ThompsonRef, subs.len);
                for (subs, 0..) |*sub, i| refs[i] = try self.c(sub);
                return self.concatRefs(refs);
            },
            .alternation => |subs| {
                var refs = try self.s().alloc(ThompsonRef, subs.len);
                for (subs, 0..) |*sub, i| refs[i] = try self.c(sub);
                return self.altRefs(refs);
            },
        }
    }

    fn cEmpty(self: *Compiler) Error!ThompsonRef {
        const id = try self.addEmpty();
        return .{ .start = id, .end = id };
    }

    fn cFail(self: *Compiler) Error!ThompsonRef {
        const id = try self.add(.fail);
        return .{ .start = id, .end = id };
    }

    /// Chain already-compiled pieces. A reverse NFA chains them backwards.
    fn concatRefs(self: *Compiler, refs: []const ThompsonRef) Error!ThompsonRef {
        if (refs.len == 0) return self.cEmpty();
        if (self.config.reverse) {
            var i = refs.len - 1;
            var out = refs[i];
            while (i > 0) {
                i -= 1;
                try self.patch(out.end, refs[i].start);
                out.end = refs[i].end;
            }
            return out;
        }
        var out = refs[0];
        for (refs[1..]) |r| {
            try self.patch(out.end, r.start);
            out.end = r.end;
        }
        return out;
    }

    fn altRefs(self: *Compiler, refs: []const ThompsonRef) Error!ThompsonRef {
        if (refs.len == 0) return self.cFail();
        if (refs.len == 1) return refs[0];
        const u = try self.addUnion(true);
        const end = try self.addEmpty();
        for (refs) |r| {
            try self.patch(u, r.start);
            try self.patch(r.end, end);
        }
        return .{ .start = u, .end = end };
    }

    fn cCap(self: *Compiler, index: u32, name: ?[]const u8, sub: *const Hir) Error!ThompsonRef {
        switch (self.config.which_captures) {
            .none => return self.c(sub),
            .implicit => if (index > 0) return self.c(sub),
            .all => {},
        }
        const names = &self.group_names.items[self.pattern_id];
        // Groups are numbered in pattern order, so index == names.len here
        // when first seen. Repetition compiles a group several times.
        while (names.items.len <= index) try names.append(self.s(), null);
        if (name) |n| names.items[index] = n;
        const start = try self.add(.{ .capture = .{ .next = 0, .pattern_id = self.pattern_id, .group_index = index, .slot = 0 } });
        const inner = try self.c(sub);
        const end = try self.add(.{ .capture = .{ .next = 0, .pattern_id = self.pattern_id, .group_index = index, .slot = 1 } });
        try self.patch(start, inner.start);
        try self.patch(inner.end, end);
        // A reverse NFA sees the group end first.
        if (self.config.reverse) {
            self.states.items[start].capture.slot = 1;
            self.states.items[end].capture.slot = 0;
        }
        return .{ .start = start, .end = end };
    }

    fn cExactly(self: *Compiler, sub: *const Hir, n: u32) Error!ThompsonRef {
        var refs = try self.s().alloc(ThompsonRef, n);
        for (0..n) |i| refs[i] = try self.c(sub);
        return self.concatRefs(refs);
    }

    fn cZeroOrOne(self: *Compiler, sub: *const Hir, greedy: bool) Error!ThompsonRef {
        const u = try self.addUnion(greedy);
        const compiled = try self.c(sub);
        const empty = try self.addEmpty();
        try self.patch(u, compiled.start);
        try self.patch(u, empty);
        try self.patch(compiled.end, empty);
        return .{ .start = u, .end = empty };
    }

    fn cBounded(self: *Compiler, sub: *const Hir, greedy: bool, min: u32, max: u32) Error!ThompsonRef {
        const prefix = try self.cExactly(sub, min);
        if (min == max) return prefix;
        const empty = try self.addEmpty();
        var prev_end = prefix.end;
        var i = min;
        while (i < max) : (i += 1) {
            const u = try self.addUnion(greedy);
            const compiled = try self.c(sub);
            try self.patch(prev_end, u);
            try self.patch(u, compiled.start);
            try self.patch(u, empty);
            prev_end = compiled.end;
        }
        try self.patch(prev_end, empty);
        return .{ .start = prefix.start, .end = empty };
    }

    fn cAtLeast(self: *Compiler, sub: *const Hir, greedy: bool, n: u32) Error!ThompsonRef {
        if (n == 0) {
            if ((sub.props.minimum_len orelse 0) > 0) {
                const u = try self.addUnion(greedy);
                const compiled = try self.c(sub);
                try self.patch(u, compiled.start);
                try self.patch(compiled.end, u);
                return .{ .start = u, .end = u };
            }
            // `x*` where x can match empty compiles as `(x+)?` so that
            // leftmost-first priorities come out right.
            const compiled = try self.c(sub);
            const plus = try self.addUnion(greedy);
            try self.patch(compiled.end, plus);
            try self.patch(plus, compiled.start);
            const question = try self.addUnion(greedy);
            const empty = try self.addEmpty();
            try self.patch(question, compiled.start);
            try self.patch(question, empty);
            try self.patch(plus, empty);
            return .{ .start = question, .end = empty };
        }
        if (n == 1) {
            const compiled = try self.c(sub);
            const u = try self.addUnion(greedy);
            try self.patch(compiled.end, u);
            try self.patch(u, compiled.start);
            return .{ .start = compiled.start, .end = u };
        }
        const prefix = try self.cExactly(sub, n - 1);
        const last = try self.c(sub);
        const u = try self.addUnion(greedy);
        try self.patch(prefix.end, last.start);
        try self.patch(last.end, u);
        try self.patch(u, last.start);
        return .{ .start = prefix.start, .end = u };
    }

    fn cByteClass(self: *Compiler, rs: []const hir_mod.BRange) Error!ThompsonRef {
        if (rs.len == 0) return self.cFail();
        const end = try self.addEmpty();
        var trans = try self.s().alloc(Transition, rs.len);
        for (rs, 0..) |r, i| trans[i] = .{ .start = r.start, .end = r.end, .next = end };
        return .{ .start = try self.addSparse(trans), .end = end };
    }

    fn cUnicodeClass(self: *Compiler, rs: []const hir_mod.URange) Error!ThompsonRef {
        if (rs.len == 0) return self.cFail();
        if (rs[rs.len - 1].end <= 0x7F) {
            const end = try self.addEmpty();
            var trans = try self.s().alloc(Transition, rs.len);
            for (rs, 0..) |r, i| trans[i] = .{ .start = @intCast(r.start), .end = @intCast(r.end), .next = end };
            return .{ .start = try self.addSparse(trans), .end = end };
        }
        if (self.config.reverse) return self.cUnicodeClassReverse(rs);
        var u8c = try Utf8Compiler.init(self);
        for (rs) |r| {
            var it = utf8.Utf8Sequences.init(r.start, r.end);
            while (it.next()) |seq| try u8c.addSeq(seq.slice());
        }
        return u8c.finish();
    }

    /// Reverse UTF-8 automaton: one chain per sequence, read backwards,
    /// sharing chains that end in the same suffix.
    fn cUnicodeClassReverse(self: *Compiler, rs: []const hir_mod.URange) Error!ThompsonRef {
        self.suffix_cache.clearRetainingCapacity();
        const u = try self.addUnion(true);
        const alt_end = try self.addEmpty();
        for (rs) |r| {
            var it = utf8.Utf8Sequences.init(r.start, r.end);
            while (it.next()) |seq| {
                var end = alt_end;
                for (seq.slice()) |br| {
                    const key: SuffixKey = .{ .from = end, .start = br.start, .end = br.end };
                    if (self.suffix_cache.get(key)) |id| {
                        end = id;
                        continue;
                    }
                    const id = try self.addRange(br.start, br.end);
                    try self.patch(id, end);
                    end = id;
                    try self.suffix_cache.put(self.s(), key, end);
                }
                try self.patch(u, end);
            }
        }
        return .{ .start = u, .end = alt_end };
    }

    // ---- top level -------------------------------------------------------

    fn compileMany(self: *Compiler, hirs: []const Hir) Error!NFA {
        if (hirs.len >= std.math.maxInt(PatternID)) return error.TooManyPatterns;
        const reverse = self.config.reverse;
        var all_anchored = hirs.len > 0;
        var has_empty = false;
        var look_any: LookSet = .empty;
        for (hirs) |*h| {
            const ls = if (reverse) h.props.look_set_suffix else h.props.look_set_prefix;
            if (!ls.contains(if (reverse) .end else .start)) all_anchored = false;
            if (h.props.minimum_len == @as(?usize, 0)) has_empty = true;
            look_any = look_any.unionWith(h.props.look_set);
        }
        if (reverse) {
            var rev: LookSet = .empty;
            for (std.enums.values(Look)) |l| {
                if (look_any.contains(l)) rev = rev.insert(l.reversed());
            }
            look_any = rev;
        }

        // `(?s-u:.)*?`
        const prefix: ThompsonRef = if (self.config.anchored or all_anchored) try self.cEmpty() else blk: {
            const any: Hir = .{ .kind = .{ .class = .{ .bytes = &.{.{ .start = 0, .end = 255 }} } }, .props = .{ .minimum_len = 1, .maximum_len = 1, .utf8 = false } };
            break :blk try self.cAtLeast(&any, false, 0);
        };

        var starts: std.ArrayList(StateID) = .empty;
        var refs: std.ArrayList(ThompsonRef) = .empty;
        for (hirs, 0..) |*h, pid| {
            self.pattern_id = @intCast(pid);
            try self.group_names.append(self.s(), .empty);
            try self.group_names.items[pid].append(self.s(), null);
            const one = try self.cCap(0, null, h);
            const m = try self.add(.{ .match = @intCast(pid) });
            try self.patch(one.end, m);
            try starts.append(self.s(), one.start);
            try refs.append(self.s(), .{ .start = one.start, .end = m });
        }
        const all = try self.altRefs(refs.items);
        try self.patch(prefix.end, all.start);
        return self.build(prefix.start, all.start, starts.items, look_any, has_empty, all_anchored);
    }

    /// Resolve empty states, lay out slots and copy into the final NFA.
    fn build(self: *Compiler, start_unanchored: StateID, start_anchored: StateID, starts: []const StateID, look_any: LookSet, has_empty: bool, all_anchored: bool) Error!NFA {
        const a = self.arena.allocator();
        const n = self.states.items.len;

        // Group layout.
        const pattern_len = self.group_names.items.len;
        const explicit_start = try a.alloc(u32, pattern_len);
        const group_len = try a.alloc(u32, pattern_len);
        const names = try a.alloc([]const ?[]const u8, pattern_len);
        var next_slot: u32 = @intCast(2 * pattern_len);
        for (self.group_names.items, 0..) |g, pid| {
            explicit_start[pid] = next_slot;
            group_len[pid] = @intCast(g.items.len);
            const ns = try a.alloc(?[]const u8, g.items.len);
            for (g.items, 0..) |name, i| ns[i] = if (name) |nm| try a.dupe(u8, nm) else null;
            names[pid] = ns;
            next_slot += 2 * @as(u32, @intCast(g.items.len -| 1));
        }
        const gi: GroupInfo = .{ .explicit_slot_start = explicit_start, .group_len = group_len, .names = names, .slot_len = next_slot };

        // Map each builder state to the first non-empty state it leads to.
        const resolved = try self.s().alloc(StateID, n);
        for (0..n) |i| {
            var id: StateID = @intCast(i);
            var steps: usize = 0;
            while (true) : (steps += 1) {
                switch (self.states.items[id]) {
                    .empty => |next| id = next,
                    .@"union", .union_reverse => |alts| if (alts.items.len == 1) {
                        id = alts.items[0];
                    } else break,
                    else => break,
                }
                if (steps > n) break; // an epsilon cycle; cannot happen in practice
            }
            resolved[i] = id;
        }
        // Number the surviving states.
        const new_id = try self.s().alloc(StateID, n);
        var count: StateID = 0;
        for (0..n) |i| {
            if (resolved[i] == i) {
                new_id[i] = count;
                count += 1;
            }
        }
        const map = struct {
            fn f(r: []const StateID, ni: []const StateID, id: StateID) StateID {
                return ni[r[id]];
            }
        }.f;

        const states = try a.alloc(State, count);
        var memory: usize = 0;
        for (0..n) |i| {
            if (resolved[i] != i) continue;
            const out = &states[new_id[i]];
            out.* = switch (self.states.items[i]) {
                .empty => unreachable,
                .byte_range => |t| .{ .byte_range = .{ .start = t.start, .end = t.end, .next = map(resolved, new_id, t.next) } },
                .sparse => |ts| blk: {
                    const nt = try a.alloc(Transition, ts.len);
                    for (ts, nt) |t, *o| o.* = .{ .start = t.start, .end = t.end, .next = map(resolved, new_id, t.next) };
                    memory += nt.len * @sizeOf(Transition);
                    break :blk .{ .sparse = nt };
                },
                .look => |l| .{ .look = .{ .look = l.look, .next = map(resolved, new_id, l.next) } },
                .@"union", .union_reverse => |alts| blk: {
                    if (alts.items.len == 0) break :blk .fail;
                    const rev = self.states.items[i] == .union_reverse;
                    const na = try a.alloc(StateID, alts.items.len);
                    for (alts.items, 0..) |alt, j| {
                        const k = if (rev) alts.items.len - 1 - j else j;
                        na[k] = map(resolved, new_id, alt);
                    }
                    if (na.len == 2) break :blk .{ .binary_union = .{ .alt1 = na[0], .alt2 = na[1] } };
                    memory += na.len * @sizeOf(StateID);
                    break :blk .{ .@"union" = na };
                },
                .capture => |cp| .{ .capture = .{
                    .next = map(resolved, new_id, cp.next),
                    .pattern_id = cp.pattern_id,
                    .group_index = cp.group_index,
                    .slot = @intCast(gi.slot(cp.pattern_id, cp.group_index, cp.slot == 1).?),
                } },
                .fail => .fail,
                .match => |pid| .{ .match = pid },
            };
            memory += @sizeOf(State);
        }
        const sp = try a.alloc(StateID, starts.len);
        for (starts, sp) |st, *o| o.* = map(resolved, new_id, st);

        return .{
            .arena = self.arena,
            .states = states,
            .start_anchored = map(resolved, new_id, start_anchored),
            .start_unanchored = map(resolved, new_id, start_unanchored),
            .start_pattern = sp,
            .group_info = gi,
            .look_set_any = look_any,
            .look_matcher = .{ .line_terminator = self.config.line_terminator },
            .utf8 = self.config.utf8,
            .has_empty = has_empty,
            .reverse = self.config.reverse,
            .always_anchored = all_anchored,
            .byte_class_boundaries = self.boundaries,
            .memory_usage = memory,
        };
    }
};

/// Builds a minimal-ish UTF-8 automaton from sorted byte-range sequences:
/// shares prefixes as a trie and suffixes by hashing finished nodes.
///
/// Port of `Utf8Compiler` from `regex-automata` (MIT/Apache-2.0), which
/// uses Daciuk's incremental construction.
const Utf8Compiler = struct {
    comp: *Compiler,
    target: StateID,
    uncompiled: std.ArrayList(Node) = .empty,

    const Node = struct {
        trans: std.ArrayList(Transition) = .empty,
        last: ?struct { start: u8, end: u8 } = null,

        fn setLast(self: *Node, gpa: Allocator, next: StateID) Allocator.Error!void {
            if (self.last) |l| {
                try self.trans.append(gpa, .{ .start = l.start, .end = l.end, .next = next });
                self.last = null;
            }
        }
    };

    fn init(comp: *Compiler) Error!Utf8Compiler {
        comp.utf8_cache.clearRetainingCapacity();
        var u: Utf8Compiler = .{ .comp = comp, .target = try comp.addEmpty() };
        try u.uncompiled.append(comp.s(), .{});
        return u;
    }

    fn finish(self: *Utf8Compiler) Error!ThompsonRef {
        try self.compileFrom(0);
        std.debug.assert(self.uncompiled.items.len == 1);
        const root = self.uncompiled.pop().?;
        const start = try self.compileNode(root.trans.items);
        return .{ .start = start, .end = self.target };
    }

    fn addSeq(self: *Utf8Compiler, ranges: []const utf8.ByteRange) Error!void {
        var prefix_len: usize = 0;
        while (prefix_len < ranges.len and prefix_len < self.uncompiled.items.len) : (prefix_len += 1) {
            const l = self.uncompiled.items[prefix_len].last orelse break;
            if (l.start != ranges[prefix_len].start or l.end != ranges[prefix_len].end) break;
        }
        std.debug.assert(prefix_len < ranges.len);
        try self.compileFrom(prefix_len);
        // add suffix
        const g = self.comp.s();
        const last = &self.uncompiled.items[self.uncompiled.items.len - 1];
        last.last = .{ .start = ranges[prefix_len].start, .end = ranges[prefix_len].end };
        for (ranges[prefix_len + 1 ..]) |r| {
            try self.uncompiled.append(g, .{ .last = .{ .start = r.start, .end = r.end } });
        }
    }

    fn compileFrom(self: *Utf8Compiler, from: usize) Error!void {
        const g = self.comp.s();
        var next = self.target;
        while (from + 1 < self.uncompiled.items.len) {
            var node = self.uncompiled.pop().?;
            try node.setLast(g, next);
            next = try self.compileNode(node.trans.items);
        }
        try self.uncompiled.items[self.uncompiled.items.len - 1].setLast(g, next);
    }

    fn compileNode(self: *Utf8Compiler, trans: []const Transition) Error!StateID {
        const key = std.mem.sliceAsBytes(trans);
        if (self.comp.utf8_cache.get(key)) |id| return id;
        const id = try self.comp.addSparse(trans);
        try self.comp.utf8_cache.put(self.comp.s(), try self.comp.s().dupe(u8, key), id);
        return id;
    }
};

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");

fn compileOne(pattern: []const u8) !NFA {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const h = try syntax.parse(arena.allocator(), pattern, .{}, null);
    return compile(testing.allocator, &.{h}, .{});
}

test "compile basics" {
    var nfa = try compileOne("a(b|c)*d");
    defer nfa.deinit();
    try testing.expectEqual(@as(usize, 1), nfa.patternLen());
    try testing.expectEqual(@as(u32, 2), nfa.group_info.group_len[0]);
    try testing.expectEqual(@as(u32, 4), nfa.group_info.slot_len);

    var w = try compileOne("\\w+");
    defer w.deinit();
    try testing.expect(w.states.len < 2000);

    var big = std.heap.ArenaAllocator.init(testing.allocator);
    defer big.deinit();
    const h = try syntax.parse(big.allocator(), "\\w{1000}{1000}", .{}, null);
    try testing.expectError(error.NfaTooBig, compile(testing.allocator, &.{h}, .{}));
}
