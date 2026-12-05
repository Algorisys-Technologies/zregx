//! Aho-Corasick multi-literal search with leftmost-first and "all"
//! (standard / overlapping) match semantics.
//!
//! The construction follows the `aho-corasick` crate by Andrew Gallant
//! (https://github.com/BurntSushi/aho-corasick, `src/nfa/noncontiguous.rs`
//! and `src/dfa.rs`, MIT/Apache-2.0):
//!
//! - A trie of the literals. Under leftmost-first, a literal is not added
//!   when an earlier literal is a proper prefix of it: that earlier literal
//!   always wins at the same start, so the longer one can never be reported.
//! - Failure links by breadth-first search. Under leftmost-first, match
//!   states (and so, by propagation, every state below them) fail to DEAD:
//!   once a match is seen, following a failure link could only find a match
//!   that starts later, which is never the leftmost one.
//! - Leftmost search keeps the last match seen and stops at DEAD.
//!
//! Instead of copying the match lists of failure states into each state,
//! this file keeps "dictionary suffix links" (the nearest state on the
//! failure chain that ends a literal). Reporting every overlapping match is
//! then a walk down that chain, O(1) per reported match.
//!
//! Two search forms are built:
//! - a noncontiguous NFA (sparse transitions + failure links), always; and
//! - a dense DFA over byte equivalence classes, when its table fits in
//!   `Options.dfa_size_limit`. The DFA does one table lookup per byte.
//!
//! Both are linear: the DFA does O(1) work per byte; the NFA follows at most
//! as many failure links as it has taken forward steps (amortised O(1) per
//! byte). Build time and memory are O(total literal length) for the NFA and
//! O(states · classes) for the DFA. Reporting all overlapping matches costs
//! O(n + number of matches).

const std = @import("std");
const core = @import("../core.zig");
const mc = @import("memchr.zig");

const Allocator = std.mem.Allocator;
pub const MatchKind = core.MatchKind;
pub const Match = core.Match;
pub const Span = core.Span;

const NONE: u32 = std.math.maxInt(u32);
const DEAD: u32 = 0;
const START: u32 = 1;

/// Options for building an `AhoCorasick`.
pub const Options = struct {
    /// `.leftmost_first`: `find` reports the leftmost match, ties broken by
    /// the lowest literal index. `.all`: `find` reports the match that ends
    /// first (standard Aho-Corasick), and `overlapping` reports every match.
    kind: MatchKind = .leftmost_first,
    /// Match ASCII letters without regard to case. Other bytes are exact.
    ascii_case_insensitive: bool = false,
    /// Largest DFA transition table, in bytes. Above it, searches use the
    /// NFA. 0 disables the DFA.
    dfa_size_limit: usize = 16 << 20,
};

/// The errors `AhoCorasick.init` can return.
pub const Error = Allocator.Error || error{
    /// A literal is empty. Empty literals match at every position, so they
    /// are rejected; callers should not build a literal search for them.
    EmptyPattern,
    /// The automaton needs more than 2^32 - 2 states.
    TooManyStates,
};

const Trans = struct { byte: u8, next: u32, link: u32 };
const MatchEntry = struct { pid: u32, link: u32 };

/// An Aho-Corasick automaton over a set of literals. It is read-only after
/// build and needs no cache, so it is safe to share between threads.
pub const AhoCorasick = struct {
    kind: MatchKind,
    ascii_case_insensitive: bool,
    pattern_lens: []u32,

    // ---- NFA (index = state id; 0 = DEAD, 1 = START)
    root: [256]u32,
    /// Trie edges of state `s` (other than START, which uses `root`):
    /// `tr_byte/tr_next[tr_start[s]..tr_start[s + 1]]`, sorted by byte.
    tr_start: []u32,
    tr_byte: []u8,
    tr_next: []u32,
    /// States near the root have many edges and are visited most, so they
    /// also get a dense row (over byte classes) in `dense`: `dense_row[s]`
    /// is the row offset, or NONE. Same idea as `aho-corasick`'s
    /// `dense_depth`.
    dense_row: []u32,
    dense: []u32,
    classes: [256]u8,
    fail: []u32,
    /// Nearest state on the failure chain (excluding self) with own matches.
    dict: []u32,
    /// Literals that end exactly at this state, in index order.
    match_head: []u32,
    matches: []MatchEntry,
    /// First reportable literal of the state (own, else via `dict`).
    first_pid: []u32,

    // ---- DFA (optional)
    dfa: ?Dfa,

    /// Up to 3 distinct first bytes of all literals, for skipping ahead
    /// while the unanchored search sits in the start state.
    start_bytes: [3]u8,
    num_start_bytes: u8,
    /// 1 for every byte that leaves the start state.
    start_table: [256]u8,

    /// Builds the automaton. Literals are copied into the automaton's own
    /// structures; the caller may free them afterwards.
    pub fn init(gpa: Allocator, patterns: []const []const u8, opts: Options) Error!AhoCorasick {
        var b: Builder = .{ .gpa = gpa, .opts = opts };
        defer b.deinitScratch();
        errdefer b.deinitAll();
        return b.build(patterns);
    }

    /// Frees the memory of the automaton.
    pub fn deinit(self: *AhoCorasick, gpa: Allocator) void {
        gpa.free(self.pattern_lens);
        gpa.free(self.tr_start);
        gpa.free(self.tr_byte);
        gpa.free(self.tr_next);
        gpa.free(self.dense_row);
        gpa.free(self.dense);
        gpa.free(self.fail);
        gpa.free(self.dict);
        gpa.free(self.match_head);
        gpa.free(self.matches);
        gpa.free(self.first_pid);
        if (self.dfa) |*d| d.deinit(gpa);
        self.* = undefined;
    }

    /// The number of literals the automaton was built from.
    pub fn patternCount(self: *const AhoCorasick) usize {
        return self.pattern_lens.len;
    }

    /// Whether the dense DFA was built. Without it, searches use the NFA.
    pub fn hasDfa(self: *const AhoCorasick) bool {
        return self.dfa != null;
    }

    /// Bytes of heap used.
    pub fn memoryUsage(self: *const AhoCorasick) usize {
        var n = self.pattern_lens.len * 4 + self.tr_byte.len * 5 +
            self.matches.len * @sizeOf(MatchEntry) + self.fail.len * 4 * 6 + self.dense.len * 4;
        if (self.dfa) |d| n += d.trans.len * 4 + d.nfa_of.len * 4;
        return n;
    }

    inline fn toLower(b: u8) u8 {
        return std.ascii.toLower(b);
    }

    /// Trie transition only (no failure links). DEAD and START are total.
    inline fn goto(self: *const AhoCorasick, s: u32, byte: u8) u32 {
        if (s == START) {
            const t = self.root[byte];
            return if (t == NONE) START else t;
        }
        if (s == DEAD) return DEAD;
        return self.sparseLookup(s, byte);
    }

    inline fn sparseLookup(self: *const AhoCorasick, s: u32, byte: u8) u32 {
        const row = self.dense_row[s];
        if (row != NONE) return self.dense[row + self.classes[byte]];
        const lo = self.tr_start[s];
        const hi = self.tr_start[s + 1];
        // Contiguous and sorted: a short scan beats pointer chasing.
        for (self.tr_byte[lo..hi], lo..) |b, i| {
            if (b >= byte) return if (b == byte) self.tr_next[i] else NONE;
        }
        return NONE;
    }

    /// Full NFA transition: trie edge, else follow failure links.
    inline fn nfaNext(self: *const AhoCorasick, s0: u32, byte: u8) u32 {
        var s = s0;
        while (true) {
            const t = self.goto(s, byte);
            if (t != NONE) return t;
            s = self.fail[s];
        }
    }

    /// Gives states at depth 1 and 2 (depth 1 only if that is too big) a
    /// dense row of trie edges. Needs `tr_*`, `root` and `classes` set.
    fn buildDenseRows(self: *AhoCorasick, gpa: Allocator, stride: u32) Allocator.Error!void {
        const n = self.tr_start.len - 1;
        self.dense_row = try gpa.alloc(u32, n);
        errdefer gpa.free(self.dense_row);
        @memset(self.dense_row, NONE);
        var reps: [256]u8 = undefined;
        for (0..256) |byte| reps[self.classes[byte]] = @intCast(byte);
        const limit_entries: usize = (8 << 20) / 4;

        // Depth-1 states are START's children; depth-2 their children.
        var d1: usize = 0;
        var d2: usize = 0;
        var mark = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
        defer mark.deinit(gpa);
        for (self.root) |t| {
            if (t == NONE or mark.isSet(t)) continue;
            mark.set(t);
            d1 += 1;
            d2 += self.tr_start[t + 1] - self.tr_start[t];
        }
        var max_depth: u8 = 2;
        if ((d1 + d2) * stride > limit_entries) max_depth = 1;
        if (max_depth == 1 and d1 * stride > limit_entries) max_depth = 0;
        const rows: usize = switch (max_depth) {
            2 => d1 + d2,
            1 => d1,
            else => 0,
        };
        self.dense = try gpa.alloc(u32, rows * stride);
        errdefer gpa.free(self.dense);
        var next_row: u32 = 0;
        for (self.root) |t| {
            if (max_depth == 0 or t == NONE or self.dense_row[t] != NONE) continue;
            self.fillDenseRow(t, &next_row, stride, reps);
            if (max_depth < 2) continue;
            for (self.tr_next[self.tr_start[t]..self.tr_start[t + 1]]) |c| {
                if (self.dense_row[c] == NONE) self.fillDenseRow(c, &next_row, stride, reps);
            }
        }
        std.debug.assert(next_row <= rows * stride);
    }

    fn fillDenseRow(self: *AhoCorasick, s: u32, next_row: *u32, stride: u32, reps: [256]u8) void {
        const row = next_row.*;
        for (0..stride) |c| self.dense[row + c] = self.sparseLookup(s, reps[c]);
        self.dense_row[s] = row;
        next_row.* += stride;
    }

    inline fn makeMatch(self: *const AhoCorasick, pid: u32, end: usize) Match {
        return .{ .pattern = pid, .span = .{ .start = end - self.pattern_lens[pid], .end = end } };
    }

    /// Next position in `haystack[at..end]` holding a possible first byte.
    /// With 1 to 3 distinct first bytes this is `memchr`; otherwise a
    /// table-driven loop whose loads do not depend on each other (unlike
    /// stepping the automaton, where each load waits for the previous one).
    inline fn skipToStart(self: *const AhoCorasick, haystack: []const u8, at: usize, end: usize) ?usize {
        const h = haystack[at..end];
        const sb = self.start_bytes;
        const i = switch (self.num_start_bytes) {
            1 => mc.memchr(sb[0], h),
            2 => mc.memchr2(sb[0], sb[1], h),
            3 => mc.memchr3(sb[0], sb[1], sb[2], h),
            else => blk: {
                const tbl = &self.start_table;
                var j: usize = 0;
                while (j + 4 <= h.len) : (j += 4) {
                    if (tbl[h[j]] | tbl[h[j + 1]] | tbl[h[j + 2]] | tbl[h[j + 3]] != 0) break;
                }
                while (j < h.len) : (j += 1) {
                    if (tbl[h[j]] != 0) break :blk j;
                }
                break :blk null;
            },
        } orelse return null;
        return at + i;
    }

    /// Unanchored search in `haystack[span.start..span.end]` (absolute
    /// offsets). Leftmost-first automaton: leftmost match, lowest literal
    /// index on ties. `.all` automaton: the match with the earliest end.
    pub fn find(self: *const AhoCorasick, haystack: []const u8, span: Span) ?Match {
        if (span.start >= span.end) return null;
        if (self.dfa) |*d| return self.findDfa(d, haystack, span);
        return self.findNfa(haystack, span);
    }

    /// Skipping ahead in START pays only when it jumps over several bytes
    /// per call. Each skip earns the bytes it jumped and pays this much; when
    /// the balance goes negative the search stops skipping, as `memchr`'s
    /// and Rust's prefilter "effectiveness" checks do.
    const skip_cost = 4;
    const skip_credit = 64;

    fn findDfa(self: *const AhoCorasick, d: *const Dfa, haystack: []const u8, span: Span) ?Match {
        const leftmost = self.kind == .leftmost_first;
        var s = d.start;
        var at = self.skipToStart(haystack, span.start, span.end) orelse return null;
        var last: ?Match = null;
        var credit: isize = skip_credit;
        // Phase 1: START is special, and we skip ahead from it.
        while (at < span.end) {
            s = d.trans[s + d.classes[haystack[at]]];
            at += 1;
            if (s <= d.start) {
                if (s == d.start) {
                    // No match is pending in START (see `Builder.build`).
                    const next = self.skipToStart(haystack, at, span.end) orelse return last;
                    credit += @as(isize, @intCast(@min(next - at, 1024))) - skip_cost;
                    at = next;
                    if (credit < 0) break;
                    continue;
                }
                if (s == DEAD) return last;
                const m = self.makeMatch(self.first_pid[d.nfa_of[s / d.stride]], at);
                if (!leftmost) return m;
                last = m;
            }
        }
        // Phase 2: plain table walk; only DEAD and match states are special.
        while (at < span.end) {
            s = d.trans[s + d.classes[haystack[at]]];
            at += 1;
            if (s <= d.max_match) {
                if (s == DEAD) return last;
                const m = self.makeMatch(self.first_pid[d.nfa_of[s / d.stride]], at);
                if (!leftmost) return m;
                last = m;
            }
        }
        return last;
    }

    fn findNfa(self: *const AhoCorasick, haystack: []const u8, span: Span) ?Match {
        const leftmost = self.kind == .leftmost_first;
        var s = START;
        var at = self.skipToStart(haystack, span.start, span.end) orelse return null;
        var last: ?Match = null;
        var credit: isize = skip_credit;
        while (at < span.end) {
            s = self.nfaNext(s, haystack[at]);
            at += 1;
            if (s == DEAD) return last;
            if (s == START) {
                if (credit >= 0) {
                    const next = self.skipToStart(haystack, at, span.end) orelse return last;
                    credit += @as(isize, @intCast(@min(next - at, 1024))) - skip_cost;
                    at = next;
                }
                continue;
            }
            const pid = self.first_pid[s];
            if (pid != NONE) {
                const m = self.makeMatch(pid, at);
                if (!leftmost) return m;
                last = m;
            }
        }
        return last;
    }

    /// A match that starts exactly at `span.start`. Leftmost-first
    /// automaton: the lowest-index literal that is a prefix of the span.
    /// `.all` automaton: the shortest such literal.
    pub fn findAnchored(self: *const AhoCorasick, haystack: []const u8, span: Span) ?Match {
        if (span.start > span.end) return null;
        var s = START;
        var at = span.start;
        var last: ?Match = null;
        while (at < span.end) {
            s = if (s == START) self.root[haystack[at]] else self.sparseLookup(s, haystack[at]);
            at += 1;
            if (s == NONE) break;
            const l = self.match_head[s];
            if (l != NONE) {
                if (self.kind != .leftmost_first) return self.makeMatch(self.matches[l].pid, at);
                // Leftmost-first trie: a deeper own match was inserted earlier
                // (lower index) than every shallower one on this path.
                last = self.makeMatch(self.matches[l].pid, at);
            }
        }
        return last;
    }

    /// Iterates over every match (overlapping), in order of end offset, then
    /// longest first for a shared end. Requires an automaton built with
    /// `kind = .all`.
    pub fn overlapping(self: *const AhoCorasick, haystack: []const u8, span: Span) OverlappingIter {
        std.debug.assert(self.kind == .all);
        return .{ .ac = self, .haystack = haystack, .at = span.start, .end = @max(span.start, span.end) };
    }

    /// An iterator over overlapping matches. Make one with `overlapping`.
    pub const OverlappingIter = struct {
        ac: *const AhoCorasick,
        haystack: []const u8,
        at: usize,
        end: usize,
        state: u32 = START,
        /// Pending report: state whose own list is being walked, and the
        /// next entry in that list.
        chain: u32 = NONE,
        link: u32 = NONE,

        /// Returns the next match, or null when the span is done.
        pub fn next(it: *OverlappingIter) ?Match {
            const ac = it.ac;
            while (true) {
                while (it.chain != NONE) {
                    if (it.link != NONE) {
                        const e = ac.matches[it.link];
                        it.link = e.link;
                        return ac.makeMatch(e.pid, it.at);
                    }
                    it.chain = ac.dict[it.chain];
                    if (it.chain != NONE) it.link = ac.match_head[it.chain];
                }
                if (it.at >= it.end) return null;
                const byte = it.haystack[it.at];
                it.state = if (ac.dfa) |*d|
                    d.nfa_of[d.trans[d.premul(d.dfa_of[it.state]) + d.classes[byte]] / d.stride]
                else
                    ac.nfaNext(it.state, byte);
                it.at += 1;
                if (ac.first_pid[it.state] != NONE) {
                    it.chain = it.state;
                    it.link = ac.match_head[it.state];
                }
            }
        }
    };
};

const Dfa = struct {
    /// Premultiplied state ids: id = index * stride.
    trans: []u32,
    /// DFA index -> NFA state, and NFA state -> DFA index.
    nfa_of: []u32,
    dfa_of: []u32,
    classes: [256]u8,
    stride: u32,
    /// Premultiplied ids: DEAD = 0, match states in (0, max_match],
    /// start = max_match + stride. So `id <= start` is the one branch the
    /// hot loop takes for every special state.
    max_match: u32,
    start: u32,

    inline fn premul(d: *const Dfa, idx: u32) u32 {
        return idx * d.stride;
    }

    fn deinit(d: *Dfa, gpa: Allocator) void {
        gpa.free(d.trans);
        gpa.free(d.nfa_of);
        gpa.free(d.dfa_of);
    }
};

const Builder = struct {
    gpa: Allocator,
    opts: Options,
    pattern_lens: std.ArrayList(u32) = .empty,
    trans_head: std.ArrayList(u32) = .empty,
    trans: std.ArrayList(Trans) = .empty,
    match_head: std.ArrayList(u32) = .empty,
    match_tail: std.ArrayList(u32) = .empty,
    matches: std.ArrayList(MatchEntry) = .empty,
    fail: []u32 = &.{},
    dict: []u32 = &.{},
    first_pid: []u32 = &.{},
    bfs: []u32 = &.{},
    dfa: ?Dfa = null,
    root: [256]u32 = @splat(NONE),

    fn deinitScratch(b: *Builder) void {
        b.match_tail.deinit(b.gpa);
        b.trans_head.deinit(b.gpa);
        b.trans.deinit(b.gpa);
        b.gpa.free(b.bfs);
    }

    fn deinitAll(b: *Builder) void {
        b.pattern_lens.deinit(b.gpa);
        b.match_head.deinit(b.gpa);
        b.matches.deinit(b.gpa);
        b.gpa.free(b.fail);
        b.gpa.free(b.dict);
        b.gpa.free(b.first_pid);
        if (b.dfa) |*d| d.deinit(b.gpa);
    }

    fn addState(b: *Builder) Error!u32 {
        const n = b.trans_head.items.len;
        if (n >= NONE - 1) return error.TooManyStates;
        try b.trans_head.append(b.gpa, NONE);
        try b.match_head.append(b.gpa, NONE);
        try b.match_tail.append(b.gpa, NONE);
        return @intCast(n);
    }

    fn lookup(b: *const Builder, s: u32, byte: u8) u32 {
        if (s == START) return b.root[byte];
        var l = b.trans_head.items[s];
        while (l != NONE) {
            const t = b.trans.items[l];
            if (t.byte == byte) return t.next;
            l = t.link;
        }
        return NONE;
    }

    fn addTrans(b: *Builder, s: u32, byte: u8, next: u32) Error!void {
        if (s == START) {
            b.root[byte] = next;
            return;
        }
        try b.trans.append(b.gpa, .{ .byte = byte, .next = next, .link = b.trans_head.items[s] });
        b.trans_head.items[s] = @intCast(b.trans.items.len - 1);
    }

    fn goto(b: *const Builder, s: u32, byte: u8) u32 {
        if (s == DEAD) return DEAD;
        if (s == START) {
            const t = b.root[byte];
            return if (t == NONE) START else t;
        }
        return b.lookup(s, byte);
    }

    fn build(b: *Builder, patterns: []const []const u8) Error!AhoCorasick {
        const gpa = b.gpa;
        const ci = b.opts.ascii_case_insensitive;
        const leftmost = b.opts.kind == .leftmost_first;
        _ = try b.addState(); // DEAD
        _ = try b.addState(); // START
        try b.pattern_lens.ensureTotalCapacity(gpa, patterns.len);

        var used: [256]bool = @splat(false);
        var first_bytes: [256]bool = @splat(false);

        pats: for (patterns, 0..) |pat, i| {
            if (pat.len == 0) return error.EmptyPattern;
            if (pat.len > NONE or i >= NONE) return error.TooManyStates;
            b.pattern_lens.appendAssumeCapacity(@intCast(pat.len));
            var prev = START;
            for (pat) |byte| {
                if (leftmost and b.match_head.items[prev] != NONE) continue :pats;
                const alt = if (ci) otherCase(byte) else byte;
                used[byte] = true;
                used[alt] = true;
                if (prev == START) {
                    first_bytes[byte] = true;
                    first_bytes[alt] = true;
                }
                const next = b.lookup(prev, byte);
                if (next != NONE) {
                    prev = next;
                } else {
                    const ns = try b.addState();
                    try b.addTrans(prev, byte, ns);
                    if (alt != byte) try b.addTrans(prev, alt, ns);
                    prev = ns;
                }
            }
            // Append the literal to the state's own list, keeping index order.
            try b.matches.append(gpa, .{ .pid = @intCast(i), .link = NONE });
            const e: u32 = @intCast(b.matches.items.len - 1);
            if (b.match_tail.items[prev] == NONE) {
                b.match_head.items[prev] = e;
            } else {
                b.matches.items[b.match_tail.items[prev]].link = e;
            }
            b.match_tail.items[prev] = e;
        }

        const n = b.trans_head.items.len;
        b.fail = try gpa.alloc(u32, n);
        b.dict = try gpa.alloc(u32, n);
        b.first_pid = try gpa.alloc(u32, n);
        b.bfs = try gpa.alloc(u32, n);
        @memset(b.fail, START);
        @memset(b.dict, NONE);
        b.fail[DEAD] = DEAD;
        const own = b.match_head.items;

        // Breadth-first failure links. `bfs` doubles as the queue and, at the
        // end, the BFS order of all non-DEAD states.
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
        defer seen.deinit(gpa);
        var qlen: usize = 0;
        b.bfs[qlen] = START;
        qlen += 1;
        seen.set(START);
        seen.set(DEAD);
        for (b.root) |t| {
            if (t == NONE or seen.isSet(t)) continue;
            seen.set(t);
            b.bfs[qlen] = t;
            qlen += 1;
            b.fail[t] = if (leftmost and own[t] != NONE) DEAD else START;
        }
        var qi: usize = 1;
        while (qi < qlen) : (qi += 1) {
            const id = b.bfs[qi];
            var l = b.trans_head.items[id];
            while (l != NONE) : (l = b.trans.items[l].link) {
                const t = b.trans.items[l];
                if (seen.isSet(t.next)) continue; // case-insensitive duplicate edge
                seen.set(t.next);
                b.bfs[qlen] = t.next;
                qlen += 1;
                if (leftmost and own[t.next] != NONE) {
                    b.fail[t.next] = DEAD;
                    continue;
                }
                var f = b.fail[id];
                while (b.goto(f, t.byte) == NONE) f = b.fail[f];
                f = b.goto(f, t.byte);
                b.fail[t.next] = f;
            }
        }
        std.debug.assert(qlen == n - 1);
        // Dictionary links and first reportable literal, in BFS order so a
        // state's failure target is finished first.
        b.first_pid[DEAD] = NONE;
        for (b.bfs[0..qlen]) |s| {
            const f = b.fail[s];
            if (s != START and f != DEAD) {
                b.dict[s] = if (own[f] != NONE) f else b.dict[f];
            }
            b.first_pid[s] = if (own[s] != NONE)
                b.matches.items[own[s]].pid
            else if (b.dict[s] != NONE)
                b.matches.items[own[b.dict[s]]].pid
            else
                NONE;
        }
        // Skipping ahead while in START is sound: START never has a match,
        // and under leftmost-first no state reachable after a match leads
        // back to START (their failure chains end in DEAD).

        var nsb: u8 = 0;
        var sb: [3]u8 = .{ 0, 0, 0 };
        for (first_bytes, 0..) |isf, byte| {
            if (!isf) continue;
            if (nsb == 3) {
                nsb = 4;
                break;
            }
            sb[nsb] = @intCast(byte);
            nsb += 1;
        }
        if (nsb > 3) nsb = 0;
        var start_table: [256]u8 = undefined;
        for (&start_table, first_bytes) |*t, isf| t.* = @intFromBool(isf);

        try b.buildDfa(used, qlen);

        var ac: AhoCorasick = .{
            .kind = b.opts.kind,
            .ascii_case_insensitive = ci,
            .pattern_lens = try b.pattern_lens.toOwnedSlice(gpa),
            .root = b.root,
            .tr_start = undefined,
            .tr_byte = undefined,
            .tr_next = undefined,
            .dense_row = undefined,
            .dense = undefined,
            .classes = undefined,
            .fail = b.fail,
            .dict = b.dict,
            .match_head = undefined,
            .matches = undefined,
            .first_pid = b.first_pid,
            .dfa = b.dfa,
            .start_bytes = sb,
            .num_start_bytes = nsb,
            .start_table = start_table,
        };
        errdefer gpa.free(ac.pattern_lens);
        ac.tr_start = try gpa.alloc(u32, n + 1);
        errdefer gpa.free(ac.tr_start);
        ac.tr_byte = try gpa.alloc(u8, b.trans.items.len);
        errdefer gpa.free(ac.tr_byte);
        ac.tr_next = try gpa.alloc(u32, b.trans.items.len);
        errdefer gpa.free(ac.tr_next);
        b.fillCsr(ac.tr_start, ac.tr_byte, ac.tr_next);
        const cls = byteClasses(used);
        ac.classes = cls.classes;
        try ac.buildDenseRows(gpa, cls.count);
        errdefer {
            gpa.free(ac.dense_row);
            gpa.free(ac.dense);
        }
        ac.match_head = try b.match_head.toOwnedSlice(gpa);
        errdefer gpa.free(ac.match_head);
        ac.matches = try b.matches.toOwnedSlice(gpa);
        return ac;
    }

    /// Flattens the per-state linked edge lists into sorted contiguous runs.
    fn fillCsr(b: *const Builder, start: []u32, bytes: []u8, next: []u32) void {
        var k: u32 = 0;
        for (b.trans_head.items, 0..) |head, s| {
            start[s] = k;
            var l = head;
            while (l != NONE) : (l = b.trans.items[l].link) {
                bytes[k] = b.trans.items[l].byte;
                next[k] = b.trans.items[l].next;
                k += 1;
            }
            // Insertion sort by byte; runs are short (at most 256).
            var i = start[s] + 1;
            while (i < k) : (i += 1) {
                var j = i;
                while (j > start[s] and bytes[j - 1] > bytes[j]) : (j -= 1) {
                    std.mem.swap(u8, &bytes[j - 1], &bytes[j]);
                    std.mem.swap(u32, &next[j - 1], &next[j]);
                }
            }
        }
        start[b.trans_head.items.len] = k;
    }

    fn buildDfa(b: *Builder, used: [256]bool, qlen: usize) Error!void {
        const gpa = b.gpa;
        const cls = byteClasses(used);
        const classes = cls.classes;
        const nclasses: u32 = cls.count;
        var reps: [256]u8 = undefined;
        for (0..256) |byte| reps[classes[byte]] = @intCast(byte);

        const n: usize = b.trans_head.items.len;
        const stride: usize = nclasses;
        const table = std.math.mul(usize, n, stride) catch return;
        if (b.opts.dfa_size_limit == 0 or table > b.opts.dfa_size_limit / 4) return;
        if (table >= NONE) return; // premultiplied ids must fit in u32

        // Numbering: DEAD, match states, START, the rest.
        const nfa_of = try gpa.alloc(u32, n);
        errdefer gpa.free(nfa_of);
        const dfa_of = try gpa.alloc(u32, n);
        errdefer gpa.free(dfa_of);
        var k: u32 = 0;
        nfa_of[k] = DEAD;
        k += 1;
        for (b.bfs[0..qlen]) |s| {
            if (b.first_pid[s] != NONE) {
                nfa_of[k] = s;
                k += 1;
            }
        }
        const max_match_idx = k - 1;
        nfa_of[k] = START;
        k += 1;
        for (b.bfs[0..qlen]) |s| {
            if (s != START and b.first_pid[s] == NONE) {
                nfa_of[k] = s;
                k += 1;
            }
        }
        std.debug.assert(k == n);
        for (nfa_of, 0..) |s, i| dfa_of[s] = @intCast(i);

        const trans = try gpa.alloc(u32, table);
        errdefer gpa.free(trans);
        const s32: u32 = @intCast(stride);
        // DEAD loops to itself.
        @memset(trans[0..stride], 0);
        // BFS order: a state's failure target is always filled first.
        for (b.bfs[0..qlen]) |s| {
            const row = @as(usize, dfa_of[s]) * stride;
            const f = b.fail[s];
            for (0..stride) |c| {
                const byte = reps[c];
                const t = b.goto(s, byte);
                trans[row + c] = if (t != NONE)
                    dfa_of[t] * s32
                else if (s == START)
                    unreachable // goto(START, _) is total
                else if (f == DEAD)
                    0
                else
                    trans[@as(usize, dfa_of[f]) * stride + c];
            }
        }
        b.dfa = .{
            .trans = trans,
            .nfa_of = nfa_of,
            .dfa_of = dfa_of,
            .classes = classes,
            .stride = s32,
            .max_match = max_match_idx * s32,
            .start = (max_match_idx + 1) * s32,
        };
    }
};

/// Byte classes: one per byte used in a literal (both cases under
/// case-insensitivity), plus class 0 for every other byte. All unused bytes
/// behave the same in every state.
fn byteClasses(used: [256]bool) struct { classes: [256]u8, count: u32 } {
    var classes: [256]u8 = @splat(0);
    var n: u32 = 1;
    for (used, 0..) |u, byte| {
        if (u) {
            classes[byte] = @intCast(n);
            n += 1;
        }
    }
    if (n > 256) {
        // Every byte is used: drop the unused class.
        for (&classes) |*c| c.* -= 1;
        n = 256;
    }
    return .{ .classes = classes, .count = n };
}

fn otherCase(b: u8) u8 {
    if (std.ascii.isLower(b)) return std.ascii.toUpper(b);
    if (std.ascii.isUpper(b)) return std.ascii.toLower(b);
    return b;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn eqFold(a: []const u8, b: []const u8, ci: bool) bool {
    return if (ci) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn isPrefix(hay: []const u8, lit: []const u8, ci: bool) bool {
    return hay.len >= lit.len and eqFold(hay[0..lit.len], lit, ci);
}

/// Naive leftmost-first.
fn naiveLeftmost(lits: []const []const u8, hay: []const u8, span: Span, ci: bool) ?Match {
    var pos = span.start;
    while (pos < span.end) : (pos += 1) {
        for (lits, 0..) |lit, id| {
            if (isPrefix(hay[pos..span.end], lit, ci))
                return .{ .pattern = @intCast(id), .span = .{ .start = pos, .end = pos + lit.len } };
        }
    }
    return null;
}

/// Naive standard: earliest end; ties by longest (as the automaton's own
/// list first, then shorter suffixes); among equal literals lowest index.
fn naiveStandard(lits: []const []const u8, hay: []const u8, span: Span, ci: bool) ?Match {
    var end = span.start + 1;
    while (end <= span.end) : (end += 1) {
        var best: ?Match = null;
        for (lits, 0..) |lit, id| {
            if (lit.len > end - span.start) continue;
            if (!eqFold(hay[end - lit.len .. end], lit, ci)) continue;
            if (best == null or lit.len > best.?.span.len())
                best = .{ .pattern = @intCast(id), .span = .{ .start = end - lit.len, .end = end } };
        }
        if (best) |m| return m;
    }
    return null;
}

test "aho-corasick leftmost-first basics" {
    const gpa = testing.allocator;
    var ac = try AhoCorasick.init(gpa, &.{ "Samwise", "Sam" }, .{});
    defer ac.deinit(gpa);
    const hay = "Hello Samwise and Sam";
    try testing.expectEqual(Match{ .pattern = 0, .span = .{ .start = 6, .end = 13 } }, ac.find(hay, .{ .start = 0, .end = hay.len }).?);
    try testing.expectEqual(Match{ .pattern = 1, .span = .{ .start = 18, .end = 21 } }, ac.find(hay, .{ .start = 7, .end = hay.len }).?);

    var ac2 = try AhoCorasick.init(gpa, &.{ "Sam", "Samwise" }, .{});
    defer ac2.deinit(gpa);
    try testing.expectEqual(Match{ .pattern = 0, .span = .{ .start = 6, .end = 9 } }, ac2.find(hay, .{ .start = 0, .end = hay.len }).?);

    // Leftmost start beats an earlier end.
    var ac3 = try AhoCorasick.init(gpa, &.{ "abcd", "b", "bcd", "cd" }, .{});
    defer ac3.deinit(gpa);
    try testing.expectEqual(Match{ .pattern = 0, .span = .{ .start = 0, .end = 4 } }, ac3.find("abcd", .{ .start = 0, .end = 4 }).?);
    try testing.expectEqual(Match{ .pattern = 1, .span = .{ .start = 1, .end = 2 } }, ac3.find("abce", .{ .start = 0, .end = 4 }).?);
    try testing.expectEqual(Match{ .pattern = 0, .span = .{ .start = 0, .end = 4 } }, ac3.findAnchored("abcd", .{ .start = 0, .end = 4 }).?);
    try testing.expectEqual(@as(?Match, null), ac3.findAnchored("abce", .{ .start = 0, .end = 4 }));
}

test "aho-corasick overlapping" {
    const gpa = testing.allocator;
    var ac = try AhoCorasick.init(gpa, &.{ "append", "appendage", "app" }, .{ .kind = .all });
    defer ac.deinit(gpa);
    var it = ac.overlapping("appendage", .{ .start = 0, .end = 9 });
    const want = [_]Match{
        .{ .pattern = 2, .span = .{ .start = 0, .end = 3 } },
        .{ .pattern = 0, .span = .{ .start = 0, .end = 6 } },
        .{ .pattern = 1, .span = .{ .start = 0, .end = 9 } },
    };
    for (want) |w| try testing.expectEqual(w, it.next().?);
    try testing.expectEqual(@as(?Match, null), it.next());
}

test "aho-corasick case insensitive" {
    const gpa = testing.allocator;
    var ac = try AhoCorasick.init(gpa, &.{ "foo", "BAR" }, .{ .ascii_case_insensitive = true });
    defer ac.deinit(gpa);
    try testing.expectEqual(Match{ .pattern = 1, .span = .{ .start = 2, .end = 5 } }, ac.find("xxbArFOO", .{ .start = 0, .end = 8 }).?);
    try testing.expectEqual(Match{ .pattern = 0, .span = .{ .start = 5, .end = 8 } }, ac.find("xxbArFOO", .{ .start = 3, .end = 8 }).?);
    try testing.expectError(error.EmptyPattern, AhoCorasick.init(gpa, &.{ "a", "" }, .{}));
}

/// Builds with and without the DFA so both search paths are checked.
fn checkRandom(seed: u64, iters: usize, max_lits: usize, max_len: usize) !void {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var hbuf: [400]u8 = undefined;
    const lbuf = try gpa.alloc(u8, max_lits * max_len);
    defer gpa.free(lbuf);
    const lits = try gpa.alloc([]const u8, max_lits);
    defer gpa.free(lits);
    var all: std.ArrayList(Match) = .empty;
    defer all.deinit(gpa);
    for (0..iters) |_| {
        const alpha: u16 = switch (r.uintLessThan(u8, 4)) {
            0 => 2,
            1 => 3,
            2 => 26,
            else => 256,
        };
        const ci = r.uintLessThan(u8, 4) == 0;
        const base: u16 = if (alpha == 26 or ci) 'A' else 0;
        const hlen = r.uintLessThan(usize, 301);
        const hay = hbuf[r.uintLessThan(usize, 17)..][0..hlen];
        for (hay) |*b| {
            var c: u8 = @intCast(@min(255, base + r.uintLessThan(u16, alpha)));
            if (ci and r.boolean()) c = otherCase(c);
            b.* = c;
        }
        const nlits = 1 + r.uintLessThan(usize, max_lits);
        for (0..nlits) |i| {
            const l = 1 + r.uintLessThan(usize, max_len);
            const dst = lbuf[i * max_len ..][0..l];
            if (r.uintLessThan(u8, 3) == 0 and hlen >= l) {
                @memcpy(dst, hay[r.uintLessThan(usize, hlen - l + 1)..][0..l]);
            } else {
                for (dst) |*b| b.* = @intCast(@min(255, base + r.uintLessThan(u16, alpha)));
            }
            lits[i] = dst;
        }
        var s = r.uintLessThan(usize, hlen + 1);
        var e = r.uintLessThan(usize, hlen + 1);
        if (r.boolean()) {
            s = 0;
            e = hlen;
        } else if (s > e) std.mem.swap(usize, &s, &e);
        const span: Span = .{ .start = s, .end = e };
        for ([_]usize{ 16 << 20, 0 }) |limit| {
            var lf = try AhoCorasick.init(gpa, lits[0..nlits], .{ .ascii_case_insensitive = ci, .dfa_size_limit = limit });
            defer lf.deinit(gpa);
            testing.expectEqual(naiveLeftmost(lits[0..nlits], hay, span, ci), lf.find(hay, span)) catch |err| {
                std.debug.print("ci={} span={any}\nhay={any}\nlits={any}\n", .{ ci, span, hay, lits[0..nlits] });
                return err;
            };
            // Anchored: naive leftmost restricted to the start.
            const want_anch: ?Match = blk: {
                for (lits[0..nlits], 0..) |lit, id| {
                    if (isPrefix(hay[s..e], lit, ci))
                        break :blk .{ .pattern = @intCast(id), .span = .{ .start = s, .end = s + lit.len } };
                }
                break :blk null;
            };
            try testing.expectEqual(want_anch, lf.findAnchored(hay, span));

            var st = try AhoCorasick.init(gpa, lits[0..nlits], .{ .kind = .all, .ascii_case_insensitive = ci, .dfa_size_limit = limit });
            defer st.deinit(gpa);
            const got_std = st.find(hay, span);
            const want_std = naiveStandard(lits[0..nlits], hay, span, ci);
            // Duplicate literals may report either index; compare spans and
            // that the literal really matches there.
            try testing.expectEqual(want_std == null, got_std == null);
            if (got_std) |g| {
                try testing.expectEqual(want_std.?.span, g.span);
                try testing.expect(eqFold(hay[g.span.start..g.span.end], lits[g.pattern], ci));
            }
            // Overlapping: exactly the set of (pattern, span) pairs.
            all.clearRetainingCapacity();
            var it = st.overlapping(hay, span);
            while (it.next()) |m| try all.append(gpa, m);
            var count: usize = 0;
            var end = s + 1;
            while (end <= e) : (end += 1) {
                for (lits[0..nlits], 0..) |lit, id| {
                    if (lit.len > end - s or !eqFold(hay[end - lit.len .. end], lit, ci)) continue;
                    count += 1;
                    const want: Match = .{ .pattern = @intCast(id), .span = .{ .start = end - lit.len, .end = end } };
                    var found = false;
                    for (all.items) |m| found = found or std.meta.eql(m, want);
                    try testing.expect(found);
                }
            }
            try testing.expectEqual(count, all.items.len);
        }
    }
}

test "aho-corasick differential: small sets" {
    try checkRandom(0x5eed_0004, 1500, 8, 6);
}

test "aho-corasick differential: larger sets" {
    try checkRandom(0x5eed_0005, 250, 200, 10);
}

test "aho-corasick thousands of literals" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed_0006);
    const r = prng.random();
    const n = 5000;
    const buf = try gpa.alloc(u8, n * 8);
    defer gpa.free(buf);
    const lits = try gpa.alloc([]const u8, n);
    defer gpa.free(lits);
    for (0..n) |i| {
        const l = 3 + r.uintLessThan(usize, 6);
        for (buf[i * 8 ..][0..l]) |*b| b.* = 'a' + r.uintLessThan(u8, 26);
        lits[i] = buf[i * 8 ..][0..l];
    }
    const hay = try gpa.alloc(u8, 6000);
    defer gpa.free(hay);
    for (hay) |*b| b.* = 'a' + r.uintLessThan(u8, 26);
    for ([_]usize{ 16 << 20, 0 }) |limit| {
        var ac = try AhoCorasick.init(gpa, lits, .{ .dfa_size_limit = limit });
        defer ac.deinit(gpa);
        try testing.expectEqual(limit != 0, ac.hasDfa());
        var at: usize = 0;
        var matches: usize = 0;
        while (at < hay.len) {
            const span: Span = .{ .start = at, .end = hay.len };
            const got = ac.find(hay, span);
            const want = naiveLeftmost(lits, hay, span, false);
            try testing.expectEqual(want, got);
            const m = got orelse break;
            matches += 1;
            at = m.span.end;
        }
        try testing.expect(matches > 10);
    }
}
