//! Pattern text → AST.
//!
//! The parser is iterative: groups and nested classes use explicit stacks, so
//! deeply nested input cannot overflow the call stack. A separate pass then
//! enforces the nesting limit before any recursive pass runs on the tree.
//!
//! Ported from `regex-syntax::ast::parse` (MIT/Apache-2.0), including its
//! error kinds and edge cases, so both libraries accept the same patterns.

const std = @import("std");
const ast = @import("ast.zig");
const err_mod = @import("error.zig");
const unicode = @import("../unicode/unicode.zig");

const Allocator = std.mem.Allocator;
const Ast = ast.Ast;
const Span = ast.Span;
const ErrorKind = err_mod.ErrorKind;
const Diagnostic = err_mod.Diagnostic;

/// Options for the parser.
pub const Config = struct {
    /// Start in `x` mode.
    ignore_whitespace: bool = false,
    /// Maximum nesting depth of groups, classes and repetitions.
    nest_limit: u32 = 250,
    /// Accept `\123` octal escapes. Off by default, so `\1` reports that
    /// backreferences are unsupported.
    octal: bool = false,
};

/// The errors `parse` can return. `Syntax` means a bad pattern; `diag` has the
/// details.
pub const Error = error{ Syntax, OutOfMemory };

/// Parse `pattern`. Every node is allocated in `arena`. On a syntax error,
/// `diag` (if given) says what and where.
pub fn parse(arena: Allocator, pattern: []const u8, config: Config, diag: ?*Diagnostic) Error!Ast {
    var p: Parser = .{
        .arena = arena,
        .pattern = pattern,
        .config = config,
        .ignore_ws = config.ignore_whitespace,
        .diag = diag,
    };
    if (!std.unicode.utf8ValidateSlice(pattern)) {
        return p.fail(.{ .start = 0, .end = pattern.len }, .pattern_invalid_utf8);
    }
    const tree = try p.parseAll();
    var limiter: NestLimiter = .{ .p = &p };
    try limiter.check(tree);
    return tree;
}

/// A concatenation being built. Turned into an `Ast` when finished.
const ConcatBuilder = struct {
    span: Span,
    asts: std.ArrayList(Ast) = .empty,

    fn intoAst(self: *ConcatBuilder, arena: Allocator) Allocator.Error!Ast {
        return switch (self.asts.items.len) {
            0 => .{ .empty = self.span },
            1 => self.asts.items[0],
            else => blk: {
                const c = try arena.create(ast.Concat);
                c.* = .{ .span = self.span, .asts = try self.asts.toOwnedSlice(arena) };
                break :blk .{ .concat = c };
            },
        };
    }
};

const AltBuilder = struct {
    span: Span,
    asts: std.ArrayList(Ast) = .empty,

    fn intoAst(self: *AltBuilder, arena: Allocator) Allocator.Error!Ast {
        return switch (self.asts.items.len) {
            0 => .{ .empty = self.span },
            1 => self.asts.items[0],
            else => blk: {
                const a = try arena.create(ast.Alternation);
                a.* = .{ .span = self.span, .asts = try self.asts.toOwnedSlice(arena) };
                break :blk .{ .alternation = a };
            },
        };
    }
};

const GroupState = union(enum) {
    group: struct { concat: ConcatBuilder, group: *ast.Group, ignore_ws: bool },
    alternation: AltBuilder,
};

const UnionBuilder = struct {
    span: Span,
    items: std.ArrayList(ast.ClassSetItem) = .empty,

    fn push(self: *UnionBuilder, arena: Allocator, item: ast.ClassSetItem) Allocator.Error!void {
        if (self.items.items.len == 0) self.span.start = item.span().start;
        self.span.end = item.span().end;
        try self.items.append(arena, item);
    }

    fn intoItem(self: *UnionBuilder, arena: Allocator) Allocator.Error!ast.ClassSetItem {
        return switch (self.items.items.len) {
            0 => .{ .empty = self.span },
            1 => self.items.items[0],
            else => .{ .@"union" = .{ .span = self.span, .items = try self.items.toOwnedSlice(arena) } },
        };
    }
};

const ClassState = union(enum) {
    open: struct { @"union": UnionBuilder, set: *ast.ClassBracketed },
    op: struct { kind: ast.ClassSetBinaryOpKind, lhs: ast.ClassSet },
};

/// A single item parsed by `parsePrimitive` / `parseEscape`.
const Primitive = union(enum) {
    literal: ast.Literal,
    assertion: ast.Assertion,
    dot: Span,
    perl: ast.ClassPerl,
    unicode: ast.ClassUnicode,

    fn span(self: Primitive) Span {
        return switch (self) {
            .literal => |l| l.span,
            .assertion => |a| a.span,
            .dot => |s| s,
            .perl => |p| p.span,
            .unicode => |u| u.span,
        };
    }

    fn intoAst(self: Primitive) Ast {
        return switch (self) {
            .literal => |l| .{ .literal = l },
            .assertion => |a| .{ .assertion = a },
            .dot => |s| .{ .dot = s },
            .perl => |p| .{ .class_perl = p },
            .unicode => |u| .{ .class_unicode = u },
        };
    }
};

const Parser = struct {
    arena: Allocator,
    pattern: []const u8,
    config: Config,
    pos: usize = 0,
    ignore_ws: bool,
    capture_index: u32 = 0,
    capture_names: std.ArrayList(ast.CaptureName) = .empty,
    stack_group: std.ArrayList(GroupState) = .empty,
    stack_class: std.ArrayList(ClassState) = .empty,
    diag: ?*Diagnostic,

    fn fail(self: *Parser, span: Span, kind: ErrorKind) Error {
        if (self.diag) |d| d.* = .{ .kind = kind, .span = span };
        return error.Syntax;
    }

    // ---- cursor ------------------------------------------------------

    fn isEof(self: *const Parser) bool {
        return self.pos >= self.pattern.len;
    }

    /// The codepoint at the cursor. Must not be at EOF.
    fn char(self: *const Parser) u21 {
        return self.charAt(self.pos);
    }

    fn charAt(self: *const Parser, i: usize) u21 {
        const len = std.unicode.utf8ByteSequenceLength(self.pattern[i]) catch unreachable;
        return std.unicode.utf8Decode(self.pattern[i..][0..len]) catch unreachable;
    }

    fn charLen(self: *const Parser) usize {
        return std.unicode.utf8ByteSequenceLength(self.pattern[self.pos]) catch unreachable;
    }

    /// Move past the current char. Returns false at EOF.
    fn bump(self: *Parser) bool {
        if (self.isEof()) return false;
        self.pos += self.charLen();
        return !self.isEof();
    }

    fn bumpIf(self: *Parser, prefix: []const u8) bool {
        if (std.mem.startsWith(u8, self.pattern[self.pos..], prefix)) {
            self.pos += prefix.len;
            return true;
        }
        return false;
    }

    fn bumpAndBumpSpace(self: *Parser) bool {
        if (!self.bump()) return false;
        self.bumpSpace();
        return !self.isEof();
    }

    /// In `x` mode, skip whitespace and `#` comments.
    fn bumpSpace(self: *Parser) void {
        if (!self.ignore_ws) return;
        while (!self.isEof()) {
            const c = self.char();
            if (isWhitespace(c)) {
                _ = self.bump();
            } else if (c == '#') {
                _ = self.bump();
                while (!self.isEof()) {
                    const cc = self.char();
                    _ = self.bump();
                    if (cc == '\n') break;
                }
            } else break;
        }
    }

    fn peek(self: *const Parser) ?u21 {
        if (self.isEof()) return null;
        const next = self.pos + self.charLen();
        if (next >= self.pattern.len) return null;
        return self.charAt(next);
    }

    fn peekSpace(self: *const Parser) ?u21 {
        if (!self.ignore_ws) return self.peek();
        if (self.isEof()) return null;
        var i = self.pos + self.charLen();
        var in_comment = false;
        while (i < self.pattern.len) {
            const c = self.charAt(i);
            const len = std.unicode.utf8ByteSequenceLength(self.pattern[i]) catch unreachable;
            if (isWhitespace(c)) {
                // skip
            } else if (!in_comment and c == '#') {
                in_comment = true;
            } else if (in_comment and c == '\n') {
                in_comment = false;
            } else if (!in_comment) {
                return c;
            }
            i += len;
        }
        return null;
    }

    fn spanHere(self: *const Parser) Span {
        return Span.splat(self.pos);
    }

    fn spanChar(self: *const Parser) Span {
        return .{ .start = self.pos, .end = self.pos + self.charLen() };
    }

    // ---- top level ---------------------------------------------------

    fn parseAll(self: *Parser) Error!Ast {
        var concat: ConcatBuilder = .{ .span = self.spanHere() };
        while (true) {
            self.bumpSpace();
            if (self.isEof()) break;
            switch (self.char()) {
                '(' => concat = try self.pushGroup(concat),
                ')' => concat = try self.popGroup(concat),
                '|' => concat = try self.pushAlternate(concat),
                '[' => {
                    const class = try self.parseSetClass();
                    try concat.asts.append(self.arena, .{ .class_bracketed = class });
                },
                '?' => try self.parseUncountedRepetition(&concat, .zero_or_one),
                '*' => try self.parseUncountedRepetition(&concat, .zero_or_more),
                '+' => try self.parseUncountedRepetition(&concat, .one_or_more),
                '{' => try self.parseCountedRepetition(&concat),
                else => {
                    const prim = try self.parsePrimitive();
                    try concat.asts.append(self.arena, prim.intoAst());
                },
            }
        }
        return self.popGroupEnd(&concat);
    }

    fn pushAlternate(self: *Parser, concat_in: ConcatBuilder) Error!ConcatBuilder {
        var concat = concat_in;
        concat.span.end = self.pos;
        const item = try concat.intoAst(self.arena);
        if (self.stack_group.items.len > 0) {
            const top = &self.stack_group.items[self.stack_group.items.len - 1];
            if (top.* == .alternation) {
                try top.alternation.asts.append(self.arena, item);
                _ = self.bump();
                return .{ .span = self.spanHere() };
            }
        }
        var alt: AltBuilder = .{ .span = .{ .start = concat.span.start, .end = self.pos } };
        try alt.asts.append(self.arena, item);
        try self.stack_group.append(self.arena, .{ .alternation = alt });
        _ = self.bump();
        return .{ .span = self.spanHere() };
    }

    fn pushGroup(self: *Parser, concat_in: ConcatBuilder) Error!ConcatBuilder {
        var concat = concat_in;
        const res = try self.parseGroup();
        switch (res) {
            .flags => |set| {
                if (set.flags.flagState(.ignore_whitespace)) |v| self.ignore_ws = v;
                try concat.asts.append(self.arena, .{ .flags = set });
                return concat;
            },
            .group => |group| {
                const old = self.ignore_ws;
                const new = if (group.flags()) |f| f.flagState(.ignore_whitespace) orelse old else old;
                try self.stack_group.append(self.arena, .{ .group = .{ .concat = concat, .group = group, .ignore_ws = old } });
                self.ignore_ws = new;
                return .{ .span = self.spanHere() };
            },
        }
    }

    fn popGroup(self: *Parser, group_concat_in: ConcatBuilder) Error!ConcatBuilder {
        var group_concat = group_concat_in;
        const top = self.stack_group.pop() orelse return self.fail(self.spanChar(), .group_unopened);
        var prior: ConcatBuilder = undefined;
        var group: *ast.Group = undefined;
        var alt: ?AltBuilder = null;
        switch (top) {
            .group => |g| {
                prior = g.concat;
                group = g.group;
                self.ignore_ws = g.ignore_ws;
            },
            .alternation => |a| {
                const below = self.stack_group.pop() orelse return self.fail(self.spanChar(), .group_unopened);
                switch (below) {
                    .group => |g| {
                        prior = g.concat;
                        group = g.group;
                        self.ignore_ws = g.ignore_ws;
                        alt = a;
                    },
                    .alternation => return self.fail(self.spanChar(), .group_unopened),
                }
            },
        }
        group_concat.span.end = self.pos;
        _ = self.bump();
        group.span.end = self.pos;
        if (alt) |*a| {
            a.span.end = group_concat.span.end;
            try a.asts.append(self.arena, try group_concat.intoAst(self.arena));
            group.ast = try a.intoAst(self.arena);
        } else {
            group.ast = try group_concat.intoAst(self.arena);
        }
        try prior.asts.append(self.arena, .{ .group = group });
        return prior;
    }

    fn popGroupEnd(self: *Parser, concat: *ConcatBuilder) Error!Ast {
        concat.span.end = self.pos;
        const top = self.stack_group.pop();
        const result: Ast = if (top) |t| switch (t) {
            .alternation => |a_in| blk: {
                var a = a_in;
                a.span.end = self.pos;
                try a.asts.append(self.arena, try concat.intoAst(self.arena));
                break :blk try a.intoAst(self.arena);
            },
            .group => |g| return self.fail(g.group.span, .group_unclosed),
        } else try concat.intoAst(self.arena);
        if (self.stack_group.pop()) |t| switch (t) {
            .alternation => unreachable,
            .group => |g| return self.fail(g.group.span, .group_unclosed),
        };
        return result;
    }

    // ---- repetition --------------------------------------------------

    fn popRepeatable(self: *Parser, concat: *ConcatBuilder) Error!Ast {
        const last = concat.asts.pop() orelse return self.fail(self.spanHere(), .repetition_missing);
        switch (last) {
            .empty, .flags => return self.fail(self.spanHere(), .repetition_missing),
            else => return last,
        }
    }

    fn parseUncountedRepetition(self: *Parser, concat: *ConcatBuilder, kind: ast.RepetitionKind) Error!void {
        const op_start = self.pos;
        const sub = try self.popRepeatable(concat);
        var greedy = true;
        if (self.bump() and self.char() == '?') {
            greedy = false;
            _ = self.bump();
        }
        const rep = try self.arena.create(ast.Repetition);
        rep.* = .{
            .span = .{ .start = sub.span().start, .end = self.pos },
            .op_span = .{ .start = op_start, .end = self.pos },
            .kind = kind,
            .greedy = greedy,
            .ast = sub,
        };
        try concat.asts.append(self.arena, .{ .repetition = rep });
    }

    const DecimalResult = union(enum) { ok: u32, empty: Span, invalid: Span };

    fn parseCountedRepetition(self: *Parser, concat: *ConcatBuilder) Error!void {
        const start = self.pos;
        const sub = try self.popRepeatable(concat);
        if (!self.bumpAndBumpSpace()) return self.fail(.{ .start = start, .end = self.pos }, .repetition_count_unclosed);
        const count_start = self.parseDecimal();
        if (self.isEof()) return self.fail(.{ .start = start, .end = self.pos }, .repetition_count_unclosed);
        var kind: ast.RepetitionKind = undefined;
        if (self.char() == ',') {
            if (!self.bumpAndBumpSpace()) return self.fail(.{ .start = start, .end = self.pos }, .repetition_count_unclosed);
            if (self.char() != '}') {
                const min = try self.decimalOk(count_start);
                const max = try self.decimalOk(self.parseDecimal());
                kind = .{ .bounded = .{ .min = min, .max = max } };
            } else {
                kind = .{ .at_least = try self.decimalOk(count_start) };
            }
        } else {
            kind = .{ .exactly = try self.decimalOk(count_start) };
        }
        if (self.isEof() or self.char() != '}') return self.fail(.{ .start = start, .end = self.pos }, .repetition_count_unclosed);
        var greedy = true;
        if (self.bumpAndBumpSpace() and self.char() == '?') {
            greedy = false;
            _ = self.bump();
        }
        const op_span: Span = .{ .start = start, .end = self.pos };
        if (kind == .bounded and kind.bounded.min > kind.bounded.max) return self.fail(op_span, .repetition_count_invalid);
        const rep = try self.arena.create(ast.Repetition);
        rep.* = .{
            .span = .{ .start = sub.span().start, .end = self.pos },
            .op_span = op_span,
            .kind = kind,
            .greedy = greedy,
            .ast = sub,
        };
        try concat.asts.append(self.arena, .{ .repetition = rep });
    }

    fn decimalOk(self: *Parser, r: DecimalResult) Error!u32 {
        return switch (r) {
            .ok => |n| n,
            .empty => |s| self.fail(s, .repetition_count_decimal_empty),
            .invalid => |s| self.fail(s, .decimal_invalid),
        };
    }

    fn parseDecimal(self: *Parser) DecimalResult {
        while (!self.isEof() and isWhitespace(self.char())) _ = self.bump();
        const start = self.pos;
        var value: u64 = 0;
        var digits: usize = 0;
        var overflow = false;
        while (!self.isEof() and self.char() >= '0' and self.char() <= '9') {
            value = value * 10 + (self.char() - '0');
            if (value > std.math.maxInt(u32)) overflow = true;
            digits += 1;
            _ = self.bumpAndBumpSpace();
        }
        const span: Span = .{ .start = start, .end = self.pos };
        while (!self.isEof() and isWhitespace(self.char())) _ = self.bumpAndBumpSpace();
        if (digits == 0) return .{ .empty = span };
        if (overflow) return .{ .invalid = span };
        return .{ .ok = @intCast(value) };
    }

    // ---- groups and flags --------------------------------------------

    const GroupResult = union(enum) { flags: ast.SetFlags, group: *ast.Group };

    fn parseGroup(self: *Parser) Error!GroupResult {
        const open_span = self.spanChar();
        _ = self.bump();
        self.bumpSpace();
        if (self.bumpIf("?=") or self.bumpIf("?!") or self.bumpIf("?<=") or self.bumpIf("?<!")) {
            return self.fail(.{ .start = open_span.start, .end = self.pos }, .unsupported_look_around);
        }
        const inner_span = self.spanHere();
        var starts_with_p = true;
        const named = self.bumpIf("?P<") or blk: {
            starts_with_p = false;
            break :blk self.bumpIf("?<");
        };
        if (named) {
            const index = try self.nextCaptureIndex(open_span);
            const name = try self.parseCaptureName(index);
            const g = try self.arena.create(ast.Group);
            g.* = .{ .span = open_span, .kind = .{ .capture_name = .{ .starts_with_p = starts_with_p, .name = name } }, .ast = .{ .empty = self.spanHere() } };
            return .{ .group = g };
        } else if (self.bumpIf("?")) {
            if (self.isEof()) return self.fail(open_span, .group_unclosed);
            const flags = try self.parseFlags();
            const char_end = self.char();
            _ = self.bump();
            if (char_end == ')') {
                // `(?)` is read as a repetition operator with nothing to repeat.
                if (flags.items.len == 0) return self.fail(inner_span, .repetition_missing);
                return .{ .flags = .{ .span = .{ .start = open_span.start, .end = self.pos }, .flags = flags } };
            }
            std.debug.assert(char_end == ':');
            const g = try self.arena.create(ast.Group);
            g.* = .{ .span = open_span, .kind = .{ .non_capturing = flags }, .ast = .{ .empty = self.spanHere() } };
            return .{ .group = g };
        } else {
            const index = try self.nextCaptureIndex(open_span);
            const g = try self.arena.create(ast.Group);
            g.* = .{ .span = open_span, .kind = .{ .capture_index = index }, .ast = .{ .empty = self.spanHere() } };
            return .{ .group = g };
        }
    }

    fn nextCaptureIndex(self: *Parser, span: Span) Error!u32 {
        if (self.capture_index == std.math.maxInt(u32)) return self.fail(span, .capture_limit_exceeded);
        self.capture_index += 1;
        return self.capture_index;
    }

    fn parseCaptureName(self: *Parser, index: u32) Error!ast.CaptureName {
        if (self.isEof()) return self.fail(self.spanHere(), .group_name_unexpected_eof);
        const start = self.pos;
        while (true) {
            if (self.char() == '>') break;
            if (!isCaptureChar(self.char(), self.pos == start)) return self.fail(self.spanChar(), .group_name_invalid);
            if (!self.bump()) break;
        }
        const end = self.pos;
        if (self.isEof()) return self.fail(self.spanHere(), .group_name_unexpected_eof);
        _ = self.bump();
        const name = self.pattern[start..end];
        if (name.len == 0) return self.fail(Span.splat(start), .group_name_empty);
        const cap: ast.CaptureName = .{ .span = .{ .start = start, .end = end }, .name = name, .index = index };
        for (self.capture_names.items) |prev| {
            if (std.mem.eql(u8, prev.name, name)) return self.fail(cap.span, .group_name_duplicate);
        }
        try self.capture_names.append(self.arena, cap);
        return cap;
    }

    fn parseFlags(self: *Parser) Error!ast.Flags {
        var items: std.ArrayList(ast.FlagsItem) = .empty;
        const start = self.pos;
        var last_was_negation: ?Span = null;
        while (self.char() != ':' and self.char() != ')') {
            if (self.char() == '-') {
                last_was_negation = self.spanChar();
                for (items.items) |it| {
                    if (it.flag == null) return self.fail(self.spanChar(), .flag_repeated_negation);
                }
                try items.append(self.arena, .{ .span = self.spanChar(), .flag = null });
            } else {
                last_was_negation = null;
                const flag: ast.Flag = switch (self.char()) {
                    'i' => .case_insensitive,
                    'm' => .multi_line,
                    's' => .dot_matches_new_line,
                    'U' => .swap_greed,
                    'u' => .unicode,
                    'R' => .crlf,
                    'x' => .ignore_whitespace,
                    else => return self.fail(self.spanChar(), .flag_unrecognized),
                };
                for (items.items) |it| {
                    if (it.flag == flag) return self.fail(self.spanChar(), .flag_duplicate);
                }
                try items.append(self.arena, .{ .span = self.spanChar(), .flag = flag });
            }
            if (!self.bump()) return self.fail(self.spanHere(), .flag_unexpected_eof);
        }
        if (last_was_negation) |s| return self.fail(s, .flag_dangling_negation);
        return .{ .span = .{ .start = start, .end = self.pos }, .items = try items.toOwnedSlice(self.arena) };
    }

    // ---- primitives and escapes --------------------------------------

    fn parsePrimitive(self: *Parser) Error!Primitive {
        const c = self.char();
        switch (c) {
            '\\' => return self.parseEscape(),
            '.' => {
                const s = self.spanChar();
                _ = self.bump();
                return .{ .dot = s };
            },
            '^', '$' => {
                const s = self.spanChar();
                _ = self.bump();
                return .{ .assertion = .{ .span = s, .kind = if (c == '^') .start_line else .end_line } };
            },
            else => {
                const s = self.spanChar();
                _ = self.bump();
                return .{ .literal = .{ .span = s, .kind = .verbatim, .c = c } };
            },
        }
    }

    fn parseEscape(self: *Parser) Error!Primitive {
        const start = self.pos;
        if (!self.bump()) return self.fail(.{ .start = start, .end = self.pos }, .escape_unexpected_eof);
        const c = self.char();
        switch (c) {
            '0'...'7' => {
                if (!self.config.octal) return self.fail(.{ .start = start, .end = self.spanChar().end }, .unsupported_backreference);
                var lit = self.parseOctal();
                lit.span.start = start;
                return .{ .literal = lit };
            },
            '8', '9' => {
                if (!self.config.octal) return self.fail(.{ .start = start, .end = self.spanChar().end }, .unsupported_backreference);
            },
            'x', 'u', 'U' => {
                var lit = try self.parseHex();
                lit.span.start = start;
                return .{ .literal = lit };
            },
            'p', 'P' => {
                var cls = try self.parseUnicodeClass();
                cls.span.start = start;
                return .{ .unicode = cls };
            },
            'd', 's', 'w', 'D', 'S', 'W' => {
                var cls = self.parsePerlClass();
                cls.span.start = start;
                return .{ .perl = cls };
            },
            else => {},
        }
        _ = self.bump();
        const span: Span = .{ .start = start, .end = self.pos };
        if (isMetaCharacter(c)) return .{ .literal = .{ .span = span, .kind = .meta, .c = c } };
        if (isEscapeableCharacter(c)) return .{ .literal = .{ .span = span, .kind = .superfluous, .c = c } };
        const special: ?u21 = switch (c) {
            'a' => 0x07,
            'f' => 0x0C,
            't' => '\t',
            'n' => '\n',
            'r' => '\r',
            'v' => 0x0B,
            else => null,
        };
        if (special) |sc| return .{ .literal = .{ .span = span, .kind = .special, .c = sc } };
        const kind: ast.AssertionKind = switch (c) {
            'A' => .start_text,
            'z' => .end_text,
            'b' => {
                var wb: ast.Assertion = .{ .span = span, .kind = .word_boundary };
                if (!self.isEof() and self.char() == '{') {
                    if (try self.maybeParseSpecialWordBoundary(start)) |k| {
                        wb.kind = k;
                        wb.span.end = self.pos;
                    }
                }
                return .{ .assertion = wb };
            },
            'B' => .not_word_boundary,
            '<' => .word_boundary_start_angle,
            '>' => .word_boundary_end_angle,
            else => return self.fail(span, .escape_unrecognized),
        };
        return .{ .assertion = .{ .span = span, .kind = kind } };
    }

    fn maybeParseSpecialWordBoundary(self: *Parser, wb_start: usize) Error!?ast.AssertionKind {
        const isValid = struct {
            fn f(c: u21) bool {
                return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '-';
            }
        }.f;
        const start = self.pos;
        if (!self.bumpAndBumpSpace()) return self.fail(.{ .start = wb_start, .end = self.pos }, .special_word_or_repetition_unexpected_eof);
        const start_contents = self.pos;
        // Not a special word boundary: back up and let the counted
        // repetition parser handle `\b{...}`.
        if (!isValid(self.char())) {
            self.pos = start;
            return null;
        }
        var buf: [16]u8 = undefined;
        var n: usize = 0;
        var too_long = false;
        while (!self.isEof() and isValid(self.char())) {
            if (n < buf.len) {
                buf[n] = @intCast(self.char());
                n += 1;
            } else too_long = true;
            _ = self.bumpAndBumpSpace();
        }
        if (self.isEof() or self.char() != '}') return self.fail(.{ .start = start, .end = self.pos }, .special_word_boundary_unclosed);
        const end = self.pos;
        _ = self.bump();
        const name = buf[0..n];
        if (!too_long) {
            if (std.mem.eql(u8, name, "start")) return .word_boundary_start;
            if (std.mem.eql(u8, name, "end")) return .word_boundary_end;
            if (std.mem.eql(u8, name, "start-half")) return .word_boundary_start_half;
            if (std.mem.eql(u8, name, "end-half")) return .word_boundary_end_half;
        }
        return self.fail(.{ .start = start_contents, .end = end }, .special_word_boundary_unrecognized);
    }

    fn parseOctal(self: *Parser) ast.Literal {
        const start = self.pos;
        while (self.bump() and self.char() >= '0' and self.char() <= '7' and self.pos - start <= 2) {}
        const end = self.pos;
        const v = std.fmt.parseInt(u21, self.pattern[start..end], 8) catch unreachable;
        return .{ .span = .{ .start = start, .end = end }, .kind = .hex_other, .c = v };
    }

    fn parseHex(self: *Parser) Error!ast.Literal {
        const kind_char = self.char();
        const digits: usize = switch (kind_char) {
            'x' => 2,
            'u' => 4,
            else => 8,
        };
        if (!self.bumpAndBumpSpace()) return self.fail(self.spanHere(), .escape_unexpected_eof);
        if (self.char() == '{') return self.parseHexBrace();
        return self.parseHexDigits(digits, kind_char == 'x');
    }

    fn parseHexDigits(self: *Parser, digits: usize, is_x: bool) Error!ast.Literal {
        const start = self.pos;
        var value: u32 = 0;
        var i: usize = 0;
        while (i < digits) : (i += 1) {
            if (i > 0 and !self.bumpAndBumpSpace()) return self.fail(self.spanHere(), .escape_unexpected_eof);
            const c = self.char();
            const d = hexValue(c) orelse return self.fail(self.spanChar(), .escape_hex_invalid_digit);
            value = value * 16 + d;
        }
        _ = self.bumpAndBumpSpace();
        const end = self.pos;
        if (!isScalar(value)) return self.fail(.{ .start = start, .end = end }, .escape_hex_invalid);
        return .{ .span = .{ .start = start, .end = end }, .kind = if (is_x) .hex_x else .hex_other, .c = @intCast(value) };
    }

    fn parseHexBrace(self: *Parser) Error!ast.Literal {
        const brace_pos = self.pos;
        const start = self.spanChar().end;
        var value: u64 = 0;
        var count: usize = 0;
        while (self.bumpAndBumpSpace() and self.char() != '}') {
            const d = hexValue(self.char()) orelse return self.fail(self.spanChar(), .escape_hex_invalid_digit);
            if (value <= 0xFFFFFFFF) value = value * 16 + d;
            count += 1;
        }
        if (self.isEof()) return self.fail(.{ .start = brace_pos, .end = self.pos }, .escape_unexpected_eof);
        const end = self.pos;
        _ = self.bumpAndBumpSpace();
        if (count == 0) return self.fail(.{ .start = brace_pos, .end = self.pos }, .escape_hex_empty);
        if (count > 8 or !isScalar(value)) return self.fail(.{ .start = start, .end = end }, .escape_hex_invalid);
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = .hex_other, .c = @intCast(value) };
    }

    fn parseUnicodeClass(self: *Parser) Error!ast.ClassUnicode {
        const negated = self.char() == 'P';
        if (!self.bumpAndBumpSpace()) return self.fail(self.spanHere(), .escape_unexpected_eof);
        if (self.char() == '{') {
            const start = self.spanChar().end;
            var name: std.ArrayList(u8) = .empty;
            while (self.bumpAndBumpSpace() and self.char() != '}') {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(self.char(), &buf) catch unreachable;
                try name.appendSlice(self.arena, buf[0..len]);
            }
            if (self.isEof()) return self.fail(self.spanHere(), .escape_unexpected_eof);
            _ = self.bump();
            const s = name.items;
            const kind: ast.ClassUnicodeKind = if (std.mem.indexOf(u8, s, "!=")) |i|
                .{ .named_value = .{ .negated_op = true, .name = s[0..i], .value = s[i + 2 ..] } }
            else if (std.mem.indexOfScalar(u8, s, ':')) |i|
                .{ .named_value = .{ .negated_op = false, .name = s[0..i], .value = s[i + 1 ..] } }
            else if (std.mem.indexOfScalar(u8, s, '=')) |i|
                .{ .named_value = .{ .negated_op = false, .name = s[0..i], .value = s[i + 1 ..] } }
            else
                .{ .named = s };
            return .{ .span = .{ .start = start, .end = self.pos }, .negated = negated, .kind = kind };
        }
        const start = self.pos;
        const c = self.char();
        if (c == '\\') return self.fail(self.spanChar(), .unicode_class_invalid);
        _ = self.bumpAndBumpSpace();
        return .{ .span = .{ .start = start, .end = self.pos }, .negated = negated, .kind = .{ .one_letter = c } };
    }

    fn parsePerlClass(self: *Parser) ast.ClassPerl {
        const c = self.char();
        const span = self.spanChar();
        _ = self.bump();
        return switch (c) {
            'd' => .{ .span = span, .kind = .digit, .negated = false },
            'D' => .{ .span = span, .kind = .digit, .negated = true },
            's' => .{ .span = span, .kind = .space, .negated = false },
            'S' => .{ .span = span, .kind = .space, .negated = true },
            'w' => .{ .span = span, .kind = .word, .negated = false },
            'W' => .{ .span = span, .kind = .word, .negated = true },
            else => unreachable,
        };
    }

    // ---- bracketed classes -------------------------------------------

    fn parseSetClass(self: *Parser) Error!*ast.ClassBracketed {
        var un: UnionBuilder = .{ .span = self.spanHere() };
        while (true) {
            self.bumpSpace();
            if (self.isEof()) return self.unclosedClassError();
            switch (self.char()) {
                '[' => {
                    if (self.stack_class.items.len > 0) {
                        if (self.maybeParseAsciiClass()) |cls| {
                            try un.push(self.arena, .{ .ascii = cls });
                            continue;
                        }
                    }
                    un = try self.pushClassOpen(un);
                },
                ']' => switch (try self.popClass(un)) {
                    .nested => |nested| un = nested,
                    .done => |class| return class,
                },
                '&' => if (self.peek() == @as(?u21, '&')) {
                    _ = self.bumpIf("&&");
                    un = try self.pushClassOp(.intersection, un);
                } else try un.push(self.arena, try self.parseSetClassRange()),
                '-' => if (self.peek() == @as(?u21, '-')) {
                    _ = self.bumpIf("--");
                    un = try self.pushClassOp(.difference, un);
                } else try un.push(self.arena, try self.parseSetClassRange()),
                '~' => if (self.peek() == @as(?u21, '~')) {
                    _ = self.bumpIf("~~");
                    un = try self.pushClassOp(.symmetric_difference, un);
                } else try un.push(self.arena, try self.parseSetClassRange()),
                else => try un.push(self.arena, try self.parseSetClassRange()),
            }
        }
    }

    fn parseSetClassRange(self: *Parser) Error!ast.ClassSetItem {
        const prim1 = try self.parseSetClassItem();
        self.bumpSpace();
        if (self.isEof()) return self.unclosedClassError();
        // `-` before `]` is a literal; `--` is the difference operator.
        if (self.char() != '-' or self.peekSpace() == @as(?u21, ']') or self.peekSpace() == @as(?u21, '-')) {
            return self.intoClassSetItem(prim1);
        }
        if (!self.bumpAndBumpSpace()) return self.unclosedClassError();
        const prim2 = try self.parseSetClassItem();
        const range: ast.ClassSetRange = .{
            .span = .{ .start = prim1.span().start, .end = prim2.span().end },
            .start = try self.intoClassLiteral(prim1),
            .end = try self.intoClassLiteral(prim2),
        };
        if (range.start.c > range.end.c) return self.fail(range.span, .class_range_invalid);
        return .{ .range = range };
    }

    fn parseSetClassItem(self: *Parser) Error!Primitive {
        if (self.char() == '\\') return self.parseEscape();
        const lit: ast.Literal = .{ .span = self.spanChar(), .kind = .verbatim, .c = self.char() };
        _ = self.bump();
        return .{ .literal = lit };
    }

    fn intoClassSetItem(self: *Parser, prim: Primitive) Error!ast.ClassSetItem {
        return switch (prim) {
            .literal => |l| .{ .literal = l },
            .perl => |p| .{ .perl = p },
            .unicode => |u| .{ .unicode = u },
            else => self.fail(prim.span(), .class_escape_invalid),
        };
    }

    fn intoClassLiteral(self: *Parser, prim: Primitive) Error!ast.Literal {
        return switch (prim) {
            .literal => |l| l,
            else => self.fail(prim.span(), .class_range_literal),
        };
    }

    fn parseSetClassOpen(self: *Parser) Error!struct { set: *ast.ClassBracketed, un: UnionBuilder } {
        const start = self.pos;
        if (!self.bumpAndBumpSpace()) return self.fail(.{ .start = start, .end = self.pos }, .class_unclosed);
        var negated = false;
        if (self.char() == '^') {
            if (!self.bumpAndBumpSpace()) return self.fail(.{ .start = start, .end = self.pos }, .class_unclosed);
            negated = true;
        }
        var un: UnionBuilder = .{ .span = self.spanHere() };
        while (self.char() == '-') {
            try un.push(self.arena, .{ .literal = .{ .span = self.spanChar(), .kind = .verbatim, .c = '-' } });
            if (!self.bumpAndBumpSpace()) return self.fail(Span.splat(start), .class_unclosed);
        }
        // A `]` first in the set is a literal, so an empty class can't be written.
        if (un.items.items.len == 0 and self.char() == ']') {
            try un.push(self.arena, .{ .literal = .{ .span = self.spanChar(), .kind = .verbatim, .c = ']' } });
            if (!self.bumpAndBumpSpace()) return self.fail(.{ .start = start, .end = self.pos }, .class_unclosed);
        }
        const set = try self.arena.create(ast.ClassBracketed);
        set.* = .{
            .span = .{ .start = start, .end = self.pos },
            .negated = negated,
            .kind = .{ .item = .{ .empty = Span.splat(un.span.start) } },
        };
        return .{ .set = set, .un = un };
    }

    fn pushClassOpen(self: *Parser, parent: UnionBuilder) Error!UnionBuilder {
        const opened = try self.parseSetClassOpen();
        try self.stack_class.append(self.arena, .{ .open = .{ .@"union" = parent, .set = opened.set } });
        return opened.un;
    }

    const PopClass = union(enum) { nested: UnionBuilder, done: *ast.ClassBracketed };

    fn popClass(self: *Parser, nested_union_in: UnionBuilder) Error!PopClass {
        var nested_union = nested_union_in;
        const item: ast.ClassSet = .{ .item = try nested_union.intoItem(self.arena) };
        const prevset = try self.popClassOp(item);
        const top = self.stack_class.pop() orelse unreachable;
        switch (top) {
            .op => unreachable,
            .open => |o| {
                var un = o.@"union";
                _ = self.bump();
                o.set.span.end = self.pos;
                o.set.kind = prevset;
                if (self.stack_class.items.len == 0) return .{ .done = o.set };
                try un.push(self.arena, .{ .bracketed = o.set });
                return .{ .nested = un };
            },
        }
    }

    fn unclosedClassError(self: *Parser) Error {
        var i = self.stack_class.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.stack_class.items[i]) {
                .open => |o| return self.fail(o.set.span, .class_unclosed),
                .op => {},
            }
        }
        unreachable;
    }

    fn pushClassOp(self: *Parser, kind: ast.ClassSetBinaryOpKind, next_union_in: UnionBuilder) Error!UnionBuilder {
        var next_union = next_union_in;
        const item: ast.ClassSet = .{ .item = try next_union.intoItem(self.arena) };
        const new_lhs = try self.popClassOp(item);
        try self.stack_class.append(self.arena, .{ .op = .{ .kind = kind, .lhs = new_lhs } });
        return .{ .span = self.spanHere() };
    }

    fn popClassOp(self: *Parser, rhs: ast.ClassSet) Error!ast.ClassSet {
        const top = &self.stack_class.items[self.stack_class.items.len - 1];
        switch (top.*) {
            .open => return rhs,
            .op => |o| {
                _ = self.stack_class.pop();
                const b = try self.arena.create(ast.ClassSetBinaryOp);
                b.* = .{
                    .span = .{ .start = o.lhs.span().start, .end = rhs.span().end },
                    .kind = o.kind,
                    .lhs = o.lhs,
                    .rhs = rhs,
                };
                return .{ .binary_op = b };
            },
        }
    }

    /// `[:alpha:]` inside a bracket. Never fails: on any mismatch the cursor
    /// goes back to `[` and the text is parsed as a nested class.
    fn maybeParseAsciiClass(self: *Parser) ?ast.ClassAscii {
        const start = self.pos;
        var negated = false;
        if (!self.bump() or self.char() != ':') {
            self.pos = start;
            return null;
        }
        if (!self.bump()) {
            self.pos = start;
            return null;
        }
        if (self.char() == '^') {
            negated = true;
            if (!self.bump()) {
                self.pos = start;
                return null;
            }
        }
        const name_start = self.pos;
        while (self.char() != ':' and self.bump()) {}
        if (self.isEof()) {
            self.pos = start;
            return null;
        }
        const name = self.pattern[name_start..self.pos];
        if (!self.bumpIf(":]")) {
            self.pos = start;
            return null;
        }
        const kind = ast.ClassAsciiKind.fromName(name) orelse {
            self.pos = start;
            return null;
        };
        return .{ .span = .{ .start = start, .end = self.pos }, .kind = kind, .negated = negated };
    }
};

/// Enforces `Config.nest_limit`. Recursion here is bounded by the limit
/// itself: it stops one level past it.
const NestLimiter = struct {
    p: *Parser,
    depth: u32 = 0,

    fn enter(self: *NestLimiter, span: Span) Error!void {
        if (self.depth + 1 > self.p.config.nest_limit) return self.p.fail(span, .nest_limit_exceeded);
        self.depth += 1;
    }

    fn check(self: *NestLimiter, node: Ast) Error!void {
        switch (node) {
            .empty, .flags, .literal, .dot, .assertion, .class_unicode, .class_perl => {},
            .class_bracketed => |c| {
                try self.enter(c.span);
                try self.checkSet(c.kind);
                self.depth -= 1;
            },
            .repetition => |r| {
                try self.enter(r.span);
                try self.check(r.ast);
                self.depth -= 1;
            },
            .group => |g| {
                try self.enter(g.span);
                try self.check(g.ast);
                self.depth -= 1;
            },
            .alternation => |a| {
                try self.enter(a.span);
                for (a.asts) |sub| try self.check(sub);
                self.depth -= 1;
            },
            .concat => |c| {
                try self.enter(c.span);
                for (c.asts) |sub| try self.check(sub);
                self.depth -= 1;
            },
        }
    }

    fn checkSet(self: *NestLimiter, set: ast.ClassSet) Error!void {
        switch (set) {
            .item => |item| try self.checkItem(item),
            .binary_op => |b| {
                try self.enter(b.span);
                try self.checkSet(b.lhs);
                try self.checkSet(b.rhs);
                self.depth -= 1;
            },
        }
    }

    fn checkItem(self: *NestLimiter, item: ast.ClassSetItem) Error!void {
        switch (item) {
            .bracketed => |b| {
                try self.enter(b.span);
                try self.checkSet(b.kind);
                self.depth -= 1;
            },
            .@"union" => |u| {
                try self.enter(u.span);
                for (u.items) |sub| try self.checkItem(sub);
                self.depth -= 1;
            },
            else => {},
        }
    }
};

fn hexValue(c: u21) ?u32 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn isScalar(v: u64) bool {
    return v <= 0x10FFFF and !(v >= 0xD800 and v <= 0xDFFF);
}

/// Rust's `char::is_whitespace` (the White_Space property).
pub fn isWhitespace(c: u21) bool {
    return switch (c) {
        '\t', '\n', 0x0B, 0x0C, '\r', ' ', 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Whether `c` has a special meaning in a pattern, so it needs `\` to match
/// itself.
pub fn isMetaCharacter(c: u21) bool {
    return switch (c) {
        '\\', '.', '+', '*', '?', '(', ')', '|', '[', ']', '{', '}', '^', '$', '#', '&', '-', '~' => true,
        else => false,
    };
}

/// Whether `\c` is a valid escape that matches `c` itself. Letters, digits, `<`
/// and `>` are not, because they are kept for escapes with a special meaning.
pub fn isEscapeableCharacter(c: u21) bool {
    if (isMetaCharacter(c)) return true;
    if (c >= 0x80) return false;
    return switch (c) {
        '0'...'9', 'A'...'Z', 'a'...'z', '<', '>' => false,
        else => true,
    };
}

fn inRanges(ranges: []const unicode.Range, c: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (c < ranges[mid].start) {
            hi = mid;
        } else if (c > ranges[mid].end) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

fn isAlphabetic(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphabetic(@intCast(c));
    const r = unicode.lookupProperty("Alphabetic", null) catch return false;
    return inRanges(r, c);
}

fn isNumeric(c: u21) bool {
    if (c < 0x80) return std.ascii.isDigit(@intCast(c));
    const r = unicode.lookupProperty("gc", "N") catch return false;
    return inRanges(r, c);
}

/// Capture names: a letter or `_` first, then letters, digits, `_ . [ ]`.
fn isCaptureChar(c: u21, first: bool) bool {
    if (first) return c == '_' or isAlphabetic(c);
    return c == '_' or c == '.' or c == '[' or c == ']' or isAlphabetic(c) or isNumeric(c);
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn parseOk(arena: Allocator, pattern: []const u8) !Ast {
    var d: Diagnostic = .{};
    return parse(arena, pattern, .{}, &d) catch |e| {
        std.debug.print("unexpected error for {s}: {s} at {d}..{d}\n", .{ pattern, d.message(), d.span.start, d.span.end });
        return e;
    };
}

fn expectErr(pattern: []const u8, kind: ErrorKind) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var d: Diagnostic = .{};
    if (parse(arena_state.allocator(), pattern, .{}, &d)) |_| {
        std.debug.print("expected error {s} for {s}\n", .{ @tagName(kind), pattern });
        return error.TestExpectedError;
    } else |e| {
        try testing.expectEqual(error.Syntax, e);
        testing.expectEqual(kind, d.kind) catch |x| {
            std.debug.print("pattern: {s}\n", .{pattern});
            return x;
        };
    }
}

test "parse basics" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try testing.expect((try parseOk(a, "")) == .empty);
    try testing.expect((try parseOk(a, "a")) == .literal);
    try testing.expect((try parseOk(a, "ab")) == .concat);
    try testing.expect((try parseOk(a, "a|b")) == .alternation);
    try testing.expect((try parseOk(a, "a*")) == .repetition);
    try testing.expect((try parseOk(a, "(a)")) == .group);
    try testing.expect((try parseOk(a, "[a-z]")) == .class_bracketed);
    try testing.expect((try parseOk(a, "\\pL")) == .class_unicode);
    try testing.expect((try parseOk(a, "\\d")) == .class_perl);
    try testing.expect((try parseOk(a, "\\b{start}")) == .assertion);
    try testing.expect((try parseOk(a, "a|")) == .alternation);
    try testing.expect((try parseOk(a, "()")) == .group);

    const rep = try parseOk(a, "a{2,5}?");
    try testing.expect(!rep.repetition.greedy);
    try testing.expectEqual(@as(u32, 2), rep.repetition.kind.bounded.min);

    const named = try parseOk(a, "(?P<foo>x)(?<bar>y)");
    try testing.expectEqualStrings("foo", named.concat.asts[0].group.kind.capture_name.name.name);
    try testing.expectEqual(@as(u32, 2), named.concat.asts[1].group.kind.capture_name.name.index);

    const cls = try parseOk(a, "[a&&b--c~~d]");
    try testing.expect(cls.class_bracketed.kind == .binary_op);

    const ascii_cls = try parseOk(a, "[[:alpha:][:^digit:]]");
    try testing.expectEqual(@as(usize, 2), ascii_cls.class_bracketed.kind.item.@"union".items.len);

    // `\b{` followed by a digit is a counted repetition of `\b`.
    try testing.expect((try parseOk(a, "\\b{5}")) == .repetition);

    // x mode skips whitespace and comments.
    try testing.expect((try parseOk(a, "(?x) a b # c\n")) == .concat);
    const hex = try parseOk(a, "\\x{1F600}");
    try testing.expectEqual(@as(u21, 0x1F600), hex.literal.c);
}

test "parse errors" {
    try expectErr("(", .group_unclosed);
    try expectErr(")", .group_unopened);
    try expectErr("a)", .group_unopened);
    try expectErr("*", .repetition_missing);
    try expectErr("(?i)*", .repetition_missing);
    try expectErr("(?)", .repetition_missing);
    try expectErr("a{", .repetition_count_unclosed);
    try expectErr("a{5,3}", .repetition_count_invalid);
    try expectErr("a{,5}", .repetition_count_decimal_empty);
    try expectErr("[a", .class_unclosed);
    try expectErr("[z-a]", .class_range_invalid);
    try expectErr("[\\d-z]", .class_range_literal);
    try expectErr("[\\b]", .class_escape_invalid);
    try expectErr("\\1", .unsupported_backreference);
    try expectErr("(?=a)", .unsupported_look_around);
    try expectErr("(?<!a)", .unsupported_look_around);
    try expectErr("\\q", .escape_unrecognized);
    try expectErr("\\", .escape_unexpected_eof);
    try expectErr("\\xZZ", .escape_hex_invalid_digit);
    try expectErr("\\x{}", .escape_hex_empty);
    try expectErr("\\x{D800}", .escape_hex_invalid);
    try expectErr("(?z)", .flag_unrecognized);
    try expectErr("(?ii)", .flag_duplicate);
    try expectErr("(?i-)", .flag_dangling_negation);
    try expectErr("(?-i-s)", .flag_repeated_negation);
    try expectErr("(?P<>a)", .group_name_empty);
    try expectErr("(?P<1a>a)", .group_name_invalid);
    try expectErr("(?P<a>x)(?P<a>y)", .group_name_duplicate);
    try expectErr("(?P<a", .group_name_unexpected_eof);
    try expectErr("\\b{foo}", .special_word_boundary_unrecognized);
    try expectErr("\\b{start", .special_word_boundary_unclosed);
    try expectErr("\\p\\", .unicode_class_invalid);
}

test "nest limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [600]u8 = undefined;
    @memset(buf[0..300], '(');
    @memset(buf[300..600], ')');
    var d: Diagnostic = .{};
    try testing.expectError(error.Syntax, parse(a, &buf, .{}, &d));
    try testing.expectEqual(ErrorKind.nest_limit_exceeded, d.kind);
    _ = try parse(a, &buf, .{ .nest_limit = 1000 }, null);
}
