//! Serial I/O: the normal (8/32-bit), multi-player, UART, GPIO, and JOY bus
//! register behavior, plus normal-mode transfer timing.
const std = @import("std");

/// Mode selected by SIOCNT bits 12-13.
pub const Mode = enum(u2) { normal8 = 0, normal32 = 1, multi = 2, uart = 3 };

/// Cycles per bit for the four normal-mode baud settings.
const cycles_per_bit = [4]u32{ 64, 8, 32, 2048 };

pub const Sio = struct {
    siocnt: u16 = 0,
    rcnt: u16 = 0x8000,
    /// SIODATA32 low and high halves; only meaningful in normal 32-bit mode.
    data_lo: u16 = 0,
    data_hi: u16 = 0,
    /// SIODATA8 / SIOMLT_SEND.
    data8: u16 = 0,
    /// Cycles left before the running normal-mode transfer completes.
    remaining: u32 = 0,
    /// Set when a completed transfer asked for the serial interrupt.
    irq: bool = false,

    pub fn mode(self: *const Sio) Mode {
        return @fromBackingInt(@intCast((self.siocnt >> 12) & 3));
    }

    pub fn busy(self: *const Sio) bool {
        return self.remaining != 0;
    }

    fn joybus(self: *const Sio) bool {
        return self.rcnt & 0x4000 != 0;
    }

    fn gpio(self: *const Sio) bool {
        return self.rcnt & 0x8000 != 0;
    }

    /// Stored value of a register, without the read-time masking.
    pub fn storedHalf(self: *const Sio, address: u32) u16 {
        return switch (address) {
            0x0400_0120 => self.data_lo,
            0x0400_0122 => self.data_hi,
            0x0400_0128 => self.siocnt,
            0x0400_012a => self.data8,
            0x0400_0134 => self.rcnt,
            else => 0,
        };
    }

    pub fn readHalf(self: *const Sio, address: u32) u16 {
        return switch (address) {
            0x0400_0120 => if (self.mode() == .normal32) self.data_lo else 0,
            0x0400_0122 => if (self.mode() == .normal32) self.data_hi else 0,
            0x0400_0124, 0x0400_0126 => 0,
            0x0400_0128 => self.readControl(),
            0x0400_012a => if (self.mode() == .uart) 0 else self.data8,
            0x0400_0134 => self.readRcnt(),
            0x0400_0140 => 0x0040,
            else => 0,
        };
    }

    fn readControl(self: *const Sio) u16 {
        const base: u16 = self.siocnt & 0x4f8f;
        const mode_bits: u16 = @as(u16, @backingInt(self.mode())) << 12;
        const uart_bit: u16 = if (self.mode() == .uart) 0x20 else 0;
        return base | mode_bits | uart_bit;
    }

    fn readRcnt(self: *const Sio) u16 {
        const keep: u16 = self.rcnt & 0xc000;
        const low: u16 = if (self.joybus())
            0x01fc
        else if (self.gpio())
            0x01ff
        else if (self.mode() == .normal8 or self.mode() == .normal32)
            0x01f5
        else
            0x01ff;
        return keep | low;
    }

    pub fn writeHalf(self: *Sio, address: u32, value: u16) void {
        switch (address) {
            0x0400_0120 => {
                if (self.mode() == .normal32) self.data_lo = value;
            },
            0x0400_0122 => {
                if (self.mode() == .normal32) self.data_hi = value;
            },
            0x0400_0128 => self.writeControl(value),
            0x0400_012a => {
                if (self.mode() != .uart) self.data8 = value;
            },
            0x0400_0134 => self.rcnt = value & 0xc1ff,
            else => {},
        }
    }

    fn writeControl(self: *Sio, value: u16) void {
        self.siocnt = value;
        const selected = self.mode();
        const internal_clock = value & 0x01 != 0;
        const start = value & 0x80 != 0;
        if (!start or !internal_clock) return;
        if (selected != .normal8 and selected != .normal32) return;
        const bits: u32 = if (selected == .normal32) 32 else 8;
        const baud: u2 = @truncate((value >> 1) & 3);
        self.remaining = bits * cycles_per_bit[baud];
    }

    /// Tick a running transfer. Completion clears the busy bit, latches the
    /// idle serial line (0xFF, nothing is connected) and raises the interrupt.
    pub fn advance(self: *Sio, cycles: u32) void {
        if (self.remaining == 0) return;
        if (cycles < self.remaining) {
            self.remaining -= cycles;
            return;
        }
        self.remaining = 0;
        self.siocnt &= ~@as(u16, 0x80);
        self.data8 = 0x00ff;
        self.data_lo = 0xffff;
        self.data_hi = 0xffff;
        if (self.siocnt & 0x4000 != 0) self.irq = true;
    }

    pub fn takeIrq(self: *Sio) bool {
        const pending = self.irq;
        self.irq = false;
        return pending;
    }
};

test "normal-mode control reads keep the mode and readability mask" {
    var sio: Sio = .{};
    sio.writeHalf(0x0400_0128, 0xcfff);
    try std.testing.expectEqual(@as(u16, 0x4f8f), sio.readHalf(0x0400_0128));
    sio.writeHalf(0x0400_0128, 0xdfff);
    try std.testing.expectEqual(@as(u16, 0x5f8f), sio.readHalf(0x0400_0128));
    sio.writeHalf(0x0400_0128, 0xefff);
    try std.testing.expectEqual(@as(u16, 0x6f8f), sio.readHalf(0x0400_0128));
    sio.writeHalf(0x0400_0128, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x7faf), sio.readHalf(0x0400_0128));
}

test "data registers follow the selected serial mode" {
    var sio: Sio = .{};
    sio.siocnt = 0x1000;
    sio.writeHalf(0x0400_0120, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xffff), sio.readHalf(0x0400_0120));
    // In 8-bit mode the 32-bit data registers are not writable.
    sio.siocnt = 0x0000;
    sio.writeHalf(0x0400_0120, 0xffff);
    try std.testing.expectEqual(@as(u16, 0), sio.readHalf(0x0400_0120));
    sio.writeHalf(0x0400_012a, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xffff), sio.readHalf(0x0400_012a));
    // UART ignores both data writes.
    sio.siocnt = 0x3000;
    sio.writeHalf(0x0400_012a, 0x1234);
    try std.testing.expectEqual(@as(u16, 0), sio.readHalf(0x0400_012a));
}

test "RCNT reads depend on the JOY and normal-mode bits" {
    var sio: Sio = .{};
    sio.writeHalf(0x0400_0128, 0x2000); // multi-player mode
    sio.writeHalf(0x0400_0134, 0x3fff);
    try std.testing.expectEqual(@as(u16, 0x01ff), sio.readHalf(0x0400_0134));
    sio.siocnt = 0x0000;
    try std.testing.expectEqual(@as(u16, 0x01f5), sio.readHalf(0x0400_0134));
    sio.writeHalf(0x0400_0134, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xc1fc), sio.readHalf(0x0400_0134));
    sio.writeHalf(0x0400_0134, 0xbfff);
    try std.testing.expectEqual(@as(u16, 0x81ff), sio.readHalf(0x0400_0134));
}

test "a normal-mode transfer completes after its bit clocks" {
    var sio: Sio = .{};
    // 8 bits at 256 kHz: 64 cycles per bit.
    sio.writeHalf(0x0400_0128, 0x4081);
    try std.testing.expectEqual(@as(u32, 512), sio.remaining);
    try std.testing.expect(sio.busy());
    sio.advance(200);
    try std.testing.expect(sio.busy());
    sio.advance(400);
    try std.testing.expect(!sio.busy());
    try std.testing.expectEqual(@as(u16, 0x4001), sio.siocnt);
    try std.testing.expect(sio.takeIrq());

    // 2 MHz runs eight times faster.
    sio.writeHalf(0x0400_0128, 0x4083);
    try std.testing.expectEqual(@as(u32, 64), sio.remaining);
    sio.advance(64);
    try std.testing.expect(!sio.busy());
    // Multi-player mode never completes without a cable, so the suite skips it.
    sio.writeHalf(0x0400_0128, 0x6081);
    try std.testing.expectEqual(@as(u32, 0), sio.remaining);
}
