//! Streaming, vectored and `std.Io.Reader` scans, in the style of
//! Hyperscan's stream mode.
//!
//! A `StreamDatabase` is compiled once from one or many patterns. It is
//! immutable and can be shared between threads. Each logical input gets a
//! `Stream`: a small, caller-owned state that is fed the input in chunks
//! with `Stream.scan` and closed with `Stream.finish`. Each thread also
//! needs a `Scratch` (the working memory of a scan, like Hyperscan's
//! scratch), which any stream of the same database can use.
//!
//! Semantics are Hyperscan's, not `Regex`'s: every pattern reports every
//! offset where one of its matches ends (`MatchKind.all`), in increasing
//! end order. The callback may stop the stream. The result does not depend
//! on how the input is split into chunks: it equals a scan of the
//! concatenated input. `\A`, `^` and `\b` see the bytes of earlier chunks;
//! `\z` and `$` only match at `finish`. Splits inside a UTF-8 sequence are
//! fine. Unlike `Regex`, empty matches inside a UTF-8 sequence are not
//! suppressed (Hyperscan does not suppress them either).
//!
//! Engines. Without start-of-match tracking the lazy DFA runs the scan; a
//! stream keeps only its current DFA state between chunks. If the DFA
//! cannot go on (it quits on non-ASCII bytes when a pattern uses a Unicode
//! word boundary, or gives up when its cache thrashes), the stream turns
//! the DFA state into an NFA state set and continues with an NFA
//! simulation for the rest of its life. With `Options.som_leftmost` the
//! NFA simulation runs from the start, because it tracks the leftmost
//! start of each thread. Both run in O(m · n) time.
//!
//! The NFA simulation needs a few bytes of look-ahead for assertions
//! (one byte; four for Unicode word boundaries), so it reports a match end
//! only once those bytes have arrived, or at `finish`. Reports are still
//! in end order.

const std = @import("std");
const core = @import("../core.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const lazy = @import("../engine/lazy.zig");
const syntax = @import("../syntax/syntax.zig");
const SparseSet = @import("../util/sparse_set.zig").SparseSet;

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const LazyDFA = lazy.LazyDFA;
const StateID = core.StateID;
pub const PatternID = core.PatternID;
pub const Diagnostic = syntax.Diagnostic;

/// Compile options for a `StreamDatabase`. The flag fields match
/// `zregx.Options`.
pub const Options = struct {
    /// `i`: case-insensitive matching.
    case_insensitive: bool = false,
    /// `m`: `^` and `$` match at line boundaries.
    multi_line: bool = false,
    /// `s`: `.` matches `\n`.
    dot_matches_new_line: bool = false,
    /// `U`: swap the meaning of `x*` and `x*?`. Greed does not change which
    /// ends are reported; it is accepted for parity with `Regex`.
    swap_greed: bool = false,
    /// `x`: ignore whitespace and allow `#` comments.
    ignore_whitespace: bool = false,
    /// `u`: Unicode-aware classes, `.`, `\b` and case folding.
    unicode: bool = true,
    /// `R`: `^`, `$` and `.` treat `\r\n` as a line terminator.
    crlf: bool = false,
    /// Matches must be valid UTF-8. Turn off to use `(?-u)` byte classes.
    utf8: bool = true,
    line_terminator: u8 = '\n',
    nest_limit: u32 = 250,
    /// Approximate limit on NFA memory.
    size_limit: ?usize = 10 * (1 << 20),
    /// Also report the leftmost start of each match (Hyperscan's
    /// `HS_FLAG_SOM_LEFTMOST`). Costs speed: the scan runs as an NFA
    /// simulation, O(NFA states) work per byte, instead of a DFA lookup.
    som_leftmost: bool = false,
    /// Use the lazy DFA when it applies. Turning it off forces the NFA
    /// simulation (for testing).
    use_dfa: bool = true,
    /// Upper bound on the lazy DFA cache in each `Scratch`, in bytes.
    dfa_cache_capacity: usize = 2 * (1 << 20),
    /// Filled in with the error position when compilation fails.
    diagnostic: ?*Diagnostic = null,
};

/// Why `StreamDatabase.compile` failed.
pub const CompileError = error{
    /// The pattern is not valid; see `Options.diagnostic`.
    InvalidPattern,
    /// The compiled program would exceed `Options.size_limit`.
    PatternTooBig,
    OutOfMemory,
};

/// The only error a scan can return. After it, reset the stream.
pub const ScanError = error{OutOfMemory};

/// One reported match.
pub const Match = struct {
    pattern: PatternID,
    /// Offset just past the match, counted from the start of the stream
    /// (or of the logical concatenation, in vectored mode).
    end: u64,
    /// Leftmost start, if the database tracks it (`Options.som_leftmost`).
    start: ?u64 = null,
};

/// What the match callback wants next.
pub const Action = enum { @"continue", stop };

/// How a scan ended.
pub const Status = enum {
    ok,
    /// The callback returned `.stop`, now or in an earlier scan. The stream
    /// reports nothing more until `reset`.
    stopped,
};

/// A thread of the NFA simulation: an NFA state and the leftmost start of
/// the threads that reached it.
const Thread = struct { sid: StateID, start: u64 };

/// The bytes before a position that assertions may inspect: one codepoint.
const lookbehind = 4;

/// A compiled set of patterns for streaming. Immutable after `compile`;
/// share it freely between threads.
pub const StreamDatabase = struct {
    gpa: Allocator,
    nfa: NFA,
    dfa: ?LazyDFA,
    som: bool,
    /// Bytes past a position the NFA simulation needs before it can
    /// decide assertions at that position.
    lookahead: u8,
    stack_bound: usize,

    /// Compile one pattern.
    pub fn compile(gpa: Allocator, pattern: []const u8, opts: Options) CompileError!*StreamDatabase {
        return compileMany(gpa, &.{pattern}, opts);
    }

    /// Compile several patterns. Matches carry the index of their pattern.
    pub fn compileMany(gpa: Allocator, patterns: []const []const u8, opts: Options) CompileError!*StreamDatabase {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const hirs = try arena.allocator().alloc(syntax.Hir, patterns.len);
        for (patterns, 0..) |p, i| {
            hirs[i] = syntax.parse(arena.allocator(), p, .{
                .ignore_whitespace = opts.ignore_whitespace,
                .nest_limit = opts.nest_limit,
                .utf8 = opts.utf8,
                .line_terminator = opts.line_terminator,
                .case_insensitive = opts.case_insensitive,
                .multi_line = opts.multi_line,
                .dot_matches_new_line = opts.dot_matches_new_line,
                .swap_greed = opts.swap_greed,
                .unicode = opts.unicode,
                .crlf = opts.crlf,
            }, opts.diagnostic) catch |e| switch (e) {
                error.Syntax => {
                    if (opts.diagnostic) |d| d.pattern_index = i;
                    return error.InvalidPattern;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        const db = try gpa.create(StreamDatabase);
        errdefer gpa.destroy(db);
        db.* = .{
            .gpa = gpa,
            // Captures don't matter for match ends; dropping them makes a
            // smaller NFA.
            .nfa = nfa_mod.compile(gpa, hirs, .{
                .utf8 = opts.utf8,
                .line_terminator = opts.line_terminator,
                .size_limit = opts.size_limit,
                .which_captures = .none,
            }) catch |e| switch (e) {
                error.NfaTooBig, error.TooManyPatterns => {
                    if (opts.diagnostic) |d| d.* = .{ .kind = .nfa_too_big, .span = .{ .start = 0, .end = 0 } };
                    return error.PatternTooBig;
                },
                error.OutOfMemory => return error.OutOfMemory,
            },
            .dfa = null,
            .som = opts.som_leftmost,
            .lookahead = 1,
            .stack_bound = 1,
        };
        errdefer db.nfa.deinit();
        if (db.nfa.look_set_any.containsWordUnicode()) db.lookahead = 4;
        for (db.nfa.states) |st| db.stack_bound += switch (st) {
            .@"union" => |alts| alts.len,
            .binary_union => 2,
            else => 1,
        };
        if (opts.use_dfa and !opts.som_leftmost) {
            db.dfa = LazyDFA.init(&db.nfa, .{
                .match_kind = .all,
                .cache_capacity = opts.dfa_cache_capacity,
                .skip_cache_capacity_check = true,
            }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // Raised to the minimum instead (skip_cache_capacity_check).
                error.CacheTooSmall => null,
            };
        }
        return db;
    }

    /// Free the database. Its streams and scratches must not be used after.
    pub fn destroy(self: *StreamDatabase) void {
        self.nfa.deinit();
        self.gpa.destroy(self);
    }

    /// How many patterns the database was compiled from.
    pub fn patternLen(self: *const StreamDatabase) usize {
        return self.nfa.patternLen();
    }

    /// Working memory for scans: one per thread, usable by every stream of
    /// this database.
    pub fn createScratch(self: *const StreamDatabase, gpa: Allocator) Allocator.Error!Scratch {
        return Scratch.init(gpa, self);
    }

    /// Start a new stream at offset 0.
    pub fn openStream(self: *const StreamDatabase, gpa: Allocator) Stream {
        return .{ .db = self, .gpa = gpa };
    }

    /// The most heap memory one stream can hold, in bytes (on top of
    /// `@sizeOf(Stream)`): the saved DFA state, or the NFA thread list once
    /// the stream runs the NFA simulation. Linear in the NFA size; a
    /// stream allocates only what it uses, and never more than this.
    pub fn streamMemoryBound(self: *const StreamDatabase) usize {
        const n = self.nfa.states.len;
        const repr = 13 + 4 * (self.patternLen() + n);
        return repr + n * @sizeOf(Thread);
    }

    /// Scan one buffer as a whole input: `scanVector` with one buffer.
    pub fn scan(self: *const StreamDatabase, scratch: *Scratch, haystack: []const u8, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        return self.scanVector(scratch, &.{haystack}, context, onMatch);
    }

    /// Scan a list of buffers as one logical input, their concatenation
    /// (Hyperscan's vectored mode). Offsets are into the concatenation.
    /// Uses a stream kept in `scratch`, so it does not allocate once warm.
    pub fn scanVector(self: *const StreamDatabase, scratch: *Scratch, buffers: []const []const u8, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        std.debug.assert(scratch.db == self);
        if (scratch.vector) |*s| s.reset() else scratch.vector = self.openStream(scratch.gpa);
        const s = &scratch.vector.?;
        for (buffers) |b| {
            if (try s.scan(scratch, b, context, onMatch) == .stopped) return .stopped;
        }
        return s.finish(scratch, context, onMatch);
    }
};

/// Per-thread working memory of scans. Holds the lazy DFA cache, so
/// keeping it warm is what makes scans fast.
pub const Scratch = struct {
    gpa: Allocator,
    db: *const StreamDatabase,
    cache: ?lazy.Cache,
    set: SparseSet,
    stack: std.ArrayList(StateID) = .empty,
    /// The NFA simulation's threads at the current position.
    curr: std.ArrayList(Thread) = .empty,
    /// Its closed threads, then the threads at the next position.
    closed: std.ArrayList(Thread) = .empty,
    /// The bytes around a chunk boundary, for assertions.
    win: [lookbehind + 3 + 8]u8 = undefined,
    /// The stream behind `StreamDatabase.scanVector`.
    vector: ?Stream = null,

    fn init(gpa: Allocator, db: *const StreamDatabase) Allocator.Error!Scratch {
        const n = db.nfa.states.len;
        var s: Scratch = .{ .gpa = gpa, .db = db, .cache = null, .set = try SparseSet.init(gpa, n) };
        errdefer s.deinit();
        try s.stack.ensureTotalCapacity(gpa, db.stack_bound);
        try s.curr.ensureTotalCapacity(gpa, n);
        try s.closed.ensureTotalCapacity(gpa, n);
        if (db.dfa) |*d| s.cache = try d.createCache(gpa);
        return s;
    }

    /// Free the scratch.
    pub fn deinit(self: *Scratch) void {
        if (self.vector) |*v| v.deinit();
        if (self.cache) |*c| c.deinit();
        self.set.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.curr.deinit(self.gpa);
        self.closed.deinit(self.gpa);
    }
};

/// The state of one stream. Owned by the caller; one stream per logical
/// input. Copy it with `clone` (Hyperscan's `hs_copy_stream`).
///
/// Memory: `@sizeOf(Stream)` plus at most
/// `StreamDatabase.streamMemoryBound()` bytes of heap, whatever the input
/// length. In DFA mode that is one saved DFA state (13 bytes plus 4 per
/// NFA state in it); in NFA mode, one `Thread` per live NFA state.
pub const Stream = struct {
    db: *const StreamDatabase,
    gpa: Allocator,
    /// Bytes scanned so far.
    offset: u64 = 0,
    mode: Mode = .start,
    /// DFA mode: the representation of the current DFA state.
    repr: std.ArrayList(u8) = .empty,
    /// NFA mode: threads at `pos`, before their epsilon closure, sorted by
    /// start.
    raw: std.ArrayList(Thread) = .empty,
    /// NFA mode: the next position to process; `offset - pos` bytes wait
    /// for look-ahead.
    pos: u64 = 0,
    /// The last bytes of the input: those from `pos - lookbehind` on in
    /// NFA mode, the last `lookbehind` otherwise.
    ctx: [lookbehind + 3]u8 = undefined,
    ctx_len: u8 = 0,

    const Mode = enum { start, dfa, nfa, dead, stopped, finished };

    /// Free the stream's memory.
    pub fn deinit(self: *Stream) void {
        self.repr.deinit(self.gpa);
        self.raw.deinit(self.gpa);
    }

    /// Start over at offset 0, keeping the allocations.
    pub fn reset(self: *Stream) void {
        self.offset = 0;
        self.mode = .start;
        self.repr.clearRetainingCapacity();
        self.raw.clearRetainingCapacity();
        self.pos = 0;
        self.ctx_len = 0;
    }

    /// An independent copy that continues from the same point.
    pub fn clone(self: *const Stream, gpa: Allocator) Allocator.Error!Stream {
        var out = self.*;
        out.gpa = gpa;
        out.repr = .empty;
        out.raw = .empty;
        errdefer out.deinit();
        try out.repr.ensureTotalCapacityPrecise(gpa, self.repr.capacity);
        out.repr.appendSliceAssumeCapacity(self.repr.items);
        try out.raw.ensureTotalCapacityPrecise(gpa, self.raw.capacity);
        out.raw.appendSliceAssumeCapacity(self.raw.items);
        return out;
    }

    /// Bytes scanned so far.
    pub fn bytesScanned(self: *const Stream) u64 {
        return self.offset;
    }

    /// Scan the next chunk of the input. `onMatch` is called for each match
    /// end, in increasing end order; matches near the end of the chunk may
    /// be reported by a later call (see the module docs). Chunks may be
    /// empty.
    pub fn scan(self: *Stream, scratch: *Scratch, chunk: []const u8, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        std.debug.assert(scratch.db == self.db);
        switch (self.mode) {
            .stopped => return .stopped,
            .finished => return .ok,
            .dead => {
                self.offset += chunk.len;
                return .ok;
            },
            .start, .dfa, .nfa => {},
        }
        if (chunk.len == 0) return .ok;
        if (self.mode == .start and (self.db.dfa == null or scratch.cache == null)) try self.toNfa(&.{}, 0);
        const status = if (self.mode == .nfa)
            try self.nfaRun(scratch, chunk, false, context, onMatch)
        else
            try self.dfaRun(scratch, chunk, context, onMatch);
        if (status == .stopped) {
            self.mode = .stopped;
            return .stopped;
        }
        self.advance(chunk);
        return .ok;
    }

    /// The input has ended: report the matches that need end-of-input
    /// (`$`, `\z`, `\b` at the end) and those still waiting for
    /// look-ahead. Afterwards the stream reports nothing until `reset`.
    pub fn finish(self: *Stream, scratch: *Scratch, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        std.debug.assert(scratch.db == self.db);
        switch (self.mode) {
            .stopped => return .stopped,
            .finished => return .ok,
            .dead => {
                self.mode = .finished;
                return .ok;
            },
            .start, .dfa, .nfa => {},
        }
        if (self.mode == .start and (self.db.dfa == null or scratch.cache == null)) try self.toNfa(&.{}, 0);
        const status = if (self.mode == .nfa)
            try self.nfaRun(scratch, &.{}, true, context, onMatch)
        else
            try self.dfaFinish(scratch, context, onMatch);
        self.mode = if (status == .stopped) .stopped else .finished;
        return status;
    }

    /// Scan everything `reader` delivers until its end, in chunks of
    /// whatever it has buffered (or 4 KiB through a stack buffer, if it has
    /// no buffer). Does not call `finish`, so more input may follow.
    pub fn scanReader(self: *Stream, scratch: *Scratch, reader: *std.Io.Reader, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) (ScanError || error{ReadFailed})!Status {
        if (reader.buffer.len > 0) {
            while (true) {
                const data = reader.peekGreedy(1) catch |e| switch (e) {
                    error.EndOfStream => return .ok,
                    error.ReadFailed => return error.ReadFailed,
                };
                const status = try self.scan(scratch, data, context, onMatch);
                reader.toss(data.len);
                if (status == .stopped) return .stopped;
            }
        }
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try reader.readSliceShort(&buf);
            if (try self.scan(scratch, buf[0..n], context, onMatch) == .stopped) return .stopped;
            if (n < buf.len) return .ok;
        }
    }

    // ---- DFA mode --------------------------------------------------------

    fn dfaRun(self: *Stream, scratch: *Scratch, chunk: []const u8, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        const dfa = &self.db.dfa.?;
        const cache = &scratch.cache.?;
        const T = LazyDFA.stream_tags;
        const base = self.offset;
        cache.progress_start = 0;
        var sid = self.dfaCurrent(dfa, cache) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GaveUp, error.Quit => {
                try self.toNfa(if (self.mode == .dfa) self.repr.items else &.{}, base);
                return self.nfaRun(scratch, chunk, false, context, onMatch);
            },
        };
        const classes = &dfa.classes;
        var trans = cache.trans.items;
        var i: usize = 0;
        while (i < chunk.len) : (i += 1) {
            const prev = sid;
            sid = trans[(prev & T.mask) + classes[chunk[i]]];
            if (sid & T.any == 0) continue;
            var cur = prev;
            if (sid & T.unknown != 0) {
                sid = dfa.streamNext(cache, &cur, chunk[i], i) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // `cur` is intact: giving up happens before a clear.
                    error.GaveUp, error.Quit => T.quit,
                };
                trans = cache.trans.items;
            }
            if (sid & T.match != 0) {
                var it = dfa.streamMatchPatterns(cache, sid);
                while (it.next()) |pid| {
                    if (onMatch(context, .{ .pattern = pid, .end = base + i }) == .stop) return .stopped;
                }
            } else if (sid & T.dead != 0) {
                self.mode = .dead;
                return .ok;
            } else if (sid & T.quit != 0) {
                // `cur` is the state before byte i: its NFA states are the
                // threads at position i.
                cache.bytes_searched += i -| cache.progress_start;
                try self.toNfa(dfa.streamRepr(cache, cur), base + i);
                return self.nfaRun(scratch, chunk, false, context, onMatch);
            }
        }
        cache.bytes_searched += chunk.len -| cache.progress_start;
        try self.saveDfa(dfa, cache, sid);
        return .ok;
    }

    fn dfaFinish(self: *Stream, scratch: *Scratch, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        const dfa = &self.db.dfa.?;
        const cache = &scratch.cache.?;
        cache.progress_start = 0;
        if (self.dfaEoi(dfa, cache)) |eoi| {
            if (eoi & LazyDFA.stream_tags.match != 0) {
                var it = dfa.streamMatchPatterns(cache, eoi);
                while (it.next()) |pid| {
                    if (onMatch(context, .{ .pattern = pid, .end = self.offset }) == .stop) return .stopped;
                }
            }
            return .ok;
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GaveUp, error.Quit => {},
        }
        try self.toNfa(if (self.mode == .dfa) self.repr.items else &.{}, self.offset);
        return self.nfaRun(scratch, &.{}, true, context, onMatch);
    }

    /// The transition on end-of-input from the current DFA state.
    fn dfaEoi(self: *Stream, dfa: *const LazyDFA, cache: *lazy.Cache) lazy.Error!lazy.LazyStateID {
        return dfa.streamEoi(cache, try self.dfaCurrent(dfa, cache), 0);
    }

    /// The DFA state the stream is in, in this cache.
    fn dfaCurrent(self: *Stream, dfa: *const LazyDFA, cache: *lazy.Cache) lazy.Error!lazy.LazyStateID {
        return if (self.mode == .start) dfa.streamStart(cache) else dfa.streamResume(cache, self.repr.items);
    }

    fn saveDfa(self: *Stream, dfa: *const LazyDFA, cache: *const lazy.Cache, sid: lazy.LazyStateID) Allocator.Error!void {
        if (sid & LazyDFA.stream_tags.dead != 0) {
            // The dead state has no representation to resume from.
            self.mode = .dead;
            return;
        }
        const repr = dfa.streamRepr(cache, sid);
        self.repr.clearRetainingCapacity();
        // Precise, so the stream never holds more than the bound.
        try self.repr.ensureTotalCapacityPrecise(self.gpa, repr.len);
        self.repr.appendSliceAssumeCapacity(repr);
        self.mode = .dfa;
    }

    /// Switch to the NFA simulation at position `pos`, with the NFA states
    /// of a DFA state representation (or none, at the start) as threads.
    fn toNfa(self: *Stream, repr: []const u8, pos: u64) Allocator.Error!void {
        try self.raw.ensureTotalCapacityPrecise(self.gpa, self.db.nfa.states.len);
        self.raw.clearRetainingCapacity();
        if (repr.len > 0) {
            // The start of a thread is only tracked with SOM, which never
            // runs the DFA, so any value will do.
            var it = LazyDFA.streamReprNfaIDs(repr);
            while (it.next()) |id| self.raw.appendAssumeCapacity(.{ .sid = id, .start = 0 });
        }
        self.pos = pos;
        self.mode = .nfa;
    }

    // ---- NFA mode --------------------------------------------------------

    /// Run the NFA simulation over `chunk` (which starts at `self.offset`),
    /// from `self.pos`. Processing a position needs `lookahead` bytes after
    /// it, so the last few positions wait for the next chunk, unless
    /// `finished`.
    fn nfaRun(self: *Stream, scratch: *Scratch, chunk: []const u8, finished: bool, context: anytype, comptime onMatch: fn (@TypeOf(context), Match) Action) ScanError!Status {
        const db = self.db;
        const nfa = &db.nfa;
        const base = self.offset;
        const avail = base + chunk.len;
        const v_base = base - self.ctx_len;
        // Positions just after the chunk start see the previous chunks
        // through a small window: the context bytes, then the chunk's head.
        const head = @min(chunk.len, 8);
        const win_len = self.ctx_len + head;
        @memcpy(scratch.win[0..self.ctx_len], self.ctx[0..self.ctx_len]);
        @memcpy(scratch.win[self.ctx_len..win_len], chunk[0..head]);

        const curr = &scratch.curr;
        const closed = &scratch.closed;
        curr.clearRetainingCapacity();
        curr.appendSliceAssumeCapacity(self.raw.items);
        var at = self.pos;
        while (if (finished) at <= avail else at + db.lookahead <= avail) : (at += 1) {
            // Any slice of the input works as long as it starts at least
            // `lookbehind` bytes before `at` (or at offset 0) and ends at
            // least `lookahead` bytes after it (or at the real end).
            const w: []const u8, const j: usize = if (at >= base and (base == 0 or at - base >= lookbehind))
                .{ chunk, @intCast(at - base) }
            else
                .{ scratch.win[0..win_len], @intCast(at - v_base) };

            scratch.set.clear();
            closed.clearRetainingCapacity();
            for (curr.items) |t| self.closure(scratch, t.sid, t.start, w, j);
            if (!nfa.always_anchored or at == 0) self.closure(scratch, nfa.start_anchored, at, w, j);
            for (closed.items) |t| switch (nfa.states[t.sid]) {
                .match => |pid| {
                    const m: Match = .{ .pattern = pid, .end = at, .start = if (db.som) t.start else null };
                    if (onMatch(context, m) == .stop) return .stopped;
                },
                else => {},
            };
            if (at == avail) break;
            const b = w[j];
            curr.clearRetainingCapacity();
            for (closed.items) |t| {
                const next = nfa.states[t.sid].nextOnByte(b) orelse continue;
                curr.appendAssumeCapacity(.{ .sid = next, .start = t.start });
            }
            if (curr.items.len == 0 and nfa.always_anchored) {
                // No threads and no new ones: nothing can match any more.
                self.mode = .dead;
                return .ok;
            }
        }
        self.pos = at;
        self.raw.clearRetainingCapacity();
        self.raw.appendSliceAssumeCapacity(curr.items);
        return .ok;
    }

    /// Add the epsilon closure of `sid` at the position `w[j]` to the
    /// closed threads. States already there keep their (smaller) start.
    fn closure(self: *const Stream, scratch: *Scratch, sid: StateID, start: u64, w: []const u8, j: usize) void {
        const nfa = &self.db.nfa;
        const stack = &scratch.stack;
        stack.appendAssumeCapacity(sid);
        while (stack.pop()) |top| {
            var id = top;
            while (scratch.set.insert(id)) {
                switch (nfa.states[id]) {
                    .byte_range, .sparse, .match => {
                        scratch.closed.appendAssumeCapacity(.{ .sid = id, .start = start });
                        break;
                    },
                    .fail => break,
                    .look => |l| {
                        if (!nfa.look_matcher.matches(l.look, w, j)) break;
                        id = l.next;
                    },
                    .@"union" => |alts| {
                        if (alts.len == 0) break;
                        id = alts[0];
                        var k = alts.len;
                        while (k > 1) {
                            k -= 1;
                            stack.appendAssumeCapacity(alts[k]);
                        }
                    },
                    .binary_union => |u| {
                        id = u.alt1;
                        stack.appendAssumeCapacity(u.alt2);
                    },
                    .capture => |c| id = c.next,
                }
            }
        }
    }

    /// Account for a scanned chunk: move the offset and keep the bytes the
    /// next scan may need to look back at.
    fn advance(self: *Stream, chunk: []const u8) void {
        const base = self.offset;
        const avail = base + chunk.len;
        const v_base = base - self.ctx_len;
        const keep_from: u64 = if (self.mode == .nfa) self.pos -| lookbehind else avail -| lookbehind;
        var tmp: [lookbehind + 3]u8 = undefined;
        const n: usize = @intCast(avail - keep_from);
        for (0..n) |k| {
            const p = keep_from + k;
            tmp[k] = if (p < base) self.ctx[@intCast(p - v_base)] else chunk[@intCast(p - base)];
        }
        self.ctx = tmp;
        self.ctx_len = @intCast(n);
        self.offset = avail;
    }
};
