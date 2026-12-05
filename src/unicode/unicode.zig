//! Unicode data used by the regex translator: property classes, Perl
//! classes and simple case folding. Tables come from `tables.zig`, which
//! `zig build gen-unicode -- <ucd-dir>` generates from the UCD.
//!
//! Name resolution follows Rust's `regex-syntax` (`unicode.rs`) exactly:
//! names and values are matched loosely (UAX44-LM3: case, spaces, `_`, `-`
//! and a leading `is` are ignored), and a bare name (`\pL`, `\p{Greek}`)
//! resolves as a binary property first, then a General_Category value,
//! then a Script value. No lookup allocates.

const std = @import("std");
const tables = @import("tables.zig");

/// An inclusive range of codepoints.
pub const Range = struct { start: u21, end: u21 };

/// Why a `\p{...}` name did not resolve.
pub const LookupError = error{ PropertyNotFound, PropertyValueNotFound };

/// The Unicode version of the generated tables.
pub const unicode_version = tables.unicode_version;

/// Resolve `\p{name}` (value == null) or `\p{name=value}` / `\p{name:value}`
/// to a sorted, non-overlapping, non-adjacent list of ranges.
///
/// Errors follow regex-syntax: an unknown property (or a known property
/// that is not supported as a class, e.g. `Block`) is `PropertyNotFound`;
/// a known property with an unknown value is `PropertyValueNotFound`.
/// Surrogates (D800-DFFF) are never members, but as in regex-syntax a
/// range may span the surrogate block: `Any` is `[0, 10FFFF]` and
/// gc=Other holds `[D7FC, F8FF]`. Consumers that compile to UTF-8 must
/// skip surrogates (as Rust's `Utf8Sequences` does).
pub fn lookupProperty(name: []const u8, value: ?[]const u8) LookupError![]const Range {
    var name_buf: NormBuf = undefined;
    const norm_name = normalize(&name_buf, name);
    const v = value orelse return canonicalBinary(norm_name);

    var value_buf: NormBuf = undefined;
    const norm_value = normalize(&value_buf, v);
    const prop = findAlias(&tables.property_names, norm_name) orelse return error.PropertyNotFound;
    if (eql(prop, "General_Category")) {
        const canon = canonicalGencat(norm_value) orelse return error.PropertyValueNotFound;
        return gencat(canon);
    }
    if (eql(prop, "Script")) {
        const canon = findAlias(propertyValues("Script").?, norm_value) orelse return error.PropertyValueNotFound;
        return byName(&tables.script, canon);
    }
    const vals = propertyValues(prop) orelse return error.PropertyValueNotFound;
    const canon = findAlias(vals, norm_value) orelse return error.PropertyValueNotFound;
    if (eql(prop, "Age")) return byName(&tables.age, canon);
    if (eql(prop, "Script_Extensions")) return byName(&tables.script_extensions, canon);
    if (eql(prop, "Grapheme_Cluster_Break")) return byName(&tables.grapheme_cluster_break, canon);
    if (eql(prop, "Sentence_Break")) return byName(&tables.sentence_break, canon);
    if (eql(prop, "Word_Break")) return byName(&tables.word_break, canon);
    return error.PropertyNotFound;
}

/// Unicode-aware `\w`.
pub const perl_word: []const Range = toRanges(tables.perl_word);
/// Unicode-aware `\d` (General_Category=Decimal_Number).
pub const perl_digit: []const Range = toRanges(tables.perl_digit);
/// Unicode-aware `\s` (White_Space).
pub const perl_space: []const Range = toRanges(tables.perl_space);

/// True when `c` is in `perl_word`. Used by Unicode word boundaries.
pub fn isWordChar(c: u21) bool {
    if (c < 0x80) {
        const b: u8 = @intCast(c);
        return std.ascii.isAlphanumeric(b) or b == '_';
    }
    return contains(perl_word, c);
}

/// True when `c` is in the sorted range list `ranges`.
pub fn contains(ranges: []const Range, c: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (c < r.start) {
            hi = mid;
        } else if (c > r.end) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// Append to `out` every codepoint that simple case folding makes
/// equivalent to some codepoint in [start, end]. Ranges may overlap
/// or repeat; the caller canonicalizes.
///
/// `[start, end]` itself is appended too, so `out` may start empty. The
/// other ranges are single codepoints: the full simple case folding orbit
/// (CaseFolding.txt statuses C and S) of each codepoint in the range, as
/// regex-syntax's `ClassUnicodeRange::case_fold_simple` does.
pub fn addSimpleFoldRange(gpa: std.mem.Allocator, start: u21, end: u21, out: *std.ArrayList(Range)) std.mem.Allocator.Error!void {
    std.debug.assert(start <= end);
    try out.append(gpa, .{ .start = start, .end = end });
    // First fold entry with cp >= start.
    var lo: usize = 0;
    var hi: usize = tables.fold.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tables.fold[mid].cp < start) lo = mid + 1 else hi = mid;
    }
    var i = lo;
    while (i < tables.fold.len and tables.fold[i].cp <= end) : (i += 1) {
        for (simpleFold(tables.fold[i])) |c| try out.append(gpa, .{ .start = c, .end = c });
    }
}

/// The codepoints simple case folding makes equivalent to `c`, not
/// including `c`, in ascending order. Empty when `c` has no case variants.
/// For example, `k` gives `K` and U+212A KELVIN SIGN.
pub fn simpleFoldOrbit(c: u21) []const u21 {
    var lo: usize = 0;
    var hi: usize = tables.fold.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const f = tables.fold[mid];
        if (f.cp < c) {
            lo = mid + 1;
        } else if (f.cp > c) {
            hi = mid;
        } else return simpleFold(f);
    }
    return &.{};
}

/// True when some codepoint in [start, end] has case variants.
pub fn hasSimpleFold(start: u21, end: u21) bool {
    var lo: usize = 0;
    var hi: usize = tables.fold.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const cp = tables.fold[mid].cp;
        if (cp < start) {
            lo = mid + 1;
        } else if (cp > end) {
            hi = mid;
        } else return true;
    }
    return false;
}

// ------------------------------------------------------------- internals

fn simpleFold(f: tables.Fold) []const u21 {
    return tables.fold_data[f.off..][0..f.len];
}

/// All ranges of all tables, converted once at compile time.
const all_ranges: [tables.range_data.len / 2]Range = blk: {
    @setEvalBranchQuota(4 * tables.range_data.len + 1000);
    var out: [tables.range_data.len / 2]Range = undefined;
    for (&out, 0..) |*r, i| r.* = .{ .start = tables.range_data[2 * i], .end = tables.range_data[2 * i + 1] };
    break :blk out;
};

fn toRanges(s: tables.Set) []const Range {
    return all_ranges[s.off..][0..s.len];
}

const ascii_ranges = [_]Range{.{ .start = 0, .end = 0x7F }};
const any_ranges = [_]Range{.{ .start = 0, .end = 0x10FFFF }};

/// Longer than every name in the tables. A longer input matches nothing.
const NormBuf = [64]u8;

/// UAX44-LM3 loose matching, as regex-syntax's `symbolic_name_normalize`:
/// drop a leading "is" (any case), spaces, '_', '-' and non-ASCII bytes;
/// lowercase the rest. "isc" stays "isc" (gc=Other, not ISO_Comment).
fn normalize(buf: *NormBuf, name: []const u8) []const u8 {
    var start: usize = 0;
    const starts_with_is = name.len >= 2 and std.ascii.eqlIgnoreCase(name[0..2], "is");
    if (starts_with_is) start = 2;
    var n: usize = 0;
    for (name[start..]) |b| {
        if (b == ' ' or b == '_' or b == '-' or b >= 0x80) continue;
        // Too long for any table entry: return a key that never matches
        // (no normalized name contains 0xFF).
        if (n == buf.len) return "\xff";
        buf[n] = std.ascii.toLower(b);
        n += 1;
    }
    if (starts_with_is and n == 1 and buf[0] == 'c') {
        buf[0..3].* = "isc".*;
        n = 3;
    }
    return buf[0..n];
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn findAlias(aliases: []const tables.Alias, norm: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = aliases.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, aliases[mid].norm, norm)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return aliases[mid].canon,
        }
    }
    return null;
}

fn findNamed(sets: []const tables.NamedSet, canon: []const u8) ?[]const Range {
    var lo: usize = 0;
    var hi: usize = sets.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, sets[mid].name, canon)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return toRanges(sets[mid].set),
        }
    }
    return null;
}

fn byName(sets: []const tables.NamedSet, canon: []const u8) LookupError![]const Range {
    return findNamed(sets, canon) orelse error.PropertyValueNotFound;
}

fn propertyValues(canon_prop: []const u8) ?[]const tables.Alias {
    for (&tables.property_values) |pv| {
        if (eql(pv.property, canon_prop)) return pv.values;
    }
    return null;
}

fn canonicalGencat(norm: []const u8) ?[]const u8 {
    if (eql(norm, "any")) return "Any";
    if (eql(norm, "assigned")) return "Assigned";
    if (eql(norm, "ascii")) return "ASCII";
    return findAlias(propertyValues("General_Category").?, norm);
}

fn gencat(canon: []const u8) LookupError![]const Range {
    if (eql(canon, "Any")) return &any_ranges;
    if (eql(canon, "ASCII")) return &ascii_ranges;
    if (eql(canon, "Assigned")) return toRanges(tables.assigned);
    return byName(&tables.general_category, canon);
}

/// `\pX` / `\p{X}`: binary property, then General_Category, then Script.
fn canonicalBinary(norm: []const u8) LookupError![]const Range {
    // "cf", "sc" and "lc" are property aliases too (Case_Folding, Script,
    // Lowercase_Mapping), but as bare names they mean Format,
    // Currency_Symbol and Cased_Letter.
    if (!eql(norm, "cf") and !eql(norm, "sc") and !eql(norm, "lc")) {
        if (findAlias(&tables.property_names, norm)) |canon| {
            return findNamed(&tables.binary, canon) orelse error.PropertyNotFound;
        }
    }
    if (canonicalGencat(norm)) |canon| return gencat(canon);
    if (findAlias(propertyValues("Script").?, norm)) |canon| return byName(&tables.script, canon);
    return error.PropertyNotFound;
}

// ----------------------------------------------------------------- tests

const testing = std.testing;

fn expectContains(ranges: []const Range, c: u21) !void {
    if (!contains(ranges, c)) {
        std.debug.print("U+{X:0>4} not in set\n", .{c});
        return error.TestExpectedContains;
    }
}

fn expectNotContains(ranges: []const Range, c: u21) !void {
    if (contains(ranges, c)) {
        std.debug.print("U+{X:0>4} unexpectedly in set\n", .{c});
        return error.TestExpectedNotContains;
    }
}

fn expectSame(a: []const Range, b: []const Range) !void {
    try testing.expectEqualSlices(Range, a, b);
}

fn expectCanonical(ranges: []const Range) !void {
    for (ranges, 0..) |r, i| {
        try testing.expect(r.start <= r.end);
        if (i > 0) try testing.expect(@as(u32, ranges[i - 1].end) + 1 < r.start);
    }
}

const long_a: [100]u8 = @splat('a');
const long_x: [1000]u8 = @splat('x');

test "normalize" {
    var buf: NormBuf = undefined;
    try testing.expectEqualStrings("linebreak", normalize(&buf, "Line_Break"));
    try testing.expectEqualStrings("linebreak", normalize(&buf, "Line-break"));
    try testing.expectEqualStrings("greek", normalize(&buf, "isGreek"));
    try testing.expectEqualStrings("greek", normalize(&buf, "IS_Greek"));
    try testing.expectEqualStrings("isc", normalize(&buf, "isc"));
    try testing.expectEqualStrings("isc", normalize(&buf, "is c"));
    try testing.expectEqualStrings("isc", normalize(&buf, "is_c"));
    try testing.expectEqualStrings("abcxyz", normalize(&buf, "abc\xffxyz"));
    try testing.expectEqualStrings("\xff", normalize(&buf, &long_a));
}

test "one-letter general categories" {
    const l = try lookupProperty("L", null);
    try expectContains(l, 'a');
    try expectContains(l, 'Z');
    try expectContains(l, 0x3B1); // α
    try expectNotContains(l, '1');
    try expectSame(l, try lookupProperty("Letter", null));
    try expectSame(try lookupProperty("N", null), try lookupProperty("Number", null));
    try expectSame(try lookupProperty("Z", null), try lookupProperty("Separator", null));
    // C is gc=Other, not a property (regression 466 in regex-syntax).
    const c = try lookupProperty("C", null);
    try expectContains(c, 0x0000);
    try expectContains(c, 0x0378); // unassigned
    // As in regex-syntax, one range spans the surrogate block (Cn D7FC..D7FF,
    // Cs, Co E000..F8FF); surrogates are not scalar values, so UTF-8
    // compilation skips them.
    try expectContains(c, 0xD7FC);
    try expectContains(c, 0xF8FF);
    try expectNotContains(c, 'a');
    try expectContains(try lookupProperty("M", null), 0x0301);
    try expectContains(try lookupProperty("P", null), '!');
    try expectContains(try lookupProperty("S", null), '+');
}

test "two-letter and long general category names" {
    const lu = try lookupProperty("Lu", null);
    try expectContains(lu, 'A');
    try expectNotContains(lu, 'a');
    try expectSame(lu, try lookupProperty("Uppercase_Letter", null));
    try expectSame(lu, try lookupProperty("uppercase letter", null));
    try expectSame(lu, try lookupProperty("gc", "Lu"));
    try expectSame(lu, try lookupProperty("General_Category", "Uppercase_Letter"));
    try expectSame(lu, try lookupProperty("generalcategory", "lu"));

    // LC = Lu | Ll | Lt; "lc" as a bare name is Cased_Letter.
    const lc = try lookupProperty("LC", null);
    try expectContains(lc, 'a');
    try expectContains(lc, 0x01C5); // Lt
    try expectNotContains(lc, 0x02B0); // Lm
    try expectSame(lc, try lookupProperty("Cased_Letter", null));
    try expectSame(lc, try lookupProperty("gc", "LC"));

    // "sc" bare is Currency_Symbol, "cf" bare is Format.
    try expectContains(try lookupProperty("sc", null), '$');
    try expectContains(try lookupProperty("Cf", null), 0x00AD);

    // \d == Nd == Decimal_Number == digit alias.
    try expectSame(perl_digit, try lookupProperty("Nd", null));
    try expectSame(perl_digit, try lookupProperty("digit", null));
    try expectSame(perl_digit, try lookupProperty("gc", "Decimal_Number"));

    // Surrogate (Cs) is excluded, as in regex-syntax.
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("Cs", null));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("gc", "Surrogate"));
}

test "loose matching" {
    const greek = try lookupProperty("Greek", null);
    try expectContains(greek, 0x3B1);
    try expectNotContains(greek, 'a');
    try expectSame(greek, try lookupProperty("greek", null));
    try expectSame(greek, try lookupProperty("isGreek", null));
    try expectSame(greek, try lookupProperty("Grek", null));
    try expectSame(greek, try lookupProperty("Script", "Greek"));
    try expectSame(greek, try lookupProperty("Script ", " Greek"));
    try expectSame(greek, try lookupProperty("sc", "grek"));
    try expectSame(greek, try lookupProperty("S-C", "G_R_E_E_K"));
    const alpha = try lookupProperty("Alphabetic", null);
    try expectSame(alpha, try lookupProperty("is_alphabetic", null));
    try expectSame(alpha, try lookupProperty("ALPHA", null));
    try expectSame(alpha, try lookupProperty("Alpha betic", null));
}

test "script vs script extensions" {
    // U+0640 ARABIC TATWEEL: sc=Common, scx includes Arabic, Syriac, ...
    const sc_arab = try lookupProperty("sc", "Arabic");
    const scx_arab = try lookupProperty("scx", "Arab");
    try expectNotContains(sc_arab, 0x0640);
    try expectContains(scx_arab, 0x0640);
    try expectContains(try lookupProperty("Common", null), 0x0640);
    try expectNotContains(try lookupProperty("scx", "Common"), 0x0640);
    try expectContains(try lookupProperty("Script_Extensions", "Syriac"), 0x0640);
    try expectContains(scx_arab, 0x0627); // ARABIC LETTER ALEF: no explicit scx
    try expectSame(try lookupProperty("scx", "Greek"), try lookupProperty("Script_Extensions", "Grek"));
    // Unknown (Zzzz) has no table, as in regex-syntax.
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("sc", "Zzzz"));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("scx", "Nope"));
}

test "age is cumulative" {
    const v1_1 = try lookupProperty("age", "1.1");
    const v6_0 = try lookupProperty("Age", "V6_0");
    try expectSame(v6_0, try lookupProperty("age", "6.0"));
    try expectSame(v6_0, try lookupProperty("age", "v60"));
    try expectContains(v1_1, 'a');
    try expectContains(v6_0, 'a'); // assigned in 1.1
    try expectContains(v6_0, 0x20B9); // INDIAN RUPEE SIGN, 6.0
    try expectNotContains(try lookupProperty("age", "5.2"), 0x20B9);
    try expectContains(v6_0, 0x1F601); // 6.0
    try expectNotContains(v6_0, 0x1F600); // GRINNING FACE, 6.1
    try expectContains(try lookupProperty("age", "6.1"), 0x1F600);
    try expectNotContains(try lookupProperty("age", "6.1"), 0x20BA); // TURKISH LIRA SIGN, 6.2
    try expectContains(try lookupProperty("age", "6.2"), 0x20BA);
    try expectContains(try lookupProperty("age", "18.0"), 0x20BA);
    try expectNotContains(v1_1, 0x20AC); // EURO SIGN, 2.1
    try expectContains(try lookupProperty("age", "2.1"), 0x20AC);
    // Age counts noncharacters (gc=Cn) as assigned; Assigned does not.
    try expectContains(try lookupProperty("age", "18.0"), 0xFFFF);
    try expectNotContains(try lookupProperty("Assigned", null), 0xFFFF);
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("age", "Unassigned"));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("age", "99.0"));
}

test "binary properties" {
    const ws = try lookupProperty("White_Space", null);
    try expectSame(perl_space, ws);
    try expectSame(ws, try lookupProperty("space", null));
    try expectSame(ws, try lookupProperty("wspace", null));
    try expectContains(ws, ' ');
    try expectContains(ws, 0x3000);
    try expectContains(try lookupProperty("Emoji", null), 0x1F600);
    try expectContains(try lookupProperty("Extended_Pictographic", null), 0x1F600);
    try expectContains(try lookupProperty("Uppercase", null), 'A');
    try expectContains(try lookupProperty("XID_Start", null), 'a');
    try expectContains(try lookupProperty("Join_Control", null), 0x200D);
    try expectContains(try lookupProperty("Hex_Digit", null), 'f');
    // Known properties that are not supported as classes.
    try testing.expectError(error.PropertyNotFound, lookupProperty("Block", null));
    try testing.expectError(error.PropertyNotFound, lookupProperty("age", null));
    try testing.expectError(error.PropertyNotFound, lookupProperty("Changes_When_NFKC_Casefolded", null));
    // Binary properties take no value in regex-syntax.
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("Alphabetic", "Y"));
}

test "Any, ASCII, Assigned" {
    try expectSame(&.{.{ .start = 0, .end = 0x10FFFF }}, try lookupProperty("Any", null));
    try expectSame(&.{.{ .start = 0, .end = 0x7F }}, try lookupProperty("ASCII", null));
    try expectSame(&.{.{ .start = 0, .end = 0x7F }}, try lookupProperty("gc", "ascii"));
    const assigned = try lookupProperty("Assigned", null);
    try expectContains(assigned, 'a');
    try expectContains(assigned, 0xE000); // private use is assigned
    try expectNotContains(assigned, 0x0378);
    try expectNotContains(assigned, 0xD800);
    try expectSame(assigned, try lookupProperty("gc", "Assigned"));
    // Assigned is the complement of Cn over scalar values.
    const cn = try lookupProperty("Cn", null);
    var c: u21 = 0;
    while (c <= 0x10FFFF) : (c += 1) {
        if (c >= 0xD800 and c <= 0xDFFF) continue;
        try testing.expect(contains(assigned, c) != contains(cn, c));
    }
}

test "segmentation properties" {
    try expectContains(try lookupProperty("gcb", "RI"), 0x1F1E6);
    try expectContains(try lookupProperty("Grapheme_Cluster_Break", "Extend"), 0x0301);
    try expectContains(try lookupProperty("WB", "ALetter"), 'a');
    try expectContains(try lookupProperty("wb", "LE"), 'a');
    try expectContains(try lookupProperty("SB", "Upper"), 'A');
    try expectContains(try lookupProperty("sentencebreak", "up"), 'A');
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("gcb", "Other"));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("wb", "nope"));
}

test "errors" {
    try testing.expectError(error.PropertyNotFound, lookupProperty("NotAProperty", null));
    try testing.expectError(error.PropertyNotFound, lookupProperty("", null));
    try testing.expectError(error.PropertyNotFound, lookupProperty("NotAProperty", "x"));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("gc", "Nope"));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("sc", "Nope"));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("Block", "Basic_Latin"));
    try testing.expectError(error.PropertyNotFound, lookupProperty(&long_x, null));
    try testing.expectError(error.PropertyValueNotFound, lookupProperty("gc", &long_x));
}

test "every table is canonical" {
    inline for (.{ "general_category", "script", "script_extensions", "binary", "age", "grapheme_cluster_break", "word_break", "sentence_break" }) |t| {
        const sets = &@field(tables, t);
        for (sets, 0..) |s, i| {
            if (i > 0) try testing.expect(std.mem.lessThan(u8, sets[i - 1].name, s.name));
            try expectCanonical(toRanges(s.set));
        }
    }
    for (tables.property_names[1..], 1..) |a, i| try testing.expect(std.mem.lessThan(u8, tables.property_names[i - 1].norm, a.norm));
    for (tables.fold[1..], 1..) |f, i| try testing.expect(tables.fold[i - 1].cp < f.cp);
    try expectCanonical(perl_word);
    try expectCanonical(perl_digit);
    try expectCanonical(perl_space);
}

test "perl classes" {
    try expectContains(perl_word, 'a');
    try expectContains(perl_word, '_');
    try expectContains(perl_word, '0');
    try expectContains(perl_word, 0x0301); // combining mark
    try expectContains(perl_word, 0x200D); // ZWJ (Join_Control)
    try expectContains(perl_word, 0x203F); // UNDERTIE (Pc)
    try expectContains(perl_word, 0x0663); // ARABIC-INDIC DIGIT THREE
    try expectNotContains(perl_word, ' ');
    try expectNotContains(perl_word, '-');
    try expectContains(perl_digit, 0x0663);
    try expectNotContains(perl_digit, 0x00B2); // superscript two is No
    try expectContains(perl_space, 0x0085);
    try expectContains(perl_space, 0x2028);
    try expectNotContains(perl_space, 0x200B);
    try testing.expect(isWordChar('a'));
    try testing.expect(isWordChar('_'));
    try testing.expect(isWordChar(0x3B1));
    try testing.expect(!isWordChar(' '));
    try testing.expect(!isWordChar('!'));
    var c: u21 = 0;
    while (c < 0x3000) : (c += 1) try testing.expectEqual(contains(perl_word, c), isWordChar(c));
}

fn foldSet(start: u21, end: u21) ![]Range {
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(testing.allocator);
    try addSimpleFoldRange(testing.allocator, start, end, &out);
    const items = try out.toOwnedSlice(testing.allocator);
    std.mem.sort(Range, items, {}, struct {
        fn lt(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.lt);
    return items;
}

test "simple case folding orbits" {
    try testing.expectEqualSlices(u21, &.{ 'K', 0x212A }, simpleFoldOrbit('k'));
    try testing.expectEqualSlices(u21, &.{ 'k', 0x212A }, simpleFoldOrbit('K'));
    try testing.expectEqualSlices(u21, &.{ 'K', 'k' }, simpleFoldOrbit(0x212A));
    try testing.expectEqualSlices(u21, &.{ 'S', 0x017F }, simpleFoldOrbit('s'));
    try testing.expectEqualSlices(u21, &.{ 'S', 's' }, simpleFoldOrbit(0x017F));
    // Σ U+03A3, σ U+03C3, ς U+03C2
    try testing.expectEqualSlices(u21, &.{ 0x03C2, 0x03C3 }, simpleFoldOrbit(0x03A3));
    try testing.expectEqualSlices(u21, &.{ 0x03A3, 0x03C3 }, simpleFoldOrbit(0x03C2));
    try testing.expectEqualSlices(u21, &.{ 0x03A3, 0x03C2 }, simpleFoldOrbit(0x03C3));
    try testing.expectEqualSlices(u21, &.{'A'}, simpleFoldOrbit('a'));
    try testing.expectEqual(@as(usize, 0), simpleFoldOrbit('1').len);
    try testing.expectEqual(@as(usize, 0), simpleFoldOrbit(0x2603).len);

    const k = try foldSet('k', 'k');
    defer testing.allocator.free(k);
    try expectSame(&.{ .{ .start = 'K', .end = 'K' }, .{ .start = 'k', .end = 'k' }, .{ .start = 0x212A, .end = 0x212A } }, k);

    const sigma = try foldSet(0x03C2, 0x03C2);
    defer testing.allocator.free(sigma);
    try expectSame(&.{ .{ .start = 0x03A3, .end = 0x03A3 }, .{ .start = 0x03C2, .end = 0x03C2 }, .{ .start = 0x03C3, .end = 0x03C3 } }, sigma);

    const none = try foldSet('[', '`');
    defer testing.allocator.free(none);
    try expectSame(&.{.{ .start = '[', .end = '`' }}, none);

    try testing.expect(hasSimpleFold('A', 'A'));
    try testing.expect(hasSimpleFold('@', 'A'));
    try testing.expect(hasSimpleFold('Z', '['));
    try testing.expect(hasSimpleFold(0x2603, 0x2C00));
    try testing.expect(!hasSimpleFold('[', '`'));
    try testing.expect(!hasSimpleFold(0x2603, 0x2603));

    // Folding is symmetric: every member of an orbit maps back.
    for (tables.fold) |f| {
        for (simpleFold(f)) |o| {
            const back = simpleFoldOrbit(o);
            try testing.expect(std.mem.findScalar(u21, back, f.cp) != null);
        }
    }
}

test "lookups do not allocate" {
    // lookupProperty has no allocator parameter; this checks results are
    // static memory that outlives the call.
    const a = try lookupProperty("Greek", null);
    const b = try lookupProperty("Greek", null);
    try testing.expectEqual(a.ptr, b.ptr);
}
