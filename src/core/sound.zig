//! Sound register file. Audio output is not modelled; the registers keep their
//! writable bits so software reads back what hardware reports, and the wave RAM
//! stores samples that software can read.
const std = @import("std");

pub const Sound = struct {
    channels: [16]u16 = @splat(0),
    control: [3]u16 = @splat(0),
    wave_ram: [8]u16 = @splat(0),

    pub const base: u32 = 0x0400_0060;
    pub const last: u32 = 0x0400_00a9;

    /// Writable bits of 0x60..0x7e; the gaps between sound channels read as 0.
    const channel_masks = [16]u16{
        0x007f, 0xffc0, 0x4000, 0, 0xffc0, 0, 0x4000, 0,
        0x00e0, 0xe000, 0x4000, 0, 0xff00, 0, 0x40ff, 0,
    };
    /// SOUNDCNT_L, SOUNDCNT_H, SOUNDCNT_X.
    const control_masks = [3]u16{ 0xff77, 0x770f, 0x0080 };
    const wave_first: u32 = 0x0400_0090;
    const wave_last: u32 = 0x0400_009f;
    const control_first: u32 = 0x0400_0080;
    const control_last: u32 = 0x0400_0084;
    /// The two holes beside SOUNDCNT_X read as zero rather than open bus.
    const zero_holes = [_]u32{ 0x0400_0086, 0x0400_008a };

    fn inWaveRam(address: u32) bool {
        return address >= wave_first and address <= wave_last;
    }

    fn controlIndex(address: u32) ?usize {
        if (address < control_first or address > control_last) return null;
        return (address - control_first) >> 1;
    }

    pub fn readHalf(self: *const Sound, address: u32, open_bus: u16) u16 {
        if (inWaveRam(address)) return self.wave_ram[(address - wave_first) >> 1];
        if (controlIndex(address)) |index| return self.control[index];
        if (address < control_first) return self.channels[(address - base) >> 1];
        for (zero_holes) |hole| {
            if (address == hole) return 0;
        }
        // FIFO ports are write-only.
        return open_bus;
    }

    pub fn writeHalf(self: *Sound, address: u32, value: u16) void {
        if (inWaveRam(address)) {
            self.wave_ram[(address - wave_first) >> 1] = value;
            return;
        }
        if (controlIndex(address)) |index| {
            self.control[index] = value & control_masks[index];
            return;
        }
        if (address < control_first) {
            const index = (address - base) >> 1;
            self.channels[index] = value & channel_masks[index];
        }
    }
};

test "sound registers keep their writable bits" {
    var sound: Sound = .{};
    sound.writeHalf(0x0400_0060, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x007f), sound.readHalf(0x0400_0060, 0));
    sound.writeHalf(0x0400_0084, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x0080), sound.readHalf(0x0400_0084, 0));
    sound.writeHalf(0x0400_0090, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), sound.readHalf(0x0400_0090, 0));
    // FIFO ports are write-only and report open bus.
    sound.writeHalf(0x0400_00a0, 0x1234);
    try std.testing.expectEqual(@as(u16, 0xdead), sound.readHalf(0x0400_00a0, 0xdead));
}
