// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GBA hardware timers (TM0-TM3) with prescalers, cascade mode, and IRQ generation.
const std = @import("std");
const irq_mod = @import("irq.zig");

pub const Timers = struct {
    channels: [4]Channel = @splat(.{}),
    enabled_mask: u4 = 0,
    /// Only TM0 and TM1 can clock direct sound. Preserve repeated wraps.
    sound_overflows: [2]u32 = @splat(0),
    /// Timer IRQ bits raised by the last `writeControl` enable edge.
    edge_irq: u16 = 0,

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
        if (index != 0 and ch.cascade()) {
            var snapshot = self.*;
            _ = snapshot.advance(phase);
            return snapshot.channels[index].counter;
        }
        var copy = ch;
        const ticks: u32 = @intCast((@as(u64, copy.prescaler_cycles) + phase) >> copy.prescalerShift());
        _ = tickChannel(&copy, ticks);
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

    /// Write TMxCNT_H. An enable edge that overflows records its IRQ bits in
    /// `edge_irq` for the caller to collect with `takeEdgeIrq`.
    pub fn writeControl(self: *Timers, index: u2, value: u16) void {
        const ch = &self.channels[index];
        const was_enabled = ch.enabled();
        self.edge_irq = 0;
        ch.control = value & Channel.writable_bits;
        const bit = @as(u4, 1) << index;
        if (ch.enabled()) self.enabled_mask |= bit else self.enabled_mask &= ~bit;
        if (was_enabled or !ch.enabled()) return;
        // Enabling a timer loads the reload value into the counter one cycle
        // later. A /1 counter that already holds 0xFFFF ticks and overflows in
        // that cycle, before the load lands, and can clock the cascade
        // (NanoBoyAdvance issue 331, ares steps the timer before the reload
        // latch). Slower prescalers only reach the edge when the free-running
        // prescaler aligns, a phase this model does not track, so the rule
        // stays on the /1 path.
        const cascading = index != 0 and ch.cascade();
        if (cascading or ch.prescalerShift() != 0 or ch.counter != 0xffff) {
            ch.counter = ch.reload;
            ch.prescaler_cycles = 0;
            return;
        }
        const overflows = tickChannel(ch, 1);
        ch.counter = ch.reload;
        ch.prescaler_cycles = 0;
        if (ch.irqEnabled()) self.edge_irq |= irq_mod.timer(index);
        var propagate = overflows;
        var next: usize = @as(usize, index) + 1;
        while (propagate != 0 and next < self.channels.len) : (next += 1) {
            const cascade = &self.channels[next];
            if (!cascade.enabled() or !cascade.cascade()) break;
            propagate = tickChannel(cascade, propagate);
            if (propagate != 0 and cascade.irqEnabled()) {
                self.edge_irq |= irq_mod.timer(@intCast(next));
            }
        }
    }

    /// Take the IRQ bits the last enable edge raised, if any.
    pub fn takeEdgeIrq(self: *Timers) u16 {
        const irq = self.edge_irq;
        self.edge_irq = 0;
        return irq;
    }

    pub inline fn enabledMask(self: *const Timers) u4 {
        return self.enabled_mask;
    }

    /// Advance enabled timers and return the newly raised IRQ mask.
    pub fn advance(self: *Timers, cycles: u32) u16 {
        return self.advanceTimed(cycles, 0, 0, null);
    }

    /// Advance timers and stamp the first directly clocked IRQ in this window.
    /// Newly enabled channels in `skip` do not consume the remaining cycles.
    pub fn advanceTimed(self: *Timers, cycles: u32, skip: u4, delivery_base: u64, deadlines: ?*[4]u64) u16 {
        var irq_mask: u16 = 0;
        var prev_overflows: u32 = 0;
        self.sound_overflows = @splat(0);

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
                const phase = ch.prescaler_cycles;
                const total = @as(u64, phase) + elapsed;
                const ticks: u32 = @intCast(total >> shift);
                ch.prescaler_cycles = @truncate(total & ((@as(u64, 1) << shift) - 1));
                const to_wrap = ticksToWrap(ch.counter);
                if (ticks >= to_wrap and ch.irqEnabled()) {
                    if (deadlines) |at| {
                        if (at[idx] == 0) {
                            const offset = @max(1, (to_wrap << shift) -| phase);
                            at[idx] = delivery_base + offset;
                        }
                    }
                }
                overflows = tickChannel(ch, ticks);
            }

            if (overflows > 0) {
                if (idx < self.sound_overflows.len) self.sound_overflows[idx] = overflows;
                if (ch.irqEnabled()) irq_mask |= irq_mod.timer(@intCast(idx));
            }
            prev_overflows = overflows;
        }

        return irq_mask;
    }

    fn ticksToWrap(counter: u16) u32 {
        return 0x1_0000 - @as(u32, counter);
    }

    fn tickChannel(ch: *Channel, ticks: u32) u32 {
        const first = ticksToWrap(ch.counter);
        if (ticks < first) {
            ch.counter += @intCast(ticks);
            return 0;
        }
        const remaining = ticks - first;
        const period = ticksToWrap(ch.reload);
        if (remaining < period) {
            ch.counter = ch.reload + @as(u16, @intCast(remaining));
            return 1;
        }
        ch.counter = ch.reload + @as(u16, @intCast(remaining % period));
        return 1 + remaining / period;
    }
};

test "enabled mask tracks independent control writes and reset" {
    var timers: Timers = .{};
    timers.writeControl(1, 0x80);
    timers.writeControl(3, 0x84);
    timers.writeControl(1, 0xc1);
    try std.testing.expectEqual(@as(u4, 0b1010), timers.enabledMask());
    timers.writeControl(1, 0);
    try std.testing.expectEqual(@as(u4, 0b1000), timers.enabledMask());
    timers = .{};
    try std.testing.expectEqual(@as(u4, 0), timers.enabledMask());
}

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

test "phased reads see prescaler carry and cascade without mutating timers" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x0081);
    timers.writeReload(1, 0xfffe);
    timers.writeControl(1, 0x0084);
    _ = timers.advance(63);
    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalfPhase(1, false, 0));
    try std.testing.expectEqual(@as(u16, 0xffff), timers.readHalfPhase(1, false, 1));
    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalfPhase(1, false, 65));
    try std.testing.expectEqual(@as(u16, 0xfffe), timers.readHalf(1, false));
    try std.testing.expectEqual([2]u32{ 0, 0 }, timers.sound_overflows);

    timers.writeControl(0, 0);
    timers.writeReload(0, 12);
    timers.writeControl(0, 0x0081);
    _ = timers.advance(63);
    try std.testing.expectEqual(@as(u16, 13), timers.readHalfPhase(0, false, 1));
    try std.testing.expectEqual(@as(u16, 12), timers.readHalf(0, false));
}

test "TM0 uses the direct IRQ deadline even with the cascade bit set" {
    var timers: Timers = .{};
    var deadlines: [4]u64 = @splat(0);
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x00c4);
    try std.testing.expectEqual(@as(u16, 0x00c4), timers.readHalf(0, true));
    try std.testing.expectEqual(irq_mod.timer0, timers.advanceTimed(1, 0, 100, &deadlines));
    try std.testing.expectEqual(@as(u64, 101), deadlines[0]);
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

test "timed advance records the first overflow and preserves its deadline" {
    var timers: Timers = .{};
    var deadlines: [4]u64 = @splat(0);
    timers.writeReload(0, 0xfffe);
    timers.writeControl(0, 0x00c1);
    _ = timers.advance(63);
    try std.testing.expectEqual(@as(u16, irq_mod.timer0), timers.advanceTimed(400, 0, 1007, &deadlines));
    try std.testing.expectEqual(@as(u64, 1072), deadlines[0]);
    _ = timers.advanceTimed(400, 0, 1407, &deadlines);
    try std.testing.expectEqual(@as(u64, 1072), deadlines[0]);
}

test "a faster prescaler cannot backdate a timer IRQ before the current window" {
    var timers: Timers = .{};
    var deadlines: [4]u64 = @splat(0);
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x00c3);
    _ = timers.advance(2);
    timers.writeControl(0, 0x00c0);
    try std.testing.expectEqual(irq_mod.timer0, timers.advanceTimed(1, 0, 107, &deadlines));
    try std.testing.expectEqual(@as(u64, 108), deadlines[0]);
}

test "large timer advances propagate every overflow through cascades" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x0080);
    timers.writeReload(1, 0xfff0);
    timers.writeControl(1, 0x0084);
    timers.writeControl(2, 0x0084);
    _ = timers.advance(65539);
    try std.testing.expectEqual(@as(u16, 0xfff3), timers.readHalf(1, false));
    try std.testing.expectEqual(@as(u16, 4096), timers.readHalf(2, false));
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

test "a /1 timer enabled at 0xFFFF overflows before the reload lands" {
    var timers: Timers = .{};
    timers.writeReload(0, 0xffff);
    timers.writeControl(0, 0x0080); // Enable, /1
    _ = timers.advance(1); // 0xFFFF -> 0, overflow, reload 0xFFFF
    timers.writeControl(0, 0); // Stop; the counter keeps 0xFFFF
    timers.writeReload(0, 0);

    // The enable edge ticks the old counter before the load: the overflow and
    // its IRQ happen there, and the counter then reads the reload value.
    timers.writeControl(0, 0x00c0); // Enable with IRQ, reload 0
    try std.testing.expectEqual(irq_mod.timer0, timers.takeEdgeIrq());
    try std.testing.expectEqual(@as(u16, 0), timers.readHalf(0, false));
    try std.testing.expectEqual(@as(u16, 0), timers.advance(1));
    try std.testing.expectEqual(@as(u16, 1), timers.readHalf(0, false));
}

test "a /1 timer enabled below 0xFFFF starts from the reload value" {
    var timers: Timers = .{};
    timers.writeReload(0, 0x1234);
    timers.writeControl(0, 0x0080);
    try std.testing.expectEqual(@as(u16, 0), timers.takeEdgeIrq());
    try std.testing.expectEqual(@as(u16, 0x1234), timers.readHalf(0, false));
    try std.testing.expectEqual(@as(u16, 0), timers.advance(1));
    try std.testing.expectEqual(@as(u16, 0x1235), timers.readHalf(0, false));
}
