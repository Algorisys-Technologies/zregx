//! Literal extraction from HIR.
//!
//! Port of regex-syntax::hir::literal (MIT/Apache-2.0), by Andrew Gallant.
//! The algorithms, limits, heuristics and the test module follow the Rust
//! code closely; see THIRD_PARTY.md.
//!
//! An `Extractor` pulls prefix or suffix literals out of a `Hir` and returns
//! a `Seq` of `Literal`s. A substring search for these literals (a
//! prefilter) finds candidate match positions much faster than a regex
//! engine can, so the meta engine uses them to skip ahead.
//!
//! Heuristics, as in Rust: keep sequences small, keep literals long, and be
//! wary of literals made of common bytes. `Seq.optimizeForPrefixByPreference`
//! and `Seq.optimizeForSuffixByPreference` shrink a sequence while keeping
//! its preference order.
//!
//! ## Ownership
//!
//! Every `Literal` owns its bytes. Every finite `Seq` owns its list and the
//! literals in it. Free them with `deinit(gpa)`, using the same allocator
//! that every method call on that value was given. Methods that combine two
//! sequences (`crossForward`, `crossReverse`, `unionWith`, `unionIntoEmpty`)
//! move or free the literals of `other` and leave `other` empty (if it was
//! finite); the caller still owns `other` and must `deinit` it. Methods that
//! take a `Literal` by value (`push`, `singleton`) take ownership of it, also
//! on error. An arena allocator works too: then `deinit` is optional.
//!
//! On `error.OutOfMemory` a value is left valid (safe to `deinit`), but its
//! contents are unspecified.

const std = @import("std");
const Allocator = std.mem.Allocator;
const hir_mod = @import("../syntax/hir.zig");
const Hir = hir_mod.Hir;
const URange = hir_mod.URange;
const BRange = hir_mod.BRange;

/// The same byte frequency table as `regex-syntax/src/rank.rs`
/// (`BYTE_FREQUENCIES`); the prefilter module already carries it.
const byte_rank = @import("../prefilter/memmem.zig").byte_rank;

/// Heuristic background frequency rank of `byte`: 0 is rare, 255 is common.
pub fn rank(byte: u8) u8 {
    return byte_rank[byte];
}

/// Which literals an `Extractor` extracts.
pub const ExtractKind = enum {
    /// Literals that every match starts with.
    prefix,
    /// Literals that every match ends with.
    suffix,

    /// Whether this extracts prefixes.
    pub fn isPrefix(self: ExtractKind) bool {
        return self == .prefix;
    }
    /// Whether this extracts suffixes.
    pub fn isSuffix(self: ExtractKind) bool {
        return self == .suffix;
    }
};

/// Extracts prefix or suffix literals from a `Hir`.
///
/// The limits bound the work and the size of the result. Going over a limit
/// never makes the result wrong: the extractor gives up precision (literals
/// become inexact, or the sequence becomes infinite) instead.
pub const Extractor = struct {
    kind: ExtractKind = .prefix,
    /// A class with more than this many elements becomes an infinite
    /// sequence.
    limit_class: usize = 10,
    /// Repetitions are unrolled at most this many times.
    limit_repeat: usize = 10,
    /// Literals are cut to at most this many bytes (and made inexact).
    limit_literal_len: usize = 100,
    /// Sequences are kept at or below this many literals.
    limit_total: usize = 250,

    /// Extract a sequence of literals from `hir`. The caller owns the
    /// returned `Seq` and must `deinit` it with `gpa`.
    ///
    /// A finite empty sequence means `hir` never matches. An infinite
    /// sequence means the extractor could not find useful literals.
    pub fn extract(self: Extractor, gpa: Allocator, hir: *const Hir) Allocator.Error!Seq {
        switch (hir.kind) {
            .empty, .look => return Seq.singleton(gpa, Literal.emptyExact()),
            .literal => |bytes| {
                var seq = try Seq.singleton(gpa, try Literal.initExact(gpa, bytes));
                self.enforceLiteralLen(&seq);
                return seq;
            },
            .class => |c| switch (c) {
                .unicode => |rs| return self.extractClassUnicode(gpa, rs),
                .bytes => |rs| return self.extractClassBytes(gpa, rs),
            },
            .repetition => |rep| return self.extractRepetition(gpa, rep),
            .capture => |cap| return self.extract(gpa, cap.sub),
            .concat => |hirs| return self.extractConcat(gpa, hirs),
            .alternation => |hirs| return self.extractAlternation(gpa, hirs),
        }
    }

    fn extractConcat(self: Extractor, gpa: Allocator, hirs: []const Hir) Allocator.Error!Seq {
        var seq = try Seq.singleton(gpa, Literal.emptyExact());
        errdefer seq.deinit(gpa);
        for (0..hirs.len) |k| {
            if (seq.isInexact()) break;
            const i = switch (self.kind) {
                .prefix => k,
                .suffix => hirs.len - 1 - k,
            };
            var sub = try self.extract(gpa, &hirs[i]);
            defer sub.deinit(gpa);
            try self.cross(gpa, &seq, &sub);
        }
        return seq;
    }

    fn extractAlternation(self: Extractor, gpa: Allocator, hirs: []const Hir) Allocator.Error!Seq {
        var seq = Seq.empty();
        errdefer seq.deinit(gpa);
        for (hirs) |*h| {
            if (!seq.isFinite()) break;
            var sub = try self.extract(gpa, h);
            defer sub.deinit(gpa);
            try self.union_(gpa, &seq, &sub);
        }
        return seq;
    }

    fn extractRepetition(self: Extractor, gpa: Allocator, rep: hir_mod.Repetition) Allocator.Error!Seq {
        var subseq = try self.extract(gpa, rep.sub);
        if (rep.min == 0) {
            errdefer subseq.deinit(gpa);
            // `x?` keeps `x` exact; `x*` and `x{0,n}` do not.
            if (rep.max == null or rep.max.? != 1) subseq.makeInexact();
            var empty_seq = try Seq.singleton(gpa, Literal.emptyExact());
            defer empty_seq.deinit(gpa);
            // A lazy repetition prefers the empty string.
            if (!rep.greedy) std.mem.swap(Seq, &subseq, &empty_seq);
            try self.union_(gpa, &subseq, &empty_seq);
            return subseq;
        }
        defer subseq.deinit(gpa);
        const limit: u32 = std.math.cast(u32, self.limit_repeat) orelse std.math.maxInt(u32);
        var seq = try Seq.singleton(gpa, Literal.emptyExact());
        errdefer seq.deinit(gpa);
        var i: u32 = 0;
        while (i < @min(rep.min, limit)) : (i += 1) {
            if (seq.isInexact()) break;
            var copy = try subseq.clone(gpa);
            defer copy.deinit(gpa);
            try self.cross(gpa, &seq, &copy);
        }
        const bounded_exact = rep.max != null and rep.max.? == rep.min;
        if (!bounded_exact or rep.min > limit) seq.makeInexact();
        return seq;
    }

    fn extractClassUnicode(self: Extractor, gpa: Allocator, rs: []const URange) Allocator.Error!Seq {
        if (self.classOverLimit(rs)) return Seq.infinite();
        var seq = Seq.empty();
        errdefer seq.deinit(gpa);
        for (rs) |r| {
            var c: u32 = r.start;
            while (c <= r.end) : (c += 1) {
                var buf: [4]u8 = undefined;
                // Our classes never hold surrogates, but if one did, no
                // UTF-8 literal can stand for it: give up on this class.
                const n = std.unicode.utf8Encode(@intCast(c), &buf) catch {
                    seq.deinit(gpa);
                    return Seq.infinite();
                };
                try seq.push(gpa, try Literal.initExact(gpa, buf[0..n]));
            }
        }
        self.enforceLiteralLen(&seq);
        return seq;
    }

    fn extractClassBytes(self: Extractor, gpa: Allocator, rs: []const BRange) Allocator.Error!Seq {
        if (self.classOverLimit(rs)) return Seq.infinite();
        var seq = Seq.empty();
        errdefer seq.deinit(gpa);
        for (rs) |r| {
            var b: u16 = r.start;
            while (b <= r.end) : (b += 1) {
                try seq.push(gpa, try Literal.initExact(gpa, &.{@intCast(b)}));
            }
        }
        self.enforceLiteralLen(&seq);
        return seq;
    }

    fn classOverLimit(self: Extractor, rs: anytype) bool {
        var count: usize = 0;
        for (rs) |r| {
            if (count > self.limit_class) return true;
            count += @as(usize, r.end) - @as(usize, r.start) + 1;
        }
        return count > self.limit_class;
    }

    /// Cross `seq2` into `seq1`, respecting the limits. `seq2` is left empty
    /// or infinite; the caller still owns it.
    fn cross(self: Extractor, gpa: Allocator, seq1: *Seq, seq2: *Seq) Allocator.Error!void {
        if (seq1.maxCrossLen(seq2.*)) |len| {
            if (len > self.limit_total) seq2.makeInfinite(gpa);
        }
        switch (self.kind) {
            .suffix => try seq1.crossReverse(gpa, seq2),
            .prefix => try seq1.crossForward(gpa, seq2),
        }
        std.debug.assert((seq1.len() orelse 0) <= self.limit_total);
        self.enforceLiteralLen(seq1);
    }

    /// Union `seq2` into `seq1`, respecting the limits. If the union would
    /// be too big, first try to shrink both sides to 4-byte literals (which
    /// often makes many of them equal), and only then give up.
    fn union_(self: Extractor, gpa: Allocator, seq1: *Seq, seq2: *Seq) Allocator.Error!void {
        if (seq1.maxUnionLen(seq2.*)) |len| {
            if (len > self.limit_total) {
                switch (self.kind) {
                    .prefix => {
                        seq1.keepFirstBytes(4);
                        seq2.keepFirstBytes(4);
                    },
                    .suffix => {
                        seq1.keepLastBytes(4);
                        seq2.keepLastBytes(4);
                    },
                }
                seq1.dedup(gpa);
                seq2.dedup(gpa);
                if (seq1.maxUnionLen(seq2.*)) |len2| {
                    if (len2 > self.limit_total) seq2.makeInfinite(gpa);
                }
            }
        }
        try seq1.unionWith(gpa, seq2);
        std.debug.assert((seq1.len() orelse 0) <= self.limit_total);
    }

    fn enforceLiteralLen(self: Extractor, seq: *Seq) void {
        switch (self.kind) {
            .prefix => seq.keepFirstBytes(self.limit_literal_len),
            .suffix => seq.keepLastBytes(self.limit_literal_len),
        }
    }
};

/// A string of bytes that is either exact or inexact.
///
/// An exact literal is a complete match of the regex (for the extracted
/// part). An inexact literal is only a prefix (or suffix) of a match, so a
/// candidate found with it must be confirmed by a regex engine.
pub const Literal = struct {
    bytes: std.ArrayList(u8),
    exact: bool,

    /// The empty exact literal. Needs no allocation.
    pub fn emptyExact() Literal {
        return .{ .bytes = .empty, .exact = true };
    }

    /// An exact literal holding a copy of `bytes`.
    pub fn initExact(gpa: Allocator, bytes: []const u8) Allocator.Error!Literal {
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(gpa, bytes);
        return .{ .bytes = list, .exact = true };
    }

    /// An inexact literal holding a copy of `bytes`.
    pub fn initInexact(gpa: Allocator, bytes: []const u8) Allocator.Error!Literal {
        var lit = try initExact(gpa, bytes);
        lit.exact = false;
        return lit;
    }

    /// Frees the bytes of the literal.
    pub fn deinit(self: *Literal, gpa: Allocator) void {
        self.bytes.deinit(gpa);
        self.* = undefined;
    }

    /// Returns a copy that owns its own bytes.
    pub fn clone(self: Literal, gpa: Allocator) Allocator.Error!Literal {
        return .{ .bytes = try self.bytes.clone(gpa), .exact = self.exact };
    }

    /// The bytes of the literal. The slice is valid until the literal changes.
    pub fn asBytes(self: Literal) []const u8 {
        return self.bytes.items;
    }

    /// The number of bytes in the literal.
    pub fn len(self: Literal) usize {
        return self.bytes.items.len;
    }

    /// Whether the literal has no bytes.
    pub fn isEmpty(self: Literal) bool {
        return self.len() == 0;
    }

    /// Whether a match of the literal is a full match of the regex, not only a
    /// part of one.
    pub fn isExact(self: Literal) bool {
        return self.exact;
    }

    /// Marks the literal as only a part of a match. An inexact literal cannot
    /// grow.
    pub fn makeInexact(self: *Literal) void {
        self.exact = false;
    }

    /// Reverses the bytes in place. Suffix extraction builds literals backwards
    /// and calls this at the end.
    pub fn reverse(self: *Literal) void {
        std.mem.reverse(u8, self.bytes.items);
    }

    /// Append `other`'s bytes. Does nothing if `self` is inexact, since an
    /// inexact literal cannot grow (what follows it is unknown).
    pub fn extend(self: *Literal, gpa: Allocator, other: Literal) Allocator.Error!void {
        if (!self.exact) return;
        try self.bytes.appendSlice(gpa, other.asBytes());
    }

    /// Cut to the first `n` bytes. Makes the literal inexact if it shrinks.
    pub fn keepFirstBytes(self: *Literal, n: usize) void {
        if (n >= self.len()) return;
        self.makeInexact();
        self.bytes.shrinkRetainingCapacity(n);
    }

    /// Cut to the last `n` bytes. Makes the literal inexact if it shrinks.
    pub fn keepLastBytes(self: *Literal, n: usize) void {
        if (n >= self.len()) return;
        self.makeInexact();
        const items = self.bytes.items;
        std.mem.copyForwards(u8, items[0..n], items[items.len - n ..]);
        self.bytes.shrinkRetainingCapacity(n);
    }

    /// A literal that would make a prefilter report a candidate far too
    /// often: the empty string or a single very common byte.
    fn isPoisonous(self: Literal) bool {
        return self.isEmpty() or (self.len() == 1 and rank(self.asBytes()[0]) >= 250);
    }

    /// Whether both literals have the same bytes and the same exactness.
    pub fn eql(a: Literal, b: Literal) bool {
        return a.exact == b.exact and std.mem.eql(u8, a.asBytes(), b.asBytes());
    }

    /// Ordering by bytes, then inexact before exact (as Rust's derived
    /// `Ord`).
    pub fn order(a: Literal, b: Literal) std.math.Order {
        const o = std.mem.order(u8, a.asBytes(), b.asBytes());
        if (o != .eq) return o;
        return std.math.order(@intFromBool(a.exact), @intFromBool(b.exact));
    }

    /// A `lessThan` for `std.mem.sort`, using `order`.
    pub fn lessThan(_: void, a: Literal, b: Literal) bool {
        return order(a, b) == .lt;
    }
};

/// A sequence of literals, in preference order, or the infinite sequence.
///
/// The infinite sequence (`lits == null`) stands for "every possible
/// literal": extraction gave up. A finite empty sequence matches nothing.
pub const Seq = struct {
    /// null means infinite. Use the methods rather than this field.
    lits: ?LiteralList,

    /// The list type that holds the literals of a finite sequence.
    pub const LiteralList = std.ArrayList(Literal);

    /// The finite sequence with no literals. Needs no allocation.
    pub fn empty() Seq {
        return .{ .lits = .empty };
    }

    /// The infinite sequence. Needs no allocation.
    pub fn infinite() Seq {
        return .{ .lits = null };
    }

    /// A sequence with one literal. Takes ownership of `lit`.
    pub fn singleton(gpa: Allocator, lit: Literal) Allocator.Error!Seq {
        var l = lit;
        errdefer l.deinit(gpa);
        var list: LiteralList = .empty;
        try list.append(gpa, l);
        return .{ .lits = list };
    }

    /// A sequence of exact literals copied from `items` (Rust's `Seq::new`).
    /// Adjacent duplicates are dropped, as with `push`.
    pub fn fromBytes(gpa: Allocator, items: []const []const u8) Allocator.Error!Seq {
        var seq = empty();
        errdefer seq.deinit(gpa);
        for (items) |b| try seq.push(gpa, try Literal.initExact(gpa, b));
        return seq;
    }

    /// Frees every literal in the sequence.
    pub fn deinit(self: *Seq, gpa: Allocator) void {
        if (self.lits) |*l| freeList(gpa, l);
        self.* = undefined;
    }

    /// Returns a deep copy. The caller owns it and must call `deinit`.
    pub fn clone(self: Seq, gpa: Allocator) Allocator.Error!Seq {
        const src = self.lits orelse return infinite();
        var out = empty();
        errdefer out.deinit(gpa);
        try out.lits.?.ensureTotalCapacityPrecise(gpa, src.items.len);
        for (src.items) |lit| out.lits.?.appendAssumeCapacity(try lit.clone(gpa));
        return out;
    }

    /// The literals, or null if the sequence is infinite. The slice is
    /// borrowed from `self`.
    pub fn literals(self: *const Seq) ?[]const Literal {
        return if (self.lits) |l| l.items else null;
    }

    /// The bytes of every literal, borrowed from `self`, in a new slice the
    /// caller frees with `gpa`. Null if infinite. Convenient for
    /// `Prefilter.init`.
    pub fn literalBytes(self: *const Seq, gpa: Allocator) Allocator.Error!?[]const []const u8 {
        const lits = self.literals() orelse return null;
        const out = try gpa.alloc([]const u8, lits.len);
        for (lits, out) |lit, *o| o.* = lit.asBytes();
        return out;
    }

    /// Append `lit`, taking ownership of it. Does nothing (and frees `lit`)
    /// if the sequence is infinite or `lit` equals the last literal.
    pub fn push(self: *Seq, gpa: Allocator, lit: Literal) Allocator.Error!void {
        var l = lit;
        const list = if (self.lits) |*x| x else {
            l.deinit(gpa);
            return;
        };
        if (list.items.len > 0 and Literal.eql(list.items[list.items.len - 1], l)) {
            l.deinit(gpa);
            return;
        }
        errdefer l.deinit(gpa);
        try list.append(gpa, l);
    }

    /// Marks every literal as inexact. Does nothing to the infinite sequence.
    pub fn makeInexact(self: *Seq) void {
        const list = if (self.lits) |*x| x else return;
        for (list.items) |*lit| lit.makeInexact();
    }

    /// Frees the literals and makes the sequence infinite.
    pub fn makeInfinite(self: *Seq, gpa: Allocator) void {
        if (self.lits) |*l| freeList(gpa, l);
        self.lits = null;
    }

    /// Replace each exact literal `a` in `self` with `a ++ b` for every `b`
    /// in `other`, in order. Inexact literals in `self` are kept as is.
    /// `other` is left empty (or infinite).
    ///
    /// If `other` is infinite, `self` becomes inexact, or infinite if it
    /// has an empty literal (nothing is known about the match then).
    pub fn crossForward(self: *Seq, gpa: Allocator, other: *Seq) Allocator.Error!void {
        if (!self.crossPreamble(gpa, other)) return;
        const lits1 = &self.lits.?;
        const lits2 = &other.lits.?;
        var out: LiteralList = .empty;
        errdefer freeList(gpa, &out);
        for (lits1.items) |selflit| {
            if (!selflit.exact) {
                try appendOwned(gpa, &out, try selflit.clone(gpa));
                continue;
            }
            for (lits2.items) |otherlit| {
                var newlit = try concatLits(gpa, selflit, otherlit);
                if (!otherlit.exact) newlit.makeInexact();
                try appendOwned(gpa, &out, newlit);
            }
        }
        clearList(gpa, lits2);
        freeList(gpa, lits1);
        lits1.* = out;
        self.dedup(gpa);
    }

    /// Like `crossForward`, but prepends: each exact `a` in `self` becomes
    /// `b ++ a` for every `b` in `other`. Used for suffix extraction, which
    /// walks a concatenation backwards.
    pub fn crossReverse(self: *Seq, gpa: Allocator, other: *Seq) Allocator.Error!void {
        if (!self.crossPreamble(gpa, other)) return;
        const lits1 = &self.lits.?;
        const lits2 = &other.lits.?;
        var out: LiteralList = .empty;
        errdefer freeList(gpa, &out);
        for (lits2.items, 0..) |otherlit, i| {
            for (lits1.items) |selflit| {
                if (!selflit.exact) {
                    if (i == 0) try appendOwned(gpa, &out, try selflit.clone(gpa));
                    continue;
                }
                var newlit = try concatLits(gpa, otherlit, selflit);
                if (!otherlit.exact) newlit.makeInexact();
                try appendOwned(gpa, &out, newlit);
            }
        }
        clearList(gpa, lits2);
        freeList(gpa, lits1);
        lits1.* = out;
        self.dedup(gpa);
    }

    /// Handles the infinite cases of a cross product. Returns true if both
    /// sequences are finite and the cross product must still be computed.
    fn crossPreamble(self: *Seq, gpa: Allocator, other: *Seq) bool {
        if (other.lits == null) {
            if ((self.minLiteralLen() orelse 1) == 0) {
                self.makeInfinite(gpa);
            } else {
                self.makeInexact();
            }
            return false;
        }
        if (self.lits == null) {
            clearList(gpa, &other.lits.?);
            return false;
        }
        return true;
    }

    /// Append `other`'s literals to `self` and dedup adjacent duplicates.
    /// If `other` is infinite, `self` becomes infinite. `other` is left
    /// empty (or infinite). (Rust's `Seq::union`; `union` is a Zig keyword.)
    pub fn unionWith(self: *Seq, gpa: Allocator, other: *Seq) Allocator.Error!void {
        const lits2 = if (other.lits) |*x| x else {
            self.makeInfinite(gpa);
            return;
        };
        const lits1 = if (self.lits) |*x| x else {
            clearList(gpa, lits2);
            return;
        };
        try lits1.ensureUnusedCapacity(gpa, lits2.items.len);
        lits1.appendSliceAssumeCapacity(lits2.items);
        lits2.clearRetainingCapacity();
        self.dedup(gpa);
    }

    /// Put `other`'s literals where the first empty literal of `self` is,
    /// and drop every empty literal of `self`. Does nothing if `self` has no
    /// empty literal. `other` is always left empty (or infinite).
    pub fn unionIntoEmpty(self: *Seq, gpa: Allocator, other: *Seq) Allocator.Error!void {
        const lits1 = if (self.lits) |*x| x else {
            if (other.lits) |*l2| clearList(gpa, l2);
            return;
        };
        const first_empty = for (lits1.items, 0..) |lit, i| {
            if (lit.isEmpty()) break i;
        } else {
            if (other.lits) |*l2| clearList(gpa, l2);
            return;
        };
        const lits2 = if (other.lits) |*x| x else {
            self.makeInfinite(gpa);
            return;
        };
        try lits1.ensureUnusedCapacity(gpa, lits2.items.len);
        // Literals before `first_empty` are non-empty, so it stays valid.
        var w: usize = 0;
        for (lits1.items) |*lit| {
            if (lit.isEmpty()) {
                lit.deinit(gpa);
            } else {
                lits1.items[w] = lit.*;
                w += 1;
            }
        }
        lits1.shrinkRetainingCapacity(w);
        lits1.insertSliceAssumeCapacity(first_empty, lits2.items);
        lits2.clearRetainingCapacity();
        self.dedup(gpa);
    }

    /// Remove adjacent duplicate literals (by bytes). If two duplicates
    /// differ in exactness, the one kept becomes inexact.
    pub fn dedup(self: *Seq, gpa: Allocator) void {
        const list = if (self.lits) |*x| x else return;
        if (list.items.len == 0) return;
        var w: usize = 1;
        for (1..list.items.len) |r| {
            var cur = list.items[r];
            const prev = &list.items[w - 1];
            if (std.mem.eql(u8, cur.asBytes(), prev.asBytes())) {
                if (cur.exact != prev.exact) prev.makeInexact();
                cur.deinit(gpa);
            } else {
                list.items[w] = cur;
                w += 1;
            }
        }
        list.shrinkRetainingCapacity(w);
    }

    /// Sort by bytes, then inexact before exact. This loses preference
    /// order.
    pub fn sort(self: *Seq) void {
        const list = if (self.lits) |*x| x else return;
        std.mem.sort(Literal, list.items, {}, Literal.lessThan);
    }

    /// Reverse the bytes of every literal.
    pub fn reverseLiterals(self: *Seq) void {
        const list = if (self.lits) |*x| x else return;
        for (list.items) |*lit| lit.reverse();
    }

    /// Drop every literal that has an earlier literal as a prefix: under
    /// leftmost-first semantics the earlier one always wins, so the later
    /// one can never be the match. The earlier literal becomes inexact,
    /// since it no longer stands for the full set of matches.
    pub fn minimizeByPreference(self: *Seq, gpa: Allocator) Allocator.Error!void {
        const list = if (self.lits) |*x| x else return;
        try PreferenceTrie.minimize(gpa, list, false);
    }

    /// Cuts every literal to its first `n` bytes. Literals that shrink become
    /// inexact.
    pub fn keepFirstBytes(self: *Seq, n: usize) void {
        const list = if (self.lits) |*x| x else return;
        for (list.items) |*lit| lit.keepFirstBytes(n);
    }

    /// Cuts every literal to its last `n` bytes. Literals that shrink become
    /// inexact.
    pub fn keepLastBytes(self: *Seq, n: usize) void {
        const list = if (self.lits) |*x| x else return;
        for (list.items) |*lit| lit.keepLastBytes(n);
    }

    /// Whether the sequence is finite. The infinite sequence means extraction
    /// gave up.
    pub fn isFinite(self: Seq) bool {
        return self.lits != null;
    }

    /// True for the finite sequence with no literals (which matches
    /// nothing). The infinite sequence is not empty.
    pub fn isEmpty(self: Seq) bool {
        return (self.len() orelse 1) == 0;
    }

    /// Number of literals, or null if infinite.
    pub fn len(self: Seq) ?usize {
        return if (self.lits) |l| l.items.len else null;
    }

    /// Finite and every literal exact. (True for the empty sequence.)
    pub fn isExact(self: Seq) bool {
        const l = self.lits orelse return false;
        for (l.items) |lit| if (!lit.exact) return false;
        return true;
    }

    /// Infinite or every literal inexact. (True for the empty sequence.)
    pub fn isInexact(self: Seq) bool {
        const l = self.lits orelse return true;
        for (l.items) |lit| if (lit.exact) return false;
        return true;
    }

    /// Upper bound on the length of `self` unioned with `other`; null if
    /// either is infinite.
    pub fn maxUnionLen(self: Seq, other: Seq) ?usize {
        const a = self.len() orelse return null;
        const b = other.len() orelse return null;
        return a +| b;
    }

    /// Upper bound on the length of `self` crossed with `other`; null if
    /// either is infinite.
    pub fn maxCrossLen(self: Seq, other: Seq) ?usize {
        const a = self.len() orelse return null;
        const b = other.len() orelse return null;
        return a *| b;
    }

    /// Null if infinite or empty.
    pub fn minLiteralLen(self: Seq) ?usize {
        const l = self.lits orelse return null;
        var m: ?usize = null;
        for (l.items) |lit| m = if (m) |x| @min(x, lit.len()) else lit.len();
        return m;
    }

    /// Null if infinite or empty.
    pub fn maxLiteralLen(self: Seq) ?usize {
        const l = self.lits orelse return null;
        var m: ?usize = null;
        for (l.items) |lit| m = if (m) |x| @max(x, lit.len()) else lit.len();
        return m;
    }

    /// The longest prefix shared by every literal, borrowed from `self`.
    /// Null if infinite or empty.
    pub fn longestCommonPrefix(self: *const Seq) ?[]const u8 {
        const l = self.lits orelse return null;
        if (l.items.len == 0) return null;
        const base = l.items[0].asBytes();
        var n = base.len;
        for (l.items[1..]) |lit| {
            const b = lit.asBytes();
            var k: usize = 0;
            while (k < n and k < b.len and b[k] == base[k]) k += 1;
            n = k;
            if (n == 0) return base[0..0];
        }
        return base[0..n];
    }

    /// The longest suffix shared by every literal, borrowed from `self`.
    /// Null if infinite or empty.
    pub fn longestCommonSuffix(self: *const Seq) ?[]const u8 {
        const l = self.lits orelse return null;
        if (l.items.len == 0) return null;
        const base = l.items[0].asBytes();
        var n = base.len;
        for (l.items[1..]) |lit| {
            const b = lit.asBytes();
            var k: usize = 0;
            while (k < n and k < b.len and b[b.len - 1 - k] == base[base.len - 1 - k]) k += 1;
            n = k;
            if (n == 0) return base[base.len..];
        }
        return base[base.len - n ..];
    }

    /// Shrink the sequence for use as a prefix prefilter, keeping
    /// preference order. May make literals inexact, or make the sequence
    /// infinite when it would make a poor prefilter.
    pub fn optimizeForPrefixByPreference(self: *Seq, gpa: Allocator) Allocator.Error!void {
        return self.optimizeByPreference(gpa, true);
    }

    /// Like `optimizeForPrefixByPreference`, for suffix literals.
    pub fn optimizeForSuffixByPreference(self: *Seq, gpa: Allocator) Allocator.Error!void {
        return self.optimizeByPreference(gpa, false);
    }

    fn optimizeByPreference(self: *Seq, gpa: Allocator, prefix: bool) Allocator.Error!void {
        const origlen = self.len() orelse return;
        // An empty literal matches everywhere: no prefilter can help.
        if ((self.minLiteralLen() orelse 1) == 0) {
            self.makeInfinite(gpa);
            return;
        }
        // Under leftmost-first, `samwise` after `sam` can never match first.
        // This is only valid for prefixes. Exactness is kept here because
        // the dropped literal still matches whenever the kept one does.
        if (prefix) try PreferenceTrie.minimize(gpa, &self.lits.?, true);

        const fix = if (prefix) self.longestCommonPrefix() else self.longestCommonSuffix();
        if (fix) |f| {
            const flen = f.len;
            // A short common prefix that starts with a fairly rare byte:
            // memchr on that byte beats a multi-literal search.
            if (prefix and origlen > 1 and flen >= 1 and flen <= 3 and rank(f[0]) < 200) {
                self.keepFirstBytes(1);
                self.dedup(gpa);
                return;
            }
            // A long common prefix/suffix is a good literal on its own,
            // unless the sequence is small and exact (Teddy handles those
            // well, and exactness may let the regex engine be skipped).
            const isfast = self.isExact() and (self.len() orelse 17) <= 16;
            const usefix = flen > 4 or (flen > 1 and !isfast);
            if (usefix) {
                if (prefix) self.keepFirstBytes(flen) else self.keepLastBytes(flen);
                self.dedup(gpa);
                std.debug.assert(self.len() == 1);
            }
        }

        // Keep an exact copy: if shrinking makes things worse, restore it.
        var exact: ?Seq = if (self.isExact()) try self.clone(gpa) else null;
        defer if (exact) |*e| e.deinit(gpa);

        // Shrink literals step by step until the sequence is small enough.
        const attempts = [_][2]usize{ .{ 5, 10 }, .{ 4, 10 }, .{ 3, 64 }, .{ 2, 64 }, .{ 1, 10 } };
        for (attempts) |a| {
            const keep = a[0];
            const limit = a[1];
            const n = self.len() orelse break;
            if (n <= limit) break;
            if (prefix) self.keepFirstBytes(keep) else self.keepLastBytes(keep);
            if (prefix) try PreferenceTrie.minimize(gpa, &self.lits.?, true);
        }

        // A literal that matches (almost) everywhere poisons the whole set.
        if (self.literals()) |lits| {
            for (lits) |lit| if (lit.isPoisonous()) {
                self.makeInfinite(gpa);
                break;
            };
        }

        // An exact sequence is worth keeping as is when the shrunk one is
        // infinite, has very short literals or is still big.
        if (exact) |e| {
            const restore = !self.isFinite() or
                (self.minLiteralLen() orelse 0) <= 2 or
                (self.len() orelse 65) > 64;
            if (restore) {
                self.deinit(gpa);
                self.* = e;
                exact = null;
            }
        }
    }

    /// Same literals (bytes and exactness), same order, or both infinite.
    pub fn eql(a: Seq, b: Seq) bool {
        const la = a.lits orelse return b.lits == null;
        const lb = b.lits orelse return false;
        if (la.items.len != lb.items.len) return false;
        for (la.items, lb.items) |x, y| if (!Literal.eql(x, y)) return false;
        return true;
    }
};

fn freeList(gpa: Allocator, list: *Seq.LiteralList) void {
    for (list.items) |*lit| lit.deinit(gpa);
    list.deinit(gpa);
}

/// Free every literal but keep the (empty) list.
fn clearList(gpa: Allocator, list: *Seq.LiteralList) void {
    for (list.items) |*lit| lit.deinit(gpa);
    list.clearRetainingCapacity();
}

/// Append `lit`, taking ownership of it (also on error).
fn appendOwned(gpa: Allocator, list: *Seq.LiteralList, lit: Literal) Allocator.Error!void {
    var l = lit;
    errdefer l.deinit(gpa);
    try list.append(gpa, l);
}

/// A new exact literal `a ++ b`.
fn concatLits(gpa: Allocator, a: Literal, b: Literal) Allocator.Error!Literal {
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.ensureTotalCapacityPrecise(gpa, a.len() + b.len());
    bytes.appendSliceAssumeCapacity(a.asBytes());
    bytes.appendSliceAssumeCapacity(b.asBytes());
    return .{ .bytes = bytes, .exact = true };
}

/// A trie used to drop literals that can never win under leftmost-first
/// semantics because an earlier literal is a prefix of them.
const PreferenceTrie = struct {
    states: std.ArrayList(State) = .empty,
    /// Per state: the 1-based index of the literal ending there, or 0.
    matches: std.ArrayList(usize) = .empty,
    next_literal_index: usize = 1,

    const State = struct {
        /// Sorted by byte.
        trans: std.ArrayList(Trans) = .empty,
    };
    const Trans = struct { byte: u8, next: usize };
    const Insert = union(enum) {
        /// Inserted as literal number `ok` (1-based).
        ok: usize,
        /// Literal number `dup` is a prefix of the bytes.
        dup: usize,
    };

    fn deinit(self: *PreferenceTrie, gpa: Allocator) void {
        for (self.states.items) |*s| s.trans.deinit(gpa);
        self.states.deinit(gpa);
        self.matches.deinit(gpa);
    }

    /// Remove from `lits` each literal that has an earlier kept literal as
    /// a prefix (or equals one). Unless `keep_exact`, the earlier literal
    /// becomes inexact. On OOM `lits` is unchanged.
    fn minimize(gpa: Allocator, lits: *Seq.LiteralList, keep_exact: bool) Allocator.Error!void {
        var trie: PreferenceTrie = .{};
        defer trie.deinit(gpa);
        const keep = try gpa.alloc(bool, lits.items.len);
        defer gpa.free(keep);
        var make_inexact: std.ArrayList(usize) = .empty;
        defer make_inexact.deinit(gpa);
        for (lits.items, keep) |lit, *k| {
            switch (try trie.insert(gpa, lit.asBytes())) {
                .ok => k.* = true,
                .dup => |i| {
                    k.* = false;
                    // Indices count kept literals only, so `i - 1` is the
                    // literal's index after removal.
                    if (!keep_exact) try make_inexact.append(gpa, i - 1);
                },
            }
        }
        var w: usize = 0;
        for (0..lits.items.len) |r| {
            if (keep[r]) {
                lits.items[w] = lits.items[r];
                w += 1;
            } else {
                lits.items[r].deinit(gpa);
            }
        }
        lits.shrinkRetainingCapacity(w);
        for (make_inexact.items) |i| lits.items[i].makeInexact();
    }

    fn insert(self: *PreferenceTrie, gpa: Allocator, bytes: []const u8) Allocator.Error!Insert {
        var prev = try self.root(gpa);
        if (self.matches.items[prev] != 0) return .{ .dup = self.matches.items[prev] };
        for (bytes) |b| {
            const trans = self.states.items[prev].trans.items;
            var lo: usize = 0;
            var hi: usize = trans.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (trans[mid].byte < b) lo = mid + 1 else hi = mid;
            }
            if (lo < trans.len and trans[lo].byte == b) {
                prev = trans[lo].next;
                if (self.matches.items[prev] != 0) return .{ .dup = self.matches.items[prev] };
            } else {
                // `createState` may move `states`: index again afterwards.
                const next = try self.createState(gpa);
                try self.states.items[prev].trans.insert(gpa, lo, .{ .byte = b, .next = next });
                prev = next;
            }
        }
        const idx = self.next_literal_index;
        self.next_literal_index += 1;
        self.matches.items[prev] = idx;
        return .{ .ok = idx };
    }

    fn root(self: *PreferenceTrie, gpa: Allocator) Allocator.Error!usize {
        if (self.states.items.len != 0) return 0;
        return self.createState(gpa);
    }

    fn createState(self: *PreferenceTrie, gpa: Allocator) Allocator.Error!usize {
        const id = self.states.items.len;
        try self.states.ensureUnusedCapacity(gpa, 1);
        try self.matches.ensureUnusedCapacity(gpa, 1);
        self.states.appendAssumeCapacity(.{});
        self.matches.appendAssumeCapacity(0);
        return id;
    }
};

// ---------------------------------------------------------------- tests
//
// Ported from the `tests` module of regex-syntax/src/hir/literal.rs.

const testing = std.testing;
const syntax = @import("../syntax/syntax.zig");

const TL = struct { b: []const u8, x: bool };
fn E(s: []const u8) TL {
    return .{ .b = s, .x = true };
}
fn I(s: []const u8) TL {
    return .{ .b = s, .x = false };
}

/// Rust's `Seq::from_iter`: built with `push`. null = infinite.
fn mk(gpa: Allocator, lits: ?[]const TL) !Seq {
    const ls = lits orelse return Seq.infinite();
    var seq = Seq.empty();
    errdefer seq.deinit(gpa);
    for (ls) |l| {
        try seq.push(gpa, if (l.x) try Literal.initExact(gpa, l.b) else try Literal.initInexact(gpa, l.b));
    }
    return seq;
}

fn dump(label: []const u8, seq: Seq) void {
    std.debug.print("{s}: ", .{label});
    const lits = seq.literals() orelse {
        std.debug.print("Seq[inf]\n", .{});
        return;
    };
    std.debug.print("Seq[", .{});
    for (lits) |l| std.debug.print("{s}(\"{s}\") ", .{ if (l.exact) "E" else "I", l.asBytes() });
    std.debug.print("]\n", .{});
}

fn expectSeq(pattern: []const u8, which: []const u8, want: Seq, got: Seq) !void {
    if (!Seq.eql(want, got)) {
        std.debug.print("pattern {s} ({s})\n", .{ pattern, which });
        dump("  want", want);
        dump("  got ", got);
        return error.TestExpectedEqual;
    }
}

fn parseHir(arena: Allocator, pattern: []const u8) !Hir {
    // Rust's tests parse with `utf8(false)`.
    return syntax.parse(arena, pattern, .{ .utf8 = false }, null);
}

fn extractWith(ex: Extractor, kind: ExtractKind, pattern: []const u8) !Seq {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const h = try parseHir(arena_state.allocator(), pattern);
    var e = ex;
    e.kind = kind;
    return e.extract(testing.allocator, &h);
}

/// Rust's `assert_eq!((p, s), e(pattern))` with the given extractor.
fn checkWith(ex: Extractor, pattern: []const u8, p: ?[]const TL, s: ?[]const TL) !void {
    const gpa = testing.allocator;
    inline for (.{ ExtractKind.prefix, ExtractKind.suffix }) |kind| {
        var got = try extractWith(ex, kind, pattern);
        defer got.deinit(gpa);
        var want = try mk(gpa, if (kind == .prefix) p else s);
        defer want.deinit(gpa);
        try expectSeq(pattern, @tagName(kind), want, got);
    }
}

fn check(pattern: []const u8, p: ?[]const TL, s: ?[]const TL) !void {
    return checkWith(.{}, pattern, p, s);
}

/// Rust's `assert_eq!(exact([...]), e(pattern))`.
fn checkExact(pattern: []const u8, strs: []const []const u8) !void {
    var buf: [64]TL = undefined;
    for (strs, 0..) |s, i| buf[i] = E(s);
    return check(pattern, buf[0..strs.len], buf[0..strs.len]);
}

fn checkInfinite(pattern: []const u8) !void {
    return check(pattern, null, null);
}

test "literal" {
    try checkExact("a", &.{"a"});
    try checkExact("aaaaa", &.{"aaaaa"});
    try checkExact("(?i-u)a", &.{ "A", "a" });
    try checkExact("(?i-u)ab", &.{ "AB", "Ab", "aB", "ab" });
    try checkExact("ab(?i-u)c", &.{ "abC", "abc" });

    try checkExact("(?-u:\\xFF)", &.{"\xFF"});

    // unicode-case
    try checkExact("☃", &.{"☃"});
    try checkExact("(?i)☃", &.{"☃"});
    try checkExact("☃☃☃☃☃", &.{"☃☃☃☃☃"});
    try checkExact("Δ", &.{"Δ"});
    try checkExact("δ", &.{"δ"});
    try checkExact("(?i)Δ", &.{ "Δ", "δ" });
    try checkExact("(?i)δ", &.{ "Δ", "δ" });
    try checkExact("(?i)S", &.{ "S", "s", "ſ" });
    try checkExact("(?i)s", &.{ "S", "s", "ſ" });
    try checkExact("(?i)ſ", &.{ "S", "s", "ſ" });

    const letters = "ͱͳͷΐάέήίΰαβγδεζηθικλμνξοπρςστυφχψωϊϋ";
    try checkExact(letters, &.{letters});
}

test "class" {
    try checkExact("[abc]", &.{ "a", "b", "c" });
    try checkExact("a[123]b", &.{ "a1b", "a2b", "a3b" });
    try checkExact("[εδ]", &.{ "δ", "ε" });
    try checkExact("(?i)[εδ]", &.{ "Δ", "Ε", "δ", "ε", "ϵ" });
}

test "look" {
    const pats = [_][]const u8{
        "a\\Ab", "a\\zb", "a(?m:^)b",    "a(?m:$)b",
        "a\\bb", "a\\Bb", "a(?-u:\\b)b", "a(?-u:\\B)b",
        "^ab",   "$ab",   "(?m:^)ab",    "(?m:$)ab",
        "\\bab", "\\Bab", "(?-u:\\b)ab", "(?-u:\\B)ab",
        "ab^",   "ab$",   "ab(?m:^)",    "ab(?m:$)",
        "ab\\b", "ab\\B", "ab(?-u:\\b)", "ab(?-u:\\B)",
    };
    for (pats) |p| try checkExact(p, &.{"ab"});

    try check("^aZ*b", &.{ I("aZ"), E("ab") }, &.{ I("Zb"), E("ab") });
}

test "repetition" {
    try checkExact("a?", &.{ "a", "" });
    try checkExact("a??", &.{ "", "a" });
    try check("a*", &.{ I("a"), E("") }, &.{ I("a"), E("") });
    try check("a*?", &.{ E(""), I("a") }, &.{ E(""), I("a") });
    try check("a+", &.{I("a")}, &.{I("a")});
    try check("(a+)+", &.{I("a")}, &.{I("a")});

    try checkExact("aZ{0}b", &.{"ab"});
    try checkExact("aZ?b", &.{ "aZb", "ab" });
    try checkExact("aZ??b", &.{ "ab", "aZb" });
    try check("aZ*b", &.{ I("aZ"), E("ab") }, &.{ I("Zb"), E("ab") });
    try check("aZ*?b", &.{ E("ab"), I("aZ") }, &.{ E("ab"), I("Zb") });
    try check("aZ+b", &.{I("aZ")}, &.{I("Zb")});
    try check("aZ+?b", &.{I("aZ")}, &.{I("Zb")});

    try checkExact("aZ{2}b", &.{"aZZb"});
    try check("aZ{2,3}b", &.{I("aZZ")}, &.{I("ZZb")});

    try checkExact("(abc)?", &.{ "abc", "" });
    try checkExact("(abc)??", &.{ "", "abc" });

    try check("a*b", &.{ I("a"), E("b") }, &.{ I("ab"), E("b") });
    try check("a*?b", &.{ E("b"), I("a") }, &.{ E("b"), I("ab") });
    try check("ab+", &.{I("ab")}, &.{I("b")});
    try check("a*b+", &.{ I("a"), I("b") }, &.{I("b")});

    // Rust FIXME: suffix preference order is off here, but consistently so.
    try check("a*b*c", &.{ I("a"), I("b"), E("c") }, &.{ I("bc"), I("ac"), E("c") });
    try check("(a+)?(b+)?c", &.{ I("a"), I("b"), E("c") }, &.{ I("bc"), I("ac"), E("c") });
    try check("(a+|)(b+|)c", &.{ I("a"), I("b"), E("c") }, &.{ I("bc"), I("ac"), E("c") });
    try check("a*b*c*", &.{ I("a"), I("b"), I("c"), E("") }, &.{ I("c"), I("b"), I("a"), E("") });
    try check("a*b*c+", &.{ I("a"), I("b"), I("c") }, &.{I("c")});
    try check("a*b+c", &.{ I("a"), I("b") }, &.{I("bc")});
    try check("a*b+c*", &.{ I("a"), I("b") }, &.{ I("c"), I("b") });
    try check("ab*", &.{ I("ab"), E("a") }, &.{ I("b"), E("a") });
    try check("ab*c", &.{ I("ab"), E("ac") }, &.{ I("bc"), E("ac") });
    try check("ab+", &.{I("ab")}, &.{I("b")});
    try check("ab+c", &.{I("ab")}, &.{I("bc")});

    try check("z*azb", &.{ I("z"), E("azb") }, &.{ I("zazb"), E("azb") });

    try checkExact("[ab]{3}", &.{ "aaa", "aab", "aba", "abb", "baa", "bab", "bba", "bbb" });
    const ab3 = [_]TL{ I("aaa"), I("aab"), I("aba"), I("abb"), I("baa"), I("bab"), I("bba"), I("bbb") };
    try check("[ab]{3,4}", &ab3, &ab3);
}

test "concat" {
    try checkExact("abc()xyz", &.{"abcxyz"});
    try checkExact("(abc)(xyz)", &.{"abcxyz"});
    try checkExact("abc()mno()xyz", &.{"abcmnoxyz"});
    try checkExact("abc[a&&b]xyz", &.{});
    try checkExact("abc[a&&b]*xyz", &.{"abcxyz"});
}

test "alternation" {
    try checkExact("abc|mno|xyz", &.{ "abc", "mno", "xyz" });
    try check("abc|mZ*o|xyz", &.{ E("abc"), I("mZ"), E("mo"), E("xyz") }, &.{ E("abc"), I("Zo"), E("mo"), E("xyz") });
    try checkExact("abc|M[a&&b]N|xyz", &.{ "abc", "xyz" });
    try checkExact("abc|M[a&&b]*N|xyz", &.{ "abc", "MN", "xyz" });

    try checkExact("(?:|aa)aaa", &.{ "aaa", "aaaaa" });
    try check("(?:|aa)(?:aaa)*", &.{ I("aaa"), E(""), I("aaaaa"), E("aa") }, &.{ I("aaa"), E(""), E("aa") });
    try check("(?:|aa)(?:aaa)*?", &.{ E(""), I("aaa"), E("aa"), I("aaaaa") }, &.{ E(""), I("aaa"), E("aa") });

    try check("a|b*", &.{ E("a"), I("b"), E("") }, &.{ E("a"), I("b"), E("") });
    try check("a|b+", &.{ E("a"), I("b") }, &.{ E("a"), I("b") });

    try check("a*b|c", &.{ I("a"), E("b"), E("c") }, &.{ I("ab"), E("b"), E("c") });

    try check("a|(?:b|c*)", &.{ E("a"), E("b"), I("c"), E("") }, &.{ E("a"), E("b"), I("c"), E("") });

    try check(
        "(a|b)*c|(a|ab)*c",
        &.{ I("a"), I("b"), E("c"), I("a"), I("ab"), E("c") },
        &.{ I("ac"), I("bc"), E("c"), I("ac"), I("abc"), E("c") },
    );

    try checkExact("(ab|cd)(ef|gh)", &.{ "abef", "abgh", "cdef", "cdgh" });
    try checkExact("(ab|cd)(ef|gh)(ij|kl)", &.{ "abefij", "abefkl", "abghij", "abghkl", "cdefij", "cdefkl", "cdghij", "cdghkl" });

    try check("(ab){2}", &.{E("abab")}, &.{E("abab")});
    try check("(ab){2,3}", &.{I("abab")}, &.{I("abab")});
    try check("(ab){2,}", &.{I("abab")}, &.{I("abab")});
}

test "impossible" {
    try checkExact("[a&&b]", &.{});
    try checkExact("a[a&&b]", &.{});
    try checkExact("[a&&b]b", &.{});
    try checkExact("a[a&&b]b", &.{});
    try checkExact("a|[a&&b]|b", &.{ "a", "b" });
    try checkExact("a|c[a&&b]|b", &.{ "a", "b" });
    try checkExact("a|[a&&b]d|b", &.{ "a", "b" });
    try checkExact("a|c[a&&b]d|b", &.{ "a", "b" });
    try checkExact("[a&&b]*", &.{""});
    try checkExact("M[a&&b]*N", &.{"MN"});
}

test "anything" {
    try checkInfinite(".");
    try checkInfinite("(?s).");
    try checkInfinite("[A-Za-z]");
    try checkInfinite("[A-Z]");
    try checkExact("[A-Z]{0}", &.{""});
    try checkInfinite("[A-Z]?");
    try checkInfinite("[A-Z]*");
    try checkInfinite("[A-Z]+");
    try check("1[A-Z]", &.{I("1")}, null);
    try check("1[A-Z]2", &.{I("1")}, &.{I("2")});
    try check("[A-Z]+123", null, &.{I("123")});
    try checkInfinite("[A-Z]+123[A-Z]+");
    try checkInfinite("1|[A-Z]|3");
    try check("1|2[A-Z]|3", &.{ E("1"), I("2"), E("3") }, null);
    try check("1|[A-Z]2|3", null, &.{ E("1"), I("2"), E("3") });
    try check("1|2[A-Z]3|4", &.{ E("1"), I("2"), E("4") }, &.{ E("1"), I("3"), E("4") });
    try check("(?:|1)[A-Z]2", null, &.{I("2")});
    try check("a.z", &.{I("a")}, &.{I("z")});
}

test "anything small limits" {
    const small: Extractor = .{ .limit_total = 10 };
    const ab3 = [_]TL{ I("aaa"), I("aab"), I("aba"), I("abb"), I("baa"), I("bab"), I("bba"), I("bbb") };
    try checkWith(small, "[ab]{3}{3}", &ab3, &ab3);
    try checkWith(small, "ab|cd|ef|gh|ij|kl|mn|op|qr|st|uv|wx|yz", null, null);
}

test "empty" {
    for ([_][]const u8{ "", "^", "$", "(?m:^)", "(?m:$)", "\\b", "\\B", "(?-u:\\b)", "(?-u:\\B)" }) |p| {
        try checkExact(p, &.{""});
    }
}

test "odds and ends" {
    try check(".a", null, &.{I("a")});
    try check("a.", &.{I("a")}, null);
    try checkInfinite("a|.");
    try checkInfinite(".|a");

    const pat = "M[ou]'?am+[ae]r .*([AEae]l[- ])?[GKQ]h?[aeu]+([dtz][dhz]?)+af[iy]";
    try check(pat, &.{ I("Mo'am"), I("Moam"), I("Mu'am"), I("Muam") }, &.{
        I("ddafi"), I("ddafy"), I("dhafi"), I("dhafy"), I("dzafi"), I("dzafy"), I("dafi"), I("dafy"),
        I("tdafi"), I("tdafy"), I("thafi"), I("thafy"), I("tzafi"), I("tzafy"), I("tafi"), I("tafy"),
        I("zdafi"), I("zdafy"), I("zhafi"), I("zhafy"), I("zzafi"), I("zzafy"), I("zafi"), I("zafy"),
    });

    try check("fn is_([A-Z]+)|fn as_([A-Z]+)", &.{ I("fn is_"), I("fn as_") }, null);
    try check("foo[A-Z]+bar[A-Z]+quux", &.{I("foo")}, &.{I("quux")});
    try checkInfinite("[A-Z]+bar[A-Z]+");
    try checkExact("(?m)^Sherlock Holmes|Sherlock Holmes$", &.{"Sherlock Holmes"});

    try checkExact("\\bs(?:[ab])", &.{ "sa", "sb" });
}

test "holmes" {
    const gpa = testing.allocator;
    var p = try extractWith(.{}, .prefix, "(?i)Holmes");
    defer p.deinit(gpa);
    var s = try extractWith(.{}, .suffix, "(?i)Holmes");
    defer s.deinit(gpa);
    p.keepFirstBytes(3);
    s.keepLastBytes(3);
    try p.minimizeByPreference(gpa);
    try s.minimizeByPreference(gpa);

    var wp = try mk(gpa, &.{ I("HOL"), I("HOl"), I("HoL"), I("Hol"), I("hOL"), I("hOl"), I("hoL"), I("hol") });
    defer wp.deinit(gpa);
    var ws = try mk(gpa, &.{ I("MES"), I("MEs"), I("Eſ"), I("MeS"), I("Mes"), I("eſ"), I("mES"), I("mEs"), I("meS"), I("mes") });
    defer ws.deinit(gpa);
    try expectSeq("(?i)Holmes", "prefix", wp, p);
    try expectSeq("(?i)Holmes", "suffix", ws, s);
}

test "holmes alt" {
    const gpa = testing.allocator;
    var pre = try extractWith(.{}, .prefix, "(?i)Sherlock|Holmes|Watson|Irene|Adler|John|Baker");
    defer pre.deinit(gpa);
    try testing.expect(pre.len().? > 0);
    try pre.optimizeForPrefixByPreference(gpa);
    try testing.expect(pre.len().? > 0);
}

test "crazy repeats" {
    try check("(?:){4294967295}", &.{E("")}, &.{E("")});
    try check("(?:){64}{64}{64}{64}{64}{64}", &.{E("")}, &.{E("")});
    try check("x{0}{4294967295}", &.{E("")}, &.{E("")});
    try check("(?:|){4294967295}", &.{E("")}, &.{E("")});
    try check("(?:){8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}", &.{E("")}, &.{E("")});
    const repa: []const u8 = &@as([100]u8, @splat('a'));
    try check("a{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}{8}", &.{I(repa)}, &.{I(repa)});
}

test "huge" {
    const gpa = testing.allocator;
    var p = try extractWith(.{}, .prefix, huge_pattern);
    defer p.deinit(gpa);
    var s = try extractWith(.{}, .suffix, huge_pattern);
    defer s.deinit(gpa);
    try testing.expect(!s.isFinite());
    try testing.expectEqual(@as(?usize, 243), p.len());
}

/// Rust's `opt()`: an exact seq, optimized for prefix and for suffix.
fn opt(gpa: Allocator, strs: []const []const u8) !struct { p: Seq, s: Seq } {
    var p = try Seq.fromBytes(gpa, strs);
    errdefer p.deinit(gpa);
    var s = try p.clone(gpa);
    errdefer s.deinit(gpa);
    try p.optimizeForPrefixByPreference(gpa);
    try s.optimizeForSuffixByPreference(gpa);
    return .{ .p = p, .s = s };
}

fn expectOpt(strs: []const []const u8, p: ?[]const TL, s: ?[]const TL) !void {
    const gpa = testing.allocator;
    var r = try opt(gpa, strs);
    defer r.p.deinit(gpa);
    defer r.s.deinit(gpa);
    var wp = try mk(gpa, p);
    defer wp.deinit(gpa);
    var ws = try mk(gpa, s);
    defer ws.deinit(gpa);
    try expectSeq("opt", "prefix", wp, r.p);
    try expectSeq("opt", "suffix", ws, r.s);
}

test "optimize" {
    try expectOpt(&.{ "foobarfoobar", "foobar", "foobarzfoobar", "foobarfoobar" }, &.{I("foobar")}, &.{I("foobar")});
    const abba = [_]TL{ E("abba"), E("akka"), E("abccba") };
    try expectOpt(&.{ "abba", "akka", "abccba" }, &abba, &abba);
    try expectOpt(&.{ "sam", "samwise" }, &.{E("sam")}, &.{ E("sam"), E("samwise") });
    // The empty string is poisonous.
    try expectOpt(&.{ "foobarfoo", "foo", "", "foozfoo", "foofoo" }, null, null);

    // A space is poisonous too, but only when the seq is not fully exact.
    const gpa = testing.allocator;
    var p = try mk(gpa, &.{ E("foobarfoo"), I("foo"), E(" "), E("foofoo") });
    defer p.deinit(gpa);
    try p.optimizeForPrefixByPreference(gpa);
    try testing.expect(!p.isFinite());
}

// Tests below are not in the Rust module; they cover API paths the meta
// engine uses and the allocation-failure paths.

test "seq operations" {
    const gpa = testing.allocator;

    var a = try Seq.fromBytes(gpa, &.{ "ab", "", "cd" });
    defer a.deinit(gpa);
    var b = try Seq.fromBytes(gpa, &.{ "x", "y" });
    defer b.deinit(gpa);
    try a.unionIntoEmpty(gpa, &b);
    try testing.expect(b.isEmpty());
    var want = try mk(gpa, &.{ E("ab"), E("x"), E("y"), E("cd") });
    defer want.deinit(gpa);
    try expectSeq("unionIntoEmpty", "", want, a);

    var c = try mk(gpa, &.{ E("b"), I("a"), E("a"), E("c") });
    defer c.deinit(gpa);
    c.sort();
    var want_sorted = try mk(gpa, &.{ I("a"), E("a"), E("b"), E("c") });
    defer want_sorted.deinit(gpa);
    try expectSeq("sort", "", want_sorted, c);
    c.dedup(gpa);
    var want_dedup = try mk(gpa, &.{ I("a"), E("b"), E("c") });
    defer want_dedup.deinit(gpa);
    try expectSeq("dedup", "", want_dedup, c);

    var d = try Seq.fromBytes(gpa, &.{ "foobar", "fooquux" });
    defer d.deinit(gpa);
    try testing.expectEqualStrings("foo", d.longestCommonPrefix().?);
    var e = try Seq.fromBytes(gpa, &.{ "barfoo", "quuxfoo" });
    defer e.deinit(gpa);
    try testing.expectEqualStrings("foo", e.longestCommonSuffix().?);
    e.reverseLiterals();
    try testing.expectEqualStrings("oof", e.longestCommonPrefix().?);
    try testing.expectEqual(@as(?usize, 7), e.maxLiteralLen());
    try testing.expectEqual(@as(?usize, 6), e.minLiteralLen());

    var f = try Seq.fromBytes(gpa, &.{ "sam", "samwise", "frodo" });
    defer f.deinit(gpa);
    try f.minimizeByPreference(gpa);
    var want_min = try mk(gpa, &.{ I("sam"), E("frodo") });
    defer want_min.deinit(gpa);
    try expectSeq("minimize", "", want_min, f);

    const bytes = (try f.literalBytes(gpa)).?;
    defer gpa.free(bytes);
    try testing.expectEqualStrings("frodo", bytes[1]);

    var inf = Seq.infinite();
    defer inf.deinit(gpa);
    try testing.expectEqual(@as(?[]const []const u8, null), try inf.literalBytes(gpa));
    try f.crossForward(gpa, &inf);
    try testing.expect(f.isFinite() and f.isInexact());
}

fn extractAllocFail(gpa: Allocator, pattern: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const h = try parseHir(arena_state.allocator(), pattern);
    inline for (.{ ExtractKind.prefix, ExtractKind.suffix }) |kind| {
        var seq = try (Extractor{ .kind = kind }).extract(gpa, &h);
        defer seq.deinit(gpa);
        var copy = try seq.clone(gpa);
        defer copy.deinit(gpa);
        if (kind == .prefix) try seq.optimizeForPrefixByPreference(gpa) else try seq.optimizeForSuffixByPreference(gpa);
        try copy.minimizeByPreference(gpa);
    }
}

test "no leaks on allocation failure" {
    for ([_][]const u8{ "(?i)Holmes", "a*b*c", "(ab|cd)(ef|gh)", "(?:|aa)(?:aaa)*?", "foo[A-Z]+bar", "[ab]{3,4}x" }) |p| {
        try testing.checkAllAllocationFailures(testing.allocator, extractAllocFail, .{p});
    }
}

const huge_pattern =
    \\(?-u)
    \\        2(?:
    \\          [45]\d{3}|
    \\          7(?:
    \\            1[0-267]|
    \\            2[0-289]|
    \\            3[0-29]|
    \\            4[01]|
    \\            5[1-3]|
    \\            6[013]|
    \\            7[0178]|
    \\            91
    \\          )|
    \\          8(?:
    \\            0[125]|
    \\            [139][1-6]|
    \\            2[0157-9]|
    \\            41|
    \\            6[1-35]|
    \\            7[1-5]|
    \\            8[1-8]|
    \\            90
    \\          )|
    \\          9(?:
    \\            0[0-2]|
    \\            1[0-4]|
    \\            2[568]|
    \\            3[3-6]|
    \\            5[5-7]|
    \\            6[0167]|
    \\            7[15]|
    \\            8[0146-9]
    \\          )
    \\        )\d{4}|
    \\        3(?:
    \\          12?[5-7]\d{2}|
    \\          0(?:
    \\            2(?:
    \\              [025-79]\d|
    \\              [348]\d{1,2}
    \\            )|
    \\            3(?:
    \\              [2-4]\d|
    \\              [56]\d?
    \\            )
    \\          )|
    \\          2(?:
    \\            1\d{2}|
    \\            2(?:
    \\              [12]\d|
    \\              [35]\d{1,2}|
    \\              4\d?
    \\            )
    \\          )|
    \\          3(?:
    \\            1\d{2}|
    \\            2(?:
    \\              [2356]\d|
    \\              4\d{1,2}
    \\            )
    \\          )|
    \\          4(?:
    \\            1\d{2}|
    \\            2(?:
    \\              2\d{1,2}|
    \\              [47]|
    \\              5\d{2}
    \\            )
    \\          )|
    \\          5(?:
    \\            1\d{2}|
    \\            29
    \\          )|
    \\          [67]1\d{2}|
    \\          8(?:
    \\            1\d{2}|
    \\            2(?:
    \\              2\d{2}|
    \\              3|
    \\              4\d
    \\            )
    \\          )
    \\        )\d{3}|
    \\        4(?:
    \\          0(?:
    \\            2(?:
    \\              [09]\d|
    \\              7
    \\            )|
    \\            33\d{2}
    \\          )|
    \\          1\d{3}|
    \\          2(?:
    \\            1\d{2}|
    \\            2(?:
    \\              [25]\d?|
    \\              [348]\d|
    \\              [67]\d{1,2}
    \\            )
    \\          )|
    \\          3(?:
    \\            1\d{2}(?:
    \\              \d{2}
    \\            )?|
    \\            2(?:
    \\              [045]\d|
    \\              [236-9]\d{1,2}
    \\            )|
    \\            32\d{2}
    \\          )|
    \\          4(?:
    \\            [18]\d{2}|
    \\            2(?:
    \\              [2-46]\d{2}|
    \\              3
    \\            )|
    \\            5[25]\d{2}
    \\          )|
    \\          5(?:
    \\            1\d{2}|
    \\            2(?:
    \\              3\d|
    \\              5
    \\            )
    \\          )|
    \\          6(?:
    \\            [18]\d{2}|
    \\            2(?:
    \\              3(?:
    \\                \d{2}
    \\              )?|
    \\              [46]\d{1,2}|
    \\              5\d{2}|
    \\              7\d
    \\            )|
    \\            5(?:
    \\              3\d?|
    \\              4\d|
    \\              [57]\d{1,2}|
    \\              6\d{2}|
    \\              8
    \\            )
    \\          )|
    \\          71\d{2}|
    \\          8(?:
    \\            [18]\d{2}|
    \\            23\d{2}|
    \\            54\d{2}
    \\          )|
    \\          9(?:
    \\            [18]\d{2}|
    \\            2[2-5]\d{2}|
    \\            53\d{1,2}
    \\          )
    \\        )\d{3}|
    \\        5(?:
    \\          02[03489]\d{2}|
    \\          1\d{2}|
    \\          2(?:
    \\            1\d{2}|
    \\            2(?:
    \\              2(?:
    \\                \d{2}
    \\              )?|
    \\              [457]\d{2}
    \\            )
    \\          )|
    \\          3(?:
    \\            1\d{2}|
    \\            2(?:
    \\              [37](?:
    \\                \d{2}
    \\              )?|
    \\              [569]\d{2}
    \\            )
    \\          )|
    \\          4(?:
    \\            1\d{2}|
    \\            2[46]\d{2}
    \\          )|
    \\          5(?:
    \\            1\d{2}|
    \\            26\d{1,2}
    \\          )|
    \\          6(?:
    \\            [18]\d{2}|
    \\            2|
    \\            53\d{2}
    \\          )|
    \\          7(?:
    \\            1|
    \\            24
    \\          )\d{2}|
    \\          8(?:
    \\            1|
    \\            26
    \\          )\d{2}|
    \\          91\d{2}
    \\        )\d{3}|
    \\        6(?:
    \\          0(?:
    \\            1\d{2}|
    \\            2(?:
    \\              3\d{2}|
    \\              4\d{1,2}
    \\            )
    \\          )|
    \\          2(?:
    \\            2[2-5]\d{2}|
    \\            5(?:
    \\              [3-5]\d{2}|
    \\              7
    \\            )|
    \\            8\d{2}
    \\          )|
    \\          3(?:
    \\            1|
    \\            2[3478]
    \\          )\d{2}|
    \\          4(?:
    \\            1|
    \\            2[34]
    \\          )\d{2}|
    \\          5(?:
    \\            1|
    \\            2[47]
    \\          )\d{2}|
    \\          6(?:
    \\            [18]\d{2}|
    \\            6(?:
    \\              2(?:
    \\                2\d|
    \\                [34]\d{2}
    \\              )|
    \\              5(?:
    \\                [24]\d{2}|
    \\                3\d|
    \\                5\d{1,2}
    \\              )
    \\            )
    \\          )|
    \\          72[2-5]\d{2}|
    \\          8(?:
    \\            1\d{2}|
    \\            2[2-5]\d{2}
    \\          )|
    \\          9(?:
    \\            1\d{2}|
    \\            2[2-6]\d{2}
    \\          )
    \\        )\d{3}|
    \\        7(?:
    \\          (?:
    \\            02|
    \\            [3-589]1|
    \\            6[12]|
    \\            72[24]
    \\          )\d{2}|
    \\          21\d{3}|
    \\          32
    \\        )\d{3}|
    \\        8(?:
    \\          (?:
    \\            4[12]|
    \\            [5-7]2|
    \\            1\d?
    \\          )|
    \\          (?:
    \\            0|
    \\            3[12]|
    \\            [5-7]1|
    \\            217
    \\          )\d
    \\        )\d{4}|
    \\        9(?:
    \\          [35]1|
    \\          (?:
    \\            [024]2|
    \\            81
    \\          )\d|
    \\          (?:
    \\            1|
    \\            [24]1
    \\          )\d{2}
    \\        )\d{3}
    \\        
;
