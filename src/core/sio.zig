// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Serial I/O: the normal (8/32-bit), multi-player, UART, GPIO, and JOY bus
//! register behavior, plus normal-mode transfer timing.
const std = @import("std");

/// Mode selected by SIOCNT bits 12-13.
pub const Mode = enum(u2) { normal8 = 0, normal32 = 1, multi = 2, uart = 3 };

/// The register block covers these two runs of 16-bit registers.
pub const io_first: u32 = 0x0400_0120;
pub const io_data_last: u32 = 0x0400_012a;
pub const io_rcnt_first: u32 = 0x0400_0134;
pub const io_last: u32 = 0x0400_015a;

const siodata32_lo: u32 = 0x0400_0120;
const siodata32_hi: u32 = 0x0400_0122;
const siomulti2: u32 = 0x0400_0124;
const siomulti3: u32 = 0x0400_0126;
const siocnt_addr: u32 = 0x0400_0128;
const siodata8_addr: u32 = 0x0400_012a;
const rcnt_addr: u32 = 0x0400_0134;
const joycnt_addr: u32 = 0x0400_0140;

/// SIOCNT bits that hardware reads back; the mode bits are merged in on read.
const control_read_mask: u16 = 0x4f8f;
const uart_read_bit: u16 = 0x20;
const rcnt_keep_mask: u16 = 0xc000;
const rcnt_write_mask: u16 = 0xc1ff;
const rcnt_low_multi: u16 = 0x01ff;
const rcnt_low_joy: u16 = 0x01fc;
const rcnt_low_normal: u16 = 0x01f5;
const joycnt_read: u16 = 0x0040;

const start_bit: u16 = 0x80;
const internal_clock_bit: u16 = 0x01;
const irq_enable_bit: u16 = 0x4000;
const fast_clock_bit: u16 = 0x02;

/// True when the address is one of the serial registers the bus routes here.
pub fn isRegister(address: u32) bool {
    return (address >= io_first and address <= io_data_last) or
        (address >= io_rcnt_first and address <= io_last);
}

pub const Sio = struct {
    /// Six clocks to start the internal divider, including the control write.
    pub const startup_after_write: u32 = 6 - 1;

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

    /// Time until an in-flight transfer can raise IF; null if it cannot wake Halt.
    pub fn cyclesUntilIrq(self: *const Sio) ?u32 {
        return if (self.busy() and self.siocnt & irq_enable_bit != 0) self.remaining else null;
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
            siodata32_lo => self.data_lo,
            siodata32_hi => self.data_hi,
            siocnt_addr => self.siocnt,
            siodata8_addr => self.data8,
            rcnt_addr => self.rcnt,
            else => 0,
        };
    }

    pub fn readHalf(self: *const Sio, address: u32) u16 {
        return switch (address) {
            siodata32_lo => if (self.mode() == .normal32) self.data_lo else 0,
            siodata32_hi => if (self.mode() == .normal32) self.data_hi else 0,
            siomulti2, siomulti3 => 0,
            siocnt_addr => self.readControl(),
            siodata8_addr => if (self.mode() == .uart) 0 else self.data8,
            rcnt_addr => self.readRcnt(),
            joycnt_addr => joycnt_read,
            else => 0,
        };
    }

    fn readControl(self: *const Sio) u16 {
        const base: u16 = self.siocnt & control_read_mask;
        const mode_bits: u16 = @as(u16, @backingInt(self.mode())) << 12;
        const uart_bit: u16 = if (self.mode() == .uart) uart_read_bit else 0;
        return base | mode_bits | uart_bit;
    }

    fn readRcnt(self: *const Sio) u16 {
        const keep: u16 = self.rcnt & rcnt_keep_mask;
        const low: u16 = if (self.joybus())
            rcnt_low_joy
        else if (self.gpio())
            rcnt_low_multi
        else if (self.mode() == .normal8 or self.mode() == .normal32)
            rcnt_low_normal
        else
            rcnt_low_multi;
        return keep | low;
    }

    pub fn writeHalf(self: *Sio, address: u32, value: u16) void {
        switch (address) {
            siodata32_lo => {
                if (self.mode() == .normal32) self.data_lo = value;
            },
            siodata32_hi => {
                if (self.mode() == .normal32) self.data_hi = value;
            },
            siocnt_addr => self.writeControl(value),
            siodata8_addr => {
                if (self.mode() != .uart) self.data8 = value;
            },
            rcnt_addr => self.rcnt = value & rcnt_write_mask,
            else => {},
        }
    }

    fn writeControl(self: *Sio, value: u16) void {
        self.siocnt = value;
        const selected = self.mode();
        const internal_clock = value & internal_clock_bit != 0;
        const start = value & start_bit != 0;
        if (!start or !internal_clock) return;
        if (selected != .normal8 and selected != .normal32) return;
        const bits: u32 = if (selected == .normal32) 32 else 8;
        const cycles_per_bit: u32 = if (value & fast_clock_bit != 0) 8 else 64;
        self.remaining = bits * cycles_per_bit;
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
        self.siocnt &= ~start_bit;
        self.data8 = 0x00ff;
        self.data_lo = 0xffff;
        self.data_hi = 0xffff;
        if (self.siocnt & irq_enable_bit != 0) self.irq = true;
    }

    pub fn takeIrq(self: *Sio) bool {
        const pending = self.irq;
        self.irq = false;
        return pending;
    }
};

test "normal-mode control reads keep the mode and readability mask" {
    var sio: Sio = .{};
    sio.writeHalf(siocnt_addr, 0xcfff);
    try std.testing.expectEqual(@as(u16, 0x4f8f), sio.readHalf(siocnt_addr));
    sio.writeHalf(siocnt_addr, 0xdfff);
    try std.testing.expectEqual(@as(u16, 0x5f8f), sio.readHalf(siocnt_addr));
    sio.writeHalf(siocnt_addr, 0xefff);
    try std.testing.expectEqual(@as(u16, 0x6f8f), sio.readHalf(siocnt_addr));
    sio.writeHalf(siocnt_addr, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x7faf), sio.readHalf(siocnt_addr));
}

test "data registers follow the selected serial mode" {
    var sio: Sio = .{};
    sio.siocnt = 0x1000;
    sio.writeHalf(siodata32_lo, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xffff), sio.readHalf(siodata32_lo));
    // In 8-bit mode the 32-bit data registers are not writable.
    sio.siocnt = 0x0000;
    sio.writeHalf(siodata32_lo, 0xffff);
    try std.testing.expectEqual(@as(u16, 0), sio.readHalf(siodata32_lo));
    sio.writeHalf(siodata8_addr, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xffff), sio.readHalf(siodata8_addr));
    // UART ignores both data writes.
    sio.siocnt = 0x3000;
    sio.writeHalf(siodata8_addr, 0x1234);
    try std.testing.expectEqual(@as(u16, 0), sio.readHalf(siodata8_addr));
}

test "RCNT reads depend on the JOY and normal-mode bits" {
    var sio: Sio = .{};
    sio.writeHalf(siocnt_addr, 0x2000); // multi-player mode
    sio.writeHalf(rcnt_addr, 0x3fff);
    try std.testing.expectEqual(@as(u16, 0x01ff), sio.readHalf(rcnt_addr));
    sio.siocnt = 0x0000;
    try std.testing.expectEqual(@as(u16, 0x01f5), sio.readHalf(rcnt_addr));
    sio.writeHalf(rcnt_addr, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xc1fc), sio.readHalf(rcnt_addr));
    sio.writeHalf(rcnt_addr, 0xbfff);
    try std.testing.expectEqual(@as(u16, 0x81ff), sio.readHalf(rcnt_addr));
}

test "a normal-mode transfer completes after its bit clocks" {
    var sio: Sio = .{};
    // 8 bits at 256 kHz: 64 cycles per bit.
    sio.writeHalf(siocnt_addr, 0x4081);
    try std.testing.expectEqual(@as(u32, 512), sio.remaining);
    try std.testing.expect(sio.busy());
    sio.advance(200);
    try std.testing.expect(sio.busy());
    sio.advance(400);
    try std.testing.expect(!sio.busy());
    try std.testing.expectEqual(@as(u16, 0x4001), sio.siocnt);
    try std.testing.expect(sio.takeIrq());

    // 2 MHz runs eight times faster.
    sio.writeHalf(siocnt_addr, 0x4083);
    try std.testing.expectEqual(@as(u32, 64), sio.remaining);
    sio.advance(64);
    try std.testing.expect(!sio.busy());
    // Multi-player mode never completes without a cable, so the suite skips it.
    sio.writeHalf(siocnt_addr, 0x6081);
    try std.testing.expectEqual(@as(u32, 0), sio.remaining);
}

test "the serial input bit does not change the normal-mode clock rate" {
    var sio: Sio = .{};
    sio.writeHalf(siocnt_addr, 0x4085); // 8-bit slow, SI high
    try std.testing.expectEqual(@as(?u32, 512), sio.cyclesUntilIrq());
    sio.writeHalf(siocnt_addr, 0x5087); // 32-bit fast, SI high
    try std.testing.expectEqual(@as(?u32, 256), sio.cyclesUntilIrq());
}

test "the register block predicate matches the bus routing" {
    try std.testing.expect(isRegister(0x0400_0120));
    try std.testing.expect(isRegister(0x0400_012a));
    try std.testing.expect(!isRegister(0x0400_012c));
    try std.testing.expect(isRegister(0x0400_0134));
    try std.testing.expect(isRegister(0x0400_015a));
    try std.testing.expect(!isRegister(0x0400_0132));
}
