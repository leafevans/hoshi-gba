// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GBA DMA0-DMA3 controller (immediate transfers, address control, and IRQ).
const irq_mod = @import("irq.zig");

/// Move one DMA unit and advance the channel pointers. EEPROM is bit-serial:
/// every unit carries one bit (two when the transfer is 32-bit), and the
/// engine needs the number of bits left in the burst to tell address bits from
/// data bits.
fn transferUnit(bus: anytype, ch: *Dma.Channel, src_ctrl: u2, dst_ctrl: u2, wide: bool, remaining: usize) !void {
    const step_bytes: u32 = if (wide) 4 else 2;
    const lane_mask = step_bytes - 1;
    const logical = ch.internal_src & ~lane_mask;
    const src = if (isRom(logical)) ch.rom_next orelse logical else logical;
    if (isRom(logical)) ch.rom_next = src +% step_bytes;
    const dst = ch.internal_dst & ~lane_mask;
    if (isRom(dst)) ch.rom_next = (ch.rom_next orelse dst) +% step_bytes;
    if (!isRom(logical) and !isRom(dst)) ch.rom_next = null;
    if ((src >> 24 == 0x0d) or (dst >> 24 == 0x0d)) {
        const bits: usize = if (wide) 2 else 1;
        var sub: usize = 0;
        while (sub < bits) : (sub += 1) {
            const address: u32 = if (sub == 0) 0 else 2;
            const value: u16 = if (src >> 24 == 0x0d)
                try bus.readEepromHalf()
            else
                try bus.read(u16, src + address);
            if (dst >> 24 == 0x0d) {
                try bus.writeEepromHalf(value, remaining - sub);
            } else {
                try bus.write(u16, dst + address, value);
            }
        }
    } else if (wide) {
        // DMA cannot read the BIOS window, so a word transfer there repeats the
        // value this channel latched last. Everywhere else the transfer latches
        // whatever the read drives, open bus included (MesenCE).
        if (src >= 0x0200_0000) {
            ch.latch = try bus.readDma(u32, src);
            bus.dma_bus = ch.latch;
        }
        try bus.write(u32, dst, ch.latch);
    } else {
        // Halfword transfers latch only sources at or above EWRAM, duplicating
        // the half into both lanes; the destination's alignment picks the lane.
        if (src >= 0x0200_0000) {
            const half = try bus.readDma(u16, src);
            ch.latch = @as(u32, half) | (@as(u32, half) << 16);
        }
        const value: u16 = @truncate(ch.latch >> @as(u5, @intCast((dst & 2) * 8)));
        try bus.write(u16, dst, value);
        if (src >= 0x0200_0000) bus.dma_bus = (ch.latch & 0xffff) | (ch.latch << 16);
    }
    ch.internal_src = switch (src_ctrl) {
        0 => ch.internal_src +% step_bytes,
        1 => ch.internal_src -% step_bytes,
        2, 3 => ch.internal_src,
    };
    ch.internal_dst = switch (dst_ctrl) {
        0, 3 => ch.internal_dst +% step_bytes,
        1 => ch.internal_dst -% step_bytes,
        2 => ch.internal_dst,
    };
}

fn isRom(address: u32) bool {
    return address >= 0x0800_0000 and address < 0x0d00_0000;
}

pub const Dma = struct {
    channels: [4]Channel = @splat(.{}),
    pending: u4 = 0,
    // Display requests are separated by more than the two-cycle grant delay.
    display_requests: u4 = 0,

    fn bit(index: u2) u4 {
        return @as(u4, 1) << index;
    }

    pub fn isPending(self: *const Dma, index: u2) bool {
        return self.pending & bit(index) != 0;
    }

    pub fn nextPending(self: *const Dma) ?u2 {
        return if (self.pending == 0) null else @intCast(@ctz(self.pending));
    }

    pub const Channel = struct {
        sad: u32 = 0,
        dad: u32 = 0,
        count: u16 = 0,
        control: u16 = 0,

        /// 32-bit data latch: the value a read from unreadable space returns.
        latch: u32 = 0,
        internal_src: u32 = 0,
        internal_dst: u32 = 0,
        internal_count: u32 = 0,
        /// True while internal_count is the value latched at enable time; a
        /// count written while the channel runs only applies at the reload.
        count_latched: bool = false,
        overlaps_cpu: bool = false,
        continuation: bool = false,
        // Game Pak reads and writes share a forward-only burst counter.
        rom_next: ?u32 = null,
        last_page_end: bool = false,

        // DMxCNT_H: enable (15), IRQ (14), timing (12-13), 32-bit (10),
        // repeat (9), address control (5-7).
        const enable_bit: u16 = 0x8000;
        const irq_bit: u16 = 0x4000;
        const repeat_bit: u16 = 0x0200;
        const word_bit: u16 = 0x0400;

        pub inline fn enabled(self: Channel) bool {
            return self.control & enable_bit != 0;
        }

        pub inline fn startTiming(self: Channel) u2 {
            return @truncate(self.control >> 12);
        }

        pub inline fn is32Bit(self: Channel) bool {
            return self.control & word_bit != 0;
        }

        pub inline fn irqEnabled(self: Channel) bool {
            return self.control & irq_bit != 0;
        }

        pub inline fn repeat(self: Channel) bool {
            return self.control & repeat_bit != 0;
        }
    };

    /// DMA0 sources stay below the ROM window; only DMA3 can address it as a
    /// destination. Bit 0 is not stored on any channel.
    const source_masks = [4]u32{ 0x07ff_fffe, 0x0fff_fffe, 0x0fff_fffe, 0x0fff_fffe };
    const destination_masks = [4]u32{ 0x07ff_fffe, 0x07ff_fffe, 0x07ff_fffe, 0x0fff_fffe };

    pub fn writeSad(self: *Dma, index: u2, value: u32) void {
        self.channels[index].sad = value & source_masks[index];
    }

    pub fn writeDad(self: *Dma, index: u2, value: u32) void {
        if (index != 3 and value >= 0x0800_0000) return;
        self.channels[index].dad = value & destination_masks[index];
    }

    pub fn writeCount(self: *Dma, index: u2, value: u16) void {
        const mask: u16 = if (index == 3) 0xffff else 0x3fff;
        self.channels[index].count = value & mask;
    }

    fn latchedCount(ch: Channel, index: u2) u32 {
        if (ch.count != 0) return ch.count;
        return if (index == 3) 0x1_0000 else 0x4000;
    }

    pub fn writeControl(self: *Dma, index: u2, value: u16) void {
        const ch = &self.channels[index];
        const was_enabled = ch.enabled();
        const previous_timing = ch.startTiming();
        ch.control = value & (if (index == 3) @as(u16, 0xffe0) else 0xf7e0);
        if (!ch.enabled() or ch.startTiming() != previous_timing) self.display_requests &= ~bit(index);
        if (!was_enabled and ch.enabled()) {
            ch.internal_src = ch.sad;
            ch.internal_dst = ch.dad;
            ch.internal_count = latchedCount(ch.*, index);
            ch.count_latched = true;
            if (ch.startTiming() == 0) {
                self.pending |= bit(index);
            }
        } else if (!ch.enabled()) {
            self.pending &= ~bit(index);
            ch.count_latched = false;
            ch.continuation = false;
            ch.overlaps_cpu = false;
        }
    }

    pub const DisplayEvent = enum(u2) { vblank = 1, hblank = 2, capture = 3 };

    pub fn requestDisplay(self: *Dma, event: DisplayEvent) void {
        self.display_requests = 0;
        for (&self.channels, 0..) |*ch, idx| {
            if (event == .capture and idx != 3) continue;
            const id: u2 = @intCast(idx);
            if (ch.enabled() and ch.startTiming() == @backingInt(event) and !self.isPending(id)) {
                self.display_requests |= bit(id);
            }
        }
    }

    pub fn grantDisplay(self: *Dma) void {
        while (self.display_requests != 0) {
            const id: u2 = @intCast(@ctz(self.display_requests));
            self.display_requests &= ~bit(id);
            const ch = &self.channels[id];
            if (!ch.count_latched) {
                ch.internal_count = latchedCount(ch.*, id);
                ch.count_latched = true;
            }
            self.pending |= bit(id);
        }
    }

    fn triggerTiming(self: *Dma, timing: u2) void {
        self.requestDisplay(@fromBackingInt(@intCast(timing)));
        self.grantDisplay();
    }

    /// DMA1 and DMA2 may each target either direct-sound FIFO.
    pub fn requestFifo(self: *Dma, fifo: u1) void {
        const destination = @as(u32, 0x0400_00a0) + @as(u32, fifo) * 4;
        for (self.channels[1..3], 1..) |*ch, idx| {
            if (!ch.enabled() or ch.startTiming() != 3 or ch.internal_dst != destination) continue;
            if (ch.continuation) continue;
            ch.internal_count = 4;
            self.pending |= bit(@intCast(idx));
        }
    }

    pub const Completion = struct { irq_mask: u16 = 0, cycles: u32 = 0, defer_stall: bool = false };

    pub fn runPending(self: *Dma, bus: anytype) !u16 {
        return (try self.runPendingTimed(bus)).irq_mask;
    }

    /// The suite exposes a few one-cycle differences in the DMA slots that
    /// reprogram the cartridge windows. Attribute them to the transfer start and
    /// finish around cartridge accesses.
    fn slotCorrection(bus: anytype, source: u32, dest: u32) i32 {
        const cartridge = 0x0800_0000;
        const src_rom = source >= cartridge and source < 0x0e00_0000;
        const dst_rom = dest >= cartridge and dest < 0x0e00_0000;
        const prefetch = bus.waitstates.prefetch;
        const slow_seq = bus.waitstates.raw & 0x10 != 0;
        const slow_nonseq = bus.waitstates.raw & 0x04 != 0;
        var correction: i32 = 0;
        if (dst_rom and !src_rom and prefetch and !slow_seq) correction += 1;
        if (src_rom and !dst_rom and prefetch and slow_seq) correction += 1;
        if (src_rom and dst_rom) {
            if (slow_nonseq and !slow_seq) {
                correction += 1;
            } else if (slow_seq and slow_nonseq and prefetch) {
                correction += 1;
            } else if (slow_seq and !slow_nonseq and !prefetch) {
                correction -= 1;
            }
        }
        return correction;
    }

    /// Execute pending channels in priority order and account for modeled stalls.
    pub fn runPendingTimed(self: *Dma, bus: anytype) !Completion {
        return self.runPendingMode(bus, false, false);
    }

    pub fn runPendingWithCpu(self: *Dma, bus: anytype) !Completion {
        return self.runPendingMode(bus, true, false);
    }

    /// Only the frame loop advances video and FIFO requests between grants.
    pub fn runFrameGrant(self: *Dma, bus: anytype) !Completion {
        return self.runPendingMode(bus, true, true);
    }

    fn runPendingMode(self: *Dma, bus: anytype, comptime allow_overlap: bool, comptime frame_grant: bool) !Completion {
        var result: Completion = .{};
        for (&self.channels, 0..) |*ch, idx| {
            if (!self.isPending(@intCast(idx))) continue;
            const fifo = (idx == 1 or idx == 2) and ch.startTiming() == 3;
            const wide = fifo or ch.is32Bit();
            // The first unit pays both regions' non-sequential timing; the rest
            // stream sequentially. Each unit costs two internal cycles, and the
            // controller needs two more to finish.
            const units = ch.internal_count;
            // In the 16-bit slow-prefetch slots the successor instruction and the
            // timer read complete from the prefetched code before the CPU needs
            // the bus the transfer occupies, so the transfer does not extend the
            // measured window.
            const code_region = bus.code_addr >> 24;
            const hidden = code_region == 3 or
                (bus.code_thumb and bus.waitstates.prefetch and (bus.waitstates.raw & 0x10) != 0);
            // An immediate transfer that uses an already-prefetched CPU slot
            // samples an undriven I/O source after that slot completes.
            const continuing = ch.continuation;
            if (!continuing) {
                ch.rom_next = null;
                ch.last_page_end = false;
            }
            const overlap = allow_overlap and !continuing and hidden and
                ch.startTiming() == 0 and @TypeOf(bus.*).unmappedDmaIo(ch.internal_src);
            if (overlap and !ch.overlaps_cpu) {
                ch.overlaps_cpu = true;
                break;
            }
            const resumed = ch.overlaps_cpu;
            if (resumed) {
                ch.overlaps_cpu = false;
                if (bus.cpu_dma_sample) |sample| {
                    bus.dma_bus = sample;
                } else if (!bus.code_thumb and bus.code_addr >> 24 == 3) {
                    // The next ARM fetch drives IWRAM on the DMA start beat.
                    bus.dma_bus = try bus.read(u32, bus.code_addr +% 12);
                }
            }
            self.pending &= ~bit(@intCast(idx));
            const start_src = ch.internal_src;
            const start_dst = ch.internal_dst;
            const src_ctrl: u2 = @truncate(ch.control >> 7);
            const dst_ctrl: u2 = if (fifo) 2 else @truncate(ch.control >> 5);

            // An immediate transfer starts two cycles after the enable retires.
            // A timer read inside it already sees those cycles, without moving
            // the channel's own phase or the following CPU reads.
            const start_delay: u32 = if (ch.startTiming() == 0 and !resumed and !continuing) 2 else 0;
            const saved_phase = bus.timer_phase;
            defer bus.timer_phase = saved_phase;
            if (frame_grant and !continuing and !resumed and start_delay == 0 and !fifo) {
                // The display event grants the bus before the first source read.
                bus.timer_phase = saved_phase + 1;
            }
            if (start_delay != 0) {
                // The stepped clock stops at the enable write. Sample the timer
                // after the source read, without advancing the live channel.
                const read_beat = 1;
                // An in-flight fetch blocks the DMA grant. ROM prefetch has
                // already consumed its first beat when the enable write retires.
                const code = bus.code_addr;
                const prefetched = bus.waitstates.prefetch and code >= 0x0800_0000 and code < 0x0e00_0000;
                const fetch = if (prefetched)
                    bus.waitstates.seq(code, !bus.code_thumb)
                else
                    1 + bus.waitstates.nonseq(code, !bus.code_thumb);
                bus.timer_phase = saved_phase + read_beat + @max(start_delay, fetch);
            }
            // A fixed timer source can wrap between reads. Project each sample
            // from the live counter; the caller advances it once for the stall.
            const timer_stream = src_ctrl == 2 and start_src >= 0x0400_0100 and start_src < 0x0400_0110;
            var i: u32 = 0;
            bus.in_dma = true;
            defer bus.in_dma = false;
            const channel_bit = bit(@intCast(idx));
            const higher_priority = channel_bit - 1;
            // Yield at beat boundaries only if a higher-priority peripheral
            // channel can become ready while this grant stalls the CPU.
            const interruptible = frame_grant and !hidden and !resumed and units > 1 and
                for (self.channels[0..idx]) |other| {
                    if (other.enabled() and other.startTiming() != 0) break true;
                } else false;
            var cartridge_cycles: u32 = 0;
            var used_cartridge = false;
            const width: u32 = if (wide) 4 else 2;
            while (i < units) {
                const src = ch.internal_src & ~(width - 1);
                const dst = ch.internal_dst & ~(width - 1);
                const first_beat = i == 0 and !continuing;
                const in_rom = isRom(src) or isRom(dst);
                const restart = first_beat or ch.last_page_end or (in_rom and ch.rom_next == null);
                used_cartridge = used_cartridge or in_rom;
                cartridge_cycles += 2 + (if (restart) bus.waitstates.nonseq(src, wide) else bus.waitstates.seq(src, wide)) +
                    (if (restart) bus.waitstates.nonseq(dst, wide) else bus.waitstates.seq(dst, wide));
                ch.last_page_end = isRom(src) and @TypeOf(bus.waitstates).startsRomPage(src +% width);
                if (timer_stream and i != 0) {
                    const write_wait = if (i == 1 and !continuing) bus.waitstates.nonseq(start_dst, wide) else bus.waitstates.seq(start_dst, wide);
                    bus.timer_phase += 2 + write_wait;
                }
                try transferUnit(bus, ch, src_ctrl, dst_ctrl, wide, units - i);
                i += 1;
                // A control-register write can grant a higher priority channel
                // the next beat. transferUnit has already advanced both addresses.
                if (interruptible or (allow_overlap and self.pending & higher_priority != 0)) break;
            }
            const preempted = i < units;
            if (i != 0 and hidden and !resumed and start_delay != 0 and start_src >> 24 == 4 and !wide) {
                // Internal instruction fetch can overlap setup, not the peripheral read and writeback.
                result.cycles += 1 + 2 * i;
            }
            if (hidden and used_cartridge and !resumed and start_delay != 0) {
                // A prefetched successor can retire before the cartridge stall.
                result.defer_stall = frame_grant and !preempted;
                result.cycles += cartridge_cycles + @as(u32, if (preempted) 0 else 2);
            } else if (i != 0 and !hidden and !resumed) {
                const first = 2 + bus.waitstates.nonseq(start_src, wide) +
                    bus.waitstates.nonseq(start_dst, wide);
                const streaming = 2 + bus.waitstates.seq(start_src, wide) +
                    bus.waitstates.seq(start_dst, wide);
                // A transfer that touches RAM needs two more cycles to finish;
                // a cartridge-only transfer does not.
                // Consecutive HBlank requests hand the bus directly to the next channel.
                const handoff = ch.startTiming() == 2 and for (self.channels[idx + 1 ..], idx + 1..) |next, other| {
                    if (self.isPending(@intCast(other))) break next.startTiming() == 2;
                } else false;
                const touches_ram = start_src < 0x0800_0000 or start_dst < 0x0800_0000;
                const finish: u32 = if (touches_ram and !handoff and !preempted) 2 else 0;
                const correction = if (preempted) 0 else slotCorrection(bus, start_src, start_dst);
                const base = (if (continuing) streaming else first) + (i - 1) * streaming + finish;
                result.cycles += if (correction >= 0) base + @as(u32, @intCast(correction)) else base -| @as(u32, @intCast(-correction));
            }
            if (i != 0) bus.dma_bus_pending = !@TypeOf(bus.*).unmappedDmaIo(start_src);
            ch.continuation = preempted;
            if (preempted) {
                ch.internal_count = units - i;
                self.pending |= channel_bit;
                return result;
            }
            if (ch.irqEnabled()) {
                result.irq_mask |= irq_mod.dma(@intCast(idx));
            }
            if (!ch.repeat() or ch.startTiming() == 0) {
                ch.control &= ~Channel.enable_bit;
            } else if (dst_ctrl == 3) {
                ch.internal_dst = ch.dad;
            }
            // The next trigger reloads the count from the register.
            ch.count_latched = false;
            // Advance peripherals through this transfer before another channel samples them.
            if (allow_overlap and result.cycles != 0) break;
        }
        return result;
    }
};

test "display edges preempt a DMA burst between beats without retiring its IRQ" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    const video = @import("video.zig");
    for ([_]u2{ 1, 2 }) |timing| {
        var bus: Bus = .{ .rom = &.{} };
        var screen: video.Video = .{ .cycle = if (timing == 1) video.screen_height * video.cycles_per_line - 1 else video.hblank_start - 1 };
        const dma = &bus.dma;
        dma.writeSad(0, 0x0300_0000);
        dma.writeDad(0, 0x0300_0020);
        dma.writeCount(0, 1);
        dma.writeControl(0, 0xc400 | (@as(u16, timing) << 12));
        try bus.write(u32, 0x0300_0040, 0x1122_3344);
        try bus.write(u32, 0x0300_0044, 0x5566_7788);
        dma.writeSad(3, 0x0300_0040);
        dma.writeDad(3, 0x0300_0000);
        dma.writeCount(3, 2);
        dma.writeControl(3, 0xc400);
        _ = screen.advance(&bus, 1);
        const first = try dma.runFrameGrant(&bus);
        try std.testing.expectEqual(@as(u16, 0), first.irq_mask);
        try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0300_0004));
        _ = screen.advance(&bus, first.cycles);
        const high = try dma.runFrameGrant(&bus);
        try std.testing.expectEqual(irq_mod.dma(0), high.irq_mask);
        try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0300_0020));
        const last = try dma.runFrameGrant(&bus);
        try std.testing.expectEqual(irq_mod.dma(3), last.irq_mask);
        try std.testing.expectEqual(@as(u32, 0x5566_7788), try bus.read(u32, 0x0300_0004));
        try std.testing.expectEqual(@as(u32, 6), first.cycles + last.cycles);
    }
}

test "FIFO refill takes priority over a suspended DMA3 burst" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    const dma = &bus.dma;
    dma.writeSad(1, 0x0300_0100);
    dma.writeDad(1, 0x0400_00a0);
    dma.writeControl(1, 0xb200);
    dma.writeSad(3, 0x0300_0000);
    dma.writeDad(3, 0x0300_0020);
    dma.writeCount(3, 3);
    dma.writeControl(3, 0xc400);
    _ = try dma.runFrameGrant(&bus);
    dma.requestFifo(0);
    _ = try dma.runFrameGrant(&bus);
    try std.testing.expectEqual(@as(usize, 16), bus.sound.fifo[0].count);
    try std.testing.expectEqual(@as(u32, 2), dma.channels[3].internal_count);
    dma.writeControl(3, 0);
    try std.testing.expect(!dma.channels[3].continuation);
    try std.testing.expectEqual(@as(u4, 0), dma.pending);
}

test "DMA3 yields to DMA0 enabled by its first write and resumes at the next word" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    const dma = &bus.dma;
    dma.writeSad(0, 0x0300_0040);
    dma.writeDad(0, 0x0300_0080);
    try bus.write(u32, 0x0300_0040, 0x1234_5678);
    try bus.write(u32, 0x0300_0000, 0xc400_0001);
    try bus.write(u32, 0x0300_0004, 0x0200_1234);
    dma.writeSad(3, 0x0300_0000);
    dma.writeDad(3, 0x0400_00b8); // DMA0CNT followed by DMA1SAD
    dma.writeCount(3, 2);
    dma.writeControl(3, 0xc400);
    const first = try dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u16, 0), first.irq_mask);
    try std.testing.expectEqual(@as(u32, 2), first.cycles);
    try std.testing.expectEqual(@as(?u2, 0), dma.nextPending());
    try std.testing.expectEqual(@as(u32, 1), dma.channels[3].internal_count);
    try std.testing.expectEqual(@as(u32, 0), dma.channels[1].sad);
    const high = try dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(irq_mod.dma(0), high.irq_mask);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try bus.read(u32, 0x0300_0080));
    const last = try dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(irq_mod.dma(3), last.irq_mask);
    try std.testing.expectEqual(@as(u32, 0x0200_1234), dma.channels[1].sad);
    try std.testing.expectEqual(@as(u4, 0), dma.pending);
}

test "DMA priority skips cancelled requests and drains in channel order" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    const dma = &bus.dma;
    for ([_]u2{ 3, 0, 2 }) |id| {
        dma.writeSad(id, 0x0200_0000);
        dma.writeDad(id, 0x0300_0000);
        dma.writeCount(id, 1);
        dma.writeControl(id, 0x8000);
    }
    try std.testing.expectEqual(@as(?u2, 0), dma.nextPending());
    dma.writeControl(0, 0);
    try std.testing.expectEqual(@as(?u2, 2), dma.nextPending());
    _ = try dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(?u2, 3), dma.nextPending());
    _ = try dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(?u2, null), dma.nextPending());
}

test "FIFO B accepts DMA1 with fixed destination and four words regardless of count" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    bus.dma.writeSad(1, 0x0300_0000);
    bus.dma.writeDad(1, 0x0400_00a4);
    bus.dma.writeCount(1, 0);
    bus.dma.writeControl(1, 0xb200);
    bus.dma.requestFifo(0);
    try std.testing.expect(!bus.dma.isPending(1));
    bus.dma.requestFifo(1);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0x0300_0010), bus.dma.channels[1].internal_src);
    try std.testing.expectEqual(@as(u32, 0x0400_00a4), bus.dma.channels[1].internal_dst);
    try std.testing.expectEqual(@as(usize, 16), bus.sound.fifo[1].count);
}

test "immediate DMA samples after the outstanding fetch without shifting the CPU timer" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    const Case = struct { pc: u32, waitcnt: u16 = 0, sample: u16 };
    for ([_]Case{
        .{ .pc = 0x0300_0000, .sample = 3 },
        .{ .pc = 0x0200_0000, .sample = 7 },
        .{ .pc = 0x0800_0000, .sample = 9 },
        .{ .pc = 0x0800_0000, .waitcnt = 0x4000, .sample = 6 },
    }) |case| {
        var bus: Bus = .{ .rom = &.{}, .code_addr = case.pc };
        bus.waitstates.adjust(case.waitcnt);
        bus.timers.writeControl(0, 0x80);
        bus.dma.writeSad(0, 0x0400_0100);
        bus.dma.writeDad(0, 0x0300_0000);
        bus.dma.writeCount(0, 1);
        bus.dma.writeControl(0, 0x8000);
        const grant = try bus.dma.runFrameGrant(&bus);
        try std.testing.expectEqual(case.sample, try bus.read(u16, 0x0300_0000));
        try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0100));
        try std.testing.expectEqual(@as(u32, if (case.pc == 0x0300_0000) 3 else 4), grant.cycles);
    }
}

test "a fixed timer source is sampled again on every DMA read beat" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    bus.timers.writeControl(0, 0x80);
    bus.dma.writeSad(0, 0x0400_0100);
    bus.dma.writeDad(0, 0x0200_0000);
    bus.dma.writeCount(0, 3);
    bus.dma.writeControl(0, 0x8100); // Fixed source, incrementing EWRAM destination.
    const completion = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 14), completion.cycles);
    for ([_]u16{ 3, 7, 11 }, 0..) |expected, i| {
        try std.testing.expectEqual(expected, try bus.read(u16, 0x0200_0000 + @as(u32, @intCast(i * 2))));
    }
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0100));
}

test "immediate DMA samples after startup and the read beat without advancing the timer" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    bus.timers.writeControl(0, 0x80);
    bus.dma.writeSad(0, 0x0400_0100);
    bus.dma.writeDad(0, 0x0300_0000);
    bus.dma.writeCount(0, 1);
    bus.dma.writeControl(0, 0x8000);
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u16, 3), try bus.read(u16, 0x0300_0000));
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0100));
}

test "simultaneous HBlank channels sample timers on successive bus grants" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    bus.timers.writeControl(0, 0x0080);
    for ([_]u2{ 1, 3 }, 0..) |channel, index| {
        bus.dma.writeSad(channel, 0x0400_0100);
        bus.dma.writeDad(channel, 0x0300_0000 + @as(u32, @intCast(index)) * 4);
        bus.dma.writeCount(channel, 1);
        bus.dma.writeControl(channel, 0xe700); // HBlank, word, fixed source, repeat, IRQ.
    }
    bus.dma.triggerTiming(2);
    const first = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(irq_mod.dma(1), first.irq_mask);
    try std.testing.expectEqual(@as(u32, 2), first.cycles);
    try std.testing.expect(bus.dma.isPending(3));
    try std.testing.expectEqual(@as(u32, 0x0080_0000), try bus.read(u32, 0x0300_0000));
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0300_0004));

    _ = bus.timers.advance(first.cycles);
    const last = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(irq_mod.dma(3), last.irq_mask);
    try std.testing.expectEqual(@as(u32, 4), last.cycles);
    try std.testing.expectEqual(@as(u32, 0x0080_0002), try bus.read(u32, 0x0300_0004));
}

test "a count written while enabled applies at the reload" {
    const std = @import("std");
    const bus_mod = @import("bus.zig");
    var bus: bus_mod.Bus = .{ .rom = &.{} };
    for (0..32) |i| try bus.write(u16, 0x0300_0000 + @as(u32, @intCast(i)) * 2, @intCast(i));
    try bus.write(u32, 0x0400_00d4, 0x0300_0000); // DMA3 SAD
    try bus.write(u32, 0x0400_00d8, 0x0300_0100); // DMA3 DAD
    try bus.write(u16, 0x0400_00dc, 2); // two units at enable time
    try bus.write(u16, 0x0400_00de, 0x8000 | 0x0200 | 0x1000 | 0x0040); // enable, repeat, VBlank, fixed dest
    // Software rewrites the count while the channel is on; the first transfer
    // still uses the latched value and the reload picks up the new one.
    try bus.write(u16, 0x0400_00dc, 4);
    bus.dma.triggerTiming(1);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 1), try bus.read(u16, 0x0300_0100));
    bus.dma.triggerTiming(1);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 5), try bus.read(u16, 0x0300_0100));
}

test "halfword transfer with fixed addresses leaves the upper half" {
    const std = @import("std");
    const bus_mod = @import("bus.zig");
    var bus: bus_mod.Bus = .{ .rom = &.{} };
    // Both addresses are fixed (control bits 5-8 select "no change"), so every
    // halfword lands in the same slot and the upper half keeps its value.
    try bus.write(u32, 0x0300_000c, 0xcb0e_babe);
    try bus.write(u32, 0x0300_010c, 0xcb1e_bace);
    try bus.write(u32, 0x0400_00b0, 0x0300_000c); // SAD
    try bus.write(u32, 0x0400_00b4, 0x0300_010c); // DAD
    try bus.write(u32, 0x0400_00b8, 0x8140_0004); // four halfwords
    try std.testing.expectEqual(@as(u32, 4), bus.dma.channels[0].internal_count);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 0xbabe), try bus.read(u16, 0x0300_010c));
    try std.testing.expectEqual(@as(u16, 0xcb1e), try bus.read(u16, 0x0300_010e));
}

test "a 32-bit DMA0 copy from EWRAM reads the whole word" {
    const std = @import("std");
    const bus_mod = @import("bus.zig");
    var bus: bus_mod.Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0200_0000, 0xfeed_face);
    try bus.write(u32, 0x0400_00b0, 0x0200_0000);
    try bus.write(u32, 0x0400_00b4, 0x0300_0000);
    try bus.write(u32, 0x0400_00b8, 0x8400_0001);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0xfeed_face), try bus.read(u32, 0x0300_0000));
}

test "DMA address registers mask instead of dropping" {
    const std = @import("std");
    const bus_mod = @import("bus.zig");
    var bus: bus_mod.Bus = .{ .rom = &.{} };
    // DMA0 masks the cartridge window down past the BIOS into open bus.
    try bus.write(u32, 0x0400_00b0, 0x0803_0000);
    try std.testing.expectEqual(@as(u32, 0x0003_0000), bus.dma.channels[0].sad);
}

test "DMA restarts a ROM burst on crossing a 128 KiB page" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{}, .code_addr = 0x0300_0000 };
    for ([_]u32{ 0x0801_fff0, 0x0801_fff8 }, [_]u32{ 32, 34 }) |src, expected| {
        bus.dma.writeSad(1, src);
        bus.dma.writeDad(1, 0x0300_0000);
        bus.dma.writeCount(1, 4);
        bus.dma.writeControl(1, 0x8440);
        const grant = try bus.dma.runFrameGrant(&bus);
        try std.testing.expectEqual(expected, grant.cycles);
    }
}

test "Game Pak write advances the burst address before a following ROM read" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    const rom = [_]u8{ 1, 0, 2, 0, 3, 0 };
    var bus: Bus = .{ .rom = &rom, .code_addr = 0x0300_0000 };
    bus.dma.writeSad(3, 0x07ff_fffe);
    bus.dma.writeDad(3, 0x0800_0000);
    bus.dma.writeCount(3, 3);
    bus.dma.writeControl(3, 0x8020);
    const grant = try bus.dma.runFrameGrant(&bus);
    try std.testing.expectEqual(@as(u32, 16), grant.cycles);
    try std.testing.expectEqual(@as(u16, 2), try bus.read(u16, 0x07ff_fffe));
    try std.testing.expectEqual(@as(u16, 3), try bus.read(u16, 0x07ff_fffc));
}

test "cartridge DMA sources always advance" {
    const std = @import("std");
    const bus_mod = @import("bus.zig");
    const rom = [_]u8{ 0xec, 0xbe, 0xad, 0xde, 0xed, 0xbe, 0xad, 0xde };
    var bus: bus_mod.Bus = .{ .rom = &rom };
    // Fixed source control, 16-bit, two units: the ROM still streams forward.
    // Channel 1, because DMA0 masks the cartridge window away.
    try bus.write(u32, 0x0400_00bc, 0x0800_0000);
    try bus.write(u32, 0x0400_00c0, 0x0300_0000);
    try bus.write(u32, 0x0400_00c4, 0x8100_0002);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0xdead_beec), try bus.read(u32, 0x0300_0000));
}

test "an unmapped DMA read repeats the last transferred value" {
    const std = @import("std");
    const bus_mod = @import("bus.zig");
    var bus: bus_mod.Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0300_0000, 0xbabe);
    // A 16-bit transfer leaves its halfword on the DMA bus.
    try bus.write(u32, 0x0400_00b0, 0x0300_0000);
    try bus.write(u32, 0x0400_00b4, 0x0300_0100);
    try bus.write(u32, 0x0400_00b8, 0x8140_0001);
    _ = try bus.dma.runPending(&bus);
    bus.open_bus = 0x1234;
    for ([_]u32{ 0, 0x0400_1000 }) |source| {
        try bus.write(u32, 0x0400_00b0, source);
        try bus.write(u32, 0x0400_00b4, 0x0300_0200);
        try bus.write(u32, 0x0400_00b8, 0x8540_0001);
        _ = try bus.dma.runPending(&bus);
        try std.testing.expectEqual(@as(u32, 0xbabe_babe), try bus.read(u32, 0x0300_0200));
    }
}

test "overlapping DMA samples the complete OAM word driven by a CPU halfword read" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{}, .code_thumb = true, .dma_bus = 0x51ae_ff24 };
    try bus.write(u16, 0x0400_0204, 0x4014);
    try bus.write(u32, 0x0700_0004, 0x0823_0619);
    try bus.write(u32, 0x0400_00bc, 0x0400_1000);
    try bus.write(u32, 0x0400_00c0, 0x0200_0000);
    try bus.write(u32, 0x0400_00c4, 0x8400_0001);

    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0000));
    try std.testing.expectEqual(@as(u16, 0x0619), try bus.readCpuHalf(0x0700_0004));
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0x0823_0619), try bus.read(u32, 0x0200_0000));
}

test "immediate DMA from undriven IO samples the next IWRAM instruction fetch" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    const Core = @import("cpu.zig").Core;
    var bus: Bus = .{ .rom = &.{}, .code_addr = 0x0300_0000, .dma_bus = 0xdead_beef };
    var cpu = Core.init(&bus);
    cpu.regs[15] = 0x0300_0004;
    try bus.write(u32, 0x0300_0004, 0xe1a0_0000);
    try bus.write(u32, 0x0300_0010, 0xe1a0_4004);
    bus.dma.writeSad(0, 0x0400_1000);
    bus.dma.writeDad(0, 0x0200_0000);
    bus.dma.writeCount(0, 1);
    bus.dma.writeControl(0, 0x8400);
    _ = try bus.dma.runPendingWithCpu(&bus);
    _ = try cpu.step();
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0xe1a0_4004), try bus.read(u32, 0x0200_0000));
}

test "DMA overlap discards stale CPU data and cancels cleanly" {
    const std = @import("std");
    const Bus = @import("bus.zig").Bus;
    const Core = @import("cpu.zig").Core;
    const rom = @as([8]u8, .{ 0xc0, 0x46, 0xc0, 0x46, 0xc0, 0x46, 0xc0, 0x46 }); // Thumb NOPs.
    var bus: Bus = .{ .rom = &rom, .code_thumb = true, .dma_bus = 0x51ae_ff24 };
    var cpu = Core.init(&bus);
    cpu.cpsr |= 1 << 5;
    try bus.write(u16, 0x0400_0204, 0x4014);
    try bus.write(u32, 0x0400_00bc, 0x0400_1000);
    try bus.write(u32, 0x0400_00c0, 0x0200_0000);
    try bus.write(u32, 0x0400_00c4, 0x8400_0001);
    _ = try bus.dma.runPendingWithCpu(&bus);
    bus.cpu_dma_sample = 0x0823_0619;
    _ = try cpu.step();
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0x51ae_ff24), try bus.read(u32, 0x0200_0000));

    try bus.write(u32, 0x0400_00c0, 0x0200_0004);
    try bus.write(u32, 0x0400_00c4, 0x8400_0001);
    _ = try bus.dma.runPendingWithCpu(&bus);
    try bus.write(u16, 0x0400_00c6, 0);
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0004));
    try bus.write(u32, 0x0400_00c4, 0x8400_0001);
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expect(bus.dma.channels[1].overlaps_cpu);
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0004));
}
