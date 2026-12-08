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
    const android_arch = b.option(enum { aarch64, x86_64 }, "android-arch", "Android CPU architecture (default: aarch64)") orelse .aarch64;
    const android = b.addLibrary(.{
        .name = "hoshi_mobile",
        .linkage = .dynamic,
        .use_llvm = true,
        .use_lld = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mobile.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = switch (android_arch) {
                .aarch64 => .aarch64,
                .x86_64 => .x86_64,
            }, .os_tag = .linux, .abi = .android }),
            .optimize = optimize,
        }),
    });
    const install_android = b.addInstallArtifact(android, .{});
    b.step("android-core", "Build the ARM64 Android core library").dependOn(&install_android.step);

    const mobile_tests = b.createModule(.{
        .root_source_file = b.path("src/mobile.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_step = b.step("test", "Run core, mobile ABI, and ROM integration tests");
    for ([_]*std.Build.Module{ mobile_tests, integration }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
