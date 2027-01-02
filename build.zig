//! Steps: `zig build` (the program), `run`, `test`, `test-leaks`, `lint`. For the `build.zig` of others: the artifact
//! `zlinter`, which checks the folder it runs in, and the path `leak_runner`, a test runner.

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

    addStep(b, "run", "Check a folder: `zig build run -- ../zui`", program);
    addStep(b, "lint", "Check this repository with itself", program);
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);

    const leak_runner = b.path("tools/leak_runner.zig");
    b.addNamedLazyPath("leak_runner", leak_runner);
    const leaks = b.addTest(.{ .root_module = module, .test_runner = .{ .path = leak_runner, .mode = .simple } });
    b.step("test-leaks", "Run the unit tests with each allocation failing in turn").dependOn(&b.addRunArtifact(leaks).step);
}

fn addStep(b: *std.Build, name: []const u8, description: []const u8, program: *std.Build.Step.Compile) void {
    const run = b.addRunArtifact(program);
    // With these it always runs. Which files it reads is not known here.
    run.addPassthruArgs();
    b.step(name, description).dependOn(&run.step);
}
