const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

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
    const test_step = b.step("test", "Run FIX codec tests");
    test_step.dependOn(&run_tests.step);
}
