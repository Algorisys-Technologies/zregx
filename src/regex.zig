//! The public `Regex` type.
//!
//! A `Regex` is immutable after `compile` and safe to share between threads.
//! Searches need a `Cache` for scratch memory; use one cache per thread.

const std = @import("std");
const core = @import("core.zig");
const syntax = @import("syntax/syntax.zig");
const nfa_mod = @import("nfa/nfa.zig");
const meta_mod = @import("meta/meta.zig");

const Allocator = std.mem.Allocator;
pub const Match = core.Match;
pub const Span = core.Span;
pub const Input = core.Input;
pub const MatchKind = core.MatchKind;
pub const PatternID = core.PatternID;
pub const Diagnostic = syntax.Diagnostic;
pub const HalfMatch = core.HalfMatch;
pub const ScanMatch = meta_mod.ScanMatch;
pub const ScanAction = meta_mod.ScanAction;
pub const StartMode = meta_mod.StartMode;

/// Compile options. The flag fields act like the inline flags (`i m s U x u R`)
/// for the whole pattern; an inline flag in the pattern overrides them.
pub const Options = struct {
    /// `i`: case-insensitive matching (Unicode simple case folding).
    case_insensitive: bool = false,
    /// `m`: `^` and `$` match at line boundaries.
    multi_line: bool = false,
    /// `s`: `.` matches `\n`.
    dot_matches_new_line: bool = false,
    /// `U`: swap the meaning of `x*` and `x*?`.
    swap_greed: bool = false,
    /// `x`: ignore whitespace and allow `#` comments.
    ignore_whitespace: bool = false,
    /// `u`: Unicode-aware classes, `.`, `\b` and case folding.
    unicode: bool = true,
    /// `R`: `^`, `$` and `.` treat `\r\n` as a line terminator.
    crlf: bool = false,
    /// Every match must be valid UTF-8. Turn off to match arbitrary bytes
    /// with `(?-u)` classes.
    utf8: bool = true,
    /// The line terminator for `(?m:^)`, `(?m:$)` and `.`.
    line_terminator: u8 = '\n',
    match_kind: MatchKind = .leftmost_first,
    nest_limit: u32 = 250,
    /// Approximate limit on compiled program memory.
    size_limit: ?usize = 10 * (1 << 20),
    /// Filled in with the error position when compilation fails.
    diagnostic: ?*Diagnostic = null,
};

/// Why `Regex.compile` failed.
pub const CompileError = error{
    /// The pattern is not valid; see `Options.diagnostic`.
    InvalidPattern,
    /// The compiled program would exceed `Options.size_limit`.
    PatternTooBig,
    OutOfMemory,
};

/// A compiled regex: one or more patterns behind the meta engine. Immutable
/// after `compile`, so one `Regex` can be shared by many threads; each
/// thread searches with its own `Cache`. All searches run in O(m · n) time.
pub const Regex = struct {
    gpa: Allocator,
    meta: *meta_mod.Meta,
    /// The forward NFA (owned by `meta`): pattern and group metadata.
    nfa: *const nfa_mod.NFA,
    utf8: bool,

    /// Compile one pattern.
    pub fn compile(gpa: Allocator, pattern: []const u8, opts: Options) CompileError!Regex {
        return compileMany(gpa, &.{pattern}, opts);
    }

    /// Compile several patterns into one regex. Matches report which
    /// pattern matched; the first pattern is 0.
    pub fn compileMany(gpa: Allocator, patterns: []const []const u8, opts: Options) CompileError!Regex {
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
        const meta = meta_mod.Meta.create(gpa, hirs, .{
            .match_kind = opts.match_kind,
            .utf8 = opts.utf8,
            .line_terminator = opts.line_terminator,
            .nfa_size_limit = opts.size_limit,
        }) catch |e| switch (e) {
            error.NfaTooBig, error.TooManyPatterns => {
                if (opts.diagnostic) |d| d.* = .{ .kind = .nfa_too_big, .span = .{ .start = 0, .end = 0 } };
                return error.PatternTooBig;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return .{ .gpa = gpa, .meta = meta, .nfa = &meta.nfa, .utf8 = opts.utf8 };
    }

    /// Free the regex. Caches and captures made from it must not be used after.
    pub fn deinit(self: *Regex) void {
        self.meta.destroy();
    }

    /// Make the scratch memory searches need. One cache per thread; a warm
    /// cache makes searches allocation-free.
    pub fn createCache(self: *const Regex, gpa: Allocator) Allocator.Error!Cache {
        return .{ .meta = try self.meta.createCache(gpa) };
    }

    /// Allocate a `Captures` sized for this regex.
    pub fn createCaptures(self: *const Regex, gpa: Allocator) Allocator.Error!Captures {
        const slots = try gpa.alloc(?usize, self.nfa.group_info.slot_len);
        @memset(slots, null);
        return .{ .gpa = gpa, .slots = slots, .pattern = null, .group_info = &self.nfa.group_info };
    }

    /// How many patterns the regex was compiled from.
    pub fn patternLen(self: *const Regex) usize {
        return self.nfa.patternLen();
    }

    /// Number of groups in `pid`, including the implicit group 0.
    pub fn groupLen(self: *const Regex, pid: PatternID) usize {
        return self.nfa.group_info.group_len[pid];
    }

    /// The name of each group of pattern `pid`; null for unnamed groups.
    pub fn groupNames(self: *const Regex, pid: PatternID) []const ?[]const u8 {
        return self.nfa.group_info.names[pid];
    }

    /// Whether the regex matches anywhere in `haystack`. The cheapest search:
    /// it stops at the first match end it sees and finds no match bounds.
    pub fn isMatch(self: *const Regex, cache: *Cache, haystack: []const u8) bool {
        return self.isMatchInput(cache, Input.init(haystack));
    }

    /// `isMatch` over an `Input`: a sub-span, anchoring or a single pattern.
    pub fn isMatchInput(self: *const Regex, cache: *Cache, input: Input) bool {
        return self.meta.isMatch(&cache.meta, input);
    }

    /// The leftmost match.
    pub fn find(self: *const Regex, cache: *Cache, haystack: []const u8) ?Match {
        return self.search(cache, Input.init(haystack));
    }

    /// The first match in `input.span`, honoring `input.anchored` and
    /// `input.earliest`.
    pub fn search(self: *const Regex, cache: *Cache, input: Input) ?Match {
        return self.meta.search(&cache.meta, input);
    }

    /// Fill `caps` with the leftmost match and its groups. Returns false
    /// (and clears `caps`) if there is no match.
    pub fn captures(self: *const Regex, cache: *Cache, haystack: []const u8, caps: *Captures) bool {
        return self.searchCaptures(cache, Input.init(haystack), caps);
    }

    /// `captures` over an `Input`. Returns false (and clears `caps`) if
    /// nothing matches.
    pub fn searchCaptures(self: *const Regex, cache: *Cache, input: Input, caps: *Captures) bool {
        @memset(caps.slots, null);
        caps.pattern = self.meta.searchSlots(&cache.meta, input, caps.slots);
        return caps.pattern != null;
    }

    /// Which patterns match anywhere in `input`. With `MatchKind.all` this
    /// finds every pattern; with leftmost-first it stops at the first.
    pub fn whichMatches(self: *const Regex, cache: *Cache, input: Input, set: *core.PatternSet) void {
        self.meta.whichOverlappingMatches(&cache.meta, input, set);
    }

    // ---- overlapping and per-pattern searches -----------------------------

    /// Iterate over every match end in `input`, Hyperscan style: each end
    /// of each pattern, left to right, several patterns at one end in
    /// pattern priority order. Ends only, so the scan is one linear pass;
    /// `OverlappingEndIter.start` finds a start when one is needed.
    ///
    /// With `MatchKind.all` (as `RegexSet` uses) every end of every match
    /// is reported. With `leftmost_first`, a match cuts the alternatives
    /// it is preferred over, as in Rust: `a+` on `aaa` still reports every
    /// end, but `(abc)+` stops looking for new matches after its first.
    pub fn overlappingEnds(self: *const Regex, cache: *Cache, input: Input) OverlappingEndIter {
        return .{ .re = self, .cache = cache, .input = input };
    }

    /// Iterate over every overlapping match span: for each end (as in
    /// `overlappingEnds`) every start, right to left. `.*` on `zz` gives
    /// [0,0] [1,1] [0,1] [2,2] [1,2] [0,2]. This is the overlapping search
    /// of Rust's test suite; it is quadratic in the worst case, since
    /// every substring can be a match.
    pub fn overlappingIter(self: *const Regex, cache: *Cache, input: Input) OverlappingIter {
        return .{ .re = self, .cache = cache, .input = input };
    }

    /// Report every match end in `input` to `callback(context, match)`
    /// until it returns `.stop`, like a Hyperscan block-mode scan. With
    /// `start_mode = .leftmost` each match also carries its leftmost start
    /// (Hyperscan's `HS_FLAG_SOM_LEFTMOST`). Returns true if the callback
    /// stopped the scan. Matches come in `overlappingEnds` order.
    pub fn scan(self: *const Regex, cache: *Cache, input: Input, start_mode: StartMode, context: anytype, comptime callback: fn (@TypeOf(context), ScanMatch) ScanAction) bool {
        return self.meta.scan(&cache.meta, input, start_mode, context, callback);
    }

    /// For each pattern, its leftmost-first match as if it had been
    /// compiled alone: `out[pid]`, null if it does not match. `out.len`
    /// must be at least `patternLen()`. One reverse scan finds every
    /// pattern's leftmost start, so this beats one search per pattern.
    pub fn findEachPattern(self: *const Regex, cache: *Cache, input: Input, out: []?Match) void {
        std.debug.assert(out.len >= self.patternLen());
        self.meta.searchEachPattern(&cache.meta, input, out[0..self.patternLen()]);
    }

    /// The leftmost-first match of pattern `pid` alone, or null.
    pub fn findPattern(self: *const Regex, cache: *Cache, input: Input, pid: PatternID) ?Match {
        return self.meta.searchPattern(&cache.meta, input, pid);
    }

    /// Fill `caps` with the leftmost-first match of pattern `pid` alone
    /// and its groups. Returns false (and clears `caps`) if it does not
    /// match.
    pub fn capturesPattern(self: *const Regex, cache: *Cache, input: Input, pid: PatternID, caps: *Captures) bool {
        caps.pattern = if (self.meta.searchPatternSlots(&cache.meta, input, pid, caps.slots)) pid else null;
        return caps.pattern != null;
    }

    /// Iterate over successive non-overlapping matches.
    pub fn findIter(self: *const Regex, cache: *Cache, haystack: []const u8) FindIter {
        return .{ .re = self, .cache = cache, .input = Input.init(haystack) };
    }

    /// `findIter` over an `Input`: iterate within `input.span` only.
    pub fn findIterInput(self: *const Regex, cache: *Cache, input: Input) FindIter {
        return .{ .re = self, .cache = cache, .input = input };
    }

    /// Iterate over successive non-overlapping matches with groups. Each
    /// `next` overwrites `caps`.
    pub fn capturesIter(self: *const Regex, cache: *Cache, haystack: []const u8, caps: *Captures) CapturesIter {
        return .{ .re = self, .cache = cache, .input = Input.init(haystack), .caps = caps };
    }

    /// `capturesIter` over an `Input`.
    pub fn capturesIterInput(self: *const Regex, cache: *Cache, input: Input, caps: *Captures) CapturesIter {
        return .{ .re = self, .cache = cache, .input = input, .caps = caps };
    }

    /// Replace the first match. See `replaceAll` for the replacement syntax.
    pub fn replace(self: *const Regex, gpa: Allocator, cache: *Cache, haystack: []const u8, replacement: []const u8) Allocator.Error![]u8 {
        return self.replaceN(gpa, cache, haystack, replacement, 1);
    }

    /// Replace every match. In `replacement`, `$1` / `${1}` insert group 1,
    /// `$name` / `${name}` insert a named group and `$$` inserts `$`. A
    /// group that did not take part in the match inserts nothing.
    pub fn replaceAll(self: *const Regex, gpa: Allocator, cache: *Cache, haystack: []const u8, replacement: []const u8) Allocator.Error![]u8 {
        return self.replaceN(gpa, cache, haystack, replacement, 0);
    }

    /// Replace at most `limit` matches; 0 means all.
    pub fn replaceN(self: *const Regex, gpa: Allocator, cache: *Cache, haystack: []const u8, replacement: []const u8, limit: usize) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var caps = try self.createCaptures(gpa);
        defer caps.deinit();
        var it = self.capturesIter(cache, haystack, &caps);
        var last: usize = 0;
        var n: usize = 0;
        while (it.next()) {
            const m = caps.get(0).?;
            try out.appendSlice(gpa, haystack[last..m.start]);
            try caps.interpolate(gpa, haystack, replacement, &out);
            last = m.end;
            n += 1;
            if (limit != 0 and n >= limit) break;
        }
        try out.appendSlice(gpa, haystack[last..]);
        return out.toOwnedSlice(gpa);
    }

    /// Iterate over the pieces of `haystack` between matches.
    pub fn split(self: *const Regex, cache: *Cache, haystack: []const u8) SplitIter {
        return .{ .finder = self.findIter(cache, haystack), .last = 0, .limit = 0 };
    }

    /// Like `split`, but at most `limit` pieces; the last holds the rest.
    pub fn splitN(self: *const Regex, cache: *Cache, haystack: []const u8, limit: usize) SplitIter {
        return .{ .finder = self.findIter(cache, haystack), .last = 0, .limit = limit };
    }
};

/// Scratch memory for searches. Not thread-safe: one per thread.
pub const Cache = struct {
    meta: meta_mod.Cache,

    /// Free the cache's memory.
    pub fn deinit(self: *Cache) void {
        self.meta.deinit();
    }
};

/// Match positions of every group of one match.
pub const Captures = struct {
    gpa: Allocator,
    slots: []?usize,
    pattern: ?PatternID,
    group_info: *const nfa_mod.GroupInfo,

    /// Free the slots.
    pub fn deinit(self: *Captures) void {
        self.gpa.free(self.slots);
    }

    /// Whether the last search that filled these captures found a match.
    pub fn isMatch(self: *const Captures) bool {
        return self.pattern != null;
    }

    /// Number of groups of the matched pattern, including group 0.
    pub fn groupLen(self: *const Captures) usize {
        const pid = self.pattern orelse return 0;
        return self.group_info.group_len[pid];
    }

    /// The span of group `index`; null if it did not participate.
    pub fn get(self: *const Captures, index: usize) ?Span {
        const pid = self.pattern orelse return null;
        const s = self.group_info.slot(pid, @intCast(index), false) orelse return null;
        const start = self.slots[s] orelse return null;
        const end = self.slots[s + 1] orelse return null;
        return .{ .start = start, .end = end };
    }

    /// The span of the group named `group_name`; null if there is no such
    /// group or it did not participate.
    pub fn name(self: *const Captures, group_name: []const u8) ?Span {
        const pid = self.pattern orelse return null;
        const idx = self.group_info.groupIndex(pid, group_name) orelse return null;
        return self.get(idx);
    }

    /// Expand `$ref` references in `replacement` into `out`.
    pub fn interpolate(self: *const Captures, gpa: Allocator, haystack: []const u8, replacement: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
        var i: usize = 0;
        while (i < replacement.len) {
            const dollar = std.mem.indexOfScalarPos(u8, replacement, i, '$') orelse {
                try out.appendSlice(gpa, replacement[i..]);
                return;
            };
            try out.appendSlice(gpa, replacement[i..dollar]);
            i = dollar + 1;
            if (i < replacement.len and replacement[i] == '$') {
                try out.append(gpa, '$');
                i += 1;
                continue;
            }
            // `${name}` or `$name`. A bare name is as long as possible, so
            // `$1a` is the group named `1a`; use `${1}a` to disambiguate.
            var ref: []const u8 = undefined;
            if (i < replacement.len and replacement[i] == '{') {
                const close = std.mem.indexOfScalarPos(u8, replacement, i + 1, '}') orelse {
                    try out.append(gpa, '$');
                    continue;
                };
                ref = replacement[i + 1 .. close];
                i = close + 1;
            } else {
                const start = i;
                while (i < replacement.len and (std.ascii.isAlphanumeric(replacement[i]) or replacement[i] == '_')) i += 1;
                if (i == start) {
                    try out.append(gpa, '$');
                    continue;
                }
                ref = replacement[start..i];
            }
            const span = if (std.fmt.parseInt(usize, ref, 10)) |idx| self.get(idx) else |_| self.name(ref);
            if (span) |s| try out.appendSlice(gpa, haystack[s.start..s.end]);
        }
    }
};

/// Advances past empty matches so iteration always makes progress, and
/// never reports an empty match right where the previous match ended.
/// Same rules as `regex-automata::util::iter::Searcher`.
pub const FindIter = struct {
    re: *const Regex,
    cache: *Cache,
    input: Input,
    last_match_end: ?usize = null,

    /// The next match, or null when there are no more.
    pub fn next(self: *FindIter) ?Match {
        if (self.input.span.start > self.input.span.end) return null;
        var m = self.re.search(self.cache, self.input) orelse return null;
        if (m.isEmpty() and self.last_match_end == m.end()) {
            if (self.input.span.start >= self.input.span.end) return null;
            self.input.span.start += 1;
            m = self.re.search(self.cache, self.input) orelse return null;
        }
        self.input.span.start = m.end();
        self.last_match_end = m.end();
        return m;
    }
};

/// See `Regex.capturesIter`. Each `next` overwrites the captures.
pub const CapturesIter = struct {
    re: *const Regex,
    cache: *Cache,
    input: Input,
    caps: *Captures,
    last_match_end: ?usize = null,

    /// Fills the captures given to `capturesIter`; false when done.
    pub fn next(self: *CapturesIter) bool {
        if (self.input.span.start > self.input.span.end) return false;
        if (!self.re.searchCaptures(self.cache, self.input, self.caps)) return false;
        var m = self.caps.get(0).?;
        if (m.isEmpty() and self.last_match_end == m.end) {
            if (self.input.span.start >= self.input.span.end) {
                self.caps.pattern = null;
                return false;
            }
            self.input.span.start += 1;
            if (!self.re.searchCaptures(self.cache, self.input, self.caps)) return false;
            m = self.caps.get(0).?;
        }
        self.input.span.start = m.end;
        self.last_match_end = m.end;
        return true;
    }
};

/// See `Regex.overlappingEnds`. Do not use the cache for other searches
/// while iterating.
pub const OverlappingEndIter = struct {
    re: *const Regex,
    cache: *Cache,
    input: Input,
    state: meta_mod.OverlappingState = .{},

    /// The next match end, or null when there are no more.
    pub fn next(self: *OverlappingEndIter) ?HalfMatch {
        return self.re.meta.searchOverlapping(&self.cache.meta, self.input, &self.state);
    }

    /// The leftmost start of a match of `hm.pattern` ending at
    /// `hm.offset`; `hm` must be the last value `next` returned. Costs a
    /// reverse scan, except with `MatchKind.all` when the NFA fallback
    /// already knows it.
    pub fn start(self: *OverlappingEndIter, hm: HalfMatch) usize {
        return self.re.meta.overlappingStart(&self.cache.meta, self.input, hm, &self.state);
    }
};

/// See `Regex.overlappingIter`. Do not use the cache for other searches
/// while iterating.
pub const OverlappingIter = struct {
    re: *const Regex,
    cache: *Cache,
    input: Input,
    state: meta_mod.OverlappingSpanState = .{},

    /// The next match span, or null when there are no more.
    pub fn next(self: *OverlappingIter) ?Match {
        return self.re.meta.searchOverlappingSpan(&self.cache.meta, self.input, &self.state);
    }
};

/// See `Regex.split`: the pieces of the haystack between matches.
pub const SplitIter = struct {
    finder: FindIter,
    last: usize,
    limit: usize,
    count: usize = 0,
    done: bool = false,

    /// The next piece, or null when the haystack is used up.
    pub fn next(self: *SplitIter) ?[]const u8 {
        if (self.done) return null;
        const h = self.finder.input.haystack;
        self.count += 1;
        if (self.limit != 0 and self.count >= self.limit) {
            self.done = true;
            return h[self.last..];
        }
        const m = self.finder.next() orelse {
            self.done = true;
            return h[self.last..];
        };
        const piece = h[self.last..m.start()];
        self.last = m.end();
        return piece;
    }
};

/// Escape every meta character so `text` matches literally.
pub fn escape(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (text) |b| {
        if (b < 0x80 and syntax.parser.isMetaCharacter(b)) try out.append(gpa, '\\');
        try out.append(gpa, b);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "regex api" {
    const gpa = testing.allocator;
    var re = try Regex.compile(gpa, "(?P<y>\\d{4})-(?P<m>\\d{2})", .{});
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();

    try testing.expect(re.isMatch(&cache, "on 2024-05"));
    try testing.expect(!re.isMatch(&cache, "nope"));
    const m = re.find(&cache, "on 2024-05 and 1999-12").?;
    try testing.expectEqual(@as(usize, 3), m.start());
    try testing.expectEqual(@as(usize, 10), m.end());

    var caps = try re.createCaptures(gpa);
    defer caps.deinit();
    try testing.expect(re.captures(&cache, "x 2024-05", &caps));
    try testing.expectEqual(Span{ .start = 2, .end = 6 }, caps.name("y").?);

    var it = re.findIter(&cache, "2024-05 1999-12");
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 2), count);

    const replaced = try re.replaceAll(gpa, &cache, "2024-05 1999-12", "$m/$y");
    defer gpa.free(replaced);
    try testing.expectEqualStrings("05/2024 12/1999", replaced);

    var re2 = try Regex.compile(gpa, ",\\s*", .{});
    defer re2.deinit();
    var c2 = try re2.createCache(gpa);
    defer c2.deinit();
    var sp = re2.split(&c2, "a, b,c");
    try testing.expectEqualStrings("a", sp.next().?);
    try testing.expectEqualStrings("b", sp.next().?);
    try testing.expectEqualStrings("c", sp.next().?);
    try testing.expect(sp.next() == null);

    const esc = try escape(gpa, "a.b*c");
    defer gpa.free(esc);
    try testing.expectEqualStrings("a\\.b\\*c", esc);

    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, Regex.compile(gpa, "a(b", .{ .diagnostic = &d }));
    try testing.expectEqual(syntax.ErrorKind.group_unclosed, d.kind);
}

test "empty matches do not split codepoints" {
    const gpa = testing.allocator;
    var re = try Regex.compile(gpa, "", .{});
    defer re.deinit();
    var cache = try re.createCache(gpa);
    defer cache.deinit();
    var it = re.findIter(&cache, "\u{2603}");
    try testing.expectEqual(@as(usize, 0), it.next().?.start());
    try testing.expectEqual(@as(usize, 3), it.next().?.start());
    try testing.expect(it.next() == null);
}
