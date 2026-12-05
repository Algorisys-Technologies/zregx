//! PikeVM: simulates the NFA on all threads in lock step.
//!
//! Works for every pattern, reports capture groups, and runs in
//! O(m · n) time. It is the slowest engine, so others are preferred when
//! they apply, but it is always available as the fallback.
//!
//! Follows `regex-automata::nfa::thompson::pikevm` (MIT/Apache-2.0).

const std = @import("std");
const core = @import("../core.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const SparseSet = @import("../util/sparse_set.zig").SparseSet;
const empty = @import("../util/empty.zig");

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const StateID = core.StateID;
const PatternID = core.PatternID;
const Input = core.Input;
const MatchKind = core.MatchKind;
const HalfMatch = core.HalfMatch;

/// A capture slot: a haystack offset, or null if the group did not take part.
pub const Slot = ?usize;

/// A PikeVM over an NFA. It is read-only and safe to share between threads;
/// each thread needs its own `Cache`.
pub const PikeVM = struct {
    nfa: *const NFA,
    match_kind: MatchKind = .leftmost_first,

    /// Makes a new cache sized for the NFA. The caller must call `deinit`.
    pub fn createCache(self: *const PikeVM, gpa: Allocator) Allocator.Error!Cache {
        return Cache.init(gpa, self.nfa);
    }

    /// Run a search and fill `slots` (any length; extra slots stay null,
    /// missing ones are not reported). Returns the matching pattern.
    pub fn searchSlots(self: *const PikeVM, cache: *Cache, input: Input, slots: []Slot) ?PatternID {
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        if (!utf8empty) return (self.searchSlotsImp(cache, input, slots) orelse return null).pattern;
        // Empty-match handling needs the match end, which lives in the
        // implicit slots.
        const min = self.nfa.group_info.implicitSlotLen();
        if (slots.len >= min) return (self.searchSlotsImp(cache, input, slots) orelse return null).pattern;
        var enough_buf: [64]Slot = undefined;
        const enough = if (min <= enough_buf.len) enough_buf[0..min] else blk: {
            break :blk cache.gpa.alloc(Slot, min) catch @panic("OOM");
        };
        defer if (min > enough_buf.len) cache.gpa.free(enough);
        @memset(enough, null);
        const got = self.searchSlotsImp(cache, input, enough);
        @memcpy(slots, enough[0..slots.len]);
        return if (got) |hm| hm.pattern else null;
    }

    fn searchSlotsImp(self: *const PikeVM, cache: *Cache, input: Input, slots: []Slot) ?HalfMatch {
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        const hm = self.searchImp(cache, input, slots) orelse return null;
        if (!utf8empty) return hm;
        return empty.skipSplitsFwd(input, hm, hm.offset, Ctx{ .vm = self, .cache = cache, .slots = slots }, Ctx.find);
    }

    const Ctx = struct {
        vm: *const PikeVM,
        cache: *Cache,
        slots: []Slot,
        fn find(ctx: Ctx, in: Input) ?empty.Found(HalfMatch) {
            const hm = ctx.vm.searchImp(ctx.cache, in, ctx.slots) orelse return null;
            return .{ .value = hm, .offset = hm.offset };
        }
    };

    fn startConfig(self: *const PikeVM, input: Input) ?struct { anchored: bool, start: StateID } {
        return switch (input.anchored) {
            .no => .{ .anchored = self.nfa.always_anchored, .start = self.nfa.start_anchored },
            .yes => .{ .anchored = true, .start = self.nfa.start_anchored },
            .pattern => |pid| if (pid < self.nfa.patternLen()) .{ .anchored = true, .start = self.nfa.start_pattern[pid] } else null,
        };
    }

    fn searchImp(self: *const PikeVM, cache: *Cache, input: Input, slots_in: []Slot) ?HalfMatch {
        const slots = slots_in[0..@min(slots_in.len, self.nfa.group_info.slot_len)];
        cache.setupSearch(slots.len);
        if (input.isDone()) return null;
        const allmatches = self.match_kind == .all;
        const sc = self.startConfig(input) orelse return null;
        var hm: ?HalfMatch = null;
        var at = input.start();
        while (at <= input.end()) : (at += 1) {
            if (cache.curr.set.len() == 0) {
                if (hm != null and !allmatches) break;
                if (sc.anchored and at > input.start()) break;
            }
            if ((hm == null or allmatches) and (!sc.anchored or at == input.start())) {
                const absent = cache.next.allAbsent();
                self.epsilonClosure(cache, absent, &cache.curr, input, at, sc.start);
            }
            if (self.nexts(cache, input, at, slots)) |pid| hm = .{ .pattern = pid, .offset = at };
            if (input.earliest and hm != null) break;
            std.mem.swap(ActiveStates, &cache.curr, &cache.next);
            cache.next.set.clear();
        }
        return hm;
    }

    /// Which patterns match anywhere in the input (`MatchKind.all` finds all).
    pub fn whichOverlappingMatches(self: *const PikeVM, cache: *Cache, input: Input, patset: *core.PatternSet) void {
        cache.setupSearch(0);
        if (input.isDone()) return;
        const allmatches = self.match_kind == .all;
        const sc = self.startConfig(input) orelse return;
        const utf8empty = self.nfa.has_empty and self.nfa.utf8;
        var at = input.start();
        while (at <= input.end()) : (at += 1) {
            const any = !patset.isEmpty();
            if (cache.curr.set.len() == 0) {
                if (any and !allmatches) break;
                if (sc.anchored and at > input.start()) break;
            }
            // An anchored search seeds only at its start; other live threads
            // must not let a new match begin later.
            if ((!any or allmatches) and (!sc.anchored or at == input.start())) {
                self.epsilonClosure(cache, &.{}, &cache.curr, input, at, sc.start);
            }
            // nexts_overlapping
            var i: usize = 0;
            while (i < cache.curr.set.len()) : (i += 1) {
                const sid = cache.curr.set.dense[i];
                const pid = self.step(cache, input, at, sid) orelse continue;
                if (utf8empty and !input.isCharBoundary(at)) continue;
                patset.insert(pid);
                if (!allmatches) break;
            }
            if (patset.isFull() or input.earliest) break;
            std.mem.swap(ActiveStates, &cache.curr, &cache.next);
            cache.next.set.clear();
        }
    }

    fn nexts(self: *const PikeVM, cache: *Cache, input: Input, at: usize, slots: []Slot) ?PatternID {
        var pid: ?PatternID = null;
        var i: usize = 0;
        while (i < cache.curr.set.len()) : (i += 1) {
            const sid = cache.curr.set.dense[i];
            const p = self.step(cache, input, at, sid) orelse continue;
            pid = p;
            @memcpy(slots, cache.curr.forState(sid));
            if (self.match_kind != .all) break;
        }
        return pid;
    }

    /// Advance one thread past the byte at `at`. Returns a pattern ID when
    /// the thread is in a match state.
    fn step(self: *const PikeVM, cache: *Cache, input: Input, at: usize, sid: StateID) ?PatternID {
        const st = self.nfa.states[sid];
        switch (st) {
            .match => |pid| return pid,
            .byte_range, .sparse => {
                if (at >= input.end()) return null;
                const next_sid = st.nextOnByte(input.haystack[at]) orelse return null;
                const slots = cache.curr.forState(sid);
                self.epsilonClosure(cache, slots, &cache.next, input, at + 1, next_sid);
                return null;
            },
            else => return null,
        }
    }

    fn epsilonClosure(self: *const PikeVM, cache: *Cache, curr_slots: []Slot, next: *ActiveStates, input: Input, at: usize, sid: StateID) void {
        const stack = &cache.stack;
        stack.appendAssumeCapacity(.{ .explore = sid });
        while (stack.pop()) |frame| {
            switch (frame) {
                .restore => |r| curr_slots[r.slot] = r.offset,
                .explore => |id| self.explore(stack, curr_slots, next, input, at, id),
            }
        }
    }

    fn explore(self: *const PikeVM, stack: *std.ArrayList(Frame), curr_slots: []Slot, next: *ActiveStates, input: Input, at: usize, sid_in: StateID) void {
        var sid = sid_in;
        while (true) {
            if (!next.set.insert(sid)) return;
            switch (self.nfa.states[sid]) {
                .fail, .match, .byte_range, .sparse => {
                    @memcpy(next.forState(sid), curr_slots);
                    return;
                },
                .look => |l| {
                    if (!self.nfa.look_matcher.matches(l.look, input.haystack, at)) return;
                    sid = l.next;
                },
                .@"union" => |alts| {
                    sid = alts[0];
                    var j = alts.len;
                    while (j > 1) {
                        j -= 1;
                        stack.appendAssumeCapacity(.{ .explore = alts[j] });
                    }
                },
                .binary_union => |b| {
                    sid = b.alt1;
                    stack.appendAssumeCapacity(.{ .explore = b.alt2 });
                },
                .capture => |cp| {
                    if (cp.slot < curr_slots.len) {
                        stack.appendAssumeCapacity(.{ .restore = .{ .slot = cp.slot, .offset = curr_slots[cp.slot] } });
                        curr_slots[cp.slot] = at;
                    }
                    sid = cp.next;
                },
            }
        }
    }
};

const Frame = union(enum) {
    explore: StateID,
    restore: struct { slot: u32, offset: Slot },
};

const ActiveStates = struct {
    set: SparseSet,
    /// `slots_per_state` slots for every state, then one spare row.
    table: []Slot,
    slots_per_state: usize,
    /// How many slots of each row the current search uses.
    active: usize = 0,

    fn init(gpa: Allocator, nfa: *const NFA) Allocator.Error!ActiveStates {
        const sps = nfa.group_info.slot_len;
        const table = try gpa.alloc(Slot, (nfa.states.len + 1) * sps);
        @memset(table, null);
        return .{ .set = try SparseSet.init(gpa, nfa.states.len), .table = table, .slots_per_state = sps };
    }

    fn deinit(self: *ActiveStates, gpa: Allocator) void {
        self.set.deinit(gpa);
        gpa.free(self.table);
    }

    fn forState(self: *ActiveStates, sid: StateID) []Slot {
        const i = @as(usize, sid) * self.slots_per_state;
        return self.table[i .. i + self.active];
    }

    /// A row of nulls, used to seed new threads.
    fn allAbsent(self: *ActiveStates) []Slot {
        const i = self.table.len - self.slots_per_state;
        const row = self.table[i .. i + self.active];
        @memset(row, null);
        return row;
    }
};

/// Mutable scratch for one search at a time. Not shared between threads.
pub const Cache = struct {
    gpa: Allocator,
    stack: std.ArrayList(Frame),
    curr: ActiveStates,
    next: ActiveStates,

    /// Makes a cache sized for `nfa`, so searches do not allocate. The caller
    /// must call `deinit`.
    pub fn init(gpa: Allocator, nfa: *const NFA) Allocator.Error!Cache {
        var stack: std.ArrayList(Frame) = .empty;
        // Each state is explored at most once per closure. When explored it
        // pushes one frame per extra union alternate, or one restore frame
        // for a capture, which bounds the stack.
        var bound: usize = 1;
        for (nfa.states) |st| bound += switch (st) {
            .@"union" => |alts| alts.len,
            .binary_union => 2,
            else => 1,
        };
        try stack.ensureTotalCapacity(gpa, bound);
        var curr = try ActiveStates.init(gpa, nfa);
        errdefer curr.deinit(gpa);
        return .{ .gpa = gpa, .stack = stack, .curr = curr, .next = try ActiveStates.init(gpa, nfa) };
    }

    /// Frees the memory of the cache.
    pub fn deinit(self: *Cache) void {
        self.stack.deinit(self.gpa);
        self.curr.deinit(self.gpa);
        self.next.deinit(self.gpa);
    }

    fn setupSearch(self: *Cache, active: usize) void {
        self.stack.clearRetainingCapacity();
        self.curr.set.clear();
        self.next.set.clear();
        self.curr.active = active;
        self.next.active = active;
    }
};
