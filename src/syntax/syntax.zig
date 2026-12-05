//! Pattern → HIR in one call.

const std = @import("std");
pub const ast = @import("ast.zig");
pub const hir = @import("hir.zig");
pub const interval = @import("interval.zig");
pub const parser = @import("parser.zig");
pub const translate = @import("translate.zig");
pub const err = @import("error.zig");

pub const Hir = hir.Hir;
pub const Diagnostic = err.Diagnostic;
pub const ErrorKind = err.ErrorKind;

/// Options for both parsing and translation. See `parser.Config` and
/// `translate.Config` for what each field does.
pub const Config = struct {
    /// Start in `x` mode (ignore whitespace, allow `#` comments).
    ignore_whitespace: bool = false,
    nest_limit: u32 = 250,
    octal: bool = false,
    utf8: bool = true,
    line_terminator: u8 = '\n',
    case_insensitive: bool = false,
    multi_line: bool = false,
    dot_matches_new_line: bool = false,
    swap_greed: bool = false,
    unicode: bool = true,
    crlf: bool = false,
};

/// The errors `parse` can return. `Syntax` means a bad pattern; `diag` has the
/// details.
pub const Error = error{ Syntax, OutOfMemory };

/// Parse and translate `pattern`. All memory comes from `arena`.
pub fn parse(arena: std.mem.Allocator, pattern: []const u8, config: Config, diag: ?*Diagnostic) Error!Hir {
    const tree = try parser.parse(arena, pattern, .{
        .ignore_whitespace = config.ignore_whitespace,
        .nest_limit = config.nest_limit,
        .octal = config.octal,
    }, diag);
    return translate.translate(arena, pattern, tree, .{
        .utf8 = config.utf8,
        .line_terminator = config.line_terminator,
        .case_insensitive = config.case_insensitive,
        .multi_line = config.multi_line,
        .dot_matches_new_line = config.dot_matches_new_line,
        .swap_greed = config.swap_greed,
        .unicode = config.unicode,
        .crlf = config.crlf,
    }, diag);
}

const testing = std.testing;

fn expectTranslateErr(pattern: []const u8, config: Config, kind: ErrorKind) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), pattern, config, &d));
    try testing.expectEqual(kind, d.kind);
}

test "translate" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const lit = try parse(a, "abc", .{}, null);
    try testing.expectEqualStrings("abc", lit.kind.literal);

    const ci = try parse(a, "(?i)a", .{}, null);
    try testing.expect(ci.kind == .class);

    const ci_bytes = try parse(a, "(?i-u)a", .{}, null);
    try testing.expectEqual(@as(usize, 2), ci_bytes.kind.class.bytes.len);

    const cap = try parse(a, "(?P<x>a)(b)", .{}, null);
    try testing.expectEqual(@as(usize, 2), cap.props.explicit_captures_len);

    const cls = try parse(a, "[a-c&&b-z]", .{}, null);
    try testing.expectEqual(@as(u21, 'b'), cls.kind.class.unicode[0].start);
    try testing.expectEqual(@as(u21, 'c'), cls.kind.class.unicode[0].end);

    const dot = try parse(a, ".", .{}, null);
    try testing.expectEqual(@as(usize, 2), dot.kind.class.unicode.len);

    const neg = try parse(a, "(?-u)[^a]", .{ .utf8 = false }, null);
    try testing.expectEqual(@as(usize, 2), neg.kind.class.bytes.len);

    const lazy = try parse(a, "(?U)a*", .{}, null);
    try testing.expect(!lazy.kind.repetition.greedy);

    const m = try parse(a, "(?m)^$", .{}, null);
    try testing.expectEqual(hir.Look.start_lf, m.kind.concat[0].kind.look);
}

test "translate errors" {
    try expectTranslateErr("(?-u)\\xFF", .{}, .invalid_utf8);
    try expectTranslateErr("(?-u).", .{}, .invalid_utf8);
    try expectTranslateErr("(?-u)[^a]", .{}, .invalid_utf8);
    try expectTranslateErr("(?-u)\\W", .{}, .invalid_utf8);
    try expectTranslateErr("(?-u)\\pL", .{}, .unicode_not_allowed);
    try expectTranslateErr("(?-u)[☃]", .{ .utf8 = false }, .unicode_not_allowed);
    try expectTranslateErr("\\p{NotAThing}", .{}, .unicode_property_not_found);
}
