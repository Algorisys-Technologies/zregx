//! Generates `src/unicode/tables.zig` from the Unicode Character Database.
//!
//! Usage: zig build gen-unicode -- <ucd-dir>
//! (build.zig appends `--out-dir <src/unicode>`.)
//!
//! The output mirrors the tables that Rust's `regex-syntax` builds with
//! `ucd-generate`: the same sets, the same canonical names and the same
//! normalized aliases. Every set excludes surrogates (D800-DFFF). Composite
//! sets (Assigned, cumulative Age) are precomputed so lookups never allocate.

const std = @import("std");
const Allocator = std.mem.Allocator;

const max_cp: u32 = 0x10FFFF;
const n_cp: usize = 0x110000;

const Range = struct { start: u32, end: u32 };

fn isSurrogate(cp: u32) bool {
    return cp >= 0xD800 and cp <= 0xDFFF;
}

// ---------------------------------------------------------------- parsing

const Line = struct {
    fields: [8][]const u8,
    len: usize,
};

/// Iterates over the data lines of a UCD file: comments stripped, fields
/// split on ';' and trimmed.
const LineIter = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    fn init(text: []const u8) LineIter {
        return .{ .it = std.mem.splitScalar(u8, text, '\n') };
    }

    fn next(self: *LineIter) ?Line {
        while (self.it.next()) |raw| {
            var line = raw;
            if (std.mem.findScalar(u8, line, '#')) |i| line = line[0..i];
            line = std.mem.trim(u8, line, " \t\r");
            if (line.len == 0) continue;
            var out: Line = .{ .fields = undefined, .len = 0 };
            var fit = std.mem.splitScalar(u8, line, ';');
            while (fit.next()) |f| {
                if (out.len == out.fields.len) break;
                out.fields[out.len] = std.mem.trim(u8, f, " \t");
                out.len += 1;
            }
            return out;
        }
        return null;
    }
};

fn parseCp(s: []const u8) !u32 {
    return std.fmt.parseInt(u32, s, 16);
}

/// Parses "XXXX" or "XXXX..YYYY".
fn parseRange(s: []const u8) !Range {
    if (std.mem.find(u8, s, "..")) |i| {
        return .{ .start = try parseCp(s[0..i]), .end = try parseCp(s[i + 2 ..]) };
    }
    const c = try parseCp(s);
    return .{ .start = c, .end = c };
}

/// UAX44-LM3 loose matching, exactly as regex-syntax's
/// `symbolic_name_normalize`.
fn normalize(gpa: Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var starts_with_is = false;
    if (name.len >= 2 and std.ascii.eqlIgnoreCase(name[0..2], "is")) {
        starts_with_is = true;
        start = 2;
    }
    for (name[start..]) |b| {
        if (b == ' ' or b == '_' or b == '-') continue;
        if (b >= 0x80) continue;
        try out.append(gpa, std.ascii.toLower(b));
    }
    if (starts_with_is and out.items.len == 1 and out.items[0] == 'c') {
        out.clearRetainingCapacity();
        try out.appendSlice(gpa, "isc");
    }
    return out.items;
}

// ------------------------------------------------------------ range sets

/// Builds a set by adding codepoints in increasing order.
const SetBuilder = struct {
    ranges: std.ArrayList(Range) = .empty,

    fn add(self: *SetBuilder, gpa: Allocator, cp: u32) !void {
        if (isSurrogate(cp)) return;
        if (self.ranges.items.len > 0) {
            const last = &self.ranges.items[self.ranges.items.len - 1];
            std.debug.assert(cp > last.end);
            if (cp == last.end + 1) {
                last.end = cp;
                return;
            }
        }
        try self.ranges.append(gpa, .{ .start = cp, .end = cp });
    }
};

fn rangeLess(_: void, a: Range, b: Range) bool {
    return a.start < b.start or (a.start == b.start and a.end < b.end);
}

/// Sorts and merges overlapping or adjacent ranges, then converts to
/// scalar-value ranges the way `ucd-generate --chars` does: a range inside
/// the surrogate block is dropped and an endpoint inside it is moved out.
/// A range may therefore span the surrogate block (gc=Other has
/// D7FC..F8FF, as in regex-syntax); surrogates are never members.
fn canonicalize(gpa: Allocator, in: []const Range) ![]Range {
    const tmp = try gpa.dupe(Range, in);
    std.mem.sort(Range, tmp, {}, rangeLess);
    var merged: std.ArrayList(Range) = .empty;
    for (tmp) |r| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            if (r.start <= last.end +| 1) {
                last.end = @max(last.end, r.end);
                continue;
            }
        }
        try merged.append(gpa, r);
    }
    var out: std.ArrayList(Range) = .empty;
    for (merged.items) |r0| {
        var r = r0;
        if (isSurrogate(r.start)) r.start = 0xE000;
        if (isSurrogate(r.end)) r.end = 0xD7FF;
        if (r.start > r.end) continue;
        try out.append(gpa, r);
    }
    return out.items;
}

fn unionOf(gpa: Allocator, sets: []const []const Range) ![]Range {
    var all: std.ArrayList(Range) = .empty;
    for (sets) |s| try all.appendSlice(gpa, s);
    return canonicalize(gpa, all.items);
}

/// Complement over Unicode scalar values (surrogates never included).
fn complement(gpa: Allocator, set: []const Range) ![]Range {
    var out: std.ArrayList(Range) = .empty;
    var next: u32 = 0;
    for (set) |r| {
        if (r.start > next) try out.append(gpa, .{ .start = next, .end = r.start - 1 });
        next = r.end + 1;
    }
    if (next <= max_cp) try out.append(gpa, .{ .start = next, .end = max_cp });
    return canonicalize(gpa, out.items);
}

// ------------------------------------------------------------- the output

const NamedSet = struct { name: []const u8, ranges: []const Range };
const Alias = struct { norm: []const u8, canon: []const u8 };

fn namedLess(_: void, a: NamedSet, b: NamedSet) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn aliasLess(_: void, a: Alias, b: Alias) bool {
    return std.mem.lessThan(u8, a.norm, b.norm);
}

const Emitter = struct {
    gpa: Allocator,
    /// All ranges, flattened. Sets are (offset, len) into it.
    data: std.ArrayList(Range) = .empty,
    /// Dedupes identical sets.
    seen: std.StringHashMapUnmanaged([2]usize) = .empty,

    fn intern(self: *Emitter, ranges: []const Range) ![2]usize {
        const key = std.mem.sliceAsBytes(ranges);
        if (self.seen.get(key)) |v| return v;
        const v: [2]usize = .{ self.data.items.len, ranges.len };
        try self.data.appendSlice(self.gpa, ranges);
        try self.seen.put(self.gpa, try self.gpa.dupe(u8, key), v);
        return v;
    }
};

fn emitNamed(gpa: Allocator, em: *Emitter, out: *std.ArrayList(u8), comptime doc: []const u8, name: []const u8, sets: []NamedSet) !void {
    std.mem.sort(NamedSet, sets, {}, namedLess);
    try out.print(gpa, "/// {s}\npub const {s} = [_]NamedSet{{\n", .{ doc, name });
    for (sets) |s| {
        const v = try em.intern(s.ranges);
        try out.print(gpa, "    .{{ .name = \"{s}\", .set = .{{ .off = {d}, .len = {d} }} }},\n", .{ s.name, v[0], v[1] });
    }
    try out.appendSlice(gpa, "};\n\n");
}

fn emitSet(gpa: Allocator, em: *Emitter, out: *std.ArrayList(u8), comptime doc: []const u8, name: []const u8, ranges: []const Range) !void {
    const v = try em.intern(ranges);
    try out.print(gpa, "/// {s}\npub const {s}: Set = .{{ .off = {d}, .len = {d} }};\n\n", .{ doc, name, v[0], v[1] });
}

fn emitAliases(gpa: Allocator, out: *std.ArrayList(u8), indent: []const u8, aliases: []Alias) !void {
    std.mem.sort(Alias, aliases, {}, aliasLess);
    for (aliases, 0..) |a, i| {
        if (i > 0 and std.mem.eql(u8, aliases[i - 1].norm, a.norm)) {
            if (!std.mem.eql(u8, aliases[i - 1].canon, a.canon)) {
                std.debug.print("conflicting alias {s}: {s} vs {s}\n", .{ a.norm, aliases[i - 1].canon, a.canon });
                return error.ConflictingAlias;
            }
            continue;
        }
        try out.print(gpa, "{s}.{{ .norm = \"{s}\", .canon = \"{s}\" }},\n", .{ indent, a.norm, a.canon });
    }
}

// ------------------------------------------------------------------ main

const Ctx = struct {
    gpa: Allocator,
    io: std.Io,
    ucd: []const u8,

    fn read(self: Ctx, rel: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.gpa, &.{ self.ucd, rel });
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 << 20)) catch |err| {
            std.debug.print("cannot read {s}: {t}\n", .{ path, err });
            return err;
        };
    }
};

/// Property value aliases for one property: normalized alias -> canonical.
const ValueTable = struct {
    aliases: std.ArrayList(Alias) = .empty,
    /// short or long (unnormalized) name -> canonical long name
    by_name: std.StringHashMapUnmanaged([]const u8) = .empty,
};

/// Reads a "range ; value" file into per-value range lists.
fn readEnumFile(ctx: Ctx, rel: []const u8, map: *std.StringArrayHashMapUnmanaged(std.ArrayList(Range))) !void {
    const text = try ctx.read(rel);
    var it = LineIter.init(text);
    while (it.next()) |l| {
        if (l.len < 2) continue;
        const r = try parseRange(l.fields[0]);
        const gop = try map.getOrPut(ctx.gpa, l.fields[1]);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(ctx.gpa, r);
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);

    var ucd_dir: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingOutDir;
            out_dir = args[i];
        } else {
            ucd_dir = args[i];
        }
    }
    if (ucd_dir == null or out_dir == null) {
        std.debug.print("usage: gen-unicode <ucd-dir> --out-dir <dir>\n", .{});
        return error.BadArgs;
    }
    const ctx: Ctx = .{ .gpa = gpa, .io = io, .ucd = ucd_dir.? };

    // ---- Version (from the DerivedAge.txt header).
    const version = blk: {
        const text = try ctx.read("DerivedAge.txt");
        const prefix = "# DerivedAge-";
        if (!std.mem.startsWith(u8, text, prefix)) return error.NoVersion;
        const end = std.mem.find(u8, text, ".txt") orelse return error.NoVersion;
        break :blk text[prefix.len..end];
    };

    // ---- PropertyAliases.txt
    var prop_aliases: std.ArrayList(Alias) = .empty;
    {
        const text = try ctx.read("PropertyAliases.txt");
        var it = LineIter.init(text);
        while (it.next()) |l| {
            if (l.len < 2) continue;
            const canon = l.fields[1];
            for (l.fields[0..l.len]) |f| {
                try prop_aliases.append(gpa, .{ .norm = try normalize(gpa, f), .canon = canon });
            }
        }
    }

    // ---- PropertyValueAliases.txt for the properties regex-syntax uses.
    const pv_props = [_]struct { short: []const u8, canon: []const u8 }{
        .{ .short = "age", .canon = "Age" },
        .{ .short = "gc", .canon = "General_Category" },
        .{ .short = "GCB", .canon = "Grapheme_Cluster_Break" },
        .{ .short = "sc", .canon = "Script" },
        .{ .short = "scx", .canon = "Script_Extensions" },
        .{ .short = "SB", .canon = "Sentence_Break" },
        .{ .short = "WB", .canon = "Word_Break" },
    };
    var pv: [pv_props.len]ValueTable = @splat(.{});
    {
        const text = try ctx.read("PropertyValueAliases.txt");
        var it = LineIter.init(text);
        while (it.next()) |l| {
            if (l.len < 3) continue;
            for (pv_props, 0..) |p, pi| {
                // Script_Extensions shares the Script values.
                const src = if (std.mem.eql(u8, p.short, "scx")) "sc" else p.short;
                if (!std.mem.eql(u8, l.fields[0], src)) continue;
                const canon = l.fields[2];
                for (l.fields[1..l.len]) |f| {
                    try pv[pi].aliases.append(gpa, .{ .norm = try normalize(gpa, f), .canon = canon });
                    try pv[pi].by_name.put(gpa, f, canon);
                }
            }
        }
    }
    const pv_age = &pv[0];
    const pv_gc = &pv[1];
    const pv_gcb = &pv[2];
    const pv_sc = &pv[3];
    const pv_sb = &pv[5];
    const pv_wb = &pv[6];

    // ---- UnicodeData.txt: general category per codepoint.
    const gc_names = [_][]const u8{
        "Lu", "Ll", "Lt", "Lm", "Lo", "Mn", "Mc", "Me", "Nd", "Nl", "No",
        "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po", "Sm", "Sc", "Sk", "So",
        "Zs", "Zl", "Zp", "Cc", "Cf", "Cs", "Co", "Cn",
    };
    const gc_cn: u8 = gc_names.len - 1;
    const gc_of = try gpa.alloc(u8, n_cp);
    // Bidi_Mirrored is the one binary property that lives in UnicodeData.txt.
    var mirrored: std.ArrayList(Range) = .empty;
    @memset(gc_of, gc_cn);
    {
        const text = try ctx.read("UnicodeData.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        var range_first: ?u32 = null;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var f = std.mem.splitScalar(u8, line, ';');
            const cp = try parseCp(f.next().?);
            const name = f.next().?;
            const gc_str = f.next().?;
            var skip: usize = 0;
            while (skip < 6) : (skip += 1) _ = f.next();
            const bidi_mirrored = std.mem.eql(u8, f.next() orelse "", "Y");
            const gc: u8 = for (gc_names, 0..) |g, gi| {
                if (std.mem.eql(u8, g, gc_str)) break @intCast(gi);
            } else return error.BadGeneralCategory;
            if (std.mem.endsWith(u8, name, ", First>")) {
                range_first = cp;
                continue;
            }
            const lo = if (std.mem.endsWith(u8, name, ", Last>")) range_first.? else cp;
            range_first = null;
            var c = lo;
            while (c <= cp) : (c += 1) gc_of[c] = gc;
            if (bidi_mirrored) try mirrored.append(gpa, .{ .start = lo, .end = cp });
        }
    }
    var gc_sets: [gc_names.len]SetBuilder = @splat(.{});
    for (0..n_cp) |cp| try gc_sets[gc_of[cp]].add(gpa, @intCast(cp));

    var gc_list: std.ArrayList(NamedSet) = .empty;
    for (gc_names, 0..) |g, gi| {
        if (std.mem.eql(u8, g, "Cs")) continue; // --exclude surrogate
        try gc_list.append(gpa, .{ .name = pv_gc.by_name.get(g).?, .ranges = gc_sets[gi].ranges.items });
    }
    const groups = [_]struct { name: []const u8, members: []const u8 }{
        .{ .name = "LC", .members = "Lu Ll Lt" },
        .{ .name = "L", .members = "Lu Ll Lt Lm Lo" },
        .{ .name = "M", .members = "Mn Mc Me" },
        .{ .name = "N", .members = "Nd Nl No" },
        .{ .name = "P", .members = "Pc Pd Ps Pe Pi Pf Po" },
        .{ .name = "S", .members = "Sm Sc Sk So" },
        .{ .name = "Z", .members = "Zs Zl Zp" },
        .{ .name = "C", .members = "Cc Cf Cs Co Cn" },
    };
    for (groups) |g| {
        var parts: std.ArrayList([]const Range) = .empty;
        var mit = std.mem.tokenizeScalar(u8, g.members, ' ');
        while (mit.next()) |m| {
            if (std.mem.eql(u8, m, "Cs")) {
                // SetBuilder skips surrogates; the group is built over
                // codepoints, like ucd-generate, then trimmed.
                try parts.append(gpa, &.{.{ .start = 0xD800, .end = 0xDFFF }});
                continue;
            }
            for (gc_names, 0..) |gn, gi| {
                if (std.mem.eql(u8, gn, m)) try parts.append(gpa, gc_sets[gi].ranges.items);
            }
        }
        try gc_list.append(gpa, .{ .name = pv_gc.by_name.get(g.name).?, .ranges = try unionOf(gpa, parts.items) });
    }
    const unassigned = gc_sets[gc_cn].ranges.items;
    const assigned = try complement(gpa, unassigned);
    const decimal = gc_sets[8].ranges.items; // Nd

    // ---- Scripts.txt and ScriptExtensions.txt
    var script_names: std.ArrayList([]const u8) = .empty; // canonical, in file order
    const script_of = try gpa.alloc(u16, n_cp);
    const no_script = std.math.maxInt(u16);
    @memset(script_of, no_script);
    {
        const text = try ctx.read("Scripts.txt");
        var it = LineIter.init(text);
        while (it.next()) |l| {
            if (l.len < 2) continue;
            const r = try parseRange(l.fields[0]);
            const canon = pv_sc.by_name.get(l.fields[1]) orelse return error.UnknownScript;
            const idx: u16 = for (script_names.items, 0..) |s, si| {
                if (std.mem.eql(u8, s, canon)) break @intCast(si);
            } else blk: {
                try script_names.append(gpa, canon);
                break :blk @intCast(script_names.items.len - 1);
            };
            var c = r.start;
            while (c <= r.end) : (c += 1) script_of[c] = idx;
        }
    }
    const n_scripts = script_names.items.len;
    // Explicit Script_Extensions: codepoint -> list of script indices.
    var scx_explicit: std.AutoHashMapUnmanaged(u32, []const u16) = .empty;
    {
        const text = try ctx.read("ScriptExtensions.txt");
        var it = LineIter.init(text);
        while (it.next()) |l| {
            if (l.len < 2) continue;
            const r = try parseRange(l.fields[0]);
            var list: std.ArrayList(u16) = .empty;
            var sit = std.mem.tokenizeScalar(u8, l.fields[1], ' ');
            while (sit.next()) |short| {
                const canon = pv_sc.by_name.get(short) orelse return error.UnknownScript;
                const idx: u16 = for (script_names.items, 0..) |s, si| {
                    if (std.mem.eql(u8, s, canon)) break @intCast(si);
                } else return error.ScriptWithoutCodepoints;
                try list.append(gpa, idx);
            }
            var c = r.start;
            while (c <= r.end) : (c += 1) try scx_explicit.put(gpa, c, list.items);
        }
    }
    const sc_sets = try gpa.alloc(SetBuilder, n_scripts);
    const scx_sets = try gpa.alloc(SetBuilder, n_scripts);
    @memset(sc_sets, .{});
    @memset(scx_sets, .{});
    for (0..n_cp) |cpu| {
        const cp: u32 = @intCast(cpu);
        const s = script_of[cp];
        if (s != no_script) try sc_sets[s].add(gpa, cp);
        if (scx_explicit.get(cp)) |list| {
            // Scripts are added in index order per codepoint; each set still
            // receives codepoints in increasing order.
            for (list) |x| try scx_sets[x].add(gpa, cp);
        } else if (s != no_script) {
            try scx_sets[s].add(gpa, cp);
        }
    }
    var sc_list: std.ArrayList(NamedSet) = .empty;
    var scx_list: std.ArrayList(NamedSet) = .empty;
    for (script_names.items, 0..) |name, si| {
        try sc_list.append(gpa, .{ .name = name, .ranges = sc_sets[si].ranges.items });
        if (scx_sets[si].ranges.items.len > 0)
            try scx_list.append(gpa, .{ .name = name, .ranges = scx_sets[si].ranges.items });
    }

    // ---- Binary properties: PropList, DerivedCoreProperties, emoji-data,
    // and Bidi_Mirrored from UnicodeData.txt.
    var bool_map: std.StringArrayHashMapUnmanaged(std.ArrayList(Range)) = .empty;
    try readEnumFile(ctx, "PropList.txt", &bool_map);
    try readEnumFile(ctx, "DerivedCoreProperties.txt", &bool_map);
    try readEnumFile(ctx, "emoji/emoji-data.txt", &bool_map);
    try bool_map.put(gpa, "Bidi_Mirrored", mirrored);
    var bool_list: std.ArrayList(NamedSet) = .empty;
    var white_space: []const Range = &.{};
    var alphabetic: []const Range = &.{};
    var join_control: []const Range = &.{};
    {
        var it = bool_map.iterator();
        while (it.next()) |e| {
            const set = try canonicalize(gpa, e.value_ptr.items);
            try bool_list.append(gpa, .{ .name = e.key_ptr.*, .ranges = set });
            if (std.mem.eql(u8, e.key_ptr.*, "White_Space")) white_space = set;
            if (std.mem.eql(u8, e.key_ptr.*, "Alphabetic")) alphabetic = set;
            if (std.mem.eql(u8, e.key_ptr.*, "Join_Control")) join_control = set;
        }
    }

    // ---- DerivedAge.txt: cumulative sets.
    const AgeEntry = struct { canon: []const u8, major: u32, minor: u32, ranges: std.ArrayList(Range) };
    var ages: std.ArrayList(AgeEntry) = .empty;
    {
        var map: std.StringArrayHashMapUnmanaged(std.ArrayList(Range)) = .empty;
        try readEnumFile(ctx, "DerivedAge.txt", &map);
        var it = map.iterator();
        while (it.next()) |e| {
            const v = e.key_ptr.*;
            const dot = std.mem.findScalar(u8, v, '.') orelse return error.BadAge;
            try ages.append(gpa, .{
                .canon = pv_age.by_name.get(v) orelse return error.UnknownAge,
                .major = try std.fmt.parseInt(u32, v[0..dot], 10),
                .minor = try std.fmt.parseInt(u32, v[dot + 1 ..], 10),
                .ranges = e.value_ptr.*,
            });
        }
        std.mem.sort(AgeEntry, ages.items, {}, struct {
            fn lt(_: void, a: AgeEntry, b: AgeEntry) bool {
                return a.major < b.major or (a.major == b.major and a.minor < b.minor);
            }
        }.lt);
    }
    var age_list: std.ArrayList(NamedSet) = .empty;
    {
        var acc: std.ArrayList(Range) = .empty;
        for (ages.items) |a| {
            try acc.appendSlice(gpa, a.ranges.items);
            try age_list.append(gpa, .{ .name = a.canon, .ranges = try canonicalize(gpa, acc.items) });
        }
    }

    // ---- Segmentation properties.
    const seg_files = [_]struct { file: []const u8, table: *ValueTable }{
        .{ .file = "auxiliary/GraphemeBreakProperty.txt", .table = pv_gcb },
        .{ .file = "auxiliary/WordBreakProperty.txt", .table = pv_wb },
        .{ .file = "auxiliary/SentenceBreakProperty.txt", .table = pv_sb },
    };
    var seg_lists: [3]std.ArrayList(NamedSet) = @splat(.empty);
    for (seg_files, 0..) |sf, si| {
        var map: std.StringArrayHashMapUnmanaged(std.ArrayList(Range)) = .empty;
        try readEnumFile(ctx, sf.file, &map);
        var it = map.iterator();
        while (it.next()) |e| {
            const canon = sf.table.by_name.get(e.key_ptr.*) orelse e.key_ptr.*;
            try seg_lists[si].append(gpa, .{ .name = canon, .ranges = try canonicalize(gpa, e.value_ptr.items) });
        }
    }

    // ---- Perl classes.
    var mark: []const Range = &.{};
    var pc: []const Range = &.{};
    for (gc_list.items) |g| {
        if (std.mem.eql(u8, g.name, "Mark")) mark = g.ranges;
        if (std.mem.eql(u8, g.name, "Connector_Punctuation")) pc = g.ranges;
    }
    const perl_word = try unionOf(gpa, &.{ alphabetic, mark, decimal, pc, join_control });

    // ---- CaseFolding.txt (statuses C and S): equivalence classes.
    var fold_classes: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty; // target -> members
    {
        const text = try ctx.read("CaseFolding.txt");
        var it = LineIter.init(text);
        while (it.next()) |l| {
            if (l.len < 3) continue;
            if (!std.mem.eql(u8, l.fields[1], "C") and !std.mem.eql(u8, l.fields[1], "S")) continue;
            const from = try parseCp(l.fields[0]);
            const to = try parseCp(l.fields[2]);
            const gop = try fold_classes.getOrPut(gpa, to);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
                try gop.value_ptr.append(gpa, to);
            }
            try gop.value_ptr.append(gpa, from);
        }
    }
    const FoldPair = struct { cp: u32, others: []const u32 };
    var fold_pairs: std.ArrayList(FoldPair) = .empty;
    {
        var it = fold_classes.iterator();
        while (it.next()) |e| {
            const members = e.value_ptr.items;
            std.mem.sort(u32, members, {}, std.sort.asc(u32));
            for (members) |m| {
                var others: std.ArrayList(u32) = .empty;
                for (members) |o| if (o != m) try others.append(gpa, o);
                try fold_pairs.append(gpa, .{ .cp = m, .others = others.items });
            }
        }
        std.mem.sort(FoldPair, fold_pairs.items, {}, struct {
            fn lt(_: void, a: FoldPair, b: FoldPair) bool {
                return a.cp < b.cp;
            }
        }.lt);
    }

    // ================================================================ write
    var out: std.ArrayList(u8) = .empty;
    var em: Emitter = .{ .gpa = gpa };
    try out.print(gpa,
        \\// DO NOT EDIT THIS FILE. It was generated by tools/gen_unicode.zig:
        \\//
        \\//   zig build gen-unicode -- <ucd-dir>
        \\//
        \\// Unicode version: {s}.
        \\// Data: Unicode Character Database, (c) Unicode, Inc. See THIRD_PARTY.md.
        \\
        \\pub const unicode_version = "{s}";
        \\
        \\/// A set of codepoints: `len` ranges starting at range `off` of `range_data`.
        \\pub const Set = struct {{ off: u32, len: u32 }};
        \\/// A set keyed by its canonical name. Tables of these are sorted by name.
        \\pub const NamedSet = struct {{ name: []const u8, set: Set }};
        \\/// A normalized (UAX44-LM3) alias and its canonical name.
        \\pub const Alias = struct {{ norm: []const u8, canon: []const u8 }};
        \\/// Value aliases of one property, sorted by `norm`.
        \\pub const PropertyValues = struct {{ property: []const u8, values: []const Alias }};
        \\/// Simple case folding: `cp` is equivalent to `fold_data[off..][0..len]`.
        \\pub const Fold = struct {{ cp: u21, off: u16, len: u16 }};
        \\
        \\
    , .{ version, version });

    // Property names.
    try out.appendSlice(gpa, "/// All property aliases (PropertyAliases.txt), sorted by `norm`.\npub const property_names = [_]Alias{\n");
    try emitAliases(gpa, &out, "    ", prop_aliases.items);
    try out.appendSlice(gpa, "};\n\n");

    // Property values (sorted by canonical property name).
    try out.appendSlice(gpa, "/// Value aliases for Age, gc, GCB, sc, scx, SB and WB, sorted by property.\npub const property_values = [_]PropertyValues{\n");
    for (pv_props, 0..) |p, pi| {
        try out.print(gpa, "    .{{ .property = \"{s}\", .values = &.{{\n", .{p.canon});
        try emitAliases(gpa, &out, "        ", pv[pi].aliases.items);
        try out.appendSlice(gpa, "    } },\n");
    }
    try out.appendSlice(gpa, "};\n\n");

    try emitNamed(gpa, &em, &out, "General_Category values, including the groups (L, LC, M, N, P, S, Z, C). Surrogate is excluded.", "general_category", gc_list.items);
    try emitNamed(gpa, &em, &out, "Script values.", "script", sc_list.items);
    try emitNamed(gpa, &em, &out, "Script_Extensions values.", "script_extensions", scx_list.items);
    try emitNamed(gpa, &em, &out, "Binary properties from PropList, DerivedCoreProperties, emoji-data and UnicodeData (Bidi_Mirrored).", "binary", bool_list.items);
    try emitNamed(gpa, &em, &out, "Age values. CUMULATIVE: V6_0 holds every codepoint assigned in 6.0 or earlier.", "age", age_list.items);
    try emitNamed(gpa, &em, &out, "Grapheme_Cluster_Break values.", "grapheme_cluster_break", seg_lists[0].items);
    try emitNamed(gpa, &em, &out, "Word_Break values.", "word_break", seg_lists[1].items);
    try emitNamed(gpa, &em, &out, "Sentence_Break values.", "sentence_break", seg_lists[2].items);
    try emitSet(gpa, &em, &out, "Every assigned scalar value (complement of gc=Unassigned, no surrogates).", "assigned", assigned);
    try emitSet(gpa, &em, &out, "Perl \\w: Alphabetic + Mark + Decimal_Number + Connector_Punctuation + Join_Control.", "perl_word", perl_word);
    try emitSet(gpa, &em, &out, "Perl \\d: General_Category=Decimal_Number.", "perl_digit", decimal);
    try emitSet(gpa, &em, &out, "Perl \\s: White_Space.", "perl_space", white_space);

    // Case folding.
    var fold_data: std.ArrayList(u32) = .empty;
    try out.appendSlice(gpa, "/// Simple case folding orbits (CaseFolding.txt C+S), sorted by `cp`.\npub const fold = [_]Fold{\n");
    for (fold_pairs.items) |fp| {
        try out.print(gpa, "    .{{ .cp = 0x{X}, .off = {d}, .len = {d} }},\n", .{ fp.cp, fold_data.items.len, fp.others.len });
        try fold_data.appendSlice(gpa, fp.others);
    }
    try out.appendSlice(gpa, "};\n\n");
    if (fold_data.items.len > std.math.maxInt(u16)) return error.FoldTableTooLarge;
    try out.appendSlice(gpa, "pub const fold_data = [_]u21{");
    for (fold_data.items, 0..) |c, ci| {
        if (ci % 10 == 0) try out.appendSlice(gpa, "\n   ");
        try out.print(gpa, " 0x{X},", .{c});
    }
    try out.appendSlice(gpa, "\n};\n\n");

    // Flat range data: start/end pairs.
    try out.appendSlice(gpa, "/// Inclusive [start, end] pairs for every Set above.\npub const range_data = [_]u21{");
    for (em.data.items, 0..) |r, ri| {
        if (ri % 6 == 0) try out.appendSlice(gpa, "\n   ");
        try out.print(gpa, " 0x{X}, 0x{X},", .{ r.start, r.end });
    }
    try out.appendSlice(gpa, "\n};\n");

    const out_path = try std.fs.path.join(gpa, &.{ out_dir.?, "tables.zig" });
    // Format like `zig fmt` so the committed file passes `zig fmt --check`.
    const source = try out.toOwnedSliceSentinel(gpa, 0);
    const tree = try std.zig.Ast.parse(gpa, source, .{});
    if (tree.errors.len > 0) return error.GeneratedInvalidZig;
    const formatted = try tree.renderAlloc(gpa);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = formatted });
    std.debug.print("wrote {s}: {d} bytes, {d} ranges, {d} fold entries\n", .{ out_path, formatted.len, em.data.items.len, fold_pairs.items.len });
}
