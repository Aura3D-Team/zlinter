//! Steps: `zig build` (the program), `run`, `test`, `test-leaks`, `lint`. For the `build.zig` of others: `addSteps`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    const options = b.addOptions();
    options.addOption([]const u8, "zlinter_version", @import("build.zig.zon").version);
    module.addOptions("build_options", options);
    // A test checks that it explains every rule.
    module.addAnonymousImport("PROJECT_STANDARDS.md", .{ .root_source_file = b.path("PROJECT_STANDARDS.md") });
    const program = b.addExecutable(.{ .name = "zlinter", .root_module = module });
    b.installArtifact(program);

    _ = addStep(b, "run", "Check a folder: `zig build run -- ../zui`", program);
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);

    const leak_runner = b.path("tools/leak_runner.zig");
    b.addNamedLazyPath("leak_runner", leak_runner);
    if (b.isRoot()) addStepsFor(b, program, leak_runner, &.{module});
}

/// Adds the steps `lint`, which checks the package, and `test-leaks`, which runs the tests in `test_roots` with each
/// allocation failing in turn. At the end of `build`, and only for the developers of the package:
///
/// ```zig
/// if (b.isRoot()) if (b.lazyImport(@This(), "zlinter")) |zlinter| zlinter.addSteps(b, &.{module});
/// ```
///
/// Its entry in `build.zig.zon` has to be called `zlinter`.
pub fn addSteps(b: *std.Build, test_roots: []const *std.Build.Module) void {
    const zlinter = b.dependency("zlinter", .{ .optimize = .ReleaseSafe });
    addStepsFor(b, zlinter.artifact("zlinter"), zlinter.namedLazyPath("leak_runner"), test_roots);
}

fn addStepsFor(
    b: *std.Build,
    program: *std.Build.Step.Compile,
    leak_runner: std.Build.LazyPath,
    test_roots: []const *std.Build.Module,
) void {
    // All of the package, wherever in it `zig build` was started.
    addStep(b, "lint", "Check the code against PROJECT_STANDARDS.md (-- --fix formats it)", program).setCwd(b.path("."));
    const leaks = b.step("test-leaks", "Run the tests with each allocation failing in turn");
    for (test_roots) |root| leaks.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = root,
        .test_runner = .{ .path = leak_runner, .mode = .simple },
    })).step);
}

fn addStep(b: *std.Build, name: []const u8, description: []const u8, program: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(program);
    // With these it always runs. Which files it reads is not known here.
    run.addPassthruArgs();
    b.step(name, description).dependOn(&run.step);
    return run;
}
