//! DFA minimization with Hopcroft's algorithm.
//!
//! Two states are merged when no input can tell them apart: same match
//! patterns now and after every possible continuation. The initial
//! partition separates the quit state, the non-matching states (the dead
//! state among them) and the matching states grouped by pattern IDs, so
//! minimization never changes what a search reports. States that can never
//! reach a match collapse into the dead state, which also lets searches
//! stop earlier.
//!
//! Follows `regex-automata::dfa::minimize` (MIT/Apache-2.0), but uses the
//! classic partition-refinement data structure (blocks as ranges of one
//! permutation array) so that each split costs time proportional to the
//! states that move, not to the number of blocks. That keeps it at
//! O(k · n · log n) for n states and k byte classes.

const std = @import("std");
const determinize = @import("determinize.zig");

const Allocator = std.mem.Allocator;
const Raw = determinize.Raw;

/// Replace `raw` by its minimal equivalent. State 0 stays dead and state
/// 1 stays quit.
pub fn minimize(gpa: Allocator, raw: *Raw) Allocator.Error!void {
    const n = raw.stateLen();
    const k = raw.alphabet.len();
    if (n <= 2) return;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Incoming transitions in CSR form, keyed by (target, column).
    const in_off = try arena.alloc(u32, n * k + 1);
    @memset(in_off, 0);
    for (0..n) |s| {
        for (0..k) |c| in_off[@as(usize, raw.next(@intCast(s), c)) * k + c + 1] += 1;
    }
    for (1..in_off.len) |i| in_off[i] += in_off[i - 1];
    const in_src = try arena.alloc(u32, n * k);
    {
        const fill = try arena.dupe(u32, in_off[0 .. n * k]);
        for (0..n) |s| {
            for (0..k) |c| {
                const key = @as(usize, raw.next(@intCast(s), c)) * k + c;
                in_src[fill[key]] = @intCast(s);
                fill[key] += 1;
            }
        }
    }

    var p = try Partition.init(arena, raw);

    var splitter: std.ArrayList(u32) = .empty;
    var touched: std.ArrayList(u32) = .empty;
    while (p.waiting.pop()) |blk| {
        p.in_waiting.items[blk] = false;
        splitter.clearRetainingCapacity();
        try splitter.appendSlice(arena, p.members(blk));
        for (0..k) |c| {
            touched.clearRetainingCapacity();
            for (splitter.items) |t| {
                const key = @as(usize, t) * k + c;
                for (in_src[in_off[key]..in_off[key + 1]]) |q| {
                    if (p.mark(q)) try touched.append(arena, p.block_of[q]);
                }
            }
            for (touched.items) |b| try p.split(arena, b);
        }
    }

    // Each block becomes one state, numbered in order of its smallest
    // member so the dead (0) and quit (1) states keep their indices.
    const block_len = p.bstart.items.len;
    const rep = try arena.alloc(u32, block_len);
    @memset(rep, std.math.maxInt(u32));
    for (0..n) |s| {
        const b = p.block_of[s];
        if (s < rep[b]) rep[b] = @intCast(s);
    }
    const new_index = try arena.alloc(u32, block_len);
    var count: u32 = 0;
    for (0..n) |s| {
        const b = p.block_of[s];
        if (rep[b] == s) {
            new_index[b] = count;
            count += 1;
        }
    }
    std.debug.assert(new_index[p.block_of[0]] == 0 and new_index[p.block_of[1]] == 1);

    var trans: std.ArrayList(u32) = .empty;
    errdefer trans.deinit(gpa);
    try trans.ensureTotalCapacityPrecise(gpa, @as(usize, count) << raw.stride2);
    var ranges: std.ArrayList(determinize.PidRange) = .empty;
    errdefer ranges.deinit(gpa);
    try ranges.ensureTotalCapacityPrecise(gpa, count);
    var pids: std.ArrayList(u32) = .empty;
    errdefer pids.deinit(gpa);
    for (0..n) |s| {
        if (rep[p.block_of[s]] != s) continue;
        const row = trans.items.len;
        trans.appendNTimesAssumeCapacity(0, raw.stride());
        for (0..k) |c| trans.items[row + c] = new_index[p.block_of[raw.next(@intCast(s), c)]];
        const mp = raw.matchPids(@intCast(s));
        ranges.appendAssumeCapacity(if (mp.len == 0) .{} else .{ .start = @intCast(pids.items.len), .len = @intCast(mp.len) });
        try pids.appendSlice(gpa, mp);
    }
    for (raw.starts) |*st| st.* = new_index[p.block_of[st.*]];
    raw.trans.deinit(gpa);
    raw.match_ranges.deinit(gpa);
    raw.pids.deinit(gpa);
    raw.trans = trans;
    raw.match_ranges = ranges;
    raw.pids = pids;
}

/// Blocks are ranges `[bstart, bend)` of the permutation `elems`. Marked
/// states of a block are moved to its front, so a split just cuts the
/// range in two.
const Partition = struct {
    elems: []u32,
    loc: []u32,
    block_of: []u32,
    bstart: std.ArrayList(u32) = .empty,
    bend: std.ArrayList(u32) = .empty,
    marked: std.ArrayList(u32) = .empty,
    in_waiting: std.ArrayList(bool) = .empty,
    waiting: std.ArrayList(u32) = .empty,

    fn init(arena: Allocator, raw: *const Raw) Allocator.Error!Partition {
        const n = raw.stateLen();
        var p: Partition = .{
            .elems = try arena.alloc(u32, n),
            .loc = try arena.alloc(u32, n),
            .block_of = try arena.alloc(u32, n),
        };
        // Initial blocks: non-matching (with dead), quit, then one per
        // distinct set of match patterns.
        var by_pids: std.StringHashMapUnmanaged(u32) = .empty;
        var block_count: u32 = 2;
        for (0..n) |s| {
            const mp = raw.matchPids(@intCast(s));
            p.block_of[s] = if (s == determinize.quit_index) 1 else if (mp.len == 0) 0 else blk: {
                const gop = try by_pids.getOrPut(arena, std.mem.sliceAsBytes(mp));
                if (!gop.found_existing) {
                    gop.value_ptr.* = block_count;
                    block_count += 1;
                }
                break :blk gop.value_ptr.*;
            };
        }
        // Counting sort of the states by block.
        try p.bstart.appendNTimes(arena, 0, block_count);
        try p.bend.appendNTimes(arena, 0, block_count);
        try p.marked.appendNTimes(arena, 0, block_count);
        try p.in_waiting.appendNTimes(arena, true, block_count);
        for (p.block_of) |b| p.bend.items[b] += 1;
        var acc: u32 = 0;
        for (0..block_count) |b| {
            p.bstart.items[b] = acc;
            acc += p.bend.items[b];
            p.bend.items[b] = p.bstart.items[b];
        }
        for (0..n) |s| {
            const b = p.block_of[s];
            const at = p.bend.items[b];
            p.elems[at] = @intCast(s);
            p.loc[s] = at;
            p.bend.items[b] = at + 1;
        }
        for (0..block_count) |b| {
            if (p.bend.items[b] > p.bstart.items[b]) try p.waiting.append(arena, @intCast(b)) else p.in_waiting.items[b] = false;
        }
        return p;
    }

    fn members(self: *const Partition, b: u32) []const u32 {
        return self.elems[self.bstart.items[b]..self.bend.items[b]];
    }

    /// Mark `q`; true if it is the first mark in its block.
    fn mark(self: *Partition, q: u32) bool {
        const b = self.block_of[q];
        const front = self.bstart.items[b] + self.marked.items[b];
        const i = self.loc[q];
        if (i < front) return false; // already marked
        const other = self.elems[front];
        self.elems[front] = q;
        self.loc[q] = front;
        self.elems[i] = other;
        self.loc[other] = i;
        self.marked.items[b] += 1;
        return self.marked.items[b] == 1;
    }

    /// Split block `b` into its marked and unmarked states.
    fn split(self: *Partition, arena: Allocator, b: u32) Allocator.Error!void {
        const m = self.marked.items[b];
        self.marked.items[b] = 0;
        const start = self.bstart.items[b];
        const size = self.bend.items[b] - start;
        if (m == 0 or m == size) return;
        const nb: u32 = @intCast(self.bstart.items.len);
        try self.bstart.append(arena, start);
        try self.bend.append(arena, start + m);
        try self.marked.append(arena, 0);
        try self.in_waiting.append(arena, false);
        self.bstart.items[b] = start + m;
        for (self.elems[start .. start + m]) |s| self.block_of[s] = nb;
        if (self.in_waiting.items[b]) {
            try self.waiting.append(arena, nb);
            self.in_waiting.items[nb] = true;
        } else {
            const smaller = if (m <= size - m) nb else b;
            try self.waiting.append(arena, smaller);
            self.in_waiting.items[smaller] = true;
        }
    }
};

const testing = std.testing;
const nfa_mod = @import("../../nfa/nfa.zig");
const syntax = @import("../../syntax/syntax.zig");

test "minimize merges equivalent states" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Both branches lead to identical futures; the unminimized DFA keeps
    // them apart because their NFA state sets differ.
    const h = try syntax.parse(arena.allocator(), "(?-u:ab[0-9]+|cb[0-9]+)", .{}, null);
    var nfa = try nfa_mod.compile(testing.allocator, &.{h}, .{ .which_captures = .none });
    defer nfa.deinit();
    var raw = try determinize.determinize(testing.allocator, &nfa, .{ .start_kind = .anchored });
    defer raw.deinit();
    const before = raw.stateLen();
    try minimize(testing.allocator, &raw);
    try testing.expect(raw.stateLen() < before);
    // dead, quit, start, after a|c, after b, in digits, in digits with a
    // delayed match, delayed match only.
    try testing.expectEqual(@as(usize, 8), raw.stateLen());
    for (raw.trans.items) |t| try testing.expect(t < raw.stateLen());
    // Minimizing again changes nothing.
    try minimize(testing.allocator, &raw);
    try testing.expectEqual(@as(usize, 8), raw.stateLen());
}
