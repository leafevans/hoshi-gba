const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("hoshi_gba", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const frame_dump = b.addExecutable(.{
        .name = "hoshi_dump_frame",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dump_frame.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "hoshi_gba", .module = core }},
        }),
    });
    const install_frame_dump = b.addInstallArtifact(frame_dump, .{});
    b.step("frame-dump", "Build the headless frame export tool").dependOn(&install_frame_dump.step);

    const integration = b.createModule(.{
        .root_source_file = b.path("tests/mode3.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "hoshi_gba", .module = core }},
    });
    const test_step = b.step("test", "Run core and ROM integration tests");
    for ([_]*std.Build.Module{ core, integration }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
