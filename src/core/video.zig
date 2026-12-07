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
        self.cycle += cycles;
        const wrapped = self.cycle >= cycles_per_frame;
        if (wrapped) self.cycle -= cycles_per_frame;
        bus.vcount = @intCast(self.cycle / cycles_per_line);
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
