//! Scanline timing and Mode 3 frame capture.
const std = @import("std");
const Bus = @import("bus.zig").Bus;

pub const screen_width = 240;
pub const screen_height = 160;
pub const Frame = [screen_width * screen_height]u16;
pub const cycles_per_line = 1232;
pub const lines_per_frame = 228;
pub const cycles_per_frame = cycles_per_line * lines_per_frame;

pub const Video = struct {
    cycle: u32 = 0,
    frame: Frame = @splat(0),

    /// Advance guest time and report when the next frame begins.
    pub fn advance(self: *Video, bus: *Bus, cycles: u32) bool {
        const old_cycle = self.cycle;
        const old_vcount = bus.vcount;
        const old_line_cycle = old_cycle % cycles_per_line;

        self.cycle += cycles;
        const wrapped = self.cycle >= cycles_per_frame;
        if (wrapped) self.cycle -= cycles_per_frame;
        bus.vcount = @intCast(self.cycle / cycles_per_line);

        const next_hblank = if (old_line_cycle < 960) old_cycle - old_line_cycle + 960 else old_cycle - old_line_cycle + cycles_per_line + 960;
        if (next_hblank < screen_height * cycles_per_line and cycles >= next_hblank - old_cycle) {
            bus.dma.triggerTiming(2); // HBlank DMA
        }
        if (old_vcount < 160 and bus.vcount >= 160) {
            bus.dma.triggerTiming(1); // VBlank DMA
        }
        return wrapped;
    }

    /// Capture VRAM at a frame boundary; scanline effects are not modeled yet.
    pub fn capture(self: *Video, bus: *const Bus) void {
        if (bus.dispcnt & 0x80 != 0) {
            @memset(&self.frame, 0x7fff);
        } else if (bus.dispcnt & 7 == 3 and bus.dispcnt & 0x0400 != 0) {
            for (&self.frame, 0..) |*pixel, i| {
                pixel.* = std.mem.readInt(u16, bus.vram[i * 2 ..][0..2], .little) & 0x7fff;
            }
        } else {
            @memset(&self.frame, 0);
        }
    }
};

test "scanline counter reaches VBlank and wraps without losing cycles" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{ .cycle = 160 * cycles_per_line - 1 };
    try std.testing.expect(!video.advance(&bus, 2));
    try std.testing.expectEqual(@as(u16, 160), bus.vcount);
    video.cycle = cycles_per_frame - 1;
    try std.testing.expect(video.advance(&bus, 3));
    try std.testing.expectEqual(@as(u16, 0), bus.vcount);
    try std.testing.expectEqual(@as(u32, 2), video.cycle);
}

test "HBlank DMA runs once per visible line and reloads its destination" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0200_0000, 0x2222_1111);
    try bus.write(u16, 0x0200_0004, 0x3333);
    try bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try bus.write(u32, 0x0400_00d8, 0x0300_0000);
    try bus.write(u32, 0x0400_00dc, 0xa260_0001);

    var video: Video = .{ .cycle = 158 * cycles_per_line + 959 };
    bus.vcount = 158;
    _ = video.advance(&bus, 1);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 0x1111), try bus.read(u16, 0x0300_0000));
    _ = video.advance(&bus, 1);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 0x1111), try bus.read(u16, 0x0300_0000));
    _ = video.advance(&bus, cycles_per_line - 1);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0x2222), try bus.read(u32, 0x0300_0000));
    _ = video.advance(&bus, cycles_per_line);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 0x2222), try bus.read(u16, 0x0300_0000));
}

test "VBlank transition triggers VBlank DMA" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0200_0000, 0xdead_beef);
    try bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try bus.write(u32, 0x0400_00d8, 0x0300_0000);
    // Start timing = 1 (VBlank), 32-bit, Enable
    try bus.write(u32, 0x0400_00dc, (@as(u32, 0x9400) << 16) | 1);

    var video: Video = .{ .cycle = 160 * cycles_per_line - 1 };
    _ = video.advance(&bus, 2);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0xdead_beef), try bus.read(u32, 0x0300_0000));
}
