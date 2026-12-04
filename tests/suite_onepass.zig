//! Suite adapter for the one-pass DFA (see harness.zig).

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");

const onepass = zregx.engine.onepass;

const OnePassAdapter = struct {
    pub const name = "onepass";
    dfa: onepass.DFA,
    cache: onepass.Cache,

    pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?OnePassAdapter {
        var dfa = onepass.DFA.build(gpa, nfa, .{ .match_kind = t.matchKind().? }) catch |e| switch (e) {
            // Not one-pass, or uses an assertion the DFA cannot encode.
            error.NotOnePass, error.UnsupportedLook, error.TooManyStates, error.TooManyPatterns, error.ExceededSizeLimit => return null,
            error.OutOfMemory => return e,
        };
        errdefer dfa.deinit();
        return .{ .dfa = dfa, .cache = try dfa.createCache(gpa) };
    }
    pub fn deinit(self: *OnePassAdapter) void {
        self.cache.deinit();
        self.dfa.deinit();
    }
    pub fn search(self: *OnePassAdapter, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
        // Unanchored searches are unsupported unless the regex anchors
        // itself; overlapping searches have no `which` here and are
        // skipped by the harness.
        return self.dfa.searchSlots(&self.cache, in, slots) catch error.Unsupported;
    }
};

test "suite: onepass" {
    try h.runSuite(OnePassAdapter);
}
