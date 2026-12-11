// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zlint = b.option([]const u8, "zlint", "Path to the ZLint executable") orelse "zlint";
    // ZLint 0.10.0 on Windows can silently skip files when given explicit paths.
    const lint = b.addSystemCommand(&.{zlint});
    lint.setCwd(b.path("."));
    b.step("lint", "Check Zig source with ZLint (requires ZLint)").dependOn(&lint.step);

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
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "hoshi_gba", .module = core }},
    });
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

    const ndk = b.option([]const u8, "android-ndk", "Android NDK root, e.g. $ANDROID_HOME/ndk/28.2.13676358");
    b.step("android-core", "Build the arm64-v8a Android core library").dependOn(
        addAndroidCore(b, ndk, optimize, .aarch64),
    );
    b.step("android-core-x86_64", "Build the x86_64 Android core library").dependOn(
        addAndroidCore(b, ndk, optimize, .x86_64),
    );
}

/// Android links against bionic, which Zig cannot supply on its own: the core is
/// compiled to a position-independent object and linked by the NDK's clang.
/// Pass -Dandroid-ndk=<ndk root>; the Android build does this automatically.
fn addAndroidCore(b: *std.Build, ndk: ?[]const u8, optimize: std.builtin.OptimizeMode, arch: Arch) *std.Build.Step {
    if (ndk == null) {
        return &b.addFail("the Android NDK is required: pass -Dandroid-ndk=<ndk root>").step;
    }
    const host = switch (b.graph.host.result.os.tag) {
        .windows => "windows-x86_64",
        .macos => "darwin-x86_64",
        else => "linux-x86_64",
    };
    const clang = b.pathJoin(&.{ ndk.?, "toolchains", "llvm", "prebuilt", host, "bin", "clang" });
    const triple = switch (arch) {
        .aarch64 => "aarch64-linux-android24",
        .x86_64 => "x86_64-linux-android24",
    };

    const object = b.addObject(.{
        .name = b.fmt("hoshi_mobile_{s}", .{@tagName(arch)}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mobile.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = switch (arch) {
                    .aarch64 => .aarch64,
                    .x86_64 => .x86_64,
                },
                .os_tag = .linux,
                .abi = .android,
            }),
            .optimize = optimize,
            .pic = true,
        }),
    });
    object.bundle_compiler_rt = true;

    const link = b.addSystemCommand(&.{ clang, b.fmt("--target={s}", .{triple}), "-shared", "-o" });
    const library = link.addOutputFileArg("libhoshi_mobile.so");
    link.addFileArg(object.getEmittedBin());
    return &b.addInstallFileWithDir(library, .lib, "libhoshi_mobile.so").step;
}

const Arch = enum { aarch64, x86_64 };
