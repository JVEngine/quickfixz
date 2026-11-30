const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Consumers: `const quickfixz = b.dependency("quickfixz", .{}).module("quickfixz");`
    const module = b.addModule("quickfixz", .{
        .root_source_file = b.path("src/fix.zig"),
        .target = target,
        .optimize = optimize,
    });

    const library = b.addStaticLibrary(.{
        .name = "quickfixz",
        .root_source_file = b.path("src/fix.zig"),
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(library);

    const tests = b.addTest(.{
        .root_source_file = b.path("src/fix.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_tests.step);

    const example = b.addExecutable(.{
        .name = "loopback",
        .root_source_file = b.path("examples/loopback.zig"),
        .target = target,
        .optimize = optimize,
    });
    example.root_module.addImport("quickfixz", module);
    const run_example = b.addRunArtifact(example);
    const example_step = b.step("example", "Run the in-memory client/server example");
    example_step.dependOn(&run_example.step);
}
