//! Runs the Rust `regex` test suite against every engine. See harness.zig.

const std = @import("std");
const zregx = @import("zregx");
const h = @import("harness.zig");

test {
    _ = @import("suite_backtrack.zig");
    _ = @import("suite_onepass.zig");
    _ = @import("suite_lazy.zig");
    _ = @import("suite_dfa.zig");
    _ = @import("suite_meta.zig");
    _ = @import("suite_overlapping.zig");
    _ = @import("fuzz.zig");
    _ = @import("suite_stream.zig");
    _ = @import("fuzz_stream.zig");
    _ = @import("doc_examples.zig");
}

const PikeVMAdapter = struct {
    pub const name = "pikevm";
    vm: zregx.PikeVM,
    cache: zregx.engine.pikevm.Cache,

    pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?PikeVMAdapter {
        const vm: zregx.PikeVM = .{ .nfa = nfa, .match_kind = t.matchKind().? };
        return .{ .vm = vm, .cache = try vm.createCache(gpa) };
    }
    pub fn deinit(self: *PikeVMAdapter) void {
        self.cache.deinit();
    }
    pub fn search(self: *PikeVMAdapter, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
        return self.vm.searchSlots(&self.cache, in, slots);
    }
    pub fn which(self: *PikeVMAdapter, in: h.Input, set: *h.PatternSet) error{Unsupported}!void {
        self.vm.whichOverlappingMatches(&self.cache, in, set);
    }
};

/// The public API, compiled from the pattern text.
const RegexAdapter = struct {
    pub const name = "regex";
    re: zregx.Regex,
    cache: zregx.Cache,
    gpa: h.Allocator,

    pub fn build(gpa: h.Allocator, t: *const h.Test, nfa: *const h.NFA) !?RegexAdapter {
        _ = nfa;
        var re = try zregx.Regex.compileMany(gpa, t.regexes, .{
            .case_insensitive = t.case_insensitive,
            .unicode = t.unicode,
            .utf8 = t.utf8,
            .line_terminator = t.line_terminator,
            .match_kind = t.matchKind().?,
        });
        errdefer re.deinit();
        return .{ .re = re, .cache = try re.createCache(gpa), .gpa = gpa };
    }
    pub fn deinit(self: *RegexAdapter) void {
        self.cache.deinit();
        self.re.deinit();
    }
    pub fn search(self: *RegexAdapter, in: h.Input, slots: []?usize) error{Unsupported}!?h.PatternID {
        if (slots.len == 0) {
            if (in.earliest) return if (self.re.isMatchInput(&self.cache, in)) 0 else null;
            const m = self.re.search(&self.cache, in) orelse return null;
            return m.pattern;
        }
        if (slots.len == self.re.nfa.group_info.implicitSlotLen()) {
            const m = self.re.search(&self.cache, in) orelse return null;
            slots[2 * m.pattern] = m.span.start;
            slots[2 * m.pattern + 1] = m.span.end;
            return m.pattern;
        }
        var caps: zregx.Captures = .{ .gpa = self.gpa, .slots = slots, .pattern = null, .group_info = &self.re.nfa.group_info };
        if (!self.re.searchCaptures(&self.cache, in, &caps)) return null;
        return caps.pattern;
    }
    pub fn which(self: *RegexAdapter, in: h.Input, set: *h.PatternSet) error{Unsupported}!void {
        self.re.whichMatches(&self.cache, in, set);
    }
    pub fn overlapping(self: *RegexAdapter, gpa: h.Allocator, in: h.Input, out: *std.ArrayList(zregx.Match)) error{ Unsupported, OutOfMemory }!void {
        var it = self.re.overlappingIter(&self.cache, in);
        while (it.next()) |m| try out.append(gpa, m);
    }
};

test "suite: pikevm" {
    try h.runSuite(PikeVMAdapter);
}

test "suite: regex" {
    try h.runSuite(RegexAdapter);
}
