//! The NFA fallback for overlapping searches.
//!
//! The lazy DFA answers overlapping searches when it can (see
//! `LazyDFA.searchOverlappingFwd`). When it is not built, quits on a byte it
//! cannot handle, or gives up, this simulation takes over. It steps the
//! NFA's state set one byte at a time, exactly as the DFA's subset
//! construction does, so it reports the same match ends in the same order:
//! threads are kept in priority order, an unanchored search starts in the
//! NFA's `(?s-u:.)*?` loop (not by re-seeding at every position), and with
//! `MatchKind.leftmost_first` a match state cuts every thread of lower
//! priority. Look-around is evaluated directly on the haystack.
//!
//! Each thread also carries the position where its match started (set when
//! it passes the start of capture group 0). Threads are ordered by start,
//! oldest first, so when two threads meet in one NFA state the kept one has
//! the smaller start. With `MatchKind.all` (no thread is ever cut) the
//! start reported with a match is therefore the leftmost start of any match
//! of that pattern ending there: Hyperscan's "leftmost start of match",
//! in O(m · n) time for the whole scan.

const std = @import("std");
const core = @import("../core.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const SparseSet = @import("../util/sparse_set.zig").SparseSet;

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const StateID = core.StateID;
const PatternID = core.PatternID;
const Input = core.Input;
const MatchKind = core.MatchKind;

/// One match found by the simulation.
pub const Hit = struct {
    pattern: PatternID,
    /// Start of the thread that matched (see the module doc).
    start: usize,
    end: usize,
};

const Frame = struct { sid: StateID, start: usize };

/// Scratch memory, sized for one NFA. Lives in the meta cache.
pub const SimCache = struct {
    curr: SparseSet,
    next: SparseSet,
    curr_start: []usize,
    next_start: []usize,
    /// Never grows during a search: its capacity bounds one closure.
    stack: std.ArrayList(Frame),
    /// Matches at the current position; at most one per pattern.
    found: std.ArrayList(Hit),

    /// Makes a cache sized for `nfa`. The caller must call `deinit`.
    pub fn init(gpa: Allocator, nfa: *const NFA) Allocator.Error!SimCache {
        const n = nfa.states.len;
        var c: SimCache = .{
            .curr = try SparseSet.init(gpa, n),
            .next = undefined,
            .curr_start = &.{},
            .next_start = &.{},
            .stack = .empty,
            .found = .empty,
        };
        errdefer c.curr.deinit(gpa);
        c.next = try SparseSet.init(gpa, n);
        errdefer c.next.deinit(gpa);
        c.curr_start = try gpa.alloc(usize, n);
        errdefer gpa.free(c.curr_start);
        c.next_start = try gpa.alloc(usize, n);
        errdefer gpa.free(c.next_start);
        // A closure pushes each alternative of a union once (a state joins
        // the set at most once per step), plus the state it starts from.
        var edges: usize = 1;
        for (nfa.states) |st| switch (st) {
            .@"union" => |alts| edges += alts.len,
            .binary_union => edges += 1,
            else => {},
        };
        try c.stack.ensureTotalCapacity(gpa, edges);
        errdefer c.stack.deinit(gpa);
        try c.found.ensureTotalCapacity(gpa, nfa.patternLen());
        return c;
    }

    /// Frees the memory of the cache.
    pub fn deinit(self: *SimCache, gpa: Allocator) void {
        self.curr.deinit(gpa);
        self.next.deinit(gpa);
        gpa.free(self.curr_start);
        gpa.free(self.next_start);
        self.stack.deinit(gpa);
        self.found.deinit(gpa);
    }
};

/// Where a simulation is between calls of `next`. Start with `.{}`; the
/// thread sets live in the `SimCache`, so one simulation runs per cache at
/// a time.
pub const SimState = struct {
    at: usize = 0,
    started: bool = false,
    done: bool = false,
    /// Next entry of `SimCache.found` to report.
    idx: usize = 0,
};

/// The next match end of an overlapping search over `nfa` (a forward NFA
/// with capture states for group 0), or null when there are no more.
pub fn next(nfa: *const NFA, kind: MatchKind, sc: *SimCache, input: Input, st: *SimState) ?Hit {
    // `found` may hold the last simulation's matches.
    if (!st.started) sc.found.clearRetainingCapacity();
    while (true) {
        if (st.idx < sc.found.items.len) {
            defer st.idx += 1;
            return sc.found.items[st.idx];
        }
        if (st.done) return null;
        if (!st.started) {
            st.started = true;
            if (input.isDone()) {
                st.done = true;
                return null;
            }
            st.at = input.start();
            const start_sid = switch (input.anchored) {
                .no => nfa.start_unanchored,
                .yes => nfa.start_anchored,
                .pattern => |pid| if (pid < nfa.patternLen()) nfa.start_pattern[pid] else {
                    st.done = true;
                    return null;
                },
            };
            sc.curr.clear();
            sc.next.clear();
            closure(nfa, sc, &sc.curr, sc.curr_start, input, st.at, start_sid, st.at);
        } else {
            if (st.at >= input.end()) {
                st.done = true;
                return null;
            }
            std.mem.swap(SparseSet, &sc.curr, &sc.next);
            std.mem.swap([]usize, &sc.curr_start, &sc.next_start);
            sc.next.clear();
            st.at += 1;
        }
        if (sc.curr.len() == 0) {
            st.done = true;
            return null;
        }
        step(nfa, kind, sc, input, st);
        st.idx = 0;
    }
}

/// Collect the matches at `st.at` into `sc.found` and step every thread
/// over the byte there into `sc.next`.
fn step(nfa: *const NFA, kind: MatchKind, sc: *SimCache, input: Input, st: *SimState) void {
    const at = st.at;
    sc.found.clearRetainingCapacity();
    for (sc.curr.items()) |sid| {
        switch (nfa.states[sid]) {
            .match => |pid| {
                sc.found.appendAssumeCapacity(.{ .pattern = pid, .start = sc.curr_start[sid], .end = at });
                // Lower-priority threads die, as in the DFA's subset
                // construction.
                if (kind == .leftmost_first) break;
            },
            .byte_range, .sparse => {
                if (at >= input.end()) continue;
                const nx = nfa.states[sid].nextOnByte(input.haystack[at]) orelse continue;
                closure(nfa, sc, &sc.next, sc.next_start, input, at + 1, nx, sc.curr_start[sid]);
            },
            else => {},
        }
    }
    if (sc.found.items.len > 0 and nfa.has_empty and nfa.utf8 and !input.isCharBoundary(at)) {
        // Same rules as the DFA (`skipSplitsOverlapping`): an unanchored
        // search skips matches that split a codepoint; an anchored one ends.
        sc.found.clearRetainingCapacity();
        if (input.anchored.isAnchored()) st.done = true;
    }
}

fn closure(nfa: *const NFA, sc: *SimCache, set: *SparseSet, starts: []usize, input: Input, at: usize, sid0: StateID, start0: usize) void {
    const stack = &sc.stack;
    stack.appendAssumeCapacity(.{ .sid = sid0, .start = start0 });
    while (stack.pop()) |f| {
        var sid = f.sid;
        var start = f.start;
        while (set.insert(sid)) {
            starts[sid] = start;
            switch (nfa.states[sid]) {
                .fail, .match, .byte_range, .sparse => break,
                .look => |l| {
                    if (!nfa.look_matcher.matches(l.look, input.haystack, at)) break;
                    sid = l.next;
                },
                .@"union" => |alts| {
                    if (alts.len == 0) break;
                    sid = alts[0];
                    var j = alts.len;
                    while (j > 1) {
                        j -= 1;
                        stack.appendAssumeCapacity(.{ .sid = alts[j], .start = start });
                    }
                },
                .binary_union => |b| {
                    sid = b.alt1;
                    stack.appendAssumeCapacity(.{ .sid = b.alt2, .start = start });
                },
                .capture => |c| {
                    // Group 0's start slot is even (slot 2 * pattern).
                    if (c.group_index == 0 and c.slot % 2 == 0) start = at;
                    sid = c.next;
                },
            }
        }
    }
}
