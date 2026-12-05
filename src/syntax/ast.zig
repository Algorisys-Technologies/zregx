//! Abstract syntax tree for a regex pattern.
//!
//! The AST mirrors the pattern text closely and keeps a source span on every
//! node, so errors can point at the exact bytes. Semantic work (flags, case
//! folding, Unicode classes) happens later, in the translator (`translate.zig`).
//!
//! All nodes live in an arena owned by the parser's caller.
//!
//! The shape follows `regex-syntax::ast` (MIT/Apache-2.0).

const std = @import("std");

/// A half-open byte range [start, end) in the pattern.
pub const Span = struct {
    start: usize,
    end: usize,

    /// An empty span at `pos`, for errors that point between two bytes.
    pub fn splat(pos: usize) Span {
        return .{ .start = pos, .end = pos };
    }
};

/// One node of the AST. Large variants are pointers so the union stays small.
pub const Ast = union(enum) {
    /// An empty regex: matches everywhere.
    empty: Span,
    /// A set of flags, e.g. `(?is)`, that applies to the rest of the group.
    flags: SetFlags,
    literal: Literal,
    /// `.`
    dot: Span,
    assertion: Assertion,
    class_unicode: ClassUnicode,
    class_perl: ClassPerl,
    class_bracketed: *ClassBracketed,
    repetition: *Repetition,
    group: *Group,
    alternation: *Alternation,
    concat: *Concat,

    /// The pattern bytes this node covers.
    pub fn span(self: Ast) Span {
        return switch (self) {
            .empty, .dot => |s| s,
            .flags => |f| f.span,
            .literal => |l| l.span,
            .assertion => |a| a.span,
            .class_unicode => |c| c.span,
            .class_perl => |c| c.span,
            .class_bracketed => |c| c.span,
            .repetition => |r| r.span,
            .group => |g| g.span,
            .alternation => |a| a.span,
            .concat => |c| c.span,
        };
    }
};

/// Two or more branches joined by `|`.
pub const Alternation = struct { span: Span, asts: []Ast };
/// A sequence of nodes that match one after the other.
pub const Concat = struct { span: Span, asts: []Ast };

/// How a literal was written. The translator needs this to tell a raw byte from
/// a codepoint.
pub const LiteralKind = union(enum) {
    /// The character appeared as-is.
    verbatim,
    /// An escaped meta character, e.g. `\*`.
    meta,
    /// An escaped non-meta character that needs no escape, e.g. `\%`.
    superfluous,
    /// `\x7F`: two hex digits. Only this form may denote a raw byte.
    hex_x,
    /// `\x{..}`, `\u....`, `\u{..}`, `\U........`, `\U{..}`.
    hex_other,
    /// `\a \f \t \n \r \v`.
    special,
};

/// A single character in the pattern, with the codepoint it denotes.
pub const Literal = struct {
    span: Span,
    kind: LiteralKind,
    c: u21,

    /// The raw byte this literal denotes when Unicode mode is off. Only a
    /// fixed two-digit `\xNN` escape can name a byte above 0x7F.
    pub fn byte(self: Literal) ?u8 {
        if (self.kind == .hex_x and self.c <= 0xFF) return @intCast(self.c);
        return null;
    }
};

/// The zero-width assertions the syntax accepts. Each comment shows the source
/// form.
pub const AssertionKind = enum {
    start_line, // ^
    end_line, // $
    start_text, // \A
    end_text, // \z
    word_boundary, // \b
    not_word_boundary, // \B
    word_boundary_start, // \b{start}
    word_boundary_end, // \b{end}
    word_boundary_start_angle, // \<
    word_boundary_end_angle, // \>
    word_boundary_start_half, // \b{start-half}
    word_boundary_end_half, // \b{end-half}
};

/// A zero-width assertion, e.g. `^` or `\b`.
pub const Assertion = struct { span: Span, kind: AssertionKind };

/// The Perl class shorthands: `\d`, `\s` and `\w`.
pub const ClassPerlKind = enum { digit, space, word };

/// A Perl class such as `\d`. `negated` is set for the upper-case form, e.g.
/// `\D`.
pub const ClassPerl = struct { span: Span, kind: ClassPerlKind, negated: bool };

/// The POSIX class names allowed inside brackets, e.g. `[[:alpha:]]`.
pub const ClassAsciiKind = enum {
    alnum,
    alpha,
    ascii,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    word,
    xdigit,

    /// Looks up a POSIX class by its name. Returns null for an unknown name.
    pub fn fromName(name: []const u8) ?ClassAsciiKind {
        const map = std.StaticStringMap(ClassAsciiKind).initComptime(.{
            .{ "alnum", .alnum }, .{ "alpha", .alpha },   .{ "ascii", .ascii },
            .{ "blank", .blank }, .{ "cntrl", .cntrl },   .{ "digit", .digit },
            .{ "graph", .graph }, .{ "lower", .lower },   .{ "print", .print },
            .{ "punct", .punct }, .{ "space", .space },   .{ "upper", .upper },
            .{ "word", .word },   .{ "xdigit", .xdigit },
        });
        return map.get(name);
    }
};

/// A POSIX class such as `[[:alpha:]]`. `negated` is set for `[[:^alpha:]]`.
pub const ClassAscii = struct { span: Span, kind: ClassAsciiKind, negated: bool };

/// The three ways to write a Unicode class.
pub const ClassUnicodeKind = union(enum) {
    /// `\pL`
    one_letter: u21,
    /// `\p{Greek}`
    named: []const u8,
    /// `\p{sc=Greek}`, `\p{sc:Greek}`, `\p{sc!=Greek}`
    named_value: struct { negated_op: bool, name: []const u8, value: []const u8 },
};

/// A Unicode class such as `\pL` or `\p{Greek}`.
pub const ClassUnicode = struct {
    span: Span,
    /// `\P` instead of `\p`.
    negated: bool,
    kind: ClassUnicodeKind,

    /// Negated by `\P` or by `!=`; both together cancel out.
    pub fn isNegated(self: ClassUnicode) bool {
        return switch (self.kind) {
            .named_value => |nv| self.negated != nv.negated_op,
            else => self.negated,
        };
    }
};

/// A bracketed class such as `[a-z]`. `negated` is set for `[^...]`.
pub const ClassBracketed = struct {
    span: Span,
    negated: bool,
    kind: ClassSet,
};

/// The body of a bracketed class: one item, or a set operation on two classes.
pub const ClassSet = union(enum) {
    item: ClassSetItem,
    binary_op: *ClassSetBinaryOp,

    /// The pattern bytes this class body covers.
    pub fn span(self: ClassSet) Span {
        return switch (self) {
            .item => |i| i.span(),
            .binary_op => |b| b.span,
        };
    }
};

/// One item inside a bracketed class.
pub const ClassSetItem = union(enum) {
    empty: Span,
    literal: Literal,
    range: ClassSetRange,
    ascii: ClassAscii,
    unicode: ClassUnicode,
    perl: ClassPerl,
    bracketed: *ClassBracketed,
    @"union": ClassSetUnion,

    /// The pattern bytes this item covers.
    pub fn span(self: ClassSetItem) Span {
        return switch (self) {
            .empty => |s| s,
            .literal => |l| l.span,
            .range => |r| r.span,
            .ascii => |a| a.span,
            .unicode => |u| u.span,
            .perl => |p| p.span,
            .bracketed => |b| b.span,
            .@"union" => |u| u.span,
        };
    }
};

/// A range inside brackets, e.g. `a-z`. Both ends are inclusive.
pub const ClassSetRange = struct { span: Span, start: Literal, end: Literal };

/// Items that sit next to each other in brackets. The class is their union.
pub const ClassSetUnion = struct { span: Span, items: []ClassSetItem };

/// The set operators inside brackets: `&&`, `--` and `~~`.
pub const ClassSetBinaryOpKind = enum { intersection, difference, symmetric_difference };

/// A set operation on two bracketed classes, e.g. `[a-z&&[^aeiou]]`.
pub const ClassSetBinaryOp = struct {
    span: Span,
    kind: ClassSetBinaryOpKind,
    lhs: ClassSet,
    rhs: ClassSet,
};

/// The repetition operators: `?`, `*`, `+` and the `{..}` counted forms.
pub const RepetitionKind = union(enum) {
    zero_or_one,
    zero_or_more,
    one_or_more,
    exactly: u32,
    at_least: u32,
    bounded: struct { min: u32, max: u32 },
};

/// A repeated node. `op_span` covers only the operator, so errors can point at
/// it.
pub const Repetition = struct {
    span: Span,
    op_span: Span,
    kind: RepetitionKind,
    greedy: bool,
    ast: Ast,
};

/// The name of a named group. `index` is its capture group number.
pub const CaptureName = struct { span: Span, name: []const u8, index: u32 };

/// The kinds of group: numbered capture, named capture, or non-capturing with
/// flags.
pub const GroupKind = union(enum) {
    capture_index: u32,
    capture_name: struct { starts_with_p: bool, name: CaptureName },
    non_capturing: Flags,
};

/// A parenthesized group and the node inside it.
pub const Group = struct {
    span: Span,
    kind: GroupKind,
    ast: Ast,

    /// The inline flags of a non-capturing group, e.g. `(?i:...)`. Returns null
    /// for a capture group.
    pub fn flags(self: *const Group) ?Flags {
        return switch (self.kind) {
            .non_capturing => |f| f,
            else => null,
        };
    }
};

/// The inline flags. Each comment shows the flag letter.
pub const Flag = enum {
    case_insensitive, // i
    multi_line, // m
    dot_matches_new_line, // s
    swap_greed, // U
    unicode, // u
    crlf, // R
    ignore_whitespace, // x
};

/// One entry in a flag list: a flag or the `-` that negates the flags after it.
pub const FlagsItem = struct {
    span: Span,
    /// null means the negation marker `-`.
    flag: ?Flag,
};

/// A flag list as written, e.g. `is-m`.
pub const Flags = struct {
    span: Span,
    items: []FlagsItem,

    /// Whether `flag` is turned on (true), off (false) or not mentioned.
    pub fn flagState(self: Flags, flag: Flag) ?bool {
        var enable = true;
        for (self.items) |item| {
            if (item.flag) |f| {
                if (f == flag) return enable;
            } else enable = false;
        }
        return null;
    }
};

/// A standalone flag group, e.g. `(?is)`, with its flag list.
pub const SetFlags = struct { span: Span, flags: Flags };
