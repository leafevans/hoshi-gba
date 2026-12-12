// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const bus_mod = @import("bus.zig");
const Bus = bus_mod.Bus;
const arm_mod = @import("cpu/arm.zig");
const thumb_mod = @import("cpu/thumb.zig");
const registers = @import("cpu/registers.zig");
const exception = @import("cpu/exception.zig");

pub const Error = bus_mod.Error || error{UnsupportedInstruction};

pub const Core = struct {
    regs: [16]u32 = @splat(0),
    /// Only the condition flags and the mode bits are modelled so far.
    cpsr: u32 = 0x1f,
    /// True when the next fetch continues a sequential instruction stream.
    sequential_fetch: bool = false,
    /// Cartridge cycles available to the next sequential fetch during internal data beats.
    fetch_overlap: u32 = 0,
    data_accessed: bool = false,
    user_load_pending: bool = false,
    user_load_visible: bool = false,
    /// Saved program status of the current mode.
    spsr: u32 = 0,
    /// Swap R8-R12 on each transition across the FIQ bank boundary.
    inactive_high: [5]u32 = @splat(0),
    banks: [6]Bank = registers.initialBanks(),
    /// Remaining propagation time for a continuously asserted IRQ line.
    irq_delay: ?u32 = null,
    ime_pipeline: ?u2 = null,
    irq_from_unmask: bool = false,
    /// Interrupt sources latched for the BIOS dispatcher; acknowledged on return
    /// so a handler that never writes REG_IF cannot re-enter forever.
    bios_irq_ack: u16 = 0,
    /// IntrWait keeps the SWI resident; the entry-time flag discard happens once.
    intr_waiting: bool = false,
    /// The instruction currently executing, for fault reports.
    instruction: ?u32 = null,
    bus: *Bus,

    pub const Mode = registers.Mode;
    const Bank = registers.Bank;
    pub const fiq_mode = registers.fiq_mode;
    pub const undefined_vector: u32 = 0x04;

    pub fn init(bus: *Bus) Core {
        var core: Core = .{ .bus = bus };
        // The BIOS hands control to the cartridge at 0x08000000 with the
        // system stack already pointing into IWRAM.
        core.regs[15] = 0x0800_0000;
        core.regs[13] = core.banks[Mode.system.bank()].sp;
        return core;
    }

    /// Execute one instruction and return the cycles it took.
    pub fn step(self: *Core) Error!u32 {
        // A ROM instruction fetch uses the cartridge bus, not the internal
        // data bus. Retire the DMA latch after a data access or an internal fetch.
        self.bus.cpu_dma_sample = null;
        self.data_accessed = false;
        const fallthrough = self.regs[15] +% (if (self.cpsr & 0x20 != 0) @as(u32, 2) else 4);
        defer if (self.data_accessed or self.bus.code_addr < bus_mod.rom_base or self.regs[15] != fallthrough) {
            self.bus.dma_bus_pending = false;
        };
        self.bus.data_cycle_paid = true;
        defer self.bus.data_cycle_paid = false;
        self.instruction = null;
        self.user_load_visible = self.user_load_pending;
        self.user_load_pending = false;
        defer self.user_load_visible = false;
        exception.sampleIrq(self);
        // IME unmasking an existing request drains two pipeline slots. Their
        // duration depends on the instruction stream, not just elapsed cycles.
        if (self.irq_delay == null or self.cpsr & 0x80 != 0) {
            self.ime_pipeline = null;
            self.bus.ime_unmasked = false;
        } else if (self.bus.ime_unmasked) {
            self.ime_pipeline = 2;
            self.bus.ime_unmasked = false;
        }
        const ready = if (self.ime_pipeline) |slots| slots == 0 else self.irq_delay == 0;
        if (self.ime_pipeline) |*slots| slots.* -|= 1;
        if (self.cpsr & 0x80 == 0 and ready) {
            self.irq_from_unmask = self.ime_pipeline != null;
            self.ime_pipeline = null;
            var cycles: u32 = 0;
            self.irq_delay = null;
            // The BIOS handler records the acknowledged sources in the IWRAM
            // flag word that IntrWait polls after the guest clears REG_IF.
            self.bios_irq_ack = self.bus.ie & self.bus.irq_flags;
            self.bus.irq_guest_ack = 0;
            const bios_if = try self.bus.read(u16, exception.bios_flag_word);
            try self.bus.write(u16, exception.bios_flag_word, bios_if | self.bios_irq_ack);
            exception.enterException(self, exception.irq_vector, self.regs[15] +% 4, 0x12, &cycles);
            return cycles;
        }
        // The BIOS interrupt dispatcher is emulated rather than executed: with
        // an HLE BIOS the vector region reads as open bus, so its prologue and
        // epilogue are intercepted here.
        if (self.bus.bios.len == 0 and self.cpsr & 0x3f == 0x12 and (self.regs[15] == exception.irq_vector or self.regs[15] == exception.bios_irq_return)) {
            var cycles: u32 = 0;
            try exception.biosIrqStub(self, self.regs[15], &cycles);
            return cycles;
        }
        if (self.cpsr & 0x20 != 0) return thumb_mod.thumbStep(self);
        return arm_mod.step(self);
    }

    pub fn finishRefill(self: *Core) void {
        self.bus.dma_bus_pending = false;
        self.fetch_overlap = 0;
        self.sequential_fetch = true;
    }

    pub fn exchange(self: *Core, target: u32, cycles: *u32) void {
        const thumb = target & 1 != 0;
        registers.setThumb(self, thumb);
        self.regs[15] = target & (if (thumb) @as(u32, 0xffff_fffe) else @as(u32, 0xffff_fffc));
        self.charge(cycles, 2 + self.bus.waitstates.branch(self.regs[15], !thumb));
        self.finishRefill();
    }

    pub fn tick(self: *Core, count: u32) void {
        exception.sampleIrq(self);
        // The clock edge that raises IF is the first propagation cycle.
        // Split waits only while a timer can assert an unmasked IRQ.
        if (self.irq_delay == null and self.bus.ime & 1 != 0 and
            self.bus.ie & 0x78 != 0 and self.bus.timers.enabledMask() != 0)
        {
            for (0..count) |_| {
                self.bus.tick(1);
                exception.sampleIrq(self);
                if (self.irq_delay) |*remaining| remaining.* -|= 1;
            }
            return;
        }
        if (self.irq_delay) |*remaining| remaining.* -|= count;
        self.bus.tick(count);
        exception.sampleIrq(self);
    }

    /// Internal data beats leave the cartridge available for sequential prefetch.
    pub fn chargeData(self: *Core, cycles: *u32, address: u32, wait: u32) void {
        self.data_accessed = true;
        const cartridge = address >= 0x0800_0000 and address < 0x1000_0000;
        const pc = self.bus.code_addr;
        if (cartridge and self.bus.waitstates.prefetch and self.fetch_overlap != 0 and
            pc >= 0x0800_0000 and pc < 0x0e00_0000)
        {
            // A Game Pak data access waits for an in-flight halfword's final cycle.
            const duty = 1 + self.bus.waitstates.seq(pc, false);
            if (self.fetch_overlap < 8 * duty and self.fetch_overlap % duty == duty - 1) self.charge(cycles, 1);
        }
        if (!self.bus.waitstates.prefetch or cartridge) {
            self.sequential_fetch = false;
            self.fetch_overlap = 0;
        } else if (self.sequential_fetch) {
            self.fetch_overlap +|= wait;
        }
        self.charge(cycles, wait);
    }

    pub fn chargeFetch(self: *Core, cycles: *u32, pc: u32, wait: u32) void {
        const overlap = self.fetch_overlap;
        self.fetch_overlap = 0;
        const streaming = self.sequential_fetch and self.bus.waitstates.prefetch and
            pc >= 0x0800_0000 and pc < 0x0e00_0000;
        // A buffered fetch still consumes its CPU beat, during which the
        // cartridge can work on the following halfword. Keep unused progress
        // up to the eight-halfword capacity of the Game Pak buffer.
        if (streaming) {
            const half_cycles = 1 + self.bus.waitstates.seq(pc, false);
            self.fetch_overlap = @min(overlap, 8 * half_cycles) -| wait;
        }
        self.charge(cycles, if (streaming) wait -| overlap else wait);
    }

    /// Charge cycles to the bus clock and to this instruction.
    pub fn charge(self: *Core, cycles: *u32, wait: u32) void {
        self.tick(wait);
        cycles.* += wait;
        self.runDma(cycles);
    }

    /// A transfer that became due during the charged cycles starts now: its
    /// duration is CPU stall time, and the clock advances through it so timers
    /// and the prefetch unit keep moving.
    pub fn runDma(self: *Core, cycles: *u32) void {
        // The frame loop resumes an overlapping DMA after the CPU data beat.
        const index = self.bus.dma.nextPending() orelse return;
        if (self.bus.dma.channels[index].overlaps_cpu) return;
        const completion = self.bus.dma.runPendingWithCpu(self.bus) catch return;
        if (completion.cycles == 0) {
            self.bus.irq_flags |= completion.irq_mask;
            return;
        }
        self.tick(completion.cycles);
        self.bus.irq_flags |= completion.irq_mask;
        cycles.* += completion.cycles;
    }

    /// A value and the carry the barrel shifter produced with it.
    pub const Load = enum { byte, signed_byte, half, signed_half, word };

    // ARM7TDMI rotates unaligned words and treats an odd LDRSH as LDRSB.
    pub inline fn loadData(self: *Core, address: u32, kind: Load) Error!u32 {
        const actual = if (kind == .signed_half and address & 1 != 0) Load.signed_byte else kind;
        return switch (actual) {
            .byte => try self.bus.read(u8, address),
            .signed_byte => @bitCast(@as(i32, @as(i8, @bitCast(try self.bus.read(u8, address))))),
            .signed_half => @bitCast(@as(i32, @as(i16, @bitCast(try self.bus.readCpuHalf(address))))),
            .half => std.math.rotr(u32, try self.bus.readCpuHalf(address), @as(u5, @intCast((address & 1) * 8))),
            .word => std.math.rotr(u32, try self.bus.read(u32, address), @as(u5, @intCast((address & 3) * 8))),
        };
    }

    // ARM and Thumb block transfers visit words in ascending address order.
    // The first beat in a new bus region cannot continue the previous burst.
    pub fn blockWait(self: *const Core, addr: u32, first: bool) u32 {
        const restart = first or (addr >> 24) != ((addr -% 4) >> 24) or @import("waitstates.zig").Waitstates.startsRomPage(addr & ~@as(u32, 3));
        return if (restart) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
    }

    /// Match the cartridge handoff phase used by Cpu.burstWait. A single
    /// ROM word has no following sequential beat to delay.
    pub fn cartHandoff(self: *Core, cycles: *u32, start: u32, end: u32) void {
        // The crossing burst accounts for the handoff here, not on its first ROM beat.
        self.fetch_overlap = 0;
        if (!self.bus.waitstates.prefetch or start >= bus_mod.rom_base or end <= bus_mod.rom_base + 4) return;
        const internal_words = (bus_mod.rom_base - start) >> 2;
        const short_seq = self.bus.waitstates.raw & 0x10 != 0;
        if ((internal_words & 1 != 0) == short_seq) self.charge(cycles, 1);
    }

    // Multiply internal cycles interrupt the instruction bus unless the
    // cartridge prefetcher can keep the sequential stream active.
    pub fn chargeMultiply(self: *Core, cycles: *u32, count: u32) void {
        if (!self.bus.waitstates.prefetch) self.sequential_fetch = false;
        self.chargeInternal(cycles, count);
    }

    pub fn chargeInternal(self: *Core, cycles: *u32, count: u32) void {
        if (self.bus.waitstates.prefetch and self.sequential_fetch) self.fetch_overlap +|= count;
        self.charge(cycles, count);
    }
};

test {
    _ = @import("cpu/tests.zig");
}
