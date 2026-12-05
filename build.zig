const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("zregx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Unit tests that live next to the code.
    const unit_tests = b.addTest(.{ .root_module = mod });
    const run_unit = b.addRunArtifact(unit_tests);

    // The Rust `regex` test suite, run against every engine.
    // `-Dsuite-filter=<substring>` limits it to matching test names.
    const suite_filter = b.option([]const u8, "suite-filter", "Only run suite tests whose full name contains this");
    const suite_opts = b.addOptions();
    suite_opts.addOption(?[]const u8, "filter", suite_filter);
    const suite_mod = b.createModule(.{
        .root_source_file = b.path("tests/suite.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zregx", .module = mod },
            .{ .name = "suite_options", .module = suite_opts.createModule() },
        },
    });
    suite_mod.addAnonymousImport("suite.json", .{ .root_source_file = b.path("testdata/rust/suite.json") });
    const suite_tests = b.addTest(.{ .root_module = suite_mod });
    const run_suite = b.addRunArtifact(suite_tests);

    // Build-time DFA compiler for `addDfaRegex`. It runs on the build
    // machine, so it is built for the host.
    const gen_dfa = b.addExecutable(.{
        .name = "zregx-dfa-gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dfa_gen.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "zregx", .module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
            }) }},
        }),
    });
    b.installArtifact(gen_dfa);

    // Regexes compiled at build time and embedded at comptime.
    const ct_mod = b.createModule(.{
        .root_source_file = b.path("tests/comptime_regex.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zregx", .module = mod }},
    });
    for (comptime_test_regexes) |r| {
        ct_mod.addAnonymousImport(r.name, .{ .root_source_file = dfaRegexFile(b, gen_dfa, r.name, r.patterns, r.options) });
    }
    const run_ct = b.addRunArtifact(b.addTest(.{ .root_module = ct_mod }));
    const ct_step = b.step("test-comptime", "Run the build-time/comptime DFA regex tests only");
    ct_step.dependOn(&run_ct.step);

    const test_step = b.step("test", "Run unit tests and the regex test suite");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&run_suite.step);
    test_step.dependOn(&run_ct.step);

    const unit_step = b.step("test-unit", "Run unit tests only");
    unit_step.dependOn(&run_unit.step);

    // Throughput benchmark, always optimized: zig build bench [-- <filter>]
    const bench_lib = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench_exe = b.addExecutable(.{
        .name = "zregx-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "zregx", .module = bench_lib }},
        }),
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run the throughput benchmark (ReleaseFast)");
    bench_step.dependOn(&run_bench.step);

    // Regenerate Unicode tables: zig build gen-unicode -- <ucd-dir>
    const gen = b.addExecutable(.{
        .name = "gen-unicode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gen_unicode.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const run_gen = b.addRunArtifact(gen);
    run_gen.addPassthruArgs();
    run_gen.addArg("--out-dir");
    run_gen.addDirectoryArg(b.path("src/unicode"));
    const gen_step = b.step("gen-unicode", "Regenerate src/unicode/tables.zig from a UCD directory");
    gen_step.dependOn(&run_gen.step);
}

/// Options for `addDfaRegex`; they mirror the `dfa-gen` flags.
pub const DfaRegexOptions = struct {
    minimize: bool = true,
    /// Emit a sparse regex (load with `sparseFromBytes`) instead of a
    /// dense one. `comptimeRegex` needs dense.
    sparse: bool = false,
    case_insensitive: bool = false,
    unicode: bool = true,
    utf8: bool = true,
    match_all: bool = false,
};

/// Compile `patterns` into a serialized DFA regex at build time, for a
/// package that depends on zregx:
///
///     const zregx_dep = b.dependency("zregx", .{});
///     const word = @import("zregx").addDfaRegex(b, zregx_dep, "word.dfa", &.{"\\w+"}, .{});
///     exe_mod.addAnonymousImport("word.dfa", .{ .root_source_file = word });
///
/// and in the program:
///
///     const re = zregx.engine.dfa.comptimeRegex(@embedFile("word.dfa"));
///
/// The Zig compiler cannot run the regex compiler itself at comptime (see
/// src/engine/dfa/comptime.zig), so it runs here, as a build step.
pub fn addDfaRegex(
    b: *std.Build,
    zregx_dep: *std.Build.Dependency,
    basename: []const u8,
    patterns: []const []const u8,
    options: DfaRegexOptions,
) std.Build.LazyPath {
    return dfaRegexFile(b, zregx_dep.artifact("zregx-dfa-gen"), basename, patterns, options);
}

fn dfaRegexFile(b: *std.Build, gen: *std.Build.Step.Compile, basename: []const u8, patterns: []const []const u8, options: DfaRegexOptions) std.Build.LazyPath {
    const run = b.addRunArtifact(gen);
    if (options.minimize) run.addArg("--minimize");
    if (options.sparse) run.addArg("--sparse");
    if (options.case_insensitive) run.addArg("--case-insensitive");
    if (!options.unicode) run.addArg("--no-unicode");
    if (!options.utf8) run.addArg("--no-utf8");
    if (options.match_all) run.addArg("--match-all");
    const out = run.addOutputFileArg(basename);
    run.addArgs(patterns);
    return out;
}

const TestRegex = struct { name: []const u8, patterns: []const []const u8, options: DfaRegexOptions = .{} };

/// Embedded by tests/comptime_regex.zig.
const comptime_test_regexes = [_]TestRegex{
    .{ .name = "ing.dfa", .patterns = &.{"[a-z]+ing"} },
    .{ .name = "date.dfa", .patterns = &.{"\\d{4}-\\d{2}-\\d{2}"}, .options = .{ .minimize = false } },
    .{ .name = "multi.dfa", .patterns = &.{ "foo[0-9]+", "[a-z]+bar", "\\bqu+x\\b" } },
    .{ .name = "holmes.dfa", .patterns = &.{"sherlock|holmes"}, .options = .{ .case_insensitive = true } },
    .{ .name = "words.dfa", .patterns = &.{"\\w+\\s+jumps"} },
};
