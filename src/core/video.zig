//! Scanline timing and bitmap rendering.
const std = @import("std");
const Bus = @import("bus.zig").Bus;

pub const screen_width = 240;
pub const screen_height = 160;
pub const Frame = [screen_width * screen_height]u16;
pub const cycles_per_line = 1232;
const hblank_start = 960;
pub const lines_per_frame = 228;
pub const cycles_per_frame = cycles_per_line * lines_per_frame;

pub const Video = struct {
    cycle: u32 = 0,
    frame: Frame = @splat(0),

    /// Advance guest time and report when the next frame begins.
    pub fn advance(self: *Video, bus: *Bus, cycles: u32) bool {
        var remaining = cycles;
        var wrapped = false;
        while (remaining != 0) {
            const line_cycle = self.cycle % cycles_per_line;
            const boundary: u32 = if (line_cycle < hblank_start) hblank_start else cycles_per_line;
            const elapsed = @min(remaining, boundary - line_cycle);
            self.cycle += elapsed;
            remaining -= elapsed;
            if (line_cycle + elapsed != boundary) break;

            if (boundary == hblank_start) {
                bus.setDisplayStatus(1, true);
                const line = self.cycle / cycles_per_line;
                if (line < screen_height) {
                    self.renderLine(bus, line);
                    bus.dma.triggerTiming(2);
                }
            } else {
                if (self.cycle == cycles_per_frame) {
                    self.cycle = 0;
                    wrapped = true;
                }
                bus.vcount = @intCast(self.cycle / cycles_per_line);
                bus.setDisplayStatus(1, false);
                bus.setDisplayStatus(0, bus.vcount >= screen_height and bus.vcount < lines_per_frame - 1);
                bus.updateVcountMatch();
                if (bus.vcount == screen_height) bus.dma.triggerTiming(1);
            }
        }
        return wrapped;
    }

    fn renderLine(self: *Video, bus: *const Bus, line: usize) void {
        const start = line * screen_width;
        const pixels = self.frame[start..][0..screen_width];
        if (bus.dispcnt & 0x80 != 0) {
            @memset(pixels, 0x7fff);
        } else if (bus.dispcnt & 0x0400 == 0) {
            @memset(pixels, 0);
        } else switch (bus.dispcnt & 7) {
            3 => for (pixels, start..) |*pixel, i| {
                pixel.* = std.mem.readInt(u16, bus.vram[i * 2 ..][0..2], .little) & 0x7fff;
            },
            4 => {
                const page: usize = if (bus.dispcnt & 0x0010 != 0) 0xa000 else 0;
                for (pixels, bus.vram[page + start ..][0..screen_width]) |*pixel, index| {
                    const color_offset = @as(usize, index) * 2;
                    pixel.* = std.mem.readInt(u16, bus.palette[color_offset..][0..2], .little) & 0x7fff;
                }
            },
            else => @memset(pixels, 0),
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

test "DISPSTAT raises display IRQs on status edges" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0004, 0x01ff);
    try std.testing.expectEqual(@as(u16, 0x0138), try bus.read(u16, 0x0400_0004));
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 2), bus.irq_flags);
    try bus.write(u16, 0x0400_0202, 2);
    _ = video.advance(&bus, 1);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    _ = video.advance(&bus, cycles_per_line - hblank_start - 1);
    try std.testing.expectEqual(@as(u16, 4), bus.irq_flags);
    try std.testing.expectEqual(@as(u32, 0x0001_013c), try bus.read(u32, 0x0400_0004));
    try bus.write(u16, 0x0400_0202, 7);
    try bus.write(u8, 0x0400_0005, 2);
    try bus.write(u8, 0x0400_0005, 1);
    try std.testing.expectEqual(@as(u16, 4), bus.irq_flags);
    _ = video.advance(&bus, (screen_height - 1) * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 7), bus.irq_flags);
    try std.testing.expectEqual(@as(u16, 1), bus.dispstat & 7);
    try bus.write(u16, 0x0400_0202, 7);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 2), bus.irq_flags);
    _ = video.advance(&bus, (lines_per_frame - 1 - screen_height) * cycles_per_line - hblank_start);
    try std.testing.expectEqual(@as(u16, 0), bus.dispstat & 7);
}

test "Mode 3 VRAM writes after HBlank do not change the line already drawn" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0403 };
    var video: Video = .{};
    const vram = 0x0600_0000;
    try bus.write(u16, vram, 0x001f);
    _ = video.advance(&bus, hblank_start);
    try bus.write(u16, vram, 0x03e0);
    try bus.write(u16, vram + screen_width * 2, 0x7c00);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[screen_width]);
}

test "Mode 4 uses BG palette indices and shows a VBlank page flip on the next frame" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    const dispcnt = 0x0400_0000;
    const palette = 0x0500_0000;
    const page0 = 0x0600_0000;
    const page1 = 0x0600_a000;
    try bus.write(u16, dispcnt, 0x0404);
    try bus.write(u16, palette, 0x7c00); // Backdrop
    try bus.write(u16, palette + 2, 0x801f); // Bit 15 is ignored.
    try bus.write(u16, palette + 255 * 2, 0x03e0);
    try bus.write(u16, page0, 0xff01);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x03e0, 0x7c00 }, video.frame[0..3]);

    // A byte write to bitmap BG VRAM fills both pixel bytes in the halfword.
    try bus.write(u8, page1 + 1, 255);
    try std.testing.expectEqual(@as(u16, 0xffff), try bus.read(u16, page1));
    const last_row = (screen_height - 1) * screen_width;
    try bus.write(u16, page0 + last_row, 0x0101);
    try bus.write(u16, page1 + last_row, 0xffff);
    _ = video.advance(&bus, screen_height * cycles_per_line - hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[last_row]);
    try bus.write(u8, dispcnt, 0x14); // Select page 1 without changing BG2 enable.
    try std.testing.expect(video.advance(&bus, (lines_per_frame - screen_height) * cycles_per_line));
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x03e0, 0x03e0, 0x7c00 }, video.frame[0..3]);
    _ = video.advance(&bus, (screen_height - 1) * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[last_row]);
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
