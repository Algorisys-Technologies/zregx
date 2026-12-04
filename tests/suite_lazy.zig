//! Suite adapter for the lazy DFA (forward + reverse). See harness.zig.
//!
//! The lazy DFA reports match spans but not groups, so capture checks are
//! skipped. Searches that quit (non-ASCII byte with a Unicode `\b`) or give
//! up are skipped too; the meta engine sends those to an NFA engine.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");
const lazy = zregx.engine.lazy;

const LazyAdapter = struct {
    pub const name = "lazy";
    arena: std.heap.ArenaAllocator,
    rev_nfa: *h.NFA,
    re: lazy.LazyRegex,
    cache: lazy.LazyRegex.RegexCache,
    implicit_slots: usize,
    gpa: h.Allocator,

    pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?LazyAdapter {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const hirs = try arena.allocator().alloc(zregx.syntax.Hir, t.regexes.len);
        for (t.regexes, 0..) |p, i| hirs[i] = try zregx.syntax.parse(arena.allocator(), p, t.syntaxConfig(), null);
        const rev_nfa = try gpa.create(h.NFA);
        errdefer gpa.destroy(rev_nfa);
        rev_nfa.* = try zregx.nfa.compile(gpa, hirs, .{
            .reverse = true,
            .which_captures = .none,
            .utf8 = t.utf8,
            .line_terminator = t.line_terminator,
        });
        errdefer rev_nfa.deinit();
        const re = lazy.LazyRegex.init(nfa, rev_nfa, .{ .match_kind = t.matchKind().? }) catch |e| switch (e) {
            // A huge NFA: Rust's lazy DFA refuses it too.
            error.CacheTooSmall => {
                rev_nfa.deinit();
                gpa.destroy(rev_nfa);
                arena.deinit();
                return null;
            },
            else => return e,
        };
        return .{
            .arena = arena,
            .rev_nfa = rev_nfa,
            .re = re,
            .cache = try re.createCache(gpa),
            .implicit_slots = nfa.group_info.implicitSlotLen(),
            .gpa = gpa,
        };
    }

    pub fn deinit(self: *LazyAdapter) void {
        self.cache.deinit();
        self.rev_nfa.deinit();
        self.gpa.destroy(self.rev_nfa);
        self.arena.deinit();
    }

    pub fn search(self: *LazyAdapter, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
        if (slots.len > self.implicit_slots) return error.Unsupported;
        if (slots.len == 0) {
            const hm = self.re.fwd.searchFwd(&self.cache.fwd, in, null) catch return error.Unsupported;
            return if (hm) |m| m.pattern else null;
        }
        const m = (self.re.search(&self.cache, in, null) catch return error.Unsupported) orelse return null;
        slots[2 * m.pattern] = m.span.start;
        slots[2 * m.pattern + 1] = m.span.end;
        return m.pattern;
    }
};

test "suite: lazy" {
    try h.runSuite(LazyAdapter);
}
