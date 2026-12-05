//! Syntax errors with source spans.

const std = @import("std");
const Span = @import("ast.zig").Span;

/// What went wrong. Names follow `regex-syntax`'s error kinds so the two
/// libraries can be compared.
pub const ErrorKind = enum {
    // Parse errors.
    capture_limit_exceeded,
    class_escape_invalid,
    class_range_invalid,
    class_range_literal,
    class_unclosed,
    decimal_empty,
    decimal_invalid,
    escape_hex_empty,
    escape_hex_invalid,
    escape_hex_invalid_digit,
    escape_unexpected_eof,
    escape_unrecognized,
    flag_dangling_negation,
    flag_duplicate,
    flag_repeated_negation,
    flag_unexpected_eof,
    flag_unrecognized,
    group_name_duplicate,
    group_name_empty,
    group_name_invalid,
    group_name_unexpected_eof,
    group_unclosed,
    group_unopened,
    nest_limit_exceeded,
    repetition_count_invalid,
    repetition_count_decimal_empty,
    repetition_count_unclosed,
    repetition_missing,
    special_word_boundary_unclosed,
    special_word_boundary_unrecognized,
    special_word_or_repetition_unexpected_eof,
    unicode_class_invalid,
    unsupported_backreference,
    unsupported_look_around,
    pattern_invalid_utf8,
    // Translation errors.
    unicode_not_allowed,
    invalid_utf8,
    invalid_line_terminator,
    unicode_property_not_found,
    unicode_property_value_not_found,
    unicode_perl_class_not_found,
    unicode_case_unavailable,
    // Compilation errors.
    nfa_too_big,
    too_many_patterns,

    /// A short, human-readable description of the error.
    pub fn message(self: ErrorKind) []const u8 {
        return switch (self) {
            .capture_limit_exceeded => "exceeded the maximum number of capturing groups",
            .class_escape_invalid => "invalid escape sequence found in character class",
            .class_range_invalid => "invalid character class range, the start must be <= the end",
            .class_range_literal => "invalid range boundary, must be a literal",
            .class_unclosed => "unclosed character class",
            .decimal_empty => "decimal literal empty",
            .decimal_invalid => "decimal literal invalid",
            .escape_hex_empty => "hexadecimal literal empty",
            .escape_hex_invalid => "hexadecimal literal is not a Unicode scalar value",
            .escape_hex_invalid_digit => "invalid hexadecimal digit",
            .escape_unexpected_eof => "incomplete escape sequence, reached end of pattern prematurely",
            .escape_unrecognized => "unrecognized escape sequence",
            .flag_dangling_negation => "dangling flag negation operator",
            .flag_duplicate => "duplicate flag",
            .flag_repeated_negation => "flag negation operator repeated",
            .flag_unexpected_eof => "expected flag but got end of regex",
            .flag_unrecognized => "unrecognized flag",
            .group_name_duplicate => "duplicate capture group name",
            .group_name_empty => "empty capture group name",
            .group_name_invalid => "invalid capture group character",
            .group_name_unexpected_eof => "unclosed capture group name",
            .group_unclosed => "unclosed group",
            .group_unopened => "unopened group",
            .nest_limit_exceeded => "exceed the maximum number of nested parentheses/brackets",
            .repetition_count_invalid => "invalid repetition count range, the start must be <= the end",
            .repetition_count_decimal_empty => "repetition quantifier expects a valid decimal",
            .repetition_count_unclosed => "unclosed counted repetition",
            .repetition_missing => "repetition operator missing expression",
            .special_word_boundary_unclosed => "special word boundary assertion is either unclosed or contains an invalid character",
            .special_word_boundary_unrecognized => "unrecognized special word boundary assertion, valid choices are: start, end, start-half or end-half",
            .special_word_or_repetition_unexpected_eof => "found either the beginning of a special word boundary or a bounded repetition on a \\b with an opening brace, but no closing brace",
            .unicode_class_invalid => "invalid Unicode character class",
            .unsupported_backreference => "backreferences are not supported",
            .unsupported_look_around => "look-around, including look-ahead and look-behind, is not supported",
            .pattern_invalid_utf8 => "pattern is not valid UTF-8",
            .unicode_not_allowed => "Unicode not allowed here",
            .invalid_utf8 => "pattern can match invalid UTF-8",
            .invalid_line_terminator => "invalid line terminator, must be ASCII",
            .unicode_property_not_found => "Unicode property not found",
            .unicode_property_value_not_found => "Unicode property value not found",
            .unicode_perl_class_not_found => "Unicode-aware Perl class not found (make sure the unicode-perl feature is enabled)",
            .unicode_case_unavailable => "Unicode-aware case insensitivity matching is not available (make sure the unicode-case feature is enabled)",
            .nfa_too_big => "compiled regex exceeds size limit",
            .too_many_patterns => "too many patterns",
        };
    }
};

/// Filled in when compiling a pattern fails, if the caller passes one.
pub const Diagnostic = struct {
    kind: ErrorKind = .group_unclosed,
    /// Where in the pattern the problem is.
    span: Span = .{ .start = 0, .end = 0 },
    /// Which pattern, when compiling several.
    pattern_index: usize = 0,

    /// A short, human-readable description of the error.
    pub fn message(self: Diagnostic) []const u8 {
        return self.kind.message();
    }

    /// Writes `regex parse error:` plus the pattern line with a caret
    /// underline, in the style of Rust's `regex`.
    pub fn format(self: Diagnostic, pattern: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("regex parse error:\n    ");
        try w.writeAll(pattern);
        try w.writeAll("\n    ");
        const start = @min(self.span.start, pattern.len);
        const end = @min(@max(self.span.end, start + 1), pattern.len + 1);
        // Count codepoints, not bytes, so the caret lines up.
        var i: usize = 0;
        while (i < start) : (i += 1) {
            if (pattern[i] & 0xC0 != 0x80) try w.writeByte(' ');
        }
        while (i < end) : (i += 1) {
            if (i >= pattern.len or pattern[i] & 0xC0 != 0x80) try w.writeByte('^');
        }
        try w.print("\nerror: {s}", .{self.message()});
    }
};
