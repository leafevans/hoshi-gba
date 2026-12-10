// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GBA hardware timers (TM0-TM3) with prescalers, cascade mode, and IRQ generation.
const std = @import("std");
const irq_mod = @import("irq.zig");

pub const Timers = struct {
    channels: [4]Channel = @splat(.{}),
    /// Channels that overflowed during the last advance, one bit each. Direct
    /// sound clocks its FIFOs from timer 0/1 overflows.
    last_overflows: u4 = 0,

    pub const Channel = struct {
        counter: u16 = 0,
        reload: u16 = 0,
        control: u16 = 0,
        prescaler_cycles: u32 = 0,

        // TMxCNT_H: prescaler select (0-1), cascade (2), IRQ (6), enable (7).
        const enable_bit: u16 = 0x0080;
        const irq_bit: u16 = 0x0040;
        const cascade_bit: u16 = 0x0004;
        const writable_bits: u16 = 0x00c7;

        pub inline fn enabled(self: Channel) bool {
            return self.control & enable_bit != 0;
        }

        pub inline fn cascade(self: Channel) bool {
            return self.control & cascade_bit != 0;
        }

        pub inline fn irqEnabled(self: Channel) bool {
            return self.control & irq_bit != 0;
        }

        pub fn prescalerShift(self: Channel) u5 {
            return switch (@as(u2, @truncate(self.control))) {
                0 => 0, // 1 cycle
                1 => 6, // 64 cycles
                2 => 8, // 256 cycles
                3 => 10, // 1024 cycles
            };
        }
    };

    pub fn readHalf(self: *const Timers, index: u2, is_control: bool) u16 {
        const ch = self.channels[index];
        return if (is_control) ch.control else ch.counter;
    }

    /// Read a timer while the current instruction's fetch phase has elapsed but
    /// has not been charged to the channels yet.
    pub fn readHalfPhase(self: *const Timers, index: u2, is_control: bool, phase: u32) u16 {
        const ch = self.channels[index];
        if (is_control or !ch.enabled() or phase == 0) return if (is_control) ch.control else ch.counter;
        var copy = ch;
        _ = tickChannel(&copy, phase >> copy.prescalerShift());
        return copy.counter;
    }

    pub fn writeReload(self: *Timers, index: u2, value: u16) void {
        self.channels[index].reload = value;
    }

    /// Move one channel's view of elapsed time without disturbing the others.
    /// Positive values expose already-elapsed cycles; negative values take them
    /// back (used when a timer is enabled mid-instruction).
    pub fn advanceChannel(self: *Timers, index: u2, cycles: i32) void {
        const ch = &self.channels[index];
        if (!ch.enabled()) return;
        if (cycles >= 0) {
            const shift = ch.prescalerShift();
            const total = ch.prescaler_cycles + @as(u32, @intCast(cycles));
            ch.prescaler_cycles = total & ((@as(u32, 1) << shift) - 1);
            _ = tickChannel(ch, total >> shift);
        } else {
            // Elapsed cycles move the up-counter forward, so taking them back
            // subtracts from it.
            ch.counter -%= @intCast(-cycles);
        }
    }

    /// Cycles until this channel's counter next wraps, or null when it cannot
    /// overflow on its own (disabled or counting up from another channel).
    pub fn cyclesToOverflow(self: *const Timers, index: u2) ?u32 {
        const ch = &self.channels[index];
        if (!ch.enabled() or ch.cascade()) return null;
        const period: u32 = @as(u32, 1) << ch.prescalerShift();
        const ticks_left: u32 = @as(u32, 0x1_0000) - ch.counter;
        return ticks_left * period - ch.prescaler_cycles;
    }

    pub fn writeControl(self: *Timers, index: u2, value: u16) void {
        const ch = &self.channels[index];
        const was_enabled = ch.enabled();
        ch.control = value & Channel.writable_bits;
        if (!was_enabled and ch.enabled()) {
            ch.counter = ch.reload;
            ch.prescaler_cycles = 0;
        }
    }

    pub fn enabledMask(self: *const Timers) u4 {
        var mask: u4 = 0;
        for (self.channels, 0..) |ch, i| {
            if (ch.enabled()) mask |= @as(u4, 1) << @as(u2, @intCast(i));
        }
        return mask;
    }

    /// Advance all enabled timers by `cycles` and return the newly raised IRQ mask (bits 3-6).
    pub fn advance(self: *Timers, cycles: u32) u16 {
        return self.advanceSkipping(cycles, 0);
    }

    /// Channels in `skip` were enabled by the instruction being retired, so its
    /// cycles are not counted: hardware starts them after that instruction.
    pub fn advanceSkipping(self: *Timers, cycles: u32, skip: u4) u16 {
        var irq_mask: u16 = 0;
        var prev_overflows: u32 = 0;
        self.last_overflows = 0;

        for (&self.channels, 0..) |*ch, idx| {
            var overflows: u32 = 0;
            if (!ch.enabled()) {
                prev_overflows = 0;
                continue;
            }
            const elapsed: u32 = if (skip & (@as(u4, 1) << @as(u2, @intCast(idx))) != 0) 0 else cycles;

            if (idx > 0 and ch.cascade()) {
                if (prev_overflows > 0) {
                    overflows = tickChannel(ch, prev_overflows);
                }
            } else {
                const shift = ch.prescalerShift();
                const total = ch.prescaler_cycles + elapsed;
                const ticks = total >> shift;
                ch.prescaler_cycles = total & ((@as(u32, 1) << shift) - 1);
                if (ticks > 0) {
                    overflows = tickChannel(ch, ticks);
                }
            }

            if (overflows > 0) {
                self.last_overflows |= @as(u4, 1) << @as(u2, @intCast(idx));
                if (ch.irqEnabled()) irq_mask |= irq_mod.timer(@intCast(idx));
            }
            prev_overflows = overflows;
        }

        return irq_mask;
    }

    fn tickChannel(ch: *Channel, ticks: u32) u32 {
        var remaining = ticks;
        var overflows: u32 = 0;
        while (remaining > 0) {
            const to_overflow: u32 = 0x1_0000 - @as(u32, ch.counter);
            if (remaining >= to_overflow) {
                remaining -= to_overflow;
                ch.counter = ch.reload;
                overflows += 1;
            } else {
                ch.counter += @as(u16, @intCast(remaining));
                remaining = 0;
            }
        }
        return overflows;
    }
};

test "Timer prescaler counts, reloads on overflow, and raises IRQ" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xfffe);
    timers.writeControl(0, 0x00c1); // Enable, IRQ, prescaler /64

    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalf(0, false));
    try std.testing.expectEqual(@as(u16, 0), timers.advance(63));
    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalf(0, false));

    // 63 + 1 = 64 cycles -> 1 tick -> 0xffff
    try std.testing.expectEqual(@as(u16, 0), timers.advance(1));
    try std.testing.expectEqual(@as(u16, 0xffff), timers.readHalf(0, false));

    // +64 cycles -> overflow -> reload 0xfffe + IRQ bit 3
    try std.testing.expectEqual(@as(u16, 1 << 3), timers.advance(64));
    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalf(0, false));
}

test "Timer cascade increments only on previous channel overflow" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x0080); // Enable, /1
    timers.writeReload(1, 0xfff0);
    timers.writeControl(1, 0x0084); // Enable, cascade

    _ = timers.advance(3); // TM0 overflows 3 times
    try std.testing.expectEqual(@as(u16, 0xfff3), timers.readHalf(1, false));
}

test "Timer cascade propagates multiple overflows and raises each enabled IRQ" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x00c0); // Enable, IRQ, /1
    timers.writeReload(1, 0xfffe);
    timers.writeControl(1, 0x00c4); // Enable, IRQ, cascade
    timers.writeReload(2, 0xfffe);
    timers.writeControl(2, 0x00c4);

    // Five TM0 overflows produce two TM1 overflows and one TM2 overflow.
    try std.testing.expectEqual(@as(u16, (1 << 3) | (1 << 4) | (1 << 5)), timers.advance(5));
    try std.testing.expectEqual(@as(u16, 0xffff), timers.readHalf(1, false));
    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalf(2, false));

    // The next cycle overflows TM0 and TM1, but only increments TM2.
    try std.testing.expectEqual(@as(u16, (1 << 3) | (1 << 4)), timers.advance(1));
    try std.testing.expectEqual(@as(u16, 0xffff), timers.readHalf(2, false));
}

test "cycles-to-overflow follows the counter and prescaler phase" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xfff0);
    timers.writeControl(0, 0x0080); // Enable, /1
    try std.testing.expectEqual(@as(?u32, 0x10), timers.cyclesToOverflow(0));
    _ = timers.advance(5);
    try std.testing.expectEqual(@as(?u32, 0x0b), timers.cyclesToOverflow(0));

    // Disabled and cascade channels never overflow on their own clock.
    timers.writeControl(0, 0x0000);
    try std.testing.expectEqual(@as(?u32, null), timers.cyclesToOverflow(0));
    timers.writeReload(1, 0xfff0);
    timers.writeControl(1, 0x0084); // Enable, cascade
    try std.testing.expectEqual(@as(?u32, null), timers.cyclesToOverflow(1));
}

test "Timer reload write while running takes effect on next overflow" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xfffe);
    timers.writeControl(0, 0x0080); // Enable, /1
    timers.writeReload(0, 0x1234); // Update reload while running

    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalf(0, false));
    _ = timers.advance(1);
    try std.testing.expectEqual(@as(u16, 0xffff), timers.readHalf(0, false));
    _ = timers.advance(1); // Overflow -> loads new reload 0x1234
    try std.testing.expectEqual(@as(u16, 0x1234), timers.readHalf(0, false));
}
