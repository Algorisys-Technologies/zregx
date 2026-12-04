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

    const test_step = b.step("test", "Run unit tests and the regex test suite");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&run_suite.step);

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
