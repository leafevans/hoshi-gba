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
    invalid[0..4].* = .{ 0, 0, 0, 0xef }; // SWI #0
    const emu = try std.testing.allocator.create(gba.Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&invalid);
    try std.testing.expectError(error.UnsupportedInstruction, emu.runFrame());
    try std.testing.expectEqual(gba.Emulator.Fault{ .pc = 0x0800_0000, .instruction = 0xef00_0000 }, emu.fault.?);
}

test "C/Thumb Mode 3 ROM runs stack calls, moves block, and changes color" {
    const allocator = std.testing.allocator;
    const emu = try allocator.create(gba.Emulator);
    defer allocator.destroy(emu);

    try emu.init(thumb_rom);
    try tick(emu);
    try tick(emu);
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
