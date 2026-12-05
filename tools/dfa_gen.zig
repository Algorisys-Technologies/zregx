//! Build-time DFA compiler: compiles patterns to a serialized DFA regex
//! (forward + reverse) that a program can `@embedFile` and load at
//! comptime with `zregx.engine.dfa.comptimeRegex`, or at run time with
//! `denseFromBytes` / `sparseFromBytes`, without copying.
//!
//!     dfa-gen [options] <out-file> <pattern>...
//!
//! Options: --minimize, --sparse, --case-insensitive, --no-unicode,
//! --no-utf8, --match-all. The output uses the build machine's byte
//! order; build steps run on the host, so it matches native targets of
//! the same endianness (loading on the other order is rejected).
//!
//! Normally run through the `addDfaRegex` helper in build.zig.

const std = @import("std");
const zregx = @import("zregx");
const dfa = zregx.engine.dfa;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);

    var opts: dfa.regex.Options = .{};
    var sparse = false;
    var out_path: ?[]const u8 = null;
    var patterns: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |a| {
        // Options come first; everything after the output file is a
        // pattern, even if it looks like an option.
        if (out_path != null) {
            try patterns.append(gpa, a);
        } else if (std.mem.eql(u8, a, "--minimize")) {
            opts.dfa.minimize = true;
        } else if (std.mem.eql(u8, a, "--sparse")) {
            sparse = true;
        } else if (std.mem.eql(u8, a, "--case-insensitive")) {
            opts.syntax.case_insensitive = true;
        } else if (std.mem.eql(u8, a, "--no-unicode")) {
            opts.syntax.unicode = false;
        } else if (std.mem.eql(u8, a, "--no-utf8")) {
            opts.syntax.utf8 = false;
        } else if (std.mem.eql(u8, a, "--match-all")) {
            opts.match_kind = .all;
        } else {
            out_path = a;
        }
    }
    if (out_path == null or patterns.items.len == 0) {
        std.debug.print("usage: dfa-gen [--minimize] [--sparse] [--case-insensitive] [--no-unicode] [--no-utf8] [--match-all] <out-file> <pattern>...\n", .{});
        return error.BadArgs;
    }
    var diag: zregx.Diagnostic = .{};
    opts.diagnostic = &diag;
    var re = dfa.buildDense(gpa, patterns.items, opts) catch |e| {
        if (e == error.InvalidPattern) std.debug.print("pattern {d}: {s}\n", .{ diag.pattern_index, diag.message() });
        return e;
    };
    const bytes = if (sparse) blk: {
        var sp = try dfa.toSparse(gpa, &re);
        break :blk try sp.toBytes(gpa);
    } else try re.toBytes(gpa);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path.?, .data = bytes });
}
