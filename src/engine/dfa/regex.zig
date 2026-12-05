//! A forward and a reverse full DFA that together report match spans.
//!
//! The forward DFA finds where the leftmost match ends; the reverse DFA,
//! run backwards and anchored from that end, finds where it starts. No
//! cache and no allocation per search: a `Regex` is just two tables.
//!
//! Port of `regex-automata::dfa::regex` (MIT/Apache-2.0). Like Rust's, it
//! does not report capture groups.

const std = @import("std");
const core = @import("../../core.zig");
const dfa = @import("dfa.zig");
const syntax = @import("../../syntax/syntax.zig");
const nfa_mod = @import("../../nfa/nfa.zig");
const DenseDFA = @import("dense.zig").DenseDFA;
const SparseDFA = @import("sparse.zig").SparseDFA;
const dsearch = @import("search.zig");

const Allocator = std.mem.Allocator;
const Input = core.Input;
const Match = core.Match;
const SearchError = dfa.SearchError;

/// A regex whose halves have the same representation `A`.
pub fn Regex(comptime A: type) type {
    return RegexOf(A, A);
}

/// A regex over dense DFAs: fastest search, one table row per state.
pub const DenseRegex = Regex(DenseDFA);
/// A regex over sparse DFAs: smaller, a little slower to search.
pub const SparseRegex = Regex(SparseDFA);

/// Why `buildDense` failed.
pub const BuildError = dfa.BuildError || error{
    /// The pattern is not valid; see `Options.diagnostic`.
    InvalidPattern,
    /// The NFA would exceed `Options.size_limit`.
    PatternTooBig,
};

/// A regex over full-DFA representations: `F` forward, `R` reverse (dense,
/// sparse or comptime; see search.zig for what they must provide).
pub fn RegexOf(comptime F: type, comptime R: type) type {
    return struct {
        const Self = @This();

        /// Forward DFA, unanchored and anchored starts.
        fwd: F,
        /// Reverse DFA, anchored starts only, `MatchKind.all`.
        rev: R,

        /// Free the DFAs (nothing to do for one loaded from bytes or comptime).
        pub fn deinit(self: *Self) void {
            if (@hasDecl(F, "deinit")) self.fwd.deinit();
            if (@hasDecl(R, "deinit")) self.rev.deinit();
        }

        /// The leftmost-first match in `input`, or null. `error.Quit`
        /// means the DFA can't decide (Unicode `\b` next to non-ASCII);
        /// use another engine.
        pub fn search(self: *const Self, input: Input) SearchError!?Match {
            const end = (try dsearch.findFwd(&self.fwd, input)) orelse return null;
            // An empty match at the start, or an anchored search, needs no
            // reverse scan.
            const anchored = input.anchored.isAnchored() or self.fwd.getFlags().always_anchored;
            if (input.start() == end.offset or anchored) {
                return .{ .pattern = end.pattern, .span = .{ .start = input.start(), .end = end.offset } };
            }
            const ra: core.Anchored = if (self.rev.getFlags().starts_for_each_pattern) .{ .pattern = end.pattern } else .yes;
            const rin = input.withSpan(.{ .start = input.start(), .end = end.offset })
                .withAnchored(ra)
                .withEarliest(false);
            // The reverse DFA always finds a start for a real match; a
            // deserialized pair that disagrees gives no match rather than
            // a crash.
            const start = (try dsearch.findRev(&self.rev, rin)) orelse return null;
            return .{ .pattern = end.pattern, .span = .{ .start = start.offset, .end = end.offset } };
        }

        /// The leftmost-first match in `haystack`, or null.
        pub fn find(self: *const Self, haystack: []const u8) SearchError!?Match {
            return self.search(Input.init(haystack));
        }

        /// Whether `haystack` contains a match. Stops at the first match end.
        pub fn isMatch(self: *const Self, haystack: []const u8) SearchError!bool {
            return self.isMatchInput(Input.init(haystack));
        }

        /// `isMatch` over an `Input`.
        pub fn isMatchInput(self: *const Self, input: Input) SearchError!bool {
            return (try dsearch.findFwd(&self.fwd, input.withEarliest(true))) != null;
        }

        /// Patterns that match anywhere (needs `MatchKind.all`).
        pub fn whichOverlapping(self: *const Self, input: Input, set: *core.PatternSet) SearchError!void {
            return dsearch.whichOverlapping(&self.fwd, input, set);
        }

        /// How many patterns the regex was built from.
        pub fn patternLen(self: *const Self) usize {
            return self.fwd.patternLen();
        }

        /// Successive non-overlapping matches.
        pub fn findIter(self: *const Self, haystack: []const u8) Iterator {
            return .{ .re = self, .input = Input.init(haystack) };
        }

        /// See `findIter`.
        pub const Iterator = struct {
            re: *const Self,
            input: Input,
            last_end: ?usize = null,

            /// The next match. Never reports an empty match where the
            /// previous one ended.
            pub fn next(it: *Iterator) SearchError!?Match {
                if (it.input.span.start > it.input.span.end) return null;
                var m = (try it.re.search(it.input)) orelse return null;
                if (m.span.isEmpty() and it.last_end == m.span.end) {
                    if (it.input.span.start >= it.input.span.end) return null;
                    it.input.span.start += 1;
                    m = (try it.re.search(it.input)) orelse return null;
                }
                it.input.span.start = m.span.end;
                it.last_end = m.span.end;
                return m;
            }
        };

        /// Bytes `writeTo` needs: a small header and both DFAs, each
        /// aligned.
        pub fn writeLen(self: *const Self) usize {
            return regex_header_len + alignUp(self.fwd.writeLen()) + alignUp(self.rev.writeLen());
        }

        /// Serialize into `buf` (at least `writeLen` bytes, aligned to
        /// `serialize_alignment`). Returns the bytes written.
        pub fn writeTo(self: *const Self, buf: []u8) usize {
            const len = self.writeLen();
            std.debug.assert(buf.len >= len);
            @memset(buf[0..len], 0);
            @memcpy(buf[0..8], &regex_magic);
            const fl = alignUp(self.fwd.writeLen());
            std.mem.writeInt(u32, buf[8..12], @intCast(fl), native);
            std.mem.writeInt(u32, buf[12..16], @intCast(len), native);
            _ = self.fwd.writeTo(buf[regex_header_len..]);
            _ = self.rev.writeTo(buf[regex_header_len + fl ..]);
            return len;
        }

        /// Serialize both DFAs (native byte order) to one aligned buffer.
        pub fn toBytes(self: *const Self, gpa: Allocator) Allocator.Error![]align(dfa.serialize_alignment) u8 {
            const buf = try gpa.alignedAlloc(u8, .fromByteUnits(dfa.serialize_alignment), self.writeLen());
            _ = self.writeTo(buf);
            return buf;
        }
    };
}

/// The forward and reverse halves of a serialized regex, after checking
/// the regex header. Each half still needs its DFA's `fromBytes`.
pub fn splitBytes(bytes: []align(dfa.serialize_alignment) const u8) dfa.DeserializeError![2][]align(dfa.serialize_alignment) const u8 {
    const o = try splitOffsets(bytes);
    const fwd: []align(dfa.serialize_alignment) const u8 = @alignCast(bytes[o[0]..o[1]]);
    const rev: []align(dfa.serialize_alignment) const u8 = @alignCast(bytes[o[1]..o[2]]);
    return .{ fwd, rev };
}

/// Where the halves of a serialized regex are: forward is `[o[0], o[1])`,
/// reverse is `[o[1], o[2])`. Both start at aligned offsets.
pub fn splitOffsets(bytes: []const u8) dfa.DeserializeError![3]usize {
    if (bytes.len < regex_header_len) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..8], &regex_magic)) return error.BadMagic;
    const fl = std.mem.readInt(u32, bytes[8..12], native);
    const total = std.mem.readInt(u32, bytes[12..16], native);
    if (fl % dfa.serialize_alignment != 0 or total < regex_header_len or fl > total - regex_header_len) return error.Invalid;
    if (bytes.len < total) return error.Truncated;
    return .{ regex_header_len, regex_header_len + fl, total };
}

/// First bytes of a serialized regex (both DFAs).
pub const regex_magic = "ZRXREGEX".*;
pub const regex_header_len = 16;
const native = @import("builtin").cpu.arch.endian();

fn alignUp(n: usize) usize {
    return std.mem.alignForward(usize, n, dfa.serialize_alignment);
}

/// Load a dense regex from serialized bytes without copying (see
/// `DenseDFA.fromBytes`). The result borrows `bytes`.
pub fn denseFromBytes(bytes: []align(dfa.serialize_alignment) const u8) dfa.DeserializeError!DenseRegex {
    const halves = try splitBytes(bytes);
    return checkPair(DenseRegex, .{ .fwd = try DenseDFA.fromBytes(halves[0]), .rev = try DenseDFA.fromBytes(halves[1]) });
}

/// Load a sparse regex from serialized bytes without copying. `scratch`
/// is only used while validating.
pub fn sparseFromBytes(scratch: Allocator, bytes: []align(dfa.serialize_alignment) const u8) (dfa.DeserializeError || Allocator.Error)!SparseRegex {
    const halves = try splitBytes(bytes);
    return checkPair(SparseRegex, .{ .fwd = try SparseDFA.fromBytes(scratch, halves[0]), .rev = try SparseDFA.fromBytes(scratch, halves[1]) });
}

/// The halves must fit together: a forward and a reverse DFA for the same
/// number of patterns.
fn checkPair(comptime R: type, re: R) dfa.DeserializeError!R {
    if (re.fwd.getFlags().reverse or !re.rev.getFlags().reverse) return error.Invalid;
    if (re.fwd.patternLen() != re.rev.patternLen()) return error.Invalid;
    return re;
}

/// How to build a DFA regex.
pub const Options = struct {
    syntax: syntax.Config = .{},
    match_kind: core.MatchKind = .leftmost_first,
    /// Limit on each NFA's memory (see `nfa.Config.size_limit`).
    nfa_size_limit: ?usize = 10 << 20,
    /// Filled in with the error position when a pattern is invalid.
    diagnostic: ?*syntax.Diagnostic = null,
    /// DFA settings (minimization, size limits, quit bytes). Its match
    /// kind and start kinds are set per DFA from `match_kind` and the
    /// DFA's role.
    dfa: dfa.Config = .{},
};

/// Compile `patterns` into a dense regex: parse, build forward and reverse
/// NFAs, determinize both (and minimize, if `opts.dfa.minimize`).
pub fn buildDense(gpa: Allocator, patterns: []const []const u8, opts: Options) BuildError!DenseRegex {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const hirs = try arena.allocator().alloc(syntax.Hir, patterns.len);
    for (patterns, 0..) |p, i| {
        hirs[i] = syntax.parse(arena.allocator(), p, opts.syntax, opts.diagnostic) catch |e| switch (e) {
            error.Syntax => {
                if (opts.diagnostic) |d| d.pattern_index = i;
                return error.InvalidPattern;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    const nc: nfa_mod.Config = .{ .utf8 = opts.syntax.utf8, .line_terminator = opts.syntax.line_terminator, .size_limit = opts.nfa_size_limit };
    return buildDenseFromHirs(gpa, hirs, nc, opts.match_kind, opts.dfa);
}

/// Like `buildDense`, from already-parsed patterns.
pub fn buildDenseFromHirs(gpa: Allocator, hirs: []const syntax.Hir, nfa_config: nfa_mod.Config, match_kind: core.MatchKind, config: dfa.Config) BuildError!DenseRegex {
    var nc = nfa_config;
    nc.which_captures = .none;
    nc.reverse = false;
    var fwd_nfa = nfa_mod.compile(gpa, hirs, nc) catch |e| return mapNfaError(e);
    defer fwd_nfa.deinit();
    nc.reverse = true;
    var rev_nfa = nfa_mod.compile(gpa, hirs, nc) catch |e| return mapNfaError(e);
    defer rev_nfa.deinit();

    var fc = config;
    fc.match_kind = match_kind;
    var fwd = try DenseDFA.build(gpa, &fwd_nfa, fc);
    errdefer fwd.deinit();
    var rc = config;
    // The reverse scan wants the longest run back to the match start.
    rc.match_kind = .all;
    rc.start_kind = .anchored;
    rc.starts_for_each_pattern = hirs.len > 1;
    const rev = try DenseDFA.build(gpa, &rev_nfa, rc);
    return .{ .fwd = fwd, .rev = rev };
}

fn mapNfaError(e: nfa_mod.Error) BuildError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NfaTooBig, error.TooManyPatterns => error.PatternTooBig,
    };
}

/// A sparse copy of a dense regex.
pub fn toSparse(gpa: Allocator, re: *const DenseRegex) Allocator.Error!SparseRegex {
    var fwd = try SparseDFA.fromDense(gpa, &re.fwd);
    errdefer fwd.deinit();
    return .{ .fwd = fwd, .rev = try SparseDFA.fromDense(gpa, &re.rev) };
}

const testing = std.testing;

test "dense regex finds spans" {
    var re = try buildDense(testing.allocator, &.{"[a-z]+ing"}, .{});
    defer re.deinit();
    const m = (try re.find("we are singing loudly")).?;
    try testing.expectEqual(core.Span{ .start = 7, .end = 14 }, m.span);
    try testing.expect(try re.isMatch("ping"));
    try testing.expect(!try re.isMatch("PING"));

    var it = re.findIter("going, coming, ring");
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, 3), n);
}

test "multi-pattern regex and serialization" {
    const gpa = testing.allocator;
    var re = try buildDense(gpa, &.{ "foo[0-9]+", "[a-z]+bar", "\\bqu+x\\b" }, .{ .dfa = .{ .minimize = true } });
    defer re.deinit();
    const hay = "xx foo12 zbar quux";
    const want = [_]Match{
        .{ .pattern = 0, .span = .{ .start = 3, .end = 8 } },
        .{ .pattern = 1, .span = .{ .start = 9, .end = 13 } },
        .{ .pattern = 2, .span = .{ .start = 14, .end = 18 } },
    };
    var it = re.findIter(hay);
    for (want) |w| try testing.expectEqual(w, (try it.next()).?);
    try testing.expectEqual(@as(?Match, null), try it.next());

    const bytes = try re.toBytes(gpa);
    defer gpa.free(bytes);
    const l = try denseFromBytes(bytes);
    it = l.findIter(hay);
    for (want) |w| try testing.expectEqual(w, (try it.next()).?);

    var sp = try toSparse(gpa, &re);
    defer sp.deinit();
    it = undefined;
    var its = sp.findIter(hay);
    for (want) |w| try testing.expectEqual(w, (try its.next()).?);
    const sbytes = try sp.toBytes(gpa);
    defer gpa.free(sbytes);
    const sl = try sparseFromBytes(gpa, sbytes);
    its = sl.findIter(hay);
    for (want) |w| try testing.expectEqual(w, (try its.next()).?);
    try testing.expectError(error.BadMagic, sparseFromBytes(gpa, bytes));
}

test "match kind all reports every pattern" {
    const gpa = testing.allocator;
    var re = try buildDense(gpa, &.{ "[a-z]+", "foo", "o+" }, .{ .match_kind = .all });
    defer re.deinit();
    var set = try core.PatternSet.init(gpa, 3);
    defer set.deinit(gpa);
    try re.whichOverlapping(Input.init("foo"), &set);
    try testing.expectEqual(@as(usize, 3), set.count);
    set.clear();
    try re.whichOverlapping(Input.init("xyz"), &set);
    try testing.expect(set.contains(0) and !set.contains(1) and !set.contains(2));
}

test "build errors" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidPattern, buildDense(gpa, &.{"a("}, .{}));
    try testing.expectError(error.DfaTooBig, buildDense(gpa, &.{"(?-u)[ab]*a[ab]{12}"}, .{ .dfa = .{ .dfa_size_limit = 1 << 16 } }));
}
