// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Headless ROM tests: video output, input sampling, DMA and timer behavior,
//! and fault reporting, driven through the public `hoshi_gba` API.
const std = @import("std");
const gba = @import("hoshi_gba");

const rom = @embedFile("fixtures/mode3.gba");
const thumb_rom = @embedFile("fixtures/thumb_mode3.gba");

fn expectColoredBlock(frame: *const gba.Frame, x: usize, y: usize, color: u16) !void {
    for (frame, 0..) |pixel, i| {
        const px = i % gba.screen_width;
        const py = i / gba.screen_width;
        const inside = px >= x and px < x + 16 and py >= y and py < y + 16;
        try std.testing.expectEqual(@as(u16, if (inside) color else 0), pixel);
    }
}

fn expectBlock(frame: *const gba.Frame, x: usize, y: usize) !void {
    for (frame, 0..) |pixel, i| {
        const px = i % gba.screen_width;
        const py = i / gba.screen_width;
        const inside = px >= x and px < x + 16 and py >= y and py < y + 16;
        try std.testing.expectEqual(@as(u16, if (inside) 0x001f else 0), pixel);
    }
}

/// Tick until the block at (x, y) shows `color`, so a fixture is not tied to
/// how many instructions it needs to finish its startup work.
fn tickUntilBlock(emu: *gba.Emulator, x: usize, y: usize, color: u16, limit: usize) !void {
    for (0..limit) |_| {
        try tick(emu);
        const pixel = emu.framebuffer()[y * gba.screen_width + x];
        if (pixel == color) return;
    }
}

fn tick(emu: *gba.Emulator) !void {
    emu.runFrame() catch |err| {
        if (emu.fault) |fault| std.debug.print("guest fault at {x}: {?x} ({s})\n", .{ fault.pc, fault.instruction, @errorName(err) });
        return err;
    };
}

test "Mode 3 ROM draws a block and responds deterministically to directional input" {
    const allocator = std.testing.allocator;
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    const expected = try allocator.create(gba.Frame);
    defer allocator.destroy(expected);

    for (0..2) |replay| {
        try emu.init(rom);
        // The boot frame starts force-blanked; VBlank writes appear next frame.
        try tick(emu);
        try tick(emu);
        try expectBlock(emu.framebuffer(), 112, 72);
        emu.setKeys(1 << 4); // Right
        try tick(emu);
        try expectBlock(emu.framebuffer(), 112, 72);
        try tick(emu);
        try expectBlock(emu.framebuffer(), 113, 72);
        emu.setKeys(1 << 7); // Down
        try tick(emu);
        try expectBlock(emu.framebuffer(), 114, 72);
        emu.setKeys(1 << 5); // Left
        try tick(emu);
        try expectBlock(emu.framebuffer(), 114, 73);
        emu.setKeys(1 << 6); // Up
        try tick(emu);
        try expectBlock(emu.framebuffer(), 113, 73);
        emu.setKeys(0);
        try tick(emu);
        try expectBlock(emu.framebuffer(), 113, 72);
        try tick(emu);
        try expectBlock(emu.framebuffer(), 113, 72);
        if (replay == 0) expected.* = emu.framebuffer().* else try std.testing.expectEqualSlices(u16, expected, emu.framebuffer());
    }
}

test "Mode 0 ROM moves an OAM sprite behind the foreground at VBlank" {
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(@embedFile("fixtures/mode0_obj.gba"));
    try tick(emu);
    try tick(emu);
    const row = 8 * gba.screen_width;
    const initial = [_]u16{ 0x03e0, 0x001f, 0x001f, 0x001f, 0x7c00, 0x7c00 };
    try std.testing.expectEqualSlices(u16, &initial, emu.framebuffer()[row + 15 ..][0..6]);
    emu.setKeys(1 << 4);
    try tick(emu);
    try std.testing.expectEqualSlices(u16, &initial, emu.framebuffer()[row + 15 ..][0..6]);
    emu.setKeys(0);
    try tick(emu);
    try std.testing.expectEqualSlices(u16, &.{ 0x03e0, 0x001f, 0x001f, 0x001f, 0x001f, 0x7c00 }, emu.framebuffer()[row + 15 ..][0..6]);
}

test "VBlank frame sampling shows each guest input update in the next visible frame" {
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    const cases = [_]struct { keys: [5]u10, red_edges: [4]usize }{
        .{ .keys = .{ 0, 0, 0, 0, 0 }, .red_edges = .{ 18, 18, 18, 18 } },
        .{ .keys = .{ 0, 0, 16, 0, 0 }, .red_edges = .{ 18, 19, 19, 19 } },
        .{ .keys = .{ 0, 0, 16, 16, 0 }, .red_edges = .{ 18, 19, 20, 20 } },
    };
    for (cases) |case| {
        try emu.init(@embedFile("fixtures/mode0_obj.gba"));
        for (case.keys, 0..) |keys, sample| {
            emu.setKeys(keys);
            try emu.runToVBlank();
            try std.testing.expectEqual(@as(u16, 160), try emu.bus.read(u16, 0x0400_0006));
            if (sample == 0) continue; // The boot frame is not a reference sample.
            const edge = case.red_edges[sample - 1];
            const row = emu.framebuffer()[8 * gba.screen_width ..][0..gba.screen_width];
            try std.testing.expectEqual(@as(u16, 0x03e0), row[15]);
            for (16..edge + 1) |x| try std.testing.expectEqual(@as(u16, 0x001f), row[x]);
            try std.testing.expectEqual(@as(u16, 0x7c00), row[edge + 1]);
        }
    }
}

test "Mode 0 replay has stable RGB555 hashes across hosts" {
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(@embedFile("fixtures/mode0_obj.gba"));
    const keys = [_]u10{ 0, 0, 16, 0 };
    const hashes = [_][]const u8{
        "59f8b047c9171e3ea5b80c5828281b15b3cb23a9847c58b3f40b0fa57a93786d",
        "a96f4ecebb602bbe31791d3d63bd981d1e433671dbdb76b03da2f3165f5bc04f",
        "a96f4ecebb602bbe31791d3d63bd981d1e433671dbdb76b03da2f3165f5bc04f",
    };
    for (keys, 0..) |pressed, sample| {
        emu.setKeys(pressed);
        try emu.runToVBlank();
        if (sample == 0) continue; // BIOS-less startup differs from mGBA.
        var bytes: [gba.screen_width * gba.screen_height * 2]u8 = undefined;
        for (emu.framebuffer(), 0..) |pixel, i| {
            std.mem.writeInt(u16, bytes[i * 2 ..][0..2], pixel, .little);
        }
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
        try std.testing.expectEqualStrings(hashes[sample - 1], &std.fmt.bytesToHex(digest, .lower));
    }
}

test "A ROM clearing forced blank on line 8 leaves earlier scanlines white" {
    var blank_rom: [0xc0]u8 = @splat(0);
    const code = [_]u32{
        0xe3a0_0301, // mov r0, #0x04000000
        0xe1d0_10b6, // wait: ldrh r1, [r0, #6]
        0xe351_0008, // cmp r1, #8
        0x3aff_fffc, // blo wait
        0xe3a0_1000, // mov r1, #0
        0xe1c0_10b0, // strh r1, [r0]
        0xeaff_fffe, // b .
    };
    for (code, 0..) |word, i| std.mem.writeInt(u32, blank_rom[i * 4 ..][0..4], word, .little);
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&blank_rom);
    try emu.runToVBlank();
    const split = 8 * gba.screen_width;
    for (emu.framebuffer()[0..split]) |pixel| try std.testing.expectEqual(@as(u16, 0x7fff), pixel);
    for (emu.framebuffer()[split..]) |pixel| try std.testing.expectEqual(@as(u16, 0), pixel);
}

test "Immediately following CPU read includes the DMA3 RAM stall in TM0" {
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(@embedFile("fixtures/timing_probe.gba"));
    try emu.runToVBlank();
    // 19 surrounding instruction cycles (ROM fetch waits included), 2 setup
    // cycles, and 7 cycles per word. This matches mGBA's measured 469.
    try std.testing.expectEqual(@as(u16, 19 + 2 + 64 * 7), try emu.bus.read(u16, 0x0600_0002));
}

test "Timer ROM observes overflow IF, acknowledges IRQ, and resumes mainline" {
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(@embedFile("fixtures/timer_irq.gba"));
    try tick(emu);
    try std.testing.expectEqual(@as(u32, 8), try emu.bus.read(u32, 0x0300_0000));
    try std.testing.expectEqual(@as(u32, 2), try emu.bus.read(u32, 0x0300_0004));
    try std.testing.expectEqual(@as(u16, 0), try emu.bus.read(u16, 0x0400_0202));
}

test "unsupported ARM instruction records its address and encoding" {
    var invalid: [0xc0]u8 = @splat(0);
    invalid[0..4].* = .{ 0, 0, 0x30, 0xef }; // SWI #0x30, not a BIOS service
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&invalid);
    try std.testing.expectError(error.UnsupportedInstruction, emu.runFrame());
    try std.testing.expectEqual(gba.Emulator.Fault{ .pc = 0x0800_0000, .instruction = 0xef30_0000 }, emu.fault.?);
}

test "C/Thumb Mode 3 ROM runs stack calls, moves block, and changes color" {
    const allocator = std.testing.allocator;
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);

    try emu.init(thumb_rom);
    // The C runtime clears VRAM at startup; with cartridge wait states that
    // takes a few frames, so wait for the block instead of counting frames.
    try tickUntilBlock(emu, 40, 60, 0x03e0, 16);
    try expectColoredBlock(emu.framebuffer(), 40, 60, 0x03e0);

    emu.setKeys((1 << 4) | (1 << 0)); // Right + A
    try tick(emu);
    try expectColoredBlock(emu.framebuffer(), 40, 60, 0x03e0);

    emu.setKeys(0);
    try tick(emu);
    try expectColoredBlock(emu.framebuffer(), 42, 60, 0x7c00);
    try tick(emu);
    try expectColoredBlock(emu.framebuffer(), 42, 60, 0x03e0);
}

test "the experimental cycle model draws the same frames" {
    const allocator = std.testing.allocator;
    const default_emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(default_emu);
    const cycle_emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(cycle_emu);

    try default_emu.init(rom);
    try cycle_emu.init(rom);
    // Bus.use_fetch_unit is the only difference, so the guest must not notice.
    cycle_emu.bus.use_fetch_unit = true;
    for (0..4) |_| {
        try tick(default_emu);
        try tick(cycle_emu);
    }
    try std.testing.expectEqualSlices(u16, default_emu.framebuffer(), cycle_emu.framebuffer());
}

test "the cycle-stepped core draws the Mode 3 block" {
    const allocator = std.testing.allocator;
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    try emu.init(rom);
    emu.enableCycleCore();
    // The fixture clears VRAM, enables its display, then waits for VBlank, so a
    // handful of frames carries the boot path and the first block.
    try tickUntilBlock(emu, 112, 72, 0x001f, 20);
    try std.testing.expectEqual(@as(u16, 0x001f), emu.framebuffer()[72 * gba.screen_width + 112]);
}

test "the cycle-stepped core runs the Thumb fixture" {
    const allocator = std.testing.allocator;
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);
    try emu.init(thumb_rom);
    emu.enableCycleCore();
    try tickUntilBlock(emu, 40, 60, 0x03e0, 20);
}
