//! Lazy DFA ("hybrid" NFA/DFA).
//!
//! DFA states are built from the Thompson NFA on demand, during the search,
//! and kept in a bounded cache. Each haystack byte then costs one table
//! lookup once the states it needs exist. When the cache fills up it is
//! cleared; if that happens too often for too little progress the search
//! gives up (`error.GaveUp`) and the caller falls back to an NFA engine.
//!
//! The DFA finds where a match ends (forward) or starts (reverse); it
//! cannot report capture groups. `Regex` pairs a forward and a reverse DFA
//! to find full match spans.
//!
//! Match states are delayed by one byte, as in Rust: a transition on byte
//! `haystack[i]` into a match state means a match ended at `i`. The delay
//! lets look-ahead assertions (`$`, `\b`) see the next byte, and a final
//! transition on the byte after the span (or end-of-input) reports matches
//! that end at the span's end.
//!
//! Unicode word boundaries can't be decided from one byte. If the pattern
//! uses them, every non-ASCII byte becomes a "quit" byte and the search
//! returns `error.Quit` when it sees one.
//!
//! Port of `regex-automata::hybrid` and `util::determinize`
//! (MIT/Apache-2.0), simplified: no start-state specialization and no
//! prefilter hooks yet.

const std = @import("std");
const core = @import("../core.zig");
const nfa_mod = @import("../nfa/nfa.zig");
const hir = @import("../syntax/hir.zig");
const SparseSet = @import("../util/sparse_set.zig").SparseSet;
const utf8 = @import("../util/utf8.zig");
const Prefilter = @import("../prefilter/prefilter.zig").Prefilter;
const PrefilterState = @import("../prefilter/prefilter.zig").PrefilterState;

const Allocator = std.mem.Allocator;
const NFA = nfa_mod.NFA;
const StateID = core.StateID;
const PatternID = core.PatternID;
const Input = core.Input;
const HalfMatch = core.HalfMatch;
const Look = hir.Look;
const LookSet = hir.LookSet;

/// An offset into the transition table, premultiplied by the stride, with
/// tag bits on top so the search loop needs one compare per byte.
pub const LazyStateID = u32;

const tag_unknown: u32 = 1 << 31;
const tag_dead: u32 = 1 << 30;
const tag_quit: u32 = 1 << 29;
/// An unanchored start state. Only set when a prefilter may be used, so
/// the search can jump ahead while nothing is in progress.
const tag_start: u32 = 1 << 28;
const tag_match: u32 = 1 << 27;
const tag_any: u32 = tag_unknown | tag_dead | tag_quit | tag_start | tag_match;
const offset_mask: u32 = (1 << 27) - 1;

const unknown_id: u32 = tag_unknown;
// The sentinel states occupy rows 0 (unknown), 1 (dead) and 2 (quit).
const sentinel_len = 3;

/// The errors a lazy DFA search can return. On `GaveUp` or `Quit` the caller
/// should run another engine.
pub const Error = error{
    /// The cache was cleared too often for the progress made.
    GaveUp,
    /// A byte the DFA cannot handle (see module docs).
    Quit,
    OutOfMemory,
};

/// Errors of `LazyDFA.searchRevLimited`.
pub const LimitedError = Error || error{
    /// The scan would re-scan bytes; retry with a normal search.
    Quadratic,
};

/// Result of `LazyDFA.searchFwdStopAt`: a match end, or the position where
/// the scan stopped without one.
pub const StopAt = union(enum) {
    match: HalfMatch,
    stop: usize,
};

/// Where an overlapping search is between calls of
/// `LazyDFA.searchOverlappingFwd` / `searchOverlappingRev`. Start each new
/// search with `.{}` and pass the same state (and cache) to every call.
/// Port of `regex-automata::hybrid::dfa::OverlappingState`.
pub const OverlappingState = struct {
    /// The match found by the last call; null when the search is over.
    mat: ?HalfMatch = null,
    /// The DFA state the search is in; null before the first call.
    id: ?u32 = null,
    /// The haystack position of the last transition.
    at: usize = 0,
    /// Index of the next pattern to report from the match state `id`;
    /// a match state can hold several patterns.
    next_match_index: ?usize = null,
    /// A reverse search has taken its end-of-input transition.
    rev_eoi: bool = false,
    /// `Cache.clear_count` when `id` was saved. A clear between calls
    /// (another search used the cache) invalidates `id`.
    clear_count: u32 = 0,

    /// The match found by the last call, or null when the search is over.
    pub fn getMatch(self: *const OverlappingState) ?HalfMatch {
        return self.mat;
    }
};

/// The errors `LazyDFA.init` can return.
pub const BuildError = error{
    /// `Config.cache_capacity` can't hold even a few states.
    CacheTooSmall,
    OutOfMemory,
};

/// Options for a lazy DFA.
pub const Config = struct {
    match_kind: core.MatchKind = .leftmost_first,
    /// Upper bound on cache memory, in bytes.
    cache_capacity: usize = 2 * (1 << 20),
    /// Give up after this many cache clears if progress is poor.
    /// null: never give up.
    minimum_cache_clear_count: ?u32 = 3,
    /// "Poor progress": fewer haystack bytes than this per cached state,
    /// since the last clear. null: give up as soon as the clear count is hit.
    minimum_bytes_per_state: ?usize = 10,
    /// If `cache_capacity` is below the minimum the DFA needs, raise it to
    /// that minimum instead of failing with `error.CacheTooSmall`.
    skip_cache_capacity_check: bool = false,
};

/// What precedes the search start; it selects the start state.
const Start = enum(u3) {
    non_word_byte,
    word_byte,
    text,
    line_lf,
    line_cr,
    custom_line_terminator,
};
const start_len = 6;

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

/// The immutable part of a lazy DFA. Safe to share between threads; each
/// thread needs its own `Cache`.
pub const LazyDFA = struct {
    nfa: *const NFA,
    config: Config,
    /// Byte → equivalence class. Refines the NFA's classes so look-around
    /// and quit bytes get classes of their own.
    classes: [256]u8,
    class_len: usize,
    /// Classes that make the search quit.
    quit_class: [256]bool,
    stride2: u5,
    start_map: [256]Start,

    /// Builds the DFA. It does not allocate; states are built later, in a
    /// `Cache`. Fails with `CacheTooSmall` when `cache_capacity` is below the
    /// minimum, unless `skip_cache_capacity_check` is set.
    pub fn init(nfa: *const NFA, config: Config) BuildError!LazyDFA {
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
            // Split word bytes from non-word bytes.
            var b: usize = 0;
            while (b < 255) : (b += 1) {
                if (utf8.isWordByte(@intCast(b)) != utf8.isWordByte(@intCast(b + 1))) bounds[b] = true;
            }
        }
        const quit_non_ascii = looks.containsWordUnicode();
        if (quit_non_ascii) mark(&bounds, 0x80, 0xFF);

        var dfa: LazyDFA = .{
            .nfa = nfa,
            .config = config,
            .classes = undefined,
            .class_len = 0,
            .quit_class = @splat(false),
            .stride2 = 0,
            .start_map = undefined,
        };
        var class: u8 = 0;
        for (0..256) |b| {
            dfa.classes[b] = class;
            if (quit_non_ascii and b >= 0x80) dfa.quit_class[class] = true;
            if (b < 255 and bounds[b]) class += 1;
        }
        dfa.class_len = @as(usize, class) + 1;
        // One extra column for end-of-input.
        dfa.stride2 = @intCast(std.math.log2_int_ceil(usize, dfa.class_len + 1));

        for (0..256) |b| {
            const byte: u8 = @intCast(b);
            dfa.start_map[b] = if (byte == '\n') .line_lf else if (byte == '\r') .line_cr else if (utf8.isWordByte(byte)) .word_byte else .non_word_byte;
        }
        if (lt != '\r' and lt != '\n') dfa.start_map[lt] = .custom_line_terminator;

        if (config.cache_capacity < dfa.minimumCacheCapacity()) {
            if (!config.skip_cache_capacity_check) return error.CacheTooSmall;
            dfa.config.cache_capacity = dfa.minimumCacheCapacity();
        }
        return dfa;
    }

    fn stride(self: *const LazyDFA) usize {
        return @as(usize, 1) << self.stride2;
    }

    fn eoiClass(self: *const LazyDFA) usize {
        return self.class_len;
    }

    /// Room for the sentinels and two more states, plus the fixed scratch
    /// space. Same accounting as Rust's `minimum_cache_capacity`.
    fn minimumCacheCapacity(self: *const LazyDFA) usize {
        const row = self.stride() * @sizeOf(u32);
        const min_states = sentinel_len + 2;
        return self.fixedMemory() + min_states * (row + stateOverhead() + header_len);
    }

    /// Memory a cache always holds: start table, sparse sets, stack and
    /// builder scratch. Charged against `cache_capacity`.
    fn fixedMemory(self: *const LazyDFA) usize {
        const n = self.nfa.states.len;
        return (2 + self.nfa.patternLen()) * start_len * @sizeOf(u32) + 6 * n * @sizeOf(StateID);
    }

    /// Makes a new cache for this DFA. Each thread needs its own. The caller
    /// must call `deinit`.
    pub fn createCache(self: *const LazyDFA, gpa: Allocator) Allocator.Error!Cache {
        return Cache.init(gpa, self);
    }

    /// The memory a cache has charged to its capacity so far.
    pub fn cacheMemoryUsage(self: *const LazyDFA, cache: *const Cache) usize {
        return self.fixedMemory() + cache.memoryUsage();
    }

    // ---- search ----------------------------------------------------------

    /// Forward search: the end of the leftmost match (leftmost-first), or the
    /// first match end seen when `input.earliest` is set.
    ///
    /// `pre`, if given, must report a literal that every match starts with
    /// (see `src/literal/`). It is used only for unanchored searches.
    pub fn searchFwd(self: *const LazyDFA, cache: *Cache, input: Input, pre: ?*const Prefilter) Error!?HalfMatch {
        std.debug.assert(!self.nfa.reverse);
        const p = if (input.anchored.isAnchored() or self.nfa.always_anchored) null else pre;
        if (p != null) cache.pre_state.begin(input.haystack, input.start());
        const hm = (try self.searchFwdImp(cache, input, p)) orelse return null;
        if (!(self.nfa.has_empty and self.nfa.utf8)) return hm;
        return self.skipSplits(cache, input, hm, true, p);
    }

    /// Reverse search with a reverse NFA: the start of the match that ends at
    /// `input.end()`, scanning backwards.
    pub fn searchRev(self: *const LazyDFA, cache: *Cache, input: Input) Error!?HalfMatch {
        std.debug.assert(self.nfa.reverse);
        const hm = (try self.searchRevImp(cache, input)) orelse return null;
        if (!(self.nfa.has_empty and self.nfa.utf8)) return hm;
        return self.skipSplits(cache, input, hm, false, null);
    }

    /// Like `searchRev`, but the scan must not go below `min_start`: if it
    /// would, it stops with `error.Quadratic`. Also `error.Quadratic` when
    /// it reaches `input.start()` without a dead state and the match it has
    /// starts after `input.start()`. `input.earliest` is ignored and empty
    /// matches are not checked for UTF-8 splits (callers only look for
    /// non-empty matches).
    ///
    /// The reverse suffix and reverse inner strategies use it to notice
    /// that they are re-scanning bytes they already scanned for an earlier
    /// literal candidate, which would make them quadratic. They then fall
    /// back to a normal search. Port of
    /// `regex-automata::meta::limited::hybrid_try_search_half_rev`.
    pub fn searchRevLimited(self: *const LazyDFA, cache: *Cache, input: Input, min_start: usize) LimitedError!?HalfMatch {
        std.debug.assert(self.nfa.reverse);
        if (input.isDone()) return null;
        const hay = input.haystack;
        cache.progress_start = input.end();
        defer cache.progress_end(input.start());

        const start_kind: Start = if (input.end() == hay.len) .text else blk: {
            const b = hay[input.end()];
            if (self.quit_class[self.classes[b]]) return error.Quit;
            break :blk self.start_map[b];
        };
        var sid = (try self.startState(cache, input.anchored, start_kind)) orelse return null;
        var mat: ?HalfMatch = null;
        if (input.start() == input.end()) {
            try self.eoiRev(cache, input, &sid, &mat);
            return mat;
        }
        const classes = &self.classes;
        var at = input.end() - 1;
        while (true) {
            const prev = sid;
            sid = cache.trans.items[(prev & offset_mask) + classes[hay[at]]];
            if (sid & tag_any != 0) {
                if (sid & tag_unknown != 0) {
                    var cur = prev;
                    sid = try self.computeNext(cache, &cur, .{ .byte = hay[at] }, at);
                }
                if (sid & tag_match != 0) {
                    mat = .{ .pattern = cache.matchPattern(sid), .offset = at + 1 };
                } else if (sid & tag_dead != 0) {
                    return mat;
                } else if (sid & tag_quit != 0) {
                    return error.Quit;
                }
            }
            if (at == input.start()) break;
            at -= 1;
            // Scanning past the previous literal candidate: re-scanning.
            if (at < min_start) return error.Quadratic;
        }
        const was_dead = sid & tag_dead != 0;
        try self.eoiRev(cache, input, &sid, &mat);
        // Alive at the start of the search, yet the match starts later: a
        // match might extend further back, so don't trust this one.
        if (mat != null and mat.?.offset > input.start() and !was_dead) return error.Quadratic;
        return mat;
    }

    fn eoiRev(self: *const LazyDFA, cache: *Cache, input: Input, sid: *u32, mat: *?HalfMatch) Error!void {
        const start = input.start();
        const unit: Unit = if (start > 0) .{ .byte = input.haystack[start - 1] } else .eoi;
        sid.* = try self.nextState(cache, sid.*, unit, start);
        if (sid.* & tag_match != 0) {
            mat.* = .{ .pattern = cache.matchPattern(sid.*), .offset = start };
        } else if (sid.* & tag_quit != 0) {
            return error.Quit;
        }
    }

    /// Like `searchFwd` without a prefilter, but when there is no match it
    /// reports where the scan stopped (the dead state, or the end of the
    /// span). The reverse inner strategy uses that to avoid re-scanning.
    /// No UTF-8 split checks (callers only look for non-empty matches).
    /// Port of `regex-automata::meta::stopat::hybrid_try_search_half_fwd`.
    pub fn searchFwdStopAt(self: *const LazyDFA, cache: *Cache, input: Input) Error!StopAt {
        std.debug.assert(!self.nfa.reverse);
        if (input.isDone()) return .{ .stop = input.start() };
        const hay = input.haystack;
        cache.progress_start = input.start();
        defer cache.progress_end(input.end());

        var at = input.start();
        const end = input.end();
        var sid = (try self.startFwd(cache, input, at, false)) orelse return .{ .stop = at };
        var mat: ?HalfMatch = null;
        const classes = &self.classes;
        while (at < end) {
            const prev = sid;
            sid = cache.trans.items[(prev & offset_mask) + classes[hay[at]]];
            if (sid & tag_any != 0) {
                if (sid & tag_unknown != 0) {
                    var cur = prev;
                    sid = try self.computeNext(cache, &cur, .{ .byte = hay[at] }, at);
                }
                if (sid & tag_match != 0) {
                    mat = .{ .pattern = cache.matchPattern(sid), .offset = at };
                    if (input.earliest) return .{ .match = mat.? };
                } else if (sid & tag_dead != 0) {
                    return if (mat) |m| .{ .match = m } else .{ .stop = at };
                } else if (sid & tag_quit != 0) {
                    return error.Quit;
                }
            }
            at += 1;
        }
        const unit: Unit = if (end < hay.len) .{ .byte = hay[end] } else .eoi;
        sid = try self.nextState(cache, sid, unit, end);
        if (sid & tag_match != 0) {
            mat = .{ .pattern = cache.matchPattern(sid), .offset = end };
        } else if (sid & tag_quit != 0) {
            return error.Quit;
        }
        return if (mat) |m| .{ .match = m } else .{ .stop = at };
    }

    /// Empty matches must not split a codepoint; re-run past the split.
    /// Same rules as `util/empty.zig`, with error propagation.
    fn skipSplits(self: *const LazyDFA, cache: *Cache, input: Input, first: HalfMatch, forward: bool, pre: ?*const Prefilter) Error!?HalfMatch {
        if (input.anchored.isAnchored()) {
            return if (input.isCharBoundary(first.offset)) first else null;
        }
        var hm = first;
        var in = input;
        while (!in.isCharBoundary(hm.offset)) {
            if (forward) {
                in.span.start += 1;
                if (in.span.start > in.span.end) return null;
                hm = (try self.searchFwdImp(cache, in, pre)) orelse return null;
            } else {
                if (in.span.end == 0 or in.span.end - 1 < in.span.start) return null;
                in.span.end -= 1;
                hm = (try self.searchRevImp(cache, in)) orelse return null;
            }
        }
        return hm;
    }

    fn searchFwdImp(self: *const LazyDFA, cache: *Cache, input: Input, pre: ?*const Prefilter) Error!?HalfMatch {
        if (input.isDone()) return null;
        const hay = input.haystack;
        cache.progress_start = input.start();
        defer cache.progress_end(input.end());

        var at = input.start();
        const end = input.end();
        if (pre) |p| if (cache.pre_state.isEffective()) {
            // Every match starts with a literal: skip to the first one.
            const sp = p.find(hay, .{ .start = at, .end = end }) orelse {
                cache.pre_state.update(end - at);
                return null;
            };
            cache.pre_state.update(sp.start - at);
            at = sp.start;
        };
        var sid = (try self.startFwd(cache, input, at, pre != null)) orelse return null;
        if (sid & tag_dead != 0) return null;

        var mat: ?HalfMatch = null;
        const classes = &self.classes;
        while (at < end) {
            const prev = sid;
            sid = cache.trans.items[(prev & offset_mask) + classes[hay[at]]];
            if (sid & tag_any != 0) {
                if (sid & tag_unknown != 0) {
                    var cur = prev;
                    sid = try self.computeNext(cache, &cur, .{ .byte = hay[at] }, at);
                }
                if (sid & tag_match != 0) {
                    mat = .{ .pattern = cache.matchPattern(sid), .offset = at };
                    if (input.earliest) return mat;
                } else if (sid & tag_dead != 0) {
                    return mat;
                } else if (sid & tag_quit != 0) {
                    return error.Quit;
                } else if (sid & tag_start != 0 and mat == null) {
                    // Back at the start with nothing in progress: no match
                    // starts before the next literal.
                    if (pre) |p| if (cache.pre_state.isEffective()) {
                        const sp = p.find(hay, .{ .start = at, .end = end }) orelse {
                            cache.pre_state.update(end - at);
                            return null;
                        };
                        cache.pre_state.update(sp.start - at);
                        if (sp.start > at) {
                            at = sp.start;
                            sid = (try self.startFwd(cache, input, at, true)) orelse return null;
                            continue;
                        }
                    };
                }
            }
            at += 1;
        }
        // The delayed match at the end: transition on the byte after the
        // span, or on end-of-input.
        const unit: Unit = if (end < hay.len) .{ .byte = hay[end] } else .eoi;
        sid = try self.nextState(cache, sid, unit, end);
        if (sid & tag_match != 0) {
            mat = .{ .pattern = cache.matchPattern(sid), .offset = end };
        } else if (sid & tag_quit != 0) {
            return error.Quit;
        }
        return mat;
    }

    fn searchRevImp(self: *const LazyDFA, cache: *Cache, input: Input) Error!?HalfMatch {
        if (input.isDone()) return null;
        const hay = input.haystack;
        cache.progress_start = input.end();
        defer cache.progress_end(input.start());

        const start_kind: Start = if (input.end() == hay.len) .text else blk: {
            const b = hay[input.end()];
            if (self.quit_class[self.classes[b]]) return error.Quit;
            break :blk self.start_map[b];
        };
        var sid = (try self.startState(cache, input.anchored, start_kind)) orelse return null;
        if (sid & tag_dead != 0) return null;

        var mat: ?HalfMatch = null;
        var at = input.end();
        const classes = &self.classes;
        while (at > input.start()) {
            at -= 1;
            const prev = sid;
            sid = cache.trans.items[(prev & offset_mask) + classes[hay[at]]];
            if (sid & tag_any != 0) {
                if (sid & tag_unknown != 0) {
                    var cur = prev;
                    sid = try self.computeNext(cache, &cur, .{ .byte = hay[at] }, at);
                }
                if (sid & tag_match != 0) {
                    mat = .{ .pattern = cache.matchPattern(sid), .offset = at + 1 };
                    if (input.earliest) return mat;
                } else if (sid & tag_dead != 0) {
                    return mat;
                } else if (sid & tag_quit != 0) {
                    return error.Quit;
                }
            }
        }
        const start = input.start();
        const unit: Unit = if (start > 0) .{ .byte = hay[start - 1] } else .eoi;
        sid = try self.nextState(cache, sid, unit, start);
        if (sid & tag_match != 0) {
            mat = .{ .pattern = cache.matchPattern(sid), .offset = start };
        } else if (sid & tag_quit != 0) {
            return error.Quit;
        }
        return mat;
    }

    fn unitClass(self: *const LazyDFA, unit: Unit) usize {
        return switch (unit) {
            .byte => |b| self.classes[b],
            .eoi => self.eoiClass(),
        };
    }

    fn nextState(self: *const LazyDFA, cache: *Cache, sid: u32, unit: Unit, at: usize) Error!u32 {
        const next = cache.trans.items[(sid & offset_mask) + self.unitClass(unit)];
        if (next & tag_unknown == 0) return next;
        var cur = sid;
        return self.computeNext(cache, &cur, unit, at);
    }

    /// Slow path: determinize the transition from `current.*` on `unit` and
    /// record it. If the cache is cleared, `current.*` is re-added and
    /// updated.
    fn computeNext(self: *const LazyDFA, cache: *Cache, current: *u32, unit: Unit, at: usize) Error!u32 {
        const class = self.unitClass(unit);
        if (unit == .byte and self.quit_class[class]) {
            const q = cache.quitID();
            cache.setTransition(current.*, class, q);
            return q;
        }
        try self.determinizeNext(cache, cache.states.items[(current.* & offset_mask) >> self.stride2], unit);
        const next = try self.addBuilderState(cache, current, at);
        cache.setTransition(current.*, class, next);
        return next;
    }

    // ---- start states ----------------------------------------------------

    /// The start state for a forward search that begins at `at`.
    fn startFwd(self: *const LazyDFA, cache: *Cache, input: Input, at: usize, tag: bool) Error!?u32 {
        const hay = input.haystack;
        const kind: Start = if (at == 0) .text else blk: {
            const b = hay[at - 1];
            // The look-behind byte decides the start state, so a quit byte
            // there makes the search quit too.
            if (self.quit_class[self.classes[b]]) return error.Quit;
            break :blk self.start_map[b];
        };
        const sid = (try self.startState(cache, input.anchored, kind)) orelse return null;
        if (!tag or input.anchored != .no or sid & (tag_dead | tag_match | tag_start) != 0) return sid;
        // Tag it so the search loop notices when it returns here. Earlier
        // transitions into the untagged ID stay valid, just untagged.
        const tagged = sid | tag_start;
        cache.starts[@backingInt(kind)] = tagged;
        const index = (sid & offset_mask) >> self.stride2;
        cache.map.getPtr(cache.states.items[index]).?.* = tagged;
        return tagged;
    }

    fn startState(self: *const LazyDFA, cache: *Cache, anchored: core.Anchored, kind: Start) Error!?u32 {
        const mode: usize, const nfa_start: StateID = switch (anchored) {
            .no => .{ 0, self.nfa.start_unanchored },
            .yes => .{ 1, self.nfa.start_anchored },
            .pattern => |pid| blk: {
                if (pid >= self.nfa.patternLen()) return null;
                break :blk .{ 2 + @as(usize, pid), self.nfa.start_pattern[pid] };
            },
        };
        const slot = mode * start_len + @backingInt(kind);
        if (cache.starts[slot] != unknown_id) return cache.starts[slot];

        var b: Builder = .{};
        self.setLookbehindFromStart(kind, &b);
        cache.set1.clear();
        try self.epsilonClosure(cache, nfa_start, b.look_have, &cache.set1);
        try self.addNfaStates(cache, &cache.set1, &b);
        try cache.serialize(&b);
        var none: u32 = unknown_id;
        const id = try self.addBuilderState(cache, &none, cache.progress_start);
        cache.starts[slot] = id;
        return id;
    }

    fn setLookbehindFromStart(self: *const LazyDFA, kind: Start, b: *Builder) void {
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

    // ---- determinization -------------------------------------------------

    /// Compute the NFA state set reached from DFA state `repr` on `unit`
    /// and leave its serialized form in `cache.buf`.
    fn determinizeNext(self: *const LazyDFA, cache: *Cache, repr: []const u8, unit: Unit) Error!void {
        const nfa = self.nfa;
        const rev = nfa.reverse;
        const st = StateView.init(repr);
        cache.set1.clear();
        cache.set2.clear();
        var it = st.nfaIDs();
        while (it.next()) |id| _ = cache.set1.insert(id);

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
                for (cache.set1.items()) |id| try self.epsilonClosure(cache, id, have, &cache.set2);
                std.mem.swap(SparseSet, &cache.set1, &cache.set2);
                cache.set2.clear();
            }
        }

        var b: Builder = .{};
        cache.pids.clearRetainingCapacity();
        const ls = nfa.look_set_any;
        const anchor_crlf = ls.contains(.start_crlf) or ls.contains(.end_crlf);
        if (ls.containsAnchorLine() and unit.isByte(nfa.look_matcher.line_terminator)) b.look_have = b.look_have.insert(.start_lf);
        if (anchor_crlf and ((rev and unit.isByte('\r')) or (!rev and unit.isByte('\n')))) b.look_have = b.look_have.insert(.start_crlf);
        if (ls.containsWord() and !unit.isWordByte()) b.look_have = b.look_have.insert(.word_start_half_ascii).insert(.word_start_half_unicode);

        for (cache.set1.items()) |id| {
            switch (nfa.states[id]) {
                .match => |pid| {
                    try cache.pids.append(cache.gpa, pid);
                    if (self.config.match_kind == .leftmost_first) break;
                },
                .byte_range => |t| switch (unit) {
                    .byte => |x| if (t.matches(x)) try self.epsilonClosure(cache, t.next, b.look_have, &cache.set2),
                    .eoi => {},
                },
                .sparse => |ts| switch (unit) {
                    .byte => |x| for (ts) |t| {
                        if (x < t.start) break;
                        if (x <= t.end) {
                            try self.epsilonClosure(cache, t.next, b.look_have, &cache.set2);
                            break;
                        }
                    },
                    .eoi => {},
                },
                else => {},
            }
        }
        if (cache.set2.len() > 0) {
            if (ls.containsWord() and unit.isWordByte()) b.from_word = true;
            if (anchor_crlf and ((rev and unit.isByte('\n')) or (!rev and unit.isByte('\r')))) b.half_crlf = true;
        }
        try self.addNfaStates(cache, &cache.set2, &b);
        try cache.serialize(&b);
    }

    fn epsilonClosure(self: *const LazyDFA, cache: *Cache, start: StateID, have: LookSet, set: *SparseSet) Error!void {
        const states = self.nfa.states;
        switch (states[start]) {
            .byte_range, .sparse, .fail, .match => {
                _ = set.insert(start);
                return;
            },
            else => {},
        }
        const stack = &cache.stack;
        std.debug.assert(stack.items.len == 0);
        try stack.append(cache.gpa, start);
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
                            try stack.append(cache.gpa, alts[i]);
                        }
                    },
                    .binary_union => |u| {
                        id = u.alt1;
                        try stack.append(cache.gpa, u.alt2);
                    },
                    .capture => |c| id = c.next,
                }
            }
        }
    }

    /// Record the states of `set` that matter for future transitions.
    /// Capture states are pure epsilons, so they are dropped.
    fn addNfaStates(self: *const LazyDFA, cache: *Cache, set: *const SparseSet, b: *Builder) Allocator.Error!void {
        cache.ids.clearRetainingCapacity();
        for (set.items()) |id| {
            switch (self.nfa.states[id]) {
                .capture => {},
                .look => |l| {
                    try cache.ids.append(cache.gpa, id);
                    b.look_need = b.look_need.insert(l.look);
                },
                else => try cache.ids.append(cache.gpa, id),
            }
        }
        // Without pending assertions, look-behind facts are irrelevant;
        // dropping them lets more states be shared.
        if (b.look_need.isEmpty()) b.look_have = .empty;
    }

    fn addBuilderState(self: *const LazyDFA, cache: *Cache, current: *u32, at: usize) Error!u32 {
        if (cache.builderIsDead()) return cache.deadID();
        if (cache.map.get(cache.buf.items)) |id| return id;
        const cost = self.stride() * @sizeOf(u32) + cache.buf.items.len + stateOverhead();
        const too_many = (cache.states.items.len + 1) << self.stride2 > offset_mask;
        if (too_many or self.fixedMemory() + cache.memoryUsage() + cost > self.config.cache_capacity) {
            try self.clearCache(cache, current, at);
        }
        return cache.addState(self, cache.buf.items);
    }

    fn clearCache(self: *const LazyDFA, cache: *Cache, current: *u32, at: usize) Error!void {
        if (self.config.minimum_cache_clear_count) |min_count| {
            if (cache.clear_count >= min_count) {
                const min_bytes = self.config.minimum_bytes_per_state orelse return error.GaveUp;
                const searched = cache.bytes_searched + absDiff(at, cache.progress_start);
                const states = cache.states.items.len - sentinel_len;
                if (searched < min_bytes * states) return error.GaveUp;
            }
        }
        // Keep the state the search is in: it must survive the clear.
        var saved: ?[]u8 = null;
        defer if (saved) |s| cache.gpa.free(s);
        if (current.* & (tag_unknown | tag_dead | tag_quit) == 0) {
            saved = try cache.gpa.dupe(u8, cache.states.items[(current.* & offset_mask) >> self.stride2]);
        }
        try cache.reset(self);
        cache.clear_count += 1;
        cache.bytes_searched = 0;
        cache.progress_start = at;
        if (saved) |s| current.* = try cache.addState(self, s);
    }

    // ---- overlapping searches -------------------------------------------

    /// Report the next match end of an overlapping search: every end of
    /// every pattern, left to right, several patterns at one end in NFA
    /// priority order. The result is in `state.mat` (null: no more). With
    /// `MatchKind.all` that is every match end (Hyperscan's block mode);
    /// with `leftmost_first` a match cuts the threads it has priority over,
    /// as in Rust. `pre` works as in `searchFwd`; its effectiveness is
    /// tracked in the cache. Port of `regex-automata::hybrid::search::
    /// find_overlapping_fwd` and `try_search_overlapping_fwd`.
    pub fn searchOverlappingFwd(self: *const LazyDFA, cache: *Cache, input: Input, state: *OverlappingState, pre: ?*const Prefilter) Error!void {
        std.debug.assert(!self.nfa.reverse);
        const p = if (input.anchored.isAnchored() or self.nfa.always_anchored) null else pre;
        if (state.id == null and p != null) cache.pre_state.begin(input.haystack, input.start());
        try self.overlappingFwdImp(cache, input, state, p);
        if (!(self.nfa.has_empty and self.nfa.utf8)) return;
        try self.skipSplitsOverlapping(cache, input, state, true, p);
    }

    /// Report the next match start of an overlapping reverse search (reverse
    /// NFA), right to left. See `searchOverlappingFwd`. Port of
    /// `find_overlapping_rev` and `try_search_overlapping_rev`.
    pub fn searchOverlappingRev(self: *const LazyDFA, cache: *Cache, input: Input, state: *OverlappingState) Error!void {
        std.debug.assert(self.nfa.reverse);
        try self.overlappingRevImp(cache, input, state);
        if (!(self.nfa.has_empty and self.nfa.utf8)) return;
        try self.skipSplitsOverlapping(cache, input, state, false, null);
    }

    /// Add every pattern that matches anywhere in `input` to `set`. Stops
    /// once every pattern is in, or after the first match when
    /// `input.earliest` is set.
    pub fn whichOverlappingMatches(self: *const LazyDFA, cache: *Cache, input: Input, set: *core.PatternSet, pre: ?*const Prefilter) Error!void {
        var state: OverlappingState = .{};
        while (true) {
            try self.searchOverlappingFwd(cache, input, &state, pre);
            const m = state.mat orelse return;
            set.insert(m.pattern);
            if (set.isFull() or input.earliest) return;
        }
    }

    /// Empty matches must not split a codepoint: keep searching past them.
    /// An anchored search ends at the first one, as in Rust.
    fn skipSplitsOverlapping(self: *const LazyDFA, cache: *Cache, input: Input, state: *OverlappingState, forward: bool, pre: ?*const Prefilter) Error!void {
        var hm = state.mat orelse return;
        if (input.anchored.isAnchored()) {
            if (!input.isCharBoundary(hm.offset)) state.mat = null;
            return;
        }
        while (!input.isCharBoundary(hm.offset)) {
            if (forward) try self.overlappingFwdImp(cache, input, state, pre) else try self.overlappingRevImp(cache, input, state);
            hm = state.mat orelse return;
        }
    }

    /// The ID saved in `state`, if the cache has not been cleared since.
    fn resumeID(cache: *const Cache, state: *const OverlappingState) Error!?u32 {
        const id = state.id orelse return null;
        // The state's row is gone: the caller must restart another way.
        if (state.clear_count != cache.clear_count) return error.GaveUp;
        return id;
    }

    /// Nothing more can match: park the search past its end.
    fn parkFwd(cache: *const Cache, input: Input, state: *OverlappingState) void {
        state.id = cache.deadID();
        state.next_match_index = null;
        state.at = input.end() + 1;
    }

    fn overlappingFwdImp(self: *const LazyDFA, cache: *Cache, input: Input, state: *OverlappingState, pre: ?*const Prefilter) Error!void {
        state.mat = null;
        if (input.isDone()) return;
        const hay = input.haystack;
        const end = input.end();
        defer state.clear_count = cache.clear_count;
        var sid: u32 = undefined;
        if (try resumeID(cache, state)) |id| {
            if (state.next_match_index) |i| {
                if (i < cache.matchLen(id)) {
                    state.next_match_index = i + 1;
                    state.mat = .{ .pattern = cache.matchPatternAt(id, i), .offset = state.at };
                    return;
                }
            }
            // Every pattern at this position is reported: move on.
            state.at += 1;
            if (state.at > end) return;
            sid = id;
        } else {
            state.at = input.start();
            if (pre) |p| if (cache.pre_state.isEffective()) {
                const sp = p.find(hay, .{ .start = state.at, .end = end }) orelse {
                    cache.pre_state.update(end - state.at);
                    parkFwd(cache, input, state);
                    return;
                };
                cache.pre_state.update(sp.start - state.at);
                state.at = sp.start;
            };
            sid = (try self.startFwd(cache, input, state.at, pre != null)) orelse {
                parkFwd(cache, input, state);
                return;
            };
            state.id = sid;
        }
        cache.progress_start = state.at;
        defer cache.progress_end(state.at);
        const classes = &self.classes;
        while (state.at < end) {
            const prev = sid;
            sid = cache.trans.items[(prev & offset_mask) + classes[hay[state.at]]];
            if (sid & tag_any != 0) {
                if (sid & tag_unknown != 0) {
                    var cur = prev;
                    sid = try self.computeNext(cache, &cur, .{ .byte = hay[state.at] }, state.at);
                }
                state.id = sid;
                if (sid & tag_start != 0) {
                    // Back at the start: nothing is in progress, so no match
                    // starts before the next literal.
                    if (pre) |p| if (cache.pre_state.isEffective()) {
                        const sp = p.find(hay, .{ .start = state.at, .end = end }) orelse {
                            cache.pre_state.update(end - state.at);
                            parkFwd(cache, input, state);
                            return;
                        };
                        cache.pre_state.update(sp.start - state.at);
                        if (sp.start > state.at) {
                            state.at = sp.start;
                            sid = (try self.startFwd(cache, input, state.at, true)) orelse {
                                parkFwd(cache, input, state);
                                return;
                            };
                            state.id = sid;
                            continue;
                        }
                    };
                } else if (sid & tag_match != 0) {
                    state.next_match_index = 1;
                    state.mat = .{ .pattern = cache.matchPatternAt(sid, 0), .offset = state.at };
                    return;
                } else if (sid & tag_dead != 0) {
                    state.next_match_index = null;
                    return;
                } else if (sid & tag_quit != 0) {
                    return error.Quit;
                }
            }
            state.at += 1;
        }
        // The delayed match at the end of the span.
        const unit: Unit = if (end < hay.len) .{ .byte = hay[end] } else .eoi;
        sid = try self.nextState(cache, sid, unit, end);
        state.id = sid;
        state.next_match_index = null;
        if (sid & tag_match != 0) {
            state.next_match_index = 1;
            state.mat = .{ .pattern = cache.matchPatternAt(sid, 0), .offset = end };
        } else if (sid & tag_quit != 0) {
            return error.Quit;
        }
    }

    fn overlappingRevImp(self: *const LazyDFA, cache: *Cache, input: Input, state: *OverlappingState) Error!void {
        state.mat = null;
        if (input.isDone()) return;
        const hay = input.haystack;
        defer state.clear_count = cache.clear_count;
        var sid: u32 = undefined;
        if (try resumeID(cache, state)) |id| {
            if (state.next_match_index) |i| {
                if (i < cache.matchLen(id)) {
                    state.next_match_index = i + 1;
                    // Matches are delayed one byte: inside the loop a match
                    // state entered on the byte at `at` matches at `at + 1`;
                    // the end-of-input one matches at `at` (the span start).
                    const off = if (state.rev_eoi) state.at else state.at + 1;
                    state.mat = .{ .pattern = cache.matchPatternAt(id, i), .offset = off };
                    return;
                }
            }
            if (state.rev_eoi) return;
            if (state.at == input.start()) {
                // Only the end-of-input transition is left.
                state.rev_eoi = true;
            } else {
                state.at -= 1;
            }
            sid = id;
        } else {
            const start_kind: Start = if (input.end() == hay.len) .text else blk: {
                const b = hay[input.end()];
                if (self.quit_class[self.classes[b]]) return error.Quit;
                break :blk self.start_map[b];
            };
            sid = (try self.startState(cache, input.anchored, start_kind)) orelse {
                state.id = cache.deadID();
                state.next_match_index = null;
                state.rev_eoi = true;
                return;
            };
            state.id = sid;
            if (input.start() == input.end()) state.rev_eoi = true else state.at = input.end() - 1;
        }
        cache.progress_start = state.at;
        defer cache.progress_end(state.at);
        const classes = &self.classes;
        while (!state.rev_eoi) {
            const prev = sid;
            sid = cache.trans.items[(prev & offset_mask) + classes[hay[state.at]]];
            if (sid & tag_any != 0) {
                if (sid & tag_unknown != 0) {
                    var cur = prev;
                    sid = try self.computeNext(cache, &cur, .{ .byte = hay[state.at] }, state.at);
                }
                state.id = sid;
                if (sid & tag_match != 0) {
                    state.next_match_index = 1;
                    state.mat = .{ .pattern = cache.matchPatternAt(sid, 0), .offset = state.at + 1 };
                    return;
                } else if (sid & tag_dead != 0) {
                    state.next_match_index = null;
                    state.rev_eoi = true;
                    return;
                } else if (sid & tag_quit != 0) {
                    return error.Quit;
                }
            }
            if (state.at == input.start()) break;
            state.at -= 1;
        }
        // The delayed match at the start of the span. `state.at` is where
        // later patterns of this match state are reported; an empty span
        // never set it.
        const start = input.start();
        state.at = start;
        const unit: Unit = if (start > 0) .{ .byte = hay[start - 1] } else .eoi;
        sid = try self.nextState(cache, sid, unit, start);
        state.rev_eoi = true;
        state.id = sid;
        state.next_match_index = null;
        if (sid & tag_match != 0) {
            state.next_match_index = 1;
            state.mat = .{ .pattern = cache.matchPatternAt(sid, 0), .offset = start };
        } else if (sid & tag_quit != 0) {
            return error.Quit;
        }
    }

    // ---- streaming hooks (src/stream/) -----------------------------------
    //
    // A stream scans input that arrives in pieces, so it runs its own byte
    // loop over the transition table and keeps one state between calls.
    // State IDs die when the cache is cleared (or when another stream uses
    // the same cache), so between calls a stream keeps the state's
    // representation and turns it back into an ID with `streamResume`.

    /// Tag bits and the offset mask of a `LazyStateID`, for stream loops.
    pub const stream_tags = struct {
        pub const any = tag_any;
        pub const unknown = tag_unknown;
        pub const dead = tag_dead;
        pub const quit = tag_quit;
        pub const match = tag_match;
        pub const mask = offset_mask;
    };

    /// The unanchored start state at the start of the text.
    pub fn streamStart(self: *const LazyDFA, cache: *Cache) Error!LazyStateID {
        // An unanchored start state always exists.
        return (try self.startState(cache, .no, .text)).?;
    }

    /// The transition from `current.*` on `byte`, when the table says it is
    /// unknown. If the cache is cleared, `current.*` is re-added and updated.
    /// `at` is the position relative to `cache.progress_start`.
    pub fn streamNext(self: *const LazyDFA, cache: *Cache, current: *LazyStateID, byte: u8, at: usize) Error!LazyStateID {
        return self.computeNext(cache, current, .{ .byte = byte }, at);
    }

    /// The transition from `sid` on end-of-input.
    pub fn streamEoi(self: *const LazyDFA, cache: *Cache, sid: LazyStateID, at: usize) Error!LazyStateID {
        return self.nextState(cache, sid, .eoi, at);
    }

    /// The representation of a live state. Valid until the cache changes.
    pub fn streamRepr(self: *const LazyDFA, cache: *const Cache, sid: LazyStateID) []const u8 {
        return cache.states.items[(sid & offset_mask) >> self.stride2];
    }

    /// The ID of the state with representation `repr`, adding it if the
    /// cache no longer has it (which may clear the cache or give up).
    pub fn streamResume(self: *const LazyDFA, cache: *Cache, repr: []const u8) Error!LazyStateID {
        if (cache.map.get(repr)) |id| return id;
        cache.buf.clearRetainingCapacity();
        try cache.buf.appendSlice(cache.gpa, repr);
        var none: u32 = unknown_id;
        return self.addBuilderState(cache, &none, cache.progress_start);
    }

    /// Pattern IDs of the matches a match state reports.
    pub fn streamMatchPatterns(self: *const LazyDFA, cache: *const Cache, sid: LazyStateID) StreamIDs {
        return .{ .bytes = StateView.init(self.streamRepr(cache, sid)).pids };
    }

    /// The NFA states of a state representation.
    pub fn streamReprNfaIDs(repr: []const u8) StreamIDs {
        return .{ .bytes = StateView.init(repr).ids };
    }

    /// An iterator over IDs packed as little-endian `u32` values in a state
    /// representation.
    pub const StreamIDs = struct {
        bytes: []const u8,
        /// Returns the next ID, or null at the end.
        pub fn next(self: *StreamIDs) ?u32 {
            if (self.bytes.len < 4) return null;
            const v = std.mem.readInt(u32, self.bytes[0..4], .little);
            self.bytes = self.bytes[4..];
            return v;
        }
    };
};

fn absDiff(a: usize, b: usize) usize {
    return if (a > b) a - b else b - a;
}

/// Approximate per-state overhead of the bookkeeping (map entry, slice).
fn stateOverhead() usize {
    return 2 * @sizeOf([]const u8) + 2 * @sizeOf(u32) + 16;
}

/// A DFA state under construction.
const Builder = struct {
    look_have: LookSet = .empty,
    look_need: LookSet = .empty,
    from_word: bool = false,
    half_crlf: bool = false,
};

// State representation (the hash-map key):
//   [0]      flags: 1 = match, 2 = from_word, 4 = half_crlf
//   [1..5]   look_have (u32 LE)
//   [5..9]   look_need (u32 LE)
//   [9..13]  number of match pattern IDs
//   pattern IDs (u32 LE each), then NFA state IDs (u32 LE each)
const header_len = 13;

const StateView = struct {
    is_match: bool,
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
            .is_match = repr[0] & 1 != 0,
            .from_word = repr[0] & 2 != 0,
            .half_crlf = repr[0] & 4 != 0,
            .look_have = .{ .bits = std.mem.readInt(u32, repr[1..5], .little) },
            .look_need = .{ .bits = std.mem.readInt(u32, repr[5..9], .little) },
            .pids = repr[header_len..pid_end],
            .ids = repr[pid_end..],
        };
    }

    const IDIter = struct {
        bytes: []const u8,
        fn next(self: *IDIter) ?u32 {
            if (self.bytes.len < 4) return null;
            const v = std.mem.readInt(u32, self.bytes[0..4], .little);
            self.bytes = self.bytes[4..];
            return v;
        }
    };

    fn nfaIDs(self: StateView) IDIter {
        return .{ .bytes = self.ids };
    }
};

/// Per-search mutable state of a lazy DFA. One per thread.
pub const Cache = struct {
    gpa: Allocator,
    /// The transition table; row i starts at i << stride2.
    trans: std.ArrayList(u32) = .empty,
    /// Serialized state of each row.
    states: std.ArrayList([]const u8) = .empty,
    map: std.StringHashMapUnmanaged(u32) = .empty,
    /// Owns the state representations.
    repr_arena: std.heap.ArenaAllocator,
    repr_bytes: usize = 0,
    /// Start states: [anchored mode][Start], modes: no, yes, then one per
    /// pattern.
    starts: []u32,
    set1: SparseSet,
    set2: SparseSet,
    stack: std.ArrayList(StateID) = .empty,
    buf: std.ArrayList(u8) = .empty,
    pids: std.ArrayList(PatternID) = .empty,
    ids: std.ArrayList(StateID) = .empty,
    clear_count: u32 = 0,
    bytes_searched: usize = 0,
    progress_start: usize = 0,
    stride2: u5,
    /// Whether the prefix prefilter still pays off in the current search
    /// (see `PrefilterState`). Per search, so it lives here.
    pre_state: PrefilterState = .{},

    fn init(gpa: Allocator, dfa: *const LazyDFA) Allocator.Error!Cache {
        const n = dfa.nfa.states.len;
        var set1 = try SparseSet.init(gpa, n);
        errdefer set1.deinit(gpa);
        var set2 = try SparseSet.init(gpa, n);
        errdefer set2.deinit(gpa);
        const starts = try gpa.alloc(u32, (2 + dfa.nfa.patternLen()) * start_len);
        errdefer gpa.free(starts);
        var c: Cache = .{
            .gpa = gpa,
            .repr_arena = .init(gpa),
            .starts = starts,
            .set1 = set1,
            .set2 = set2,
            .stride2 = dfa.stride2,
        };
        errdefer c.deinit();
        try c.reset(dfa);
        return c;
    }

    /// Frees all memory of the cache.
    pub fn deinit(self: *Cache) void {
        self.trans.deinit(self.gpa);
        self.states.deinit(self.gpa);
        self.map.deinit(self.gpa);
        self.repr_arena.deinit();
        self.gpa.free(self.starts);
        self.set1.deinit(self.gpa);
        self.set2.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.buf.deinit(self.gpa);
        self.pids.deinit(self.gpa);
        self.ids.deinit(self.gpa);
    }

    /// Forget every state; keep the allocations.
    fn reset(self: *Cache, dfa: *const LazyDFA) Allocator.Error!void {
        self.trans.clearRetainingCapacity();
        self.states.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
        _ = self.repr_arena.reset(.retain_capacity);
        self.repr_bytes = 0;
        @memset(self.starts, unknown_id);
        const s = dfa.stride();
        try self.trans.ensureTotalCapacity(self.gpa, sentinel_len * s);
        self.trans.appendNTimesAssumeCapacity(unknown_id, s);
        self.trans.appendNTimesAssumeCapacity(self.deadID(), s);
        self.trans.appendNTimesAssumeCapacity(self.quitID(), s);
        try self.states.appendNTimes(self.gpa, "", sentinel_len);
    }

    fn deadID(self: *const Cache) u32 {
        return (@as(u32, 1) << self.stride2) | tag_dead;
    }

    fn quitID(self: *const Cache) u32 {
        return (@as(u32, 2) << self.stride2) | tag_quit;
    }

    /// The memory this cache has charged to `Config.cache_capacity`, in bytes.
    pub fn memoryUsage(self: *const Cache) usize {
        return self.trans.items.len * @sizeOf(u32) + self.repr_bytes + self.states.items.len * stateOverhead();
    }

    /// How many times the cache was cleared during searches.
    pub fn clearCount(self: *const Cache) u32 {
        return self.clear_count;
    }

    fn progress_end(self: *Cache, at: usize) void {
        self.bytes_searched += absDiff(at, self.progress_start);
    }

    fn setTransition(self: *Cache, from: u32, class: usize, to: u32) void {
        self.trans.items[(from & offset_mask) + class] = to;
    }

    /// How many patterns match in match state `sid`.
    fn matchLen(self: *const Cache, sid: u32) usize {
        if (sid & tag_match == 0) return 0;
        const repr = self.states.items[(sid & offset_mask) >> self.stride2];
        return std.mem.readInt(u32, repr[9..13], .little);
    }

    /// The `i`th pattern of match state `sid`, in NFA priority order.
    fn matchPatternAt(self: *const Cache, sid: u32, i: usize) PatternID {
        const view = StateView.init(self.states.items[(sid & offset_mask) >> self.stride2]);
        return std.mem.readInt(u32, view.pids[4 * i ..][0..4], .little);
    }

    fn matchPattern(self: *const Cache, sid: u32) PatternID {
        const view = StateView.init(self.states.items[(sid & offset_mask) >> self.stride2]);
        return std.mem.readInt(u32, view.pids[0..4], .little);
    }

    fn builderIsDead(self: *const Cache) bool {
        // No NFA states and no match: nothing can happen from here.
        return self.buf.items.len == header_len and self.buf.items[0] & 1 == 0;
    }

    fn serialize(self: *Cache, b: *const Builder) Allocator.Error!void {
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

    fn addState(self: *Cache, dfa: *const LazyDFA, repr: []const u8) Allocator.Error!u32 {
        const index: u32 = @intCast(self.states.items.len);
        var id = index << self.stride2;
        if (repr[0] & 1 != 0) id |= tag_match;
        const owned = try self.repr_arena.allocator().dupe(u8, repr);
        try self.states.append(self.gpa, owned);
        try self.map.put(self.gpa, owned, id);
        try self.trans.appendNTimes(self.gpa, unknown_id, dfa.stride());
        self.repr_bytes += owned.len;
        return id;
    }
};

/// A forward and a reverse lazy DFA that together report full match spans.
pub const LazyRegex = struct {
    fwd: LazyDFA,
    rev: LazyDFA,

    /// The caches for the forward and the reverse DFA.
    pub const RegexCache = struct {
        fwd: Cache,
        rev: Cache,

        /// Frees both caches.
        pub fn deinit(self: *RegexCache) void {
            self.fwd.deinit();
            self.rev.deinit();
        }
    };

    /// `fwd_nfa` is a normal NFA; `rev_nfa` is compiled from the same
    /// patterns with `reverse = true` (captures are not needed).
    pub fn init(fwd_nfa: *const NFA, rev_nfa: *const NFA, config: Config) BuildError!LazyRegex {
        var rev_config = config;
        // The reverse scan wants the longest run back to the match start.
        rev_config.match_kind = .all;
        return .{ .fwd = try LazyDFA.init(fwd_nfa, config), .rev = try LazyDFA.init(rev_nfa, rev_config) };
    }

    /// Makes caches for both DFAs. Each thread needs its own. The caller must
    /// call `deinit`.
    pub fn createCache(self: *const LazyRegex, gpa: Allocator) Allocator.Error!RegexCache {
        var f = try self.fwd.createCache(gpa);
        errdefer f.deinit();
        return .{ .fwd = f, .rev = try self.rev.createCache(gpa) };
    }

    /// The leftmost-first match. Errors mean "ask another engine".
    pub fn search(self: *const LazyRegex, cache: *RegexCache, input: Input, pre: ?*const Prefilter) Error!?core.Match {
        const end = (try self.fwd.searchFwd(&cache.fwd, input, pre)) orelse return null;
        // An empty match at the start, or an anchored search, needs no
        // reverse scan.
        const anchored = input.anchored.isAnchored() or self.fwd.nfa.always_anchored;
        if (input.start() == end.offset or anchored) {
            return .{ .pattern = end.pattern, .span = .{ .start = input.start(), .end = end.offset } };
        }
        const rin = input.withSpan(.{ .start = input.start(), .end = end.offset })
            .withAnchored(.{ .pattern = end.pattern })
            .withEarliest(false);
        const start = (try self.rev.searchRev(&cache.rev, rin)) orelse return error.GaveUp;
        return .{ .pattern = end.pattern, .span = .{ .start = start.offset, .end = end.offset } };
    }

    /// Whether the input has a match. It stops at the first match and skips the
    /// reverse scan. Errors mean "ask another engine".
    pub fn isMatch(self: *const LazyRegex, cache: *RegexCache, input: Input, pre: ?*const Prefilter) Error!bool {
        return (try self.fwd.searchFwd(&cache.fwd, input.withEarliest(true), pre)) != null;
    }
};

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");

const TestRe = struct {
    arena: std.heap.ArenaAllocator,
    fwd: NFA,
    rev: NFA,
    re: LazyRegex,

    fn init(gpa: Allocator, pattern: []const u8, config: Config) !*TestRe {
        const t = try gpa.create(TestRe);
        t.arena = .init(gpa);
        const h = try syntax.parse(t.arena.allocator(), pattern, .{}, null);
        t.fwd = try nfa_mod.compile(gpa, &.{h}, .{});
        t.rev = try nfa_mod.compile(gpa, &.{h}, .{ .reverse = true, .which_captures = .none });
        t.re = try LazyRegex.init(&t.fwd, &t.rev, config);
        return t;
    }

    fn deinit(t: *TestRe, gpa: Allocator) void {
        t.fwd.deinit();
        t.rev.deinit();
        t.arena.deinit();
        gpa.destroy(t);
    }
};

test "lazy dfa finds spans" {
    const gpa = testing.allocator;
    const t = try TestRe.init(gpa, "[a-z]+ing\\b", .{});
    defer t.deinit(gpa);
    var cache = try t.re.createCache(gpa);
    defer cache.deinit();
    const m = (try t.re.search(&cache, Input.init("we are singing loudly"), null)).?;
    try testing.expectEqual(core.Span{ .start = 7, .end = 14 }, m.span);
    try testing.expect(try t.re.isMatch(&cache, Input.init("ping"), null));
    try testing.expect(!try t.re.isMatch(&cache, Input.init("pings"), null));
}

test "lazy dfa quits on non-ascii with unicode word boundary" {
    const gpa = testing.allocator;
    const t = try TestRe.init(gpa, "\\bx\\b", .{});
    defer t.deinit(gpa);
    var cache = try t.re.createCache(gpa);
    defer cache.deinit();
    try testing.expect(try t.re.isMatch(&cache, Input.init("a x b"), null));
    try testing.expectError(error.Quit, t.re.isMatch(&cache, Input.init("\u{e9} y"), null));
}

test "lazy dfa clears a small cache and gives up" {
    const gpa = testing.allocator;
    // (a|b)*a(a|b){12} needs ~2^13 states: far more than the cache.
    const t = try TestRe.init(gpa, "[ab]*a[ab]{12}c", .{ .cache_capacity = 64 * 1024 });
    defer t.deinit(gpa);
    var cache = try t.re.createCache(gpa);
    defer cache.deinit();
    var hay: [20000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(1);
    for (&hay) |*b| b.* = if (prng.random().boolean()) 'a' else 'b';
    try testing.expectError(error.GaveUp, t.re.isMatch(&cache, Input.init(&hay), null));
    try testing.expect(cache.fwd.clearCount() >= 3);

    // Without the give-up rule the search completes, clearing as it goes.
    const t2 = try TestRe.init(gpa, "[ab]*a[ab]{12}c", .{ .cache_capacity = 64 * 1024, .minimum_cache_clear_count = null });
    defer t2.deinit(gpa);
    var cache2 = try t2.re.createCache(gpa);
    defer cache2.deinit();
    try testing.expect(!try t2.re.isMatch(&cache2, Input.init(&hay), null));
    try testing.expect(cache2.fwd.clearCount() > 3);
    try testing.expect(t2.re.fwd.fixedMemory() + cache2.fwd.memoryUsage() <= 64 * 1024);
}

test "limited reverse search stops at the minimum start" {
    const gpa = testing.allocator;
    const t = try TestRe.init(gpa, "\\w+\\s+Holmes", .{});
    defer t.deinit(gpa);
    var cache = try t.re.createCache(gpa);
    defer cache.deinit();
    const hay = "said xyz   Holmes!";
    const in = Input.init(hay).withSpan(.{ .start = 0, .end = 17 }).withAnchored(.yes);
    // Unlimited: the start is found at "xyz".
    try testing.expectEqual(@as(?usize, 5), (try t.re.rev.searchRevLimited(&cache.rev, in, 0)).?.offset);
    try testing.expectEqual(@as(?usize, 5), (try t.re.rev.searchRev(&cache.rev, in)).?.offset);
    // The scan must pass below 8 to find it: quadratic.
    try testing.expectError(error.Quadratic, t.re.rev.searchRevLimited(&cache.rev, in, 8));
    // A dead state before the minimum is fine.
    try testing.expectEqual(@as(?HalfMatch, null), try t.re.rev.searchRevLimited(&cache.rev, in.withSpan(.{ .start = 0, .end = 16 }), 12));
    // Reaching the start of the span alive, with a later match start: the
    // match might extend further back, so the result is not trusted.
    const t2 = try TestRe.init(gpa, "(?:ab)+", .{});
    defer t2.deinit(gpa);
    var c2 = try t2.re.createCache(gpa);
    defer c2.deinit();
    const in2 = Input.init("bab").withAnchored(.yes);
    try testing.expectError(error.Quadratic, t2.re.rev.searchRevLimited(&c2.rev, in2, 0));
    try testing.expectEqual(@as(?usize, 1), (try t2.re.rev.searchRev(&c2.rev, in2)).?.offset);
    // Empty span: only the end-of-input transition.
    try testing.expectEqual(@as(?HalfMatch, null), try t2.re.rev.searchRevLimited(&c2.rev, in2.withSpan(.{ .start = 1, .end = 1 }), 0));
}

test "forward search reports where it stopped" {
    const gpa = testing.allocator;
    const t = try TestRe.init(gpa, "\\w+\\s+Holmes", .{});
    defer t.deinit(gpa);
    var cache = try t.re.createCache(gpa);
    defer cache.deinit();
    const hay = "abc Holmes abc Holm";
    const a = Input.init(hay).withAnchored(.yes);
    try testing.expectEqual(StopAt{ .match = .{ .pattern = 0, .offset = 10 } }, try t.re.fwd.searchFwdStopAt(&cache.fwd, a));
    // Dies at the '!' (index 3).
    try testing.expectEqual(StopAt{ .stop = 3 }, try t.re.fwd.searchFwdStopAt(&cache.fwd, Input.init("abc!Holmes").withAnchored(.yes)));
    // Runs to the end of the span without a match.
    try testing.expectEqual(StopAt{ .stop = hay.len }, try t.re.fwd.searchFwdStopAt(&cache.fwd, a.withSpan(.{ .start = 11, .end = hay.len })));
    try testing.expectEqual(StopAt{ .stop = 13 }, try t.re.fwd.searchFwdStopAt(&cache.fwd, a.withSpan(.{ .start = 11, .end = 13 })));
}

/// A random pattern over a tiny alphabet, so matches are frequent.
fn randomPattern(r: std.Random, buf: *std.ArrayList(u8), gpa: Allocator, depth: u32) !void {
    const atoms = [_][]const u8{ "a", "b", "c", ".", "[ab]", "[^a]", "\\w", "\\W", "^", "$", "\\b", "\\B", "(?m:^)", "(?m:$)", "\\s", "" };
    const n = r.intRangeAtMost(u32, 1, 4);
    for (0..n) |_| {
        const choice = r.uintLessThan(u32, if (depth < 3) 10 else 6);
        switch (choice) {
            0...5 => try buf.appendSlice(gpa, atoms[r.uintLessThan(usize, atoms.len)]),
            6, 7 => {
                try buf.append(gpa, '(');
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, '|');
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, ')');
            },
            else => {
                try buf.appendSlice(gpa, "(?:");
                try randomPattern(r, buf, gpa, depth + 1);
                try buf.append(gpa, ')');
                const reps = [_][]const u8{ "*", "+", "?", "{2}", "{1,3}", "*?", "+?", "??" };
                try buf.appendSlice(gpa, reps[r.uintLessThan(usize, reps.len)]);
            },
        }
    }
}

test "lazy dfa agrees with the pikevm on random patterns" {
    const gpa = testing.allocator;
    const PikeVM = @import("pikevm.zig").PikeVM;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(gpa);
    var hay: [64]u8 = undefined;
    const alphabet = "aabbc \n-";
    var checked: usize = 0;
    for (0..1500) |_| {
        pat.clearRetainingCapacity();
        try randomPattern(r, &pat, gpa, 0);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        // Haystacks are ASCII, so Unicode `\b` never makes the DFA quit.
        const h = syntax.parse(arena.allocator(), pat.items, .{}, null) catch continue;
        var fwd = try nfa_mod.compile(gpa, &.{h}, .{});
        defer fwd.deinit();
        var rev = try nfa_mod.compile(gpa, &.{h}, .{ .reverse = true, .which_captures = .none });
        defer rev.deinit();
        const re = try LazyRegex.init(&fwd, &rev, .{});
        var cache = try re.createCache(gpa);
        defer cache.deinit();
        const vm: PikeVM = .{ .nfa = &fwd, .match_kind = .leftmost_first };
        var vcache = try vm.createCache(gpa);
        defer vcache.deinit();
        for (0..8) |_| {
            const len = r.uintAtMost(usize, hay.len);
            for (hay[0..len]) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            const start = r.uintAtMost(usize, len);
            const end = r.intRangeAtMost(usize, start, len);
            var in = Input.init(hay[0..len]).withSpan(.{ .start = start, .end = end });
            if (r.uintLessThan(u32, 4) == 0) in.anchored = .yes;
            var slots: [2]?usize = .{ null, null };
            const want = vm.searchSlots(&vcache, in, &slots);
            const got = try re.search(&cache, in, null);
            checked += 1;
            if ((want == null) != (got == null) or
                (got != null and (got.?.span.start != slots[0].? or got.?.span.end != slots[1].?)))
            {
                std.debug.print("mismatch: pattern {s} haystack {f} span {d}..{d} anchored={}\n  pikevm {?d}..{?d} lazy {any}\n", .{ pat.items, std.zig.fmtString(hay[0..len]), start, end, in.anchored.isAnchored(), slots[0], slots[1], got });
                return error.Mismatch;
            }
        }
    }
    try testing.expect(checked > 5000);
}
