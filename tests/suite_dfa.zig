//! Suite adapters for the full DFAs (see harness.zig): dense, minimized
//! dense, sparse, and both forms after a round trip through bytes.
//!
//! Full DFAs report match spans but not groups, so capture checks are
//! skipped. Searches that quit (non-ASCII byte with a Unicode `\b`) are
//! skipped, and so are patterns whose DFA would exceed the size limits
//! below (Rust's DFA test runner skips those too).

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");
const dfa = zregx.engine.dfa;

const Variant = enum { dense, dense_min, sparse, dense_bytes, sparse_bytes };

fn DfaAdapter(comptime variant: Variant) type {
    return struct {
        const Self = @This();
        pub const name = "dfa-" ++ @tagName(variant);

        gpa: h.Allocator,
        /// The built regex (owned).
        dense: dfa.DenseRegex,
        sparse: ?dfa.SparseRegex = null,
        bytes: ?[]align(dfa.serialize_alignment) u8 = null,
        /// What searches use: `dense`, or views of `bytes`.
        dense_view: dfa.DenseRegex = undefined,
        sparse_view: dfa.SparseRegex = undefined,
        implicit_slots: usize,

        pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?Self {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const hirs = try arena.allocator().alloc(zregx.syntax.Hir, t.regexes.len);
            for (t.regexes, 0..) |p, i| hirs[i] = try zregx.syntax.parse(arena.allocator(), p, t.syntaxConfig(), null);
            const config: dfa.Config = .{
                .minimize = variant != .dense and variant != .sparse,
                .dfa_size_limit = 4 << 20,
                .determinize_size_limit = 4 << 20,
            };
            const re = dfa.regex.buildDenseFromHirs(gpa, hirs, .{ .utf8 = t.utf8, .line_terminator = t.line_terminator }, t.matchKind().?, config) catch |e| switch (e) {
                error.DfaTooBig, error.DeterminizeTooBig, error.TooManyStates, error.PatternTooBig => return null,
                else => return e,
            };
            var self: Self = .{ .gpa = gpa, .dense = re, .implicit_slots = nfa.group_info.implicitSlotLen() };
            errdefer self.deinit();
            switch (variant) {
                .dense, .dense_min => self.dense_view = self.dense,
                .sparse => {
                    self.sparse = try dfa.regex.toSparse(gpa, &self.dense);
                    self.sparse_view = self.sparse.?;
                },
                .dense_bytes => {
                    self.bytes = try self.dense.toBytes(gpa);
                    self.dense_view = try dfa.regex.denseFromBytes(self.bytes.?);
                },
                .sparse_bytes => {
                    self.sparse = try dfa.regex.toSparse(gpa, &self.dense);
                    self.bytes = try self.sparse.?.toBytes(gpa);
                    self.sparse_view = try dfa.regex.sparseFromBytes(gpa, self.bytes.?);
                },
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            if (self.bytes) |b| self.gpa.free(b);
            if (self.sparse) |*s| s.deinit();
            self.dense.deinit();
        }

        fn view(self: *Self) if (variant == .sparse or variant == .sparse_bytes) *const dfa.SparseRegex else *const dfa.DenseRegex {
            return if (variant == .sparse or variant == .sparse_bytes) &self.sparse_view else &self.dense_view;
        }

        pub fn search(self: *Self, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
            if (slots.len > self.implicit_slots) return error.Unsupported;
            const re = self.view();
            if (slots.len == 0) {
                const hm = re.fwd.findFwd(in) catch return error.Unsupported;
                return if (hm) |m| m.pattern else null;
            }
            const m = (re.search(in) catch return error.Unsupported) orelse return null;
            slots[2 * m.pattern] = m.span.start;
            slots[2 * m.pattern + 1] = m.span.end;
            return m.pattern;
        }

        pub fn which(self: *Self, in: h.Input, set: *h.PatternSet) error{Unsupported}!void {
            self.view().whichOverlapping(in, set) catch return error.Unsupported;
        }
    };
}

test "suite: dfa dense" {
    try h.runSuite(DfaAdapter(.dense));
}

test "suite: dfa dense minimized" {
    try h.runSuite(DfaAdapter(.dense_min));
}

test "suite: dfa sparse" {
    try h.runSuite(DfaAdapter(.sparse));
}

test "suite: dfa dense from bytes" {
    try h.runSuite(DfaAdapter(.dense_bytes));
}

test "suite: dfa sparse from bytes" {
    try h.runSuite(DfaAdapter(.sparse_bytes));
}
