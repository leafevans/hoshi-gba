// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! ARM7TDMI interpreter. Fetches, data transfers and internal cycles advance the bus in execution order.
const std = @import("std");
const arm_mul = @import("arm_mul.zig");
const irq_mod = @import("irq.zig");
const video_mod = @import("video.zig");
const bus_mod = @import("bus.zig");
const bios_mod = @import("bios.zig");
const Bus = bus_mod.Bus;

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
    banks: [6]Bank = initialBanks(),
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

    const Mode = enum(u5) {
        user = 0x10,
        fiq = 0x11,
        irq = 0x12,
        supervisor = 0x13,
        abort = 0x17,
        undefined_instruction = 0x1b,
        system = 0x1f,

        fn bank(self: Mode) usize {
            return switch (self) {
                .user, .system => 0,
                .fiq => 1,
                .irq => 2,
                .supervisor => 3,
                .abort => 4,
                .undefined_instruction => 5,
            };
        }
    };
    const Bank = struct { sp: u32 = 0, lr: u32 = 0, spsr: u32 = 0 };
    const fiq_mode: u5 = @backingInt(Mode.fiq);
    const undefined_vector: u32 = 0x04;

    fn initialBanks() [6]Bank {
        var banks: [6]Bank = @splat(.{});
        banks[Mode.system.bank()].sp = 0x0300_7f00;
        banks[Mode.irq.bank()].sp = 0x0300_7fa0;
        banks[Mode.supervisor.bank()].sp = 0x0300_7fe0;
        return banks;
    }

    pub fn init(bus: *Bus) Core {
        var core: Core = .{ .bus = bus };
        // The BIOS hands control to the cartridge at 0x08000000 with the
        // system stack already pointing into IWRAM.
        core.regs[15] = 0x0800_0000;
        core.regs[13] = core.banks[Mode.system.bank()].sp;
        return core;
    }

    /// BIOS flag word: registers the acknowledged interrupt sources.
    const bios_flag_word: u32 = 0x0300_7ff8;
    /// Where the guest installs its IRQ handler.
    const bios_irq_handler: u32 = 0x0300_7ffc;
    /// Interrupt vector and the dispatcher's epilogue slot. The real BIOS
    /// prologue runs at 0x128 and sets LR to 0x138 before calling the handler.
    const irq_vector: u32 = 0x0000_0018;
    const bios_irq_return: u32 = 0x0000_0138;
    /// Cycles the HLE dispatcher charges for its prologue and epilogue.
    const bios_entry_cycles: u32 = 17;
    // HLE estimates for unwinding the BIOS wait loops, excluding charged fetches.
    const halt_resume_cycles: u32 = 32 - 3;
    const intr_wait_resume_cycles: u32 = 40;
    const bios_exit_cycles: u32 = 8 + 3;

    /// Read a register as an instruction operand. During ARM execution
    /// `regs[15]` holds `pc + 4`, but the PC register reads `pc + 8`; in
    /// Thumb mode it holds `pc + 2` and reads `pc + 4`.
    fn readReg(self: *const Core, index: u4) u32 {
        if (index == 15) return self.regs[15] +% (if (self.cpsr & 0x20 != 0) @as(u32, 2) else @as(u32, 4));
        const value = self.regs[index];
        // ARM7TDMI briefly drives both banks after a privileged user-bank LDM.
        if (self.user_load_visible) {
            const mode: u5 = @truncate(self.cpsr);
            if (mode == fiq_mode and index >= 8 and index <= 12) return value | self.inactive_high[index - 8];
            if (mode == 0x12 or mode == 0x13) {
                if (index == 13) return value | self.banks[Mode.user.bank()].sp;
                if (index == 14) return value | self.banks[Mode.user.bank()].lr;
            }
        }
        return value;
    }

    /// Execute one instruction and return the cycles it took.
    pub fn step(self: *Core) Error!u32 {
        // A ROM instruction fetch uses the cartridge bus, not the internal
        // data bus. Retire the DMA latch after a data access or an internal fetch.
        self.bus.cpu_dma_sample = null;
        self.data_accessed = false;
        defer if (self.data_accessed or self.bus.code_addr < bus_mod.rom_base) {
            self.bus.dma_bus_pending = false;
        };
        self.bus.data_cycle_paid = true;
        defer self.bus.data_cycle_paid = false;
        self.instruction = null;
        self.user_load_visible = self.user_load_pending;
        self.user_load_pending = false;
        defer self.user_load_visible = false;
        self.sampleIrq();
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
            const bios_if = try self.bus.read(u16, bios_flag_word);
            try self.bus.write(u16, bios_flag_word, bios_if | self.bios_irq_ack);
            self.enterException(irq_vector, self.regs[15] +% 4, 0x12, &cycles);
            return cycles;
        }
        // The BIOS interrupt dispatcher is emulated rather than executed: with
        // an HLE BIOS the vector region reads as open bus, so its prologue and
        // epilogue are intercepted here.
        if (self.bus.bios.len == 0 and self.cpsr & 0x3f == 0x12 and (self.regs[15] == irq_vector or self.regs[15] == bios_irq_return)) {
            var cycles: u32 = 0;
            try self.biosIrqStub(self.regs[15], &cycles);
            return cycles;
        }
        if (self.cpsr & 0x20 != 0) return self.thumbStep();
        const pc = self.regs[15] & 0xffff_fffc;
        var cycles: u32 = 0;
        // A broken instruction stream pays a non-sequential ROM access.
        const fetch_wait = if (!self.sequential_fetch and (pc >> 24) >= 0x08)
            self.bus.waitstates.nonseq(pc, true)
        else
            self.bus.waitstates.seq(pc, true);
        self.chargeFetch(&cycles, pc, fetch_wait);
        const word = try self.bus.read(u32, pc);
        self.bus.code_addr = pc;
        self.bus.code_thumb = false;
        // The pipeline holds the next instruction word; read-only I/O and
        // unmapped reads report it as open bus (GBATEK).
        self.bus.prefetch_word = self.bus.read(u32, pc +% 8) catch self.bus.prefetch_word;
        self.bus.open_bus = @truncate(self.bus.prefetch_word);
        // The pipeline's internal cycle.
        self.charge(&cycles, 1);
        self.regs[15] = pc +% 4;
        self.sequential_fetch = true;
        self.instruction = word;

        const cond: u4 = @truncate(word >> 28);
        if (!self.condition(cond)) return cycles;

        // Halfword transfers, multiplies, and block transfers share the
        // data-processing encoding and are told apart by their fixed bits.
        // Multiplies share the bit pattern of halfword transfers and are told
        // apart by bits 6:5, which are zero for a multiply.
        if (word & 0x0fc0_00f0 == 0x0000_0090) {
            try self.multiply(word, &cycles);
            return cycles;
        }
        if (word & 0x0f80_00f0 == 0x0080_0090) {
            try self.longMultiply(word, &cycles);
            return cycles;
        }
        if (word & 0x0fb0_0ff0 == 0x0100_0090) {
            try self.swap(word, &cycles);
            return cycles;
        }
        if (word & 0x0e00_0000 == 0 and word & 0x90 == 0x90) {
            try self.halfTransfer(word, &cycles);
            return cycles;
        }
        // SWI runs the BIOS service directly; without a BIOS image the vector
        // would fault.
        if (word & 0x0f00_0000 == 0x0f00_0000) {
            try self.biosCall(@truncate(word >> 16), &cycles);
            return cycles;
        }
        // With EmbeddedICE disabled the MRC data bus is undriven. MRC to
        // R15 transfers only NZCV; it does not branch.
        if (word & 0x0f00_0f10 == 0x0e00_0e10) {
            if (word & (1 << 20) != 0) {
                const rd: u4 = @truncate(word >> 12);
                const value = self.bus.prefetch_word;
                if (rd == 15) {
                    const nzcv: u32 = 0xf000_0000;
                    self.cpsr = (self.cpsr & ~nzcv) | (value & nzcv);
                } else self.regs[rd] = value;
                self.chargeInternal(&cycles, 2);
            }
            return cycles;
        }
        // MRS and MSR move between the status registers and the register file.
        if (word & 0x0fbf_0fff == 0x010f_0000) {
            self.mrs(word);
            return cycles;
        }
        if (word & 0x0fb0_fff0 == 0x0120_f000 or word & 0x0fb0_f000 == 0x0320_f000) {
            self.msr(word);
            return cycles;
        }
        if (word & 0x0fff_fff0 == 0x012f_ff30) {
            self.undefinedInstruction(&cycles);
            return cycles;
        }
        if (word & 0x0fff_fff0 == 0x012f_ff10) {
            const rm: u4 = @truncate(word);
            self.exchange(self.readReg(rm), &cycles);
            return cycles;
        }
        switch ((word >> 25) & 0x7) {
            0, 1 => {
                try self.dataProcessing(word);
                if (!self.sequential_fetch) self.charge(&cycles, 2 + self.bus.waitstates.branch(self.regs[15], self.cpsr & 0x20 == 0));
            },
            2, 3 => try self.singleTransfer(word, &cycles),
            4 => try self.blockTransfer(word, &cycles),
            5 => try self.branch(word, &cycles),
            else => self.undefinedInstruction(&cycles),
        }
        return cycles;
    }

    fn exchange(self: *Core, target: u32, cycles: *u32) void {
        const thumb = target & 1 != 0;
        self.setThumb(thumb);
        self.regs[15] = target & (if (thumb) @as(u32, 0xffff_fffe) else @as(u32, 0xffff_fffc));
        self.charge(cycles, 2 + self.bus.waitstates.branch(self.regs[15], !thumb));
        self.fetch_overlap = 0;
        self.sequential_fetch = true;
    }

    fn sampleIrq(self: *Core) void {
        if (self.bus.ime & 1 == 0 or self.bus.ie & self.bus.irq_flags == 0) {
            self.irq_delay = null;
        } else if (self.irq_delay == null) self.irq_delay = 5;
    }

    fn tick(self: *Core, count: u32) void {
        self.sampleIrq();
        // The clock edge that raises IF is the first propagation cycle.
        // Split waits only while a timer can assert an unmasked IRQ.
        if (self.irq_delay == null and self.bus.ime & 1 != 0 and
            self.bus.ie & 0x78 != 0 and self.bus.timers.enabledMask() != 0)
        {
            for (0..count) |_| {
                self.bus.tick(1);
                self.sampleIrq();
                if (self.irq_delay) |*remaining| remaining.* -|= 1;
            }
            return;
        }
        if (self.irq_delay) |*remaining| remaining.* -|= count;
        self.bus.tick(count);
        self.sampleIrq();
    }

    /// Internal data beats leave the cartridge available for sequential prefetch.
    fn chargeData(self: *Core, cycles: *u32, address: u32, wait: u32) void {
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

    fn chargeFetch(self: *Core, cycles: *u32, pc: u32, wait: u32) void {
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
    fn charge(self: *Core, cycles: *u32, wait: u32) void {
        self.tick(wait);
        cycles.* += wait;
        self.runDma(cycles);
    }

    /// A transfer that became due during the charged cycles starts now: its
    /// duration is CPU stall time, and the clock advances through it so timers
    /// and the prefetch unit keep moving.
    fn runDma(self: *Core, cycles: *u32) void {
        // The frame loop resumes an overlapping DMA after the CPU data beat.
        for (&self.bus.dma.channels) |*channel| {
            if (channel.pending) {
                if (channel.overlaps_cpu) return;
                break;
            }
        } else return;
        const completion = self.bus.dma.runPendingWithCpu(self.bus) catch return;
        if (completion.cycles == 0) {
            self.bus.irq_flags |= completion.irq_mask;
            return;
        }
        self.tick(completion.cycles);
        self.bus.irq_flags |= completion.irq_mask;
        cycles.* += completion.cycles;
    }

    fn condition(self: *Core, cond: u4) bool {
        const n = self.cpsr & (1 << 31) != 0;
        const z = self.cpsr & (1 << 30) != 0;
        const c = self.cpsr & (1 << 29) != 0;
        const v = self.cpsr & (1 << 28) != 0;
        return switch (cond) {
            0x0 => z,
            0x1 => !z,
            0x2 => c,
            0x3 => !c,
            0x4 => n,
            0x5 => !n,
            0x6 => v,
            0x7 => !v,
            0x8 => c and !z,
            0x9 => !c or z,
            0xa => n == v,
            0xb => n != v,
            0xc => !z and n == v,
            0xd => z or n != v,
            0xe => true,
            else => false,
        };
    }

    fn setFlags(self: *Core, result: u32, carry: bool, overflow: bool) void {
        var cpsr = self.cpsr & ~@as(u32, 0xf000_0000);
        if (result & 0x8000_0000 != 0) cpsr |= 1 << 31;
        if (result == 0) cpsr |= 1 << 30;
        if (carry) cpsr |= 1 << 29;
        if (overflow) cpsr |= 1 << 28;
        self.cpsr = cpsr;
    }

    /// Set N and Z from a result, leaving C and V alone (Thumb logical ALU).
    fn setNzResult(self: *Core, result: u32) void {
        self.setNZ(result & 0x8000_0000 != 0, result == 0);
    }

    /// Set C from a computed carry, leaving N, Z, and V alone.
    fn setCarry(self: *Core, carry: bool) void {
        self.cpsr = (self.cpsr & ~@as(u32, 0x2000_0000)) | (if (carry) @as(u32, 0x2000_0000) else 0);
    }

    /// Set N and Z from the result and C from the shifter; V is untouched
    /// (ARM logical data processing and the Thumb shifts).
    fn setNzCarry(self: *Core, result: u32, carry: bool) void {
        const v = self.cpsr & 0x1000_0000;
        self.setFlags(result, carry, false);
        self.cpsr = (self.cpsr & ~@as(u32, 0x1000_0000)) | v;
    }

    /// A value and the carry the barrel shifter produced with it.
    const Shifted = struct { value: u32, carry: bool };

    /// Barrel shifter. `by_reg` tells a shift of zero apart: a register-specified
    /// zero leaves the value alone, while an immediate zero means a 32-bit shift.
    fn shift(value: u32, kind: u2, raw_amount: u8, by_reg: bool, carry_in: bool) Shifted {
        var amount: u8 = raw_amount;
        if (!by_reg and amount == 0 and kind != 0) amount = 32;
        switch (kind) {
            0 => { // LSL
                if (amount == 0) return .{ .value = value, .carry = carry_in };
                if (amount < 32) {
                    const n: u5 = @intCast(amount);
                    const below: u5 = @intCast(32 - @as(u32, amount));
                    return .{ .value = value << n, .carry = (value >> below) & 1 != 0 };
                }
                return .{ .value = 0, .carry = if (amount == 32) value & 1 != 0 else false };
            },
            1 => { // LSR
                if (amount == 0) return .{ .value = value, .carry = carry_in };
                if (amount < 32) {
                    const n: u5 = @intCast(amount);
                    const below: u5 = @intCast(amount - 1);
                    return .{ .value = value >> n, .carry = (value >> below) & 1 != 0 };
                }
                return .{ .value = 0, .carry = if (amount == 32) value >> 31 != 0 else false };
            },
            2 => { // ASR
                if (amount == 0) return .{ .value = value, .carry = carry_in };
                const signed: i32 = @bitCast(value);
                if (amount < 32) {
                    const n: u5 = @intCast(amount);
                    const below: u5 = @intCast(amount - 1);
                    return .{ .value = @bitCast(signed >> n), .carry = (value >> below) & 1 != 0 };
                }
                return .{ .value = if (signed < 0) 0xffff_ffff else 0, .carry = signed < 0 };
            },
            else => { // ROR
                if (!by_reg and raw_amount == 0) {
                    // ROR #0 encodes RRX: the carry enters at bit 31.
                    return .{
                        .value = (value >> 1) | (@as(u32, @intFromBool(carry_in)) << 31),
                        .carry = value & 1 != 0,
                    };
                }
                if (amount == 0) return .{ .value = value, .carry = carry_in };
                const rot: u8 = amount & 31;
                if (rot == 0) return .{ .value = value, .carry = value >> 31 != 0 };
                const amount5: u5 = @intCast(rot);
                const rotated = std.math.rotr(u32, value, amount5);
                return .{ .value = rotated, .carry = rotated >> 31 != 0 };
            },
        }
    }

    fn operand2(self: *Core, word: u32, carry_in: bool) Shifted {
        if (word & (1 << 25) != 0) {
            const imm = word & 0xff;
            const rot: u5 = @intCast(((word >> 8) & 0xf) * 2);
            const value = std.math.rotr(u32, imm, rot);
            return .{ .value = value, .carry = if (rot == 0) carry_in else value >> 31 != 0 };
        }
        const rm: u4 = @truncate(word);
        const value = self.readReg(rm);
        if (word & (1 << 4) != 0) {
            // Register-specified shift.
            const rs: u4 = @truncate(word >> 8);
            return shift(if (rm == 15) value +% 4 else value, @truncate(word >> 5), @truncate(self.readReg(rs)), true, carry_in);
        }
        // Immediate shift amount is bits 11:7.
        return shift(value, @truncate(word >> 5), @truncate((word >> 7) & 0x1f), false, carry_in);
    }

    /// MRS: move CPSR or SPSR into a general register.
    fn mrs(self: *Core, word: u32) void {
        const use_spsr = word & (1 << 22) != 0;
        const rd: u4 = @truncate(word >> 12);
        if (rd == 15) return; // Unpredictable; do not branch.
        self.regs[rd] = if (use_spsr) self.spsr else self.cpsr;
    }

    /// MSR: write the fsx/control fields of CPSR or SPSR. The field mask bits
    /// are c = bit 16, x = bit 17, s = bit 18, f = bit 19.
    fn msr(self: *Core, word: u32) void {
        const immediate = word & (1 << 25) != 0;
        const use_spsr = word & (1 << 22) != 0;
        const value: u32 = if (immediate) blk: {
            const rot: u5 = @intCast(((word >> 8) & 0xf) * 2);
            break :blk std.math.rotr(u32, word & 0xff, rot);
        } else self.readReg(@as(u4, @truncate(word)));
        const mode = @as(u5, @truncate(self.cpsr));

        var mask: u32 = 0;
        // The s and x fields are reserved on the ARM7TDMI and stay unchanged.
        if (word & (1 << 19) != 0) mask |= 0xf000_0000; // f
        if (word & (1 << 16) != 0 and mode != 0x10) mask |= 0x0000_00ff; // c

        if (use_spsr) {
            if (mode != 0x10 and mode != 0x1f) {
                self.spsr = (self.spsr & ~mask) | (value & mask);
            }
            return;
        }
        // MSR cannot directly change the T bit on the ARM7TDMI.
        mask &= ~@as(u32, 0x20);
        if (mask == 0) return;
        if (mask & 0xff != 0) {
            const target = @as(u5, @truncate(value));
            if (std.enums.fromInt(Mode, target) != null) {
                self.switchMode(target);
                self.cpsr = (self.cpsr & ~mask) | (value & mask);
            } else {
                // An invalid mode field leaves the mode bits unchanged.
                const kept = self.cpsr & 0x1f;
                self.cpsr = ((self.cpsr & ~mask) | (value & mask) & ~@as(u32, 0x1f)) | kept;
            }
        } else {
            self.cpsr = (self.cpsr & ~mask) | (value & mask);
        }
    }

    fn switchMode(self: *Core, new_mode: u5) void {
        const from = std.enums.fromInt(Mode, @as(u5, @truncate(self.cpsr))) orelse return;
        const to = std.enums.fromInt(Mode, new_mode) orelse return;
        if (from == to) return;
        if (from == .fiq or to == .fiq) std.mem.swap([5]u32, self.regs[8..13], &self.inactive_high);
        if (from.bank() != to.bank()) {
            self.banks[from.bank()] = .{ .sp = self.regs[13], .lr = self.regs[14], .spsr = self.spsr };
            const next = self.banks[to.bank()];
            self.regs[13] = next.sp;
            self.regs[14] = next.lr;
            self.spsr = next.spsr;
        }
        self.cpsr = (self.cpsr & ~@as(u32, 0x1f)) | new_mode;
    }

    fn undefinedInstruction(self: *Core, cycles: *u32) void {
        self.enterException(undefined_vector, self.regs[15], @backingInt(Mode.undefined_instruction), cycles);
    }

    fn dataProcessing(self: *Core, word: u32) Error!void {
        const op: u4 = @truncate(word >> 21);
        const set_flags = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const carry_in = self.cpsr & (1 << 29) != 0;
        const operand = self.operand2(word, carry_in);
        const reg_shift = word & (1 << 25) == 0 and word & (1 << 4) != 0;
        const a = if (reg_shift and rn == 15) self.regs[15] +% 8 else self.readReg(rn);
        const b = operand.value;
        var result: u32 = 0;
        var carry: bool = operand.carry;
        var overflow = false;

        switch (op) {
            0x0 => result = a & b, // AND
            0x1 => result = a ^ b, // EOR
            0x2 => { // SUB
                result = a -% b;
                carry = a >= b;
                overflow = ((a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            },
            0x3 => { // RSB
                result = b -% a;
                carry = b >= a;
                overflow = ((b ^ a) & (b ^ result) & 0x8000_0000) != 0;
            },
            0x4 => { // ADD
                const wide = @as(u64, a) + @as(u64, b);
                result = @truncate(wide);
                carry = wide > 0xffff_ffff;
                overflow = (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            },
            0x5 => { // ADC
                const wide = @as(u64, a) + @as(u64, b) + @as(u64, @intFromBool(carry_in));
                result = @truncate(wide);
                carry = wide > 0xffff_ffff;
                overflow = (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            },
            0x6 => { // SBC
                const borrow: u64 = @intFromBool(!carry_in);
                const wide = @as(u64, a) -% @as(u64, b) -% borrow;
                result = @truncate(wide);
                carry = @as(u64, a) >= @as(u64, b) + borrow;
                overflow = ((a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            },
            0x7 => { // RSC
                const borrow: u64 = @intFromBool(!carry_in);
                const wide = @as(u64, b) -% @as(u64, a) -% borrow;
                result = @truncate(wide);
                carry = @as(u64, b) >= @as(u64, a) + borrow;
                overflow = ((b ^ a) & (b ^ result) & 0x8000_0000) != 0;
            },
            0x8 => { // TST
                result = a & b;
                self.setNzCarry(result, operand.carry);
                self.restoreSpsrForCompare(rd);
                return;
            },
            0x9 => { // TEQ
                result = a ^ b;
                self.setNzCarry(result, operand.carry);
                self.restoreSpsrForCompare(rd);
                return;
            },
            0xa => { // CMP
                result = a -% b;
                carry = a >= b;
                overflow = ((a ^ b) & (a ^ result) & 0x8000_0000) != 0;
                self.setFlags(result, carry, overflow);
                self.restoreSpsrForCompare(rd);
                return;
            },
            0xb => { // CMN
                const wide = @as(u64, a) + @as(u64, b);
                result = @truncate(wide);
                carry = wide > 0xffff_ffff;
                overflow = (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0;
                self.setFlags(result, carry, overflow);
                self.restoreSpsrForCompare(rd);
                return;
            },
            0xc => result = a | b, // ORR
            0xd => result = b, // MOV
            0xe => result = a & ~b, // BIC
            0xf => result = ~b, // MVN
        }
        if (set_flags) switch (op) {
            0x0, 0x1, 0xc, 0xd, 0xe, 0xf => self.setNzCarry(result, operand.carry),
            else => self.setFlags(result, carry, overflow),
        };
        if (op != 0x8 and op != 0x9 and op != 0xa and op != 0xb) {
            if (rd == 15) {
                self.regs[15] = result;
                self.sequential_fetch = false;
                if (set_flags) self.returnFromException();
            } else {
                self.regs[rd] = result;
            }
        }
    }

    fn swap(self: *Core, word: u32, cycles: *u32) Error!void {
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const rm: u4 = @truncate(word);
        if (rn == 15 or rd == 15) return error.UnsupportedInstruction;
        const address = self.readReg(rn);
        const value = if (rm == 15) self.readReg(rm) else self.regs[rm];
        const byte = word & (1 << 22) != 0;
        const beat = 1 + self.bus.waitstates.nonseq(address, !byte);
        self.chargeData(cycles, address, beat);
        const previous: u32 = if (byte) try self.bus.read(u8, address) else std.math.rotr(u32, try self.bus.read(u32, address), @as(u5, @intCast((address & 3) * 8)));
        // SWP owns the bus until the write completes, even if DMA becomes due.
        self.tick(beat);
        cycles.* += beat;
        if (byte) try self.bus.write(u8, address, @truncate(value)) else try self.bus.write(u32, address, value);
        self.regs[rd] = previous;
        self.chargeInternal(cycles, 1);
    }

    fn singleTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
        const reg_offset = word & (1 << 25) != 0;
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const byte_mode = word & (1 << 22) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        // A register offset is shifted immediately; bit 4 is reserved.
        const offset: u32 = if (reg_offset) blk: {
            const value = self.readReg(@as(u4, @truncate(word)));
            const amount: u5 = @truncate(word >> 7);
            const sign = value >> 31 != 0;
            break :blk switch (@as(u2, @truncate(word >> 5))) {
                0 => value << amount,
                1 => if (amount == 0) 0 else value >> amount,
                2 => if (amount == 0) (if (sign) @as(u32, 0xffff_ffff) else 0) else @bitCast(@as(i32, @bitCast(value)) >> amount),
                3 => if (amount == 0)
                    (value >> 1) | (@as(u32, @intFromBool(self.cpsr & (1 << 29) != 0)) << 31)
                else
                    std.math.rotr(u32, value, amount),
            };
        } else word & 0xfff;
        const base = self.readReg(rn);
        const adjusted = if (up) base +% offset else base -% offset;
        const address = if (pre) adjusted else base;
        const wide = !byte_mode;
        self.chargeData(cycles, address, self.bus.waitstates.nonseq(address, wide) + @as(u32, @intFromBool(!load)));
        if (load) {
            const value: u32 = if (byte_mode) try self.bus.read(u8, address) else blk: {
                // Unaligned word loads rotate the aligned word.
                const raw = try self.bus.read(u32, address);
                break :blk std.math.rotr(u32, raw, @as(u5, @intCast((address & 3) * 8)));
            };
            if (!pre or writeback) self.regs[rn] = adjusted;
            self.regs[rd] = value;
            // Loads spend one internal cycle before the value is available.
            self.chargeInternal(cycles, 2);
            // Loading PC branches; the pipeline refills at the target.
            if (rd == 15) self.sequential_fetch = false;
        } else {
            // A stored PC reads as the instruction address plus 12.
            const value = if (rd == 15) self.regs[15] +% 8 else self.regs[rd];
            if (byte_mode) try self.bus.write(u8, address, @truncate(value)) else try self.bus.write(u32, address, value);
            if (!pre or writeback) self.regs[rn] = adjusted;
        }
    }

    fn halfTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const immediate = word & (1 << 22) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const sh: u2 = @truncate(word >> 5);
        const high: u32 = (word >> 4) & 0xf0;
        const offset = if (immediate) high | (word & 0xf) else self.readReg(@as(u4, @truncate(word)));
        const base = self.readReg(rn);
        const adjusted = if (up) base +% offset else base -% offset;
        const address = if (pre) adjusted else base;
        // Sample the load at the beginning of its data beat. Stores commit at the end.
        self.chargeData(cycles, address, self.bus.waitstates.nonseq(address, false) + @as(u32, @intFromBool(!load)));
        if (load) {
            const value: u32 = switch (sh) {
                1 => blk: {
                    const raw: u32 = try self.bus.readCpuHalf(address);
                    break :blk if (address & 1 != 0) std.math.rotr(u32, raw, 8) else raw;
                },
                2 => @bitCast(@as(i32, @as(i8, @bitCast(try self.bus.read(u8, address))))),
                3 => if (address & 1 != 0)
                    @bitCast(@as(i32, @as(i8, @bitCast(try self.bus.read(u8, address)))))
                else
                    @bitCast(@as(i32, @as(i16, @bitCast(try self.bus.readCpuHalf(address))))),
                else => return error.UnsupportedInstruction, // LDRD/STRD are ARMv5TE
            };
            if (!pre or writeback) self.regs[rn] = adjusted;
            self.regs[rd] = value;
            self.chargeInternal(cycles, 2); // data beat and load interlock
            if (rd == 15) self.sequential_fetch = false;
        } else {
            if (sh != 1) return self.undefinedInstruction(cycles);
            const value = if (rd == 15) self.regs[15] +% 8 else self.regs[rd];
            try self.bus.write(u16, address, @truncate(value));
            if (!pre or writeback) self.regs[rn] = adjusted;
        }
    }

    /// Run a BIOS service and return to the caller. Only the services the core
    /// can execute are accepted; anything else is reported instead of guessed.
    fn biosCall(self: *Core, comment: u8, cycles: *u32) Error!void {
        const bus = self.bus;
        const was_in_bios = bus.in_bios_service;
        bus.in_bios_service = true;
        defer bus.in_bios_service = was_in_bios;
        // The HLE service must leave the caller's LR untouched: the real SWI
        // banks it in SVC mode and restores it on return.
        const return_pc = self.regs[15];
        const thumb = self.cpsr & 0x20 != 0;
        // HLE entry and exit include the two caller-region refills. The SWI
        // fetch has already been charged by the ARM or Thumb decoder.
        if (comment >= 0x06 and comment <= 0x0c) {
            const caller = return_pc -% (if (thumb) @as(u32, 2) else 4);
            const waits = &self.bus.waitstates;
            // The decoder already charged one of the 46 service cycles.
            self.charge(cycles, 45 + 2 * waits.nonseq(caller, !thumb) + waits.seq(caller, false));
        }
        switch (comment) {
            0x06, 0x07 => { // Div / DivArm
                const num: i32 = if (comment == 0x07) @bitCast(self.regs[1]) else @bitCast(self.regs[0]);
                const den: i32 = if (comment == 0x07) @bitCast(self.regs[0]) else @bitCast(self.regs[1]);
                const result = bios_mod.div(num, den);
                self.regs[0] = @bitCast(result.quot);
                self.regs[1] = @bitCast(result.rem);
                self.regs[3] = result.magnitude;
                self.charge(cycles, result.cycles);
            },
            0x08 => { // Sqrt
                const result = bios_mod.sqrt(self.regs[0]);
                self.regs[0] = result.value;
                self.charge(cycles, result.cycles);
            },
            0x04, 0x05 => { // IntrWait / VBlankIntrWait
                const discard = if (comment == 0x05) true else self.regs[0] & 1 != 0;
                const mask: u16 = if (comment == 0x05) 1 else @truncate(self.regs[1]);
                if (!try self.biosIntrWait(discard, mask, cycles)) {
                    // Still halted: keep the SWI resident so it re-executes
                    // after the interrupt acknowledges the requested source.
                    self.regs[15] = return_pc -% (if (thumb) @as(u32, 2) else @as(u32, 4));
                    return;
                }
            },
            0x0b, 0x0c => {
                try self.biosCopy(comment == 0x0c, cycles);
                self.charge(cycles, 16);
            },
            0x0d => { // GetBiosChecksum
                self.regs[0] = 0xbaae_187f;
                self.regs[1] = 1;
                self.regs[3] = 0x4000;
                self.charge(cycles, 3);
            },
            0x11, 0x12 => { // LZ77UnComp
                const cursor = try bios_mod.lz77(self.bus, self.regs[0], self.regs[1], comment == 0x12);
                self.regs[0] = cursor.source;
                self.regs[1] = cursor.dest;
            },
            0x14, 0x15 => { // RLUnComp
                const cursor = try bios_mod.rle(self.bus, self.regs[0], self.regs[1], comment == 0x15);
                self.regs[0] = cursor.source;
                self.regs[1] = cursor.dest;
            },
            0x09 => { // ArcTan
                const result = bios_mod.arcTan(@bitCast(self.regs[0]));
                self.regs[0] = @as(u32, @bitCast(@as(i32, result.value)));
                self.regs[1] = @bitCast(result.r1);
                self.regs[3] = @bitCast(result.r3);
                self.charge(cycles, result.cycles -| 3);
            },
            0x0a => { // ArcTan2
                const result = bios_mod.arcTan2(@bitCast(self.regs[0]), @bitCast(self.regs[1]));
                self.regs[0] = result.value;
                if (result.r1) |intermediate| self.regs[1] = @bitCast(intermediate);
                self.regs[3] = 0x170;
                self.charge(cycles, result.cycles);
            },
            0x02, 0x03 => { // Halt / Stop wake on enabled IF even with IME clear.
                if (self.bus.ie & self.bus.irq_flags == 0) {
                    self.regs[15] = return_pc -% (if (thumb) @as(u32, 2) else 4);
                    // Do not poll past a wake edge. The fetch has already elapsed.
                    var wait: u32 = 3;
                    if (self.bus.ie & irq_mod.serial != 0) {
                        if (self.bus.sio.cyclesUntilIrq()) |remaining| wait = @min(wait, remaining);
                        if (self.bus.sio.irq) wait = 0;
                    }
                    if (self.bus.ie & irq_mod.hblank != 0 and self.bus.dispstat & 0x10 != 0) {
                        const phase: u32 = @intCast((self.bus.clock() + self.bus.ticked) % video_mod.cycles_per_line);
                        if (phase <= video_mod.hblank_start) wait = @min(wait, video_mod.hblank_start - phase);
                    }
                    self.charge(cycles, wait);
                    return;
                }
                // The serial HLE round-trip estimate already includes divider
                // startup. Do not bill it twice when waking on serial completion.
                const serial_wake = self.bus.ie & self.bus.irq_flags == irq_mod.serial;
                const startup = if (serial_wake) @import("sio.zig").Sio.startup_after_write else 0;
                self.charge(cycles, halt_resume_cycles - startup);
            },
            else => return error.UnsupportedInstruction,
        }
        if (bus.halt_request and !bus.halt_from_dma and bus.ie & bus.irq_flags != 0) {
            // An enabled request wakes HALTCNT even when IME is masked.
            // Otherwise the frame loop handles the pending timer deadline.
            bus.halt_request = false;
            const immediate_resume_cycles = 45;
            self.charge(cycles, immediate_resume_cycles);
        }
        self.regs[15] = return_pc;
        self.sequential_fetch = comment >= 0x06 and comment <= 0x0c;
        // The service stub's last fetched word stays in the BIOS stream.
        self.bus.bios_prefetch = 0xE3A0_2004;
    }

    // CpuSet and CpuFastSet use the transfer bus, not the CPU prefetch latch.
    fn biosCopy(self: *Core, fast: bool, cycles: *u32) Error!void {
        var src = self.regs[0];
        var dst = self.regs[1];
        const control = self.regs[2];
        const requested = control & 0x1f_ffff;
        if (src < 0x0200_0000 or requested == 0) return;
        const count = if (fast) (requested + 7) & ~@as(u32, 7) else requested;
        const wide = fast or control & (1 << 26) != 0;
        const fill = control & (1 << 24) != 0;
        const stride: u32 = if (wide) 4 else 2;
        var value: u32 = 0;
        for (0..count) |i| {
            const first = i % 8 == 0;
            const waits = &self.bus.waitstates;
            self.charge(cycles, if (first) waits.nonseq(src, wide) else waits.seq(src, wide));
            if (!fill or i == 0) {
                value = if (wide) try self.bus.readDma(u32, src) else if (src & 1 != 0) try self.bus.readDma(u8, src) else try self.bus.readDma(u16, src);
            }
            self.charge(cycles, if (first) waits.nonseq(dst, true) else waits.seq(dst, true));
            if (wide) try self.bus.write(u32, dst, value) else try self.bus.write(u16, dst, @truncate(value));
            if (!fill) src +%= stride;
            dst +%= stride;
            self.charge(cycles, 3);
        }
    }

    /// BIOS IntrWait/VBlankIntrWait. The dispatcher records acknowledged
    /// sources in the IWRAM flag word; the call returns once the requested bits
    /// appear there. Until then the SWI stays resident and the CPU polls it.
    fn biosIntrWait(self: *Core, discard: bool, mask: u16, cycles: *u32) Error!bool {
        var flag = try self.bus.read(u16, bios_flag_word);
        if (!self.intr_waiting) {
            if (discard) {
                flag &= ~mask;
                try self.bus.write(u16, bios_flag_word, flag);
            }
            self.intr_waiting = true;
        }
        self.bus.ime = 1;
        if (flag & mask == 0) {
            // While waiting for a timer, let the next IRQ boundary be sampled
            // after each IWRAM fetch instead of skipping a full poll interval.
            if (self.bus.ie & 0x78 == 0 or self.bus.timers.enabledMask() == 0) self.charge(cycles, 3);
            return false;
        }
        try self.bus.write(u16, bios_flag_word, flag & ~mask);
        self.charge(cycles, 3 + intr_wait_resume_cycles);
        self.intr_waiting = false;
        return true;
    }

    /// Emulated BIOS interrupt dispatcher. With an HLE BIOS the vector region
    /// reads as open bus, so the prologue at 0x18 and the epilogue at 0x138 are
    /// intercepted here instead of executed.
    fn biosIrqStub(self: *Core, pc: u32, cycles: *u32) Error!void {
        if (pc == irq_vector) {
            const saved = [_]u32{ self.regs[0], self.regs[1], self.regs[2], self.regs[3], self.regs[12], self.regs[14] };
            var sp = self.regs[13] -% @as(u32, saved.len * 4);
            self.regs[13] = sp;
            for (saved) |value| {
                try self.bus.write(u32, sp, value);
                sp +%= 4;
            }
            const handler = try self.bus.read(u32, bios_irq_handler);
            // The guest handler sees LR = 0x138 and r0 = 0x04000000.
            self.regs[14] = bios_irq_return;
            self.regs[0] = 0x0400_0000;
            if (handler == 0) {
                self.regs[15] = bios_irq_return;
            } else {
                const thumb = handler & 1 != 0;
                self.setThumb(thumb);
                self.regs[15] = handler & (if (thumb) @as(u32, 0xffff_fffe) else @as(u32, 0xffff_fffc));
            }
            self.sequential_fetch = false;
            self.bus.bios_prefetch = 0xe25e_f004;
            // The unmask path already retired the first dispatcher cycle.
            self.charge(cycles, bios_entry_cycles - @as(u32, @intFromBool(self.irq_from_unmask)));
            return;
        }
        // 0x138: restore the caller's registers, drop the acknowledged sources,
        // and return through the saved SPSR.
        self.bus.irq_flags &= ~(self.bios_irq_ack & ~self.bus.irq_guest_ack);
        self.bios_irq_ack = 0;
        var sp = self.regs[13];
        for ([_]u4{ 0, 1, 2, 3, 12, 14 }) |reg| {
            self.regs[reg] = try self.bus.read(u32, sp);
            sp +%= 4;
        }
        self.regs[13] = sp;
        const ret_pc = self.regs[14] -% 4;
        self.returnFromException();
        self.regs[15] = ret_pc;
        self.sequential_fetch = false;
        self.bus.bios_prefetch = 0xe55e_c002;
        self.charge(cycles, bios_exit_cycles);
    }

    /// Enter an exception: bank the current mode's stack and link registers,
    /// save the status, switch mode with interrupts disabled, and vector.
    fn enterException(self: *Core, vector: u32, return_address: u32, target_mode: u5, cycles: *u32) void {
        const saved = self.cpsr;
        self.switchMode(target_mode);
        self.cpsr |= 0x80;
        self.spsr = saved;
        self.regs[14] = return_address;
        self.regs[15] = vector;
        self.sequential_fetch = false;
        self.setThumb(false);
        self.charge(cycles, 3);
    }

    /// Return from an exception: the saved status restores the mode and flags,
    /// and the target mode's banked registers come back.
    fn returnFromException(self: *Core) void {
        const saved = self.spsr;
        self.switchMode(@truncate(saved));
        self.cpsr = saved;
        self.sequential_fetch = false;
    }

    /// A test/compare encoding with Rd = 15 restores the SPSR without
    /// branching on the ARM7TDMI.
    fn restoreSpsrForCompare(self: *Core, rd: u4) void {
        if (rd != 15) return;
        const mode = @as(u5, @truncate(self.cpsr));
        if (mode == 0x1f or mode == 0x10) return;
        self.returnFromException();
    }

    fn setThumb(self: *Core, thumb: bool) void {
        if (thumb) self.cpsr |= 0x20 else self.cpsr &= ~@as(u32, 0x20);
    }

    /// Thumb execution: a halfword fetch plus the internal cycle, then the
    /// format's accesses.
    fn thumbStep(self: *Core) Error!u32 {
        const pc = self.regs[15] & 0xffff_fffe;
        var cycles: u32 = 0;
        const fetch_wait = if (!self.sequential_fetch and (pc >> 24) >= 0x08)
            self.bus.waitstates.nonseq(pc, false)
        else
            self.bus.waitstates.seq(pc, false);
        self.chargeFetch(&cycles, pc, fetch_wait);
        const op = try self.bus.read(u16, pc);
        self.bus.code_addr = pc;
        self.bus.code_thumb = true;
        self.bus.prefetch_word = self.bus.read(u16, pc +% 4) catch @truncate(self.bus.prefetch_word);
        self.bus.open_bus = @truncate(self.bus.prefetch_word);
        self.charge(&cycles, 1);
        self.regs[15] = pc +% 2;
        self.sequential_fetch = true;
        self.instruction = op;
        try self.thumbExecute(op, &cycles);
        return cycles;
    }

    fn thumbExecute(self: *Core, op: u16, cycles: *u32) Error!void {
        const top5 = op >> 11;
        switch (top5) {
            0b00000, 0b00001, 0b00010 => { // shift by immediate
                const kind: u2 = @truncate(op >> 11);
                const rd: u4 = @truncate(op & 0x7);
                const rs: u4 = @truncate((op >> 3) & 0x7);
                const amount: u5 = @intCast((op >> 6) & 0x1f);
                const shifted = shift(self.regs[rs], kind, amount, false, self.cpsr & (1 << 29) != 0);
                self.regs[rd] = shifted.value;
                self.setNzCarry(shifted.value, shifted.carry);
            },
            0b00011 => { // add/subtract
                const immediate = op & 0x0400 != 0;
                const sub = op & 0x0200 != 0;
                const rd: u4 = @truncate(op & 0x7);
                const rs: u4 = @truncate((op >> 3) & 0x7);
                const operand = if (immediate) @as(u32, (op >> 6) & 0x7) else self.regs[@as(u4, @truncate((op >> 6) & 0x7))];
                const a = self.regs[rs];
                if (sub) {
                    self.regs[rd] = a -% operand;
                    self.setFlags(a -% operand, a >= operand, ((a ^ operand) & (a ^ (a -% operand)) & 0x8000_0000) != 0);
                } else {
                    const wide = @as(u64, a) + @as(u64, operand);
                    self.regs[rd] = @truncate(wide);
                    self.setFlags(@truncate(wide), wide > 0xffff_ffff, (~(a ^ operand) & (a ^ @as(u32, @truncate(wide))) & 0x8000_0000) != 0);
                }
            },
            0b00100, 0b00101, 0b00110, 0b00111 => { // move/compare/add/subtract immediate
                const kind: u2 = @truncate(op >> 11);
                const rd: u4 = @truncate((op >> 8) & 0x7);
                const imm: u32 = op & 0xff;
                switch (kind) {
                    0 => {
                        self.regs[rd] = imm;
                        self.setNzResult(imm);
                    },
                    1 => {
                        const difference = self.regs[rd] -% imm;
                        self.setFlags(difference, self.regs[rd] >= imm, ((self.regs[rd] ^ imm) & (self.regs[rd] ^ difference) & 0x8000_0000) != 0);
                    },
                    2 => {
                        const a = self.regs[rd];
                        const wide = @as(u64, a) + imm;
                        self.regs[rd] = @truncate(wide);
                        self.setFlags(@truncate(wide), wide > 0xffff_ffff, (~(a ^ imm) & (a ^ @as(u32, @truncate(wide))) & 0x8000_0000) != 0);
                    },
                    else => {
                        const a = self.regs[rd];
                        const result = a -% imm;
                        self.regs[rd] = result;
                        self.setFlags(result, a >= imm, ((a ^ imm) & (a ^ result) & 0x8000_0000) != 0);
                    },
                }
            },
            0b01000 => { // ALU operations, or the hi-register group
                if (op & 0xfc00 == 0x4400) {
                    const action: u2 = @truncate(op >> 8);
                    const rs: u4 = (@as(u4, @truncate((op >> 3) & 0x7))) | (@as(u4, @truncate((op >> 6) & 1)) << 3);
                    const rd: u4 = (@as(u4, @truncate(op & 0x7))) | (@as(u4, @truncate((op >> 7) & 1)) << 3);
                    if (action == 3) { // BX
                        // On ARM7TDMI bit 7 is ignored, not a link request.
                        self.exchange(self.readReg(rs), cycles);
                        return;
                    }
                    const a = self.readReg(rd);
                    const b = self.readReg(rs);
                    switch (action) {
                        0 => self.regs[rd] = a +% b,
                        1 => {
                            const difference = a -% b;
                            self.setFlags(difference, a >= b, ((a ^ b) & (a ^ difference) & 0x8000_0000) != 0);
                        },
                        2 => {
                            self.regs[rd] = b;
                            if (rd == 15) {
                                self.sequential_fetch = false;
                                return;
                            }
                        },
                        else => {},
                    }
                    return;
                }
                const subop: u4 = @truncate(op >> 6);
                const rd: u4 = @truncate(op & 0x7);
                const rs: u4 = @truncate((op >> 3) & 0x7);
                const a = self.regs[rd];
                const b = self.regs[rs];
                switch (subop) {
                    0x0 => {
                        self.regs[rd] = a & b;
                        self.setNzResult(self.regs[rd]);
                    },
                    0x1 => {
                        self.regs[rd] = a ^ b;
                        self.setNzResult(self.regs[rd]);
                    },
                    0x2, 0x3, 0x4 => {
                        const shifted = shift(a, @truncate(subop - 2), @truncate(b), true, self.cpsr & (1 << 29) != 0);
                        self.regs[rd] = shifted.value;
                        self.setNzCarry(shifted.value, shifted.carry);
                    },
                    0x5 => { // ADC
                        const carry_in = self.cpsr & (1 << 29) != 0;
                        const wide = @as(u64, a) + @as(u64, b) + @as(u64, @intFromBool(carry_in));
                        const result = @as(u32, @truncate(wide));
                        self.regs[rd] = result;
                        self.setFlags(result, wide > 0xffff_ffff, (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0);
                    },
                    0x6 => { // SBC
                        const borrow: u64 = @intFromBool(self.cpsr & (1 << 29) == 0);
                        const wide = @as(u64, a) -% @as(u64, b) -% borrow;
                        const result = @as(u32, @truncate(wide));
                        self.regs[rd] = result;
                        self.setFlags(result, @as(u64, a) >= @as(u64, b) + borrow, ((a ^ b) & (a ^ result) & 0x8000_0000) != 0);
                    },
                    0x7 => { // ROR
                        // A zero low byte leaves the value and flags alone; a
                        // multiple of 32 rotates by none but sets C from bit 31.
                        const s: u8 = @truncate(b);
                        const s5: u5 = @truncate(s);
                        const rotated = if (s == 0) a else std.math.rotr(u32, a, s5);
                        self.regs[rd] = rotated;
                        self.setNzResult(rotated);
                        if (s != 0) {
                            const carry = if (s5 == 0) a >> 31 != 0 else rotated >> 31 != 0;
                            self.setCarry(carry);
                        }
                    },
                    0x8 => self.setNzResult(a & b), // TST
                    0x9 => { // NEG
                        const negative = 0 -% b;
                        self.regs[rd] = negative;
                        self.setFlags(negative, b == 0, (b & negative & 0x8000_0000) != 0);
                    },
                    0xa => { // CMP
                        const difference = a -% b;
                        self.setFlags(difference, a >= b, ((a ^ b) & (a ^ difference) & 0x8000_0000) != 0);
                    },
                    0xb => { // CMN
                        const wide = @as(u64, a) + @as(u64, b);
                        const result = @as(u32, @truncate(wide));
                        self.setFlags(result, wide > 0xffff_ffff, (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0);
                    },
                    0xc => {
                        self.regs[rd] = a | b;
                        self.setNzResult(self.regs[rd]);
                    },
                    0xd => {
                        self.chargeMultiply(cycles, multiplierCycles(a, true));
                        self.regs[rd] = a *% b;
                        self.setNzResult(self.regs[rd]);
                    },
                    0xe => {
                        self.regs[rd] = a & ~b;
                        self.setNzResult(self.regs[rd]);
                    },
                    else => {
                        self.regs[rd] = ~b;
                        self.setNzResult(self.regs[rd]);
                    },
                }
            },
            0b01001 => { // ldr rd, [pc, #imm]
                const rd: u4 = @truncate((op >> 8) & 0x7);
                const addr = ((self.regs[15] +% 2) & 0xffff_fffc) +% (@as(u32, op & 0xff) * 4);
                self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, true));
                self.regs[rd] = try self.bus.read(u32, addr);
                self.chargeInternal(cycles, 1);
            },
            0b01010, 0b01011 => try self.thumbLoadStoreRegister(op, cycles),
            0b01100, 0b01101, 0b01110, 0b01111 => { // ldr/str immediate
                // 0110 = word (0x6xxx), 0111 = byte (0x7xxx).
                const byte_mode = op & 0x1000 != 0;
                const load = op & 0x0800 != 0;
                const imm5: u32 = (op >> 6) & 0x1f;
                const rb: u4 = @truncate((op >> 3) & 0x7);
                const rd: u4 = @truncate(op & 0x7);
                const addr = self.regs[rb] +% (if (byte_mode) imm5 else imm5 * 4);
                self.chargeData(cycles, addr, self.bus.waitstates.nonseq(addr, !byte_mode) + @as(u32, @intFromBool(!load)));
                if (load) {
                    if (byte_mode) {
                        self.regs[rd] = try self.bus.read(u8, addr);
                    } else {
                        // Unaligned word loads rotate the aligned word.
                        const raw = try self.bus.read(u32, addr);
                        self.regs[rd] = std.math.rotr(u32, raw, @as(u5, @intCast((addr & 3) * 8)));
                    }
                    self.chargeInternal(cycles, 2);
                } else {
                    if (byte_mode) try self.bus.write(u8, addr, @truncate(self.regs[rd])) else try self.bus.write(u32, addr, self.regs[rd]);
                }
            },
            0b10000, 0b10001 => { // ldrh/strh immediate
                const load = op & 0x0800 != 0;
                const imm5: u32 = (op >> 6) & 0x1f;
                const rb: u4 = @truncate((op >> 3) & 0x7);
                const rd: u4 = @truncate(op & 0x7);
                const addr = self.regs[rb] +% (imm5 * 2);
                // Like ARM LDRH, sample at the start of the data beat.
                const wait = self.bus.waitstates.nonseq(addr, false);
                self.chargeData(cycles, addr, wait + @as(u32, @intFromBool(!load)));
                if (load) {
                    const raw: u32 = try self.bus.readCpuHalf(addr);
                    self.regs[rd] = if (addr & 1 != 0) std.math.rotr(u32, raw, 8) else raw;
                    self.chargeInternal(cycles, 2);
                } else {
                    try self.bus.write(u16, addr, @truncate(self.regs[rd]));
                }
            },
            0b10010, 0b10011 => { // ldr/str sp-relative
                const load = op & 0x0800 != 0;
                const rd: u4 = @truncate((op >> 8) & 0x7);
                const addr = self.regs[13] +% (@as(u32, op & 0xff) * 4);
                self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, true));
                if (load) {
                    // Unaligned word loads rotate the aligned word.
                    const raw = try self.bus.read(u32, addr);
                    self.regs[rd] = std.math.rotr(u32, raw, @as(u5, @intCast((addr & 3) * 8)));
                    self.chargeInternal(cycles, 1);
                } else {
                    try self.bus.write(u32, addr, self.regs[rd]);
                }
            },
            0b10100, 0b10101 => { // add rd, pc/sp, #imm
                const use_sp = op & 0x0800 != 0;
                const rd: u4 = @truncate((op >> 8) & 0x7);
                const base = if (use_sp) self.regs[13] else (self.regs[15] +% 2) & 0xffff_fffc;
                self.regs[rd] = base +% (@as(u32, op & 0xff) * 4);
            },
            0b10110, 0b10111 => try self.thumbMisc(op, cycles),
            0b11000, 0b11001 => { // ldmia/stmia
                const load = op & 0x0800 != 0;
                const rb: u4 = @truncate((op >> 8) & 0x7);
                const list: u8 = @truncate(op);
                if (list == 0) {
                    // An empty list transfers PC: LDM loads it as a branch and
                    // STM stores the pipeline PC. Both step the base by 0x40.
                    const addr = self.regs[rb];
                    self.regs[rb] = addr +% 0x40;
                    self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, true));
                    if (load) {
                        const value = try self.bus.read(u32, addr);
                        self.regs[15] = value & 0xffff_fffe;
                        self.sequential_fetch = false;
                    } else {
                        // The stored value is the instruction address plus six;
                        // `regs[15]` is already instruction + 2.
                        try self.bus.write(u32, addr, self.regs[15] +% 4);
                    }
                    return;
                }
                const start = self.regs[rb];
                const final_base = start +% (@as(u32, @popCount(list)) * 4);
                var addr = start;
                const first_reg: u4 = @intCast(@ctz(list));
                var first = true;
                var i: u4 = 0;
                while (i < 8) : (i += 1) {
                    if (list & (@as(u8, 1) << @as(u3, @intCast(i))) == 0) continue;
                    if (!first and addr == bus_mod.rom_base) self.cartHandoff(cycles, start, final_base);
                    const wait = self.blockWait(addr, first);
                    self.chargeData(cycles, addr, 1 + wait);
                    first = false;
                    if (load) {
                        self.regs[i] = try self.bus.read(u32, addr);
                    } else {
                        const value = if (i == rb and i != first_reg) final_base else self.regs[i];
                        try self.bus.write(u32, addr, value);
                    }
                    addr +%= 4;
                }
                if (load) self.chargeInternal(cycles, 1);
                if (!load or list & (@as(u8, 1) << @as(u3, @intCast(rb))) == 0) {
                    self.regs[rb] = final_base;
                }
            },
            0b11010, 0b11011 => try self.thumbConditionalBranch(op, cycles),
            0b11100 => try self.thumbBranch(op, cycles),
            0b11110, 0b11111 => try self.thumbBl(op, cycles),
            else => return error.UnsupportedInstruction,
        }
    }

    fn thumbLoadStoreRegister(self: *Core, op: u16, cycles: *u32) Error!void {
        const rd: u4 = @truncate(op & 0x7);
        const rb: u4 = @truncate((op >> 3) & 0x7);
        const ro: u4 = @truncate((op >> 6) & 0x7);
        const addr = self.regs[rb] +% self.regs[ro];
        if (op & 0x0200 != 0) {
            // The halfword and sign-extended forms: bits 11:10 select.
            const kind: u2 = @truncate(op >> 10);
            self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, false));
            switch (kind) {
                0 => try self.bus.write(u16, addr, @truncate(self.regs[rd])), // STRH
                1 => self.regs[rd] = @bitCast(@as(i32, @as(i8, @bitCast(try self.bus.read(u8, addr))))), // LDRSB
                2 => { // LDRH
                    const raw: u32 = try self.bus.readCpuHalf(addr);
                    self.regs[rd] = if (addr & 1 != 0) std.math.rotr(u32, raw, 8) else raw;
                },
                else => self.regs[rd] = if (addr & 1 != 0) // LDRSH
                    @bitCast(@as(i32, @as(i8, @bitCast(try self.bus.read(u8, addr)))))
                else
                    @bitCast(@as(i32, @as(i16, @bitCast(try self.bus.readCpuHalf(addr))))),
            }
            if (kind != 0) self.chargeInternal(cycles, 1);
            return;
        }
        const load = op & (1 << 11) != 0;
        const byte_mode = op & (1 << 10) != 0;
        self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, !byte_mode));
        if (load) {
            if (byte_mode) {
                self.regs[rd] = try self.bus.read(u8, addr);
            } else {
                // Unaligned word loads rotate the aligned word.
                const raw = try self.bus.read(u32, addr);
                self.regs[rd] = std.math.rotr(u32, raw, @as(u5, @intCast((addr & 3) * 8)));
            }
            self.chargeInternal(cycles, 1);
        } else {
            if (byte_mode) try self.bus.write(u8, addr, @truncate(self.regs[rd])) else try self.bus.write(u32, addr, self.regs[rd]);
        }
    }

    // ARM and Thumb block transfers visit words in ascending address order.
    // The first beat in a new bus region cannot continue the previous burst.
    fn blockWait(self: *const Core, addr: u32, first: bool) u32 {
        const restart = first or (addr >> 24) != ((addr -% 4) >> 24);
        return if (restart) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
    }

    /// Match the cartridge handoff phase used by Cpu.burstWait. A single
    /// ROM word has no following sequential beat to delay.
    fn cartHandoff(self: *Core, cycles: *u32, start: u32, end: u32) void {
        // The crossing burst accounts for the handoff here, not on its first ROM beat.
        self.fetch_overlap = 0;
        if (!self.bus.waitstates.prefetch or start >= bus_mod.rom_base or end <= bus_mod.rom_base + 4) return;
        const internal_words = (bus_mod.rom_base - start) >> 2;
        const short_seq = self.bus.waitstates.raw & 0x10 != 0;
        if ((internal_words & 1 != 0) == short_seq) self.charge(cycles, 1);
    }

    fn thumbMisc(self: *Core, op: u16, cycles: *u32) Error!void {
        if (op & 0xff00 == 0xb000) { // add/sub sp, #imm
            const amount: u32 = @as(u32, op & 0x7f) * 4;
            if (op & 0x80 != 0) {
                self.regs[13] -%= amount;
            } else {
                self.regs[13] +%= amount;
            }
            return;
        }
        if (op & 0xfe00 == 0xb400) { // push
            const list: u8 = @truncate(op);
            const lr = op & 0x0100 != 0;
            const count: u32 = @popCount(list) + @as(u32, @intFromBool(lr));
            if (count == 0) {
                // Empty STMDB stores the pipeline PC but writes back sixteen words.
                self.regs[13] -%= 16 * @sizeOf(u32);
                const sp = self.regs[13];
                self.chargeData(cycles, sp, 1 + self.bus.waitstates.nonseq(sp, true));
                try self.bus.write(u32, sp, self.regs[15] +% 4);
                return;
            }
            var addr = self.regs[13] -% (count * 4);
            self.regs[13] = addr;
            var first = true;
            var i: u4 = 0;
            while (i < 8) : (i += 1) {
                if (list & (@as(u8, 1) << @as(u3, @intCast(i))) == 0) continue;
                const wait = self.blockWait(addr, first);
                self.chargeData(cycles, addr, 1 + wait);
                first = false;
                try self.bus.write(u32, addr, self.regs[i]);
                addr +%= 4;
            }
            if (lr) {
                const wait = self.blockWait(addr, first);
                self.chargeData(cycles, addr, 1 + wait);
                try self.bus.write(u32, addr, self.regs[14]);
            }
            return;
        }
        if (op & 0xfe00 == 0xbc00) { // pop
            const list: u8 = @truncate(op);
            const pc_bit = op & 0x0100 != 0;
            const count: u32 = @popCount(list) + @as(u32, @intFromBool(pc_bit));
            var addr = self.regs[13];
            var first = true;
            var i: u4 = 0;
            while (i < 8) : (i += 1) {
                if (list & (@as(u8, 1) << @as(u3, @intCast(i))) == 0) continue;
                const wait = self.blockWait(addr, first);
                self.chargeData(cycles, addr, 1 + wait);
                first = false;
                self.regs[i] = try self.bus.read(u32, addr);
                addr +%= 4;
            }
            if (pc_bit) {
                const wait = self.blockWait(addr, first);
                self.chargeData(cycles, addr, 1 + wait);
                const target = try self.bus.read(u32, addr);
                // ARMv4T POP loads PC without interworking.
                self.regs[15] = target & 0xffff_fffe;
                self.chargeInternal(cycles, 1);
                self.sequential_fetch = false;
            }
            self.regs[13] = self.regs[13] +% (count * 4);
            return;
        }
        return error.UnsupportedInstruction;
    }

    fn thumbBranch(self: *Core, op: u16, cycles: *u32) Error!void {
        const raw: i11 = @bitCast(@as(u11, @truncate(op)));
        // Thumb PC reads as `instruction + 4`; `regs[15]` is `instruction + 2`.
        const target = self.regs[15] +% 2 +% @as(u32, @bitCast(@as(i32, raw) * 2));
        self.charge(cycles, 2 + self.bus.waitstates.branch(target, false));
        self.regs[15] = target;
        self.fetch_overlap = 0;
        self.sequential_fetch = true;
    }

    fn thumbConditionalBranch(self: *Core, op: u16, cycles: *u32) Error!void {
        const cond: u4 = @truncate((op >> 8) & 0xf);
        if (cond == 0xf) {
            try self.biosCall(@truncate(op & 0xff), cycles);
            return;
        }
        if (!self.condition(cond)) return;
        const raw: i8 = @bitCast(@as(u8, @truncate(op)));
        const target = self.regs[15] +% 2 +% @as(u32, @bitCast(@as(i32, raw) * 2));
        self.charge(cycles, 2 + self.bus.waitstates.branch(target, false));
        self.regs[15] = target;
        self.fetch_overlap = 0;
        self.sequential_fetch = true;
    }

    fn thumbBl(self: *Core, op: u16, cycles: *u32) Error!void {
        if (op & 0x0800 == 0) {
            // First half: LR receives the high offset applied to the PC.
            var high: i32 = @intCast(op & 0x7ff);
            if (high & 0x400 != 0) high -= 0x800;
            // The PC reads as `first half + 4`; `regs[15]` is already past the
            // first half, so the remaining two bytes are added here.
            self.regs[14] = self.regs[15] +% 2 +% @as(u32, @bitCast(high << 12));
            return;
        }
        const low: u32 = @as(u32, op & 0x7ff) << 1;
        const target = self.regs[14] +% low;
        // The link register points just past the pair; `regs[15]` already is.
        self.regs[14] = self.regs[15] | 1;
        self.charge(cycles, 2 + self.bus.waitstates.branch(target, false));
        self.regs[15] = target;
        self.sequential_fetch = false;
    }

    /// Block transfer: the first unit pays its region's non-sequential time and
    /// each following unit the sequential time; a load adds the internal cycle
    /// after the last unit.
    fn blockTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const psr_user = word & (1 << 22) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const list: u16 = @truncate(word);
        const empty = list == 0;
        const count: u32 = if (empty) 16 else @popCount(list);
        const base = self.readReg(rn);
        const total = count * 4;
        const final_base = if (up) base +% total else base -% total;
        var addr: u32 = if (up)
            (if (pre) base +% 4 else base)
        else
            (if (pre) final_base else final_base +% 4);

        // LDM^/STM^ read the user bank when they do not return from an
        // exception; a load that writes PC IS the exception return.
        const user_bank = psr_user and (!load or (list & (1 << 15) == 0));
        const saved_mode = @as(u5, @truncate(self.cpsr));
        if (user_bank and saved_mode != 0x10 and saved_mode != 0x1f) {
            self.user_load_pending = load and !empty;
            self.switchMode(0x10);
        }
        defer if (user_bank and @as(u5, @truncate(self.cpsr)) != saved_mode) {
            self.switchMode(saved_mode);
        };

        if (empty) {
            // An empty list transfers PC like a single word branch.
            self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, true));
            if (load) {
                self.regs[15] = (try self.bus.read(u32, addr)) & 0xffff_fffc;
                self.sequential_fetch = false;
                self.charge(cycles, 2);
            } else {
                try self.bus.write(u32, addr, self.regs[15] +% 8);
                self.sequential_fetch = false;
            }
            if (writeback) self.regs[rn] = final_base;
            return;
        }

        const start = addr;
        const burst_end = start +% total;
        const first_reg: u4 = @intCast(@ctz(list));
        var first = true;
        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const bit = @as(u16, 1) << @as(u4, @intCast(i));
            if (list & bit == 0) continue;
            const register: u4 = @intCast(i);
            if (!first and addr == bus_mod.rom_base) self.cartHandoff(cycles, start, burst_end);
            const wait = self.blockWait(addr, first);
            self.chargeData(cycles, addr, 1 + wait);
            first = false;
            if (load) {
                self.regs[register] = try self.bus.read(u32, addr);
            } else {
                const value = if (register == rn and writeback and register != first_reg)
                    final_base
                else if (register == 15)
                    self.regs[15] +% 8
                else
                    self.regs[register];
                try self.bus.write(u32, addr, value);
            }
            addr +%= 4;
        }
        if (load) self.chargeInternal(cycles, 1);
        if (writeback and (!load or (list & (@as(u16, 1) << rn) == 0))) {
            self.regs[rn] = final_base;
        }

        if (load and (list & (1 << 15) != 0)) {
            if (psr_user and saved_mode != 0x10 and saved_mode != 0x1f) {
                self.returnFromException();
            }
            // LDM^ restores the instruction set before fetching the return target.
            const thumb = self.cpsr & 0x20 != 0;
            self.regs[15] &= if (thumb) @as(u32, 0xffff_fffe) else @as(u32, 0xffff_fffc);
            self.charge(cycles, 2 + self.bus.waitstates.branch(self.regs[15], !thumb));
            self.fetch_overlap = 0;
            self.sequential_fetch = true;
        }
    }

    /// Cycles a multiply spends on its multiplier operand: one internal cycle
    /// per significant byte, plus the accumulate and long-result cycles.
    fn multiplierCycles(value: u32, signed: bool) u32 {
        // Short and signed-long products terminate on either zero or sign extension.
        const significant = if (signed) @min(value, ~value) else value;
        if (significant <= 0xff) return 1;
        if (significant <= 0xffff) return 2;
        if (significant <= 0xffffff) return 3;
        return 4;
    }

    // Multiply internal cycles interrupt the instruction bus unless the
    // cartridge prefetcher can keep the sequential stream active.
    fn chargeMultiply(self: *Core, cycles: *u32, count: u32) void {
        if (!self.bus.waitstates.prefetch) self.sequential_fetch = false;
        self.chargeInternal(cycles, count);
    }

    fn chargeInternal(self: *Core, cycles: *u32, count: u32) void {
        if (self.bus.waitstates.prefetch and self.sequential_fetch) self.fetch_overlap +|= count;
        self.charge(cycles, count);
    }

    fn multiply(self: *Core, word: u32, cycles: *u32) Error!void {
        const accumulate = word & (1 << 21) != 0;
        const set_flags = word & (1 << 20) != 0;
        const rd: u4 = @truncate(word >> 16);
        const rn: u4 = @truncate(word >> 12);
        const rs: u4 = @truncate(word >> 8);
        const rm: u4 = @truncate(word);
        const multiplier = self.readReg(rs);
        // The flag behaviour (including the C carry-out) follows the hardware
        // multiplier model the aggregate core uses.
        const product = if (accumulate)
            arm_mul.mla(self.readReg(rm), multiplier, self.readReg(rn))
        else
            arm_mul.mul(self.readReg(rm), multiplier);
        self.regs[rd] = @truncate(product.value);
        if (set_flags) {
            self.setNzResult(self.regs[rd]);
            self.setCarry(product.carry);
        }
        self.chargeMultiply(cycles, multiplierCycles(multiplier, true) + @as(u32, @intFromBool(accumulate)));
    }

    fn longMultiply(self: *Core, word: u32, cycles: *u32) Error!void {
        const signed = word & (1 << 22) != 0;
        const accumulate = word & (1 << 21) != 0;
        const set_flags = word & (1 << 20) != 0;
        const hi: u4 = @truncate(word >> 16);
        const lo: u4 = @truncate(word >> 12);
        const rs: u4 = @truncate(word >> 8);
        const rm: u4 = @truncate(word);
        const m_val = self.readReg(rm);
        const s_val = self.readReg(rs);
        const acc_lo = self.regs[lo];
        const acc_hi = self.regs[hi];
        const product = if (accumulate)
            (if (signed) arm_mul.smlal(acc_lo, acc_hi, m_val, s_val) else arm_mul.umlal(acc_lo, acc_hi, m_val, s_val))
        else if (signed)
            arm_mul.smull(m_val, s_val)
        else
            arm_mul.umull(m_val, s_val);
        self.regs[lo] = @truncate(product.value);
        self.regs[hi] = @truncate(product.value >> 32);
        if (set_flags) {
            self.setNZ(product.value >> 63 != 0, product.value == 0);
            self.setCarry(product.carry);
        }
        self.chargeMultiply(cycles, multiplierCycles(s_val, signed) + 1 + @as(u32, @intFromBool(accumulate)));
    }

    fn setNZ(self: *Core, negative: bool, zero: bool) void {
        self.cpsr = (self.cpsr & ~@as(u32, 0xc000_0000)) |
            (if (negative) @as(u32, 1) << 31 else 0) |
            (if (zero) @as(u32, 1) << 30 else 0);
    }

    fn branch(self: *Core, word: u32, cycles: *u32) Error!void {
        const link = word & (1 << 24) != 0;
        const offset: i32 = @as(i32, @bitCast(word << 8)) >> 6;
        if (link) self.regs[14] = self.regs[15];
        // The PC reads as `pc + 8`, and `regs[15]` is already `pc + 4`.
        const target = self.regs[15] +% 4 +% @as(u32, @bitCast(offset));
        const refill = self.bus.waitstates.branch(target, true);
        self.charge(cycles, 2 + refill);
        self.regs[15] = target;
        self.fetch_overlap = 0;
        self.sequential_fetch = true;
    }
};

test "ROM ALU fetch leaves the DMA value for the next data access" {
    const rom = [_]u8{
        0x00, 0x00, 0xa0, 0xe1, // nop
        0x00, 0x00, 0x91, 0xe5, // ldr r0, [r1]
    };
    var bus: Bus = .{ .rom = &rom, .dma_bus_pending = true, .dma_bus = 0x1234_abcd };
    var core = Core.init(&bus);
    core.regs[1] = 0x1000_0000;
    _ = try core.step();
    try std.testing.expect(bus.dma_bus_pending);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_abcd), core.regs[0]);
    try std.testing.expect(!bus.dma_bus_pending);
}

test "taken Thumb BNE refills once and drops fallthrough prefetch" {
    const rom = [_]u8{ 0, 0xd1, 0, 0, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.setThumb(true);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(bus.waitstates.seq(0x0800_0004, false) + 1, try core.step());
}

test "CP14 reads the ARM prefetch slot and MRC to PC transfers only NZCV" {
    const rom = [_]u8{
        0x10, 0x0e, 0x10, 0xee, // mrc p14, 0, r0, c0, c0, 0
        0x10, 0xfe, 0x11, 0xee, // mrc p14, 0, pc, c1, c0, 0
        0x10, 0x0e, 0x00, 0xee, // mcr p14, 0, r0, c0, c0, 0
        0x00, 0x00, 0xa0, 0x81, // prefetched NZCV = N
        0x00, 0x0e, 0x00, 0xee, // cdp p14
        0x10, 0x0f, 0x10, 0xee, // mrc p15
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xee00_0e10), core.regs[0]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x8000_001f), core.cpsr);
    try std.testing.expectEqual(bus_mod.rom_base + 8, core.regs[15]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xee00_0e10), core.regs[0]);
    _ = try core.step();
    for ([_]u32{ 16, 20 }) |offset| {
        core.regs[15] = bus_mod.rom_base + offset;
        _ = try core.step();
        try std.testing.expectEqual(Core.undefined_vector, core.regs[15]);
        try std.testing.expectEqual(bus_mod.rom_base + offset + 4, core.regs[14]);
    }
}

test "ARM SWP rotates the read and SWPB exchanges only the addressed byte" {
    const rom = [_]u8{ 0x90, 0x00, 0x01, 0xe1, 0x90, 0x20, 0x41, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 0x1122_3344;
    core.regs[1] = 0x0300_0001;
    try bus.write(u32, 0x0300_0000, 0xaabb_ccdd);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xddaa_bbcc), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0300_0000));
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x33), core.regs[2]);
    try std.testing.expectEqual(@as(u32, 0x1122_cc44), try bus.read(u32, 0x0300_0000));
}

test "DMA open bus expires after the first resumed load" {
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xe5, // ldr r0, [r1]
        0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
        0x00, 0x00, 0xa0, 0xe1,
        0x78, 0x56, 0x34, 0x12,
    };
    var bus: Bus = .{ .rom = &rom, .dma_bus_pending = true, .dma_bus = 0xdead_beef };
    var core = Core.init(&bus);
    core.regs[1] = 0x0000_4000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xdead_beef), core.regs[0]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), core.regs[2]);
}

test "ARM branch refill pays the non-sequential ROM access just once" {
    const rom = [_]u8{ 0, 0, 0, 0xea, 0, 0, 0, 0, 0, 0, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    const target: u32 = 0x0800_0008;
    const n = bus.waitstates.nonseq(target, true);
    const seq = bus.waitstates.seq(target, true);
    try std.testing.expectEqual(3 + n + n + seq, try core.step());
    try std.testing.expectEqual(target, core.regs[15]);
    try std.testing.expectEqual(1 + seq, try core.step());
}

test "a taken branch discards prefetched fallthrough cycles" {
    const rom = [_]u8{ 0, 0xe0, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    bus.waitstates.adjust(0x4010);
    var core = Core.init(&bus);
    core.setThumb(true);
    core.sequential_fetch = true;
    core.fetch_overlap = 6;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0), core.fetch_overlap);
    try std.testing.expectEqual(1 + bus.waitstates.seq(0x0800_0004, false), try core.step());
}

test "ROM data waits for the last prefetch beat after a Thumb load" {
    const rom = [_]u8{ 0x08, 0x68, 0x13, 0x68, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    for ([_]u16{ 0x4000, 0x4010 }) |cnt| {
        bus.waitstates.adjust(cnt);
        var core = Core.init(&bus);
        core.setThumb(true);
        core.regs[1] = 0x0300_0000;
        core.regs[2] = 0x0800_0000;
        _ = try core.step();
        const penalty: u32 = if (cnt == 0x4010) 1 else 0;
        try std.testing.expectEqual(3 + bus.waitstates.nonseq(core.regs[2], true) + penalty, try core.step());
        try std.testing.expectEqual(@as(u32, 0x6813_6808), core.regs[3]);
        try std.testing.expectEqual(@as(u32, 0), core.fetch_overlap);
    }
}

test "Thumb prefetch keeps the remaining halfword after an internal load" {
    const rom = [_]u8{ 0x08, 0x68, 0xc0, 0x46, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    bus.waitstates.adjust(0x4010);
    var core = Core.init(&bus);
    core.setThumb(true);
    core.regs[1] = 0x0300_0000;
    _ = try core.step(); // ldr r0, [r1]
    try std.testing.expectEqual(@as(u32, 1), try core.step());
    try std.testing.expectEqual(@as(u32, 1), try core.step());
    try std.testing.expectEqual(@as(u32, 2), try core.step());
}

test "internal data access breaks ROM sequencing only without prefetch" {
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xe5, // ldr r0, [r1]
        0x00, 0x00, 0xa0, 0xe1, // nop
        0x00, 0x00, 0xa0, 0xe1, // nop
    };
    var bus: Bus = .{ .rom = &rom };
    for ([_]u16{ 0, 0x4000 }) |cnt| {
        bus.waitstates.adjust(cnt);
        var core = Core.init(&bus);
        core.regs[1] = 0x0300_0000;
        _ = try core.step();
        const next = if (cnt == 0) bus.waitstates.nonseq(0x0800_0004, true) else bus.waitstates.seq(0x0800_0004, true) - 2;
        try std.testing.expectEqual(next + 1, try core.step());
        try std.testing.expectEqual(bus.waitstates.seq(0x0800_0008, true) + 1, try core.step());
    }
}

test "ARM and Thumb register ROR distinguish zero and multiples of 32" {
    const cases = [_]struct { amount: u32, result: u32, carry: bool }{
        .{ .amount = 0, .result = 0x8000_0001, .carry = false },
        .{ .amount = 32, .result = 0x8000_0001, .carry = true },
        .{ .amount = 33, .result = 0xc000_0000, .carry = true },
        .{ .amount = 256, .result = 0x8000_0001, .carry = false },
    };
    const arm = [_]u8{ 0x71, 0x12, 0xb0, 0xe1 }; // movs r1, r1, ror r2
    const thumb = [_]u8{ 0xd1, 0x41 }; // rors r1, r2
    var bus: Bus = .{ .rom = &arm };
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        for (cases) |case| {
            var cpu = Core.init(&bus);
            cpu.setThumb(is_thumb);
            cpu.setCarry(false);
            cpu.cpsr |= 1 << 28;
            cpu.regs[1] = 0x8000_0001;
            cpu.regs[2] = case.amount;
            _ = try cpu.step();
            try std.testing.expectEqual(case.result, cpu.regs[1]);
            try std.testing.expectEqual(case.carry, (cpu.cpsr & (1 << 29) != 0));
            try std.testing.expect((cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0) and (cpu.cpsr & (1 << 28) != 0));
        }
    }
}

test "ARM and Thumb ADC and SBC distinguish carry from signed overflow" {
    const arm = [_]u8{ 0x01, 0x00, 0xb0, 0xe0, 0x01, 0x00, 0xd0, 0xe0 }; // adcs; sbcs r0, r0, r1
    const thumb = [_]u8{ 0x48, 0x41, 0x88, 0x41 }; // adcs; sbcs r0, r1
    var bus: Bus = .{ .rom = &arm };
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        var cpu = Core.init(&bus);
        cpu.setThumb(is_thumb);
        cpu.setCarry(true);
        cpu.regs[0] = 0x7fff_ffff;
        _ = try cpu.step();
        try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs[0]);
        try std.testing.expect((cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0) and !(cpu.cpsr & (1 << 29) != 0) and (cpu.cpsr & (1 << 28) != 0));
        _ = try cpu.step();
        try std.testing.expectEqual(@as(u32, 0x7fff_ffff), cpu.regs[0]);
        try std.testing.expect(!(cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0) and (cpu.cpsr & (1 << 29) != 0) and (cpu.cpsr & (1 << 28) != 0));
    }
}

test "ARM and Thumb odd-address halfword loads rotate or sign-extend" {
    // ldrh r0, [r1, r2]; ldrsh r3, [r1, r2]
    const arm = [_]u8{ 0xb2, 0x00, 0x91, 0xe1, 0xf2, 0x30, 0x91, 0xe1 };
    const thumb = [_]u8{ 0x88, 0x5a, 0x8b, 0x5e };
    const base = 0x0300_0000;
    var bus: Bus = .{ .rom = &arm };
    try bus.write(u16, base, 0x80a5);
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        var cpu = Core.init(&bus);
        cpu.setThumb(is_thumb);
        cpu.regs[1] = base;
        cpu.regs[2] = 1;
        _ = try cpu.step();
        _ = try cpu.step();
        try std.testing.expectEqual(@as(u32, 0xa500_0080), cpu.regs[0]);
        try std.testing.expectEqual(@as(u32, 0xffff_ff80), cpu.regs[3]);
    }
}

test "ARM mode switching preserves banked SP, LR, and SPSR" {
    var bus: Bus = .{ .rom = &.{} };
    var cpu = Core.init(&bus);
    cpu.regs[14] = 0x1234_5678;
    cpu.switchMode(0x12);
    try std.testing.expectEqual(@as(u32, 0x0300_7fa0), cpu.regs[13]);
    cpu.regs[14] = 0xaaaa_bbbb;
    cpu.spsr = 0x6000_001f;
    cpu.switchMode(0x1f);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), cpu.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs[14]);
    cpu.switchMode(0x12);
    try std.testing.expectEqual(@as(u32, 0xaaaa_bbbb), cpu.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x6000_001f), cpu.spsr);
}

test "ARM compare with Rd equal to PC restores SPSR without branching" {
    const rom = [_]u8{ 0x00, 0xf0, 0x5f, 0xe1 }; // CMP PC, R0 with Rd bits set.
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[8] = 32;
    cpu.switchMode(Core.fiq_mode);
    cpu.regs[8] = 64;
    cpu.spsr = 0x1f;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x1f), cpu.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 32), cpu.regs[8]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try std.testing.expect(!(cpu.cpsr & (1 << 30) != 0));
}

test "CpuSet copies and fills, CpuFastSet rounds to eight words" {
    var bus: Bus = .{ .rom = &.{} };
    var cycles: u32 = 0;
    var cpu = Core.init(&bus);
    cpu.setThumb(true);

    try bus.write(u16, 0x0200_0000, 0xbeef);
    try bus.write(u16, 0x0200_0002, 0xcafe);
    cpu.regs[0] = 0x0200_0000;
    cpu.regs[1] = 0x0200_0010;
    cpu.regs[2] = 2; // two halfwords, copy
    try cpu.biosCopy(false, &cycles);
    try std.testing.expectEqual(@as(u16, 0xbeef), try bus.read(u16, 0x0200_0010));
    try std.testing.expectEqual(@as(u16, 0xcafe), try bus.read(u16, 0x0200_0012));

    try bus.write(u16, 0x0200_0004, 0x5678);
    cpu.regs[0] = 0x0200_0004;
    cpu.regs[1] = 0x0200_0020;
    cpu.regs[2] = (1 << 24) | 1; // one halfword, fill
    try cpu.biosCopy(false, &cycles);
    try std.testing.expectEqual(@as(u16, 0x5678), try bus.read(u16, 0x0200_0020));

    // Bit 26 selects 32-bit units.
    try bus.write(u32, 0x0200_0030, 0x1122_3344);
    cpu.regs[0] = 0x0200_0030;
    cpu.regs[1] = 0x0200_0034;
    cpu.regs[2] = (1 << 26) | 1;
    try cpu.biosCopy(false, &cycles);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0200_0034));

    // A 16-bit set from an odd source reports the high byte of each halfword.
    try bus.write(u32, 0x0200_0050, 0xcafe_babe);
    cpu.regs[0] = 0x0200_0051;
    cpu.regs[1] = 0x0200_0060;
    cpu.regs[2] = 2;
    try cpu.biosCopy(false, &cycles);
    try std.testing.expectEqual(@as(u16, 0x00ba), try bus.read(u16, 0x0200_0060));
    try std.testing.expectEqual(@as(u16, 0x00ca), try bus.read(u16, 0x0200_0062));

    try bus.write(u32, 0x0200_0040, 0x1111_2222);
    cpu.regs[0] = 0x0200_0040;
    cpu.regs[1] = 0x0200_0080;
    cpu.regs[2] = 1; // rounds up to eight words
    try cpu.biosCopy(true, &cycles);
    try std.testing.expectEqual(@as(u32, 0x1111_2222), try bus.read(u32, 0x0200_0080));
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0084));

    cpu.regs[0] = 0x0200_0040;
    cpu.regs[1] = 0x0200_00a0;
    cpu.regs[2] = (1 << 24) | 1;
    try cpu.biosCopy(true, &cycles);
    for (0..8) |i| {
        try std.testing.expectEqual(@as(u32, 0x1111_2222), try bus.read(u32, 0x0200_00a0 + @as(u32, @intCast(i)) * 4));
    }
}

test "Thumb BX ignores the reserved high bit and preserves LR" {
    const rom = [_]u8{ 0x80, 0x47 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.setThumb(true);
    cpu.regs[0] = bus_mod.rom_base + 4;
    cpu.regs[14] = 0x1234;
    _ = try cpu.step();
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs[14]);
    try std.testing.expectEqual(@as(u32, @backingInt(Core.Mode.system)), cpu.cpsr);
}

test "a coprocessor instruction raises the undefined exception" {
    const rom = [_]u8{ 0x10, 0x0f, 0x10, 0xee }; // mrc p15, 0, r0, c0, c0, 0
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x1b), cpu.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[14]);
}

test "an ARMv5 doubleword store raises the undefined exception" {
    const rom = [_]u8{ 0xf0, 0x20, 0xcb, 0xe1 }; // strd r2, [r11], an ARMv5TE encoding
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x1b), cpu.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[14]);
}

test "ARM ADD wraps and sets flags followed by a conditional MOV" {
    // adds r0, r0, #1; movne r1, #1; moveq r1, #2
    const rom = [_]u8{ 1, 0, 0x90, 0xe2, 1, 0x10, 0xa0, 0x13, 2, 0x10, 0xa0, 0x03 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[0] = 0xffff_ffff;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expect((cpu.cpsr & (1 << 30) != 0) and (cpu.cpsr & (1 << 29) != 0) and !(cpu.cpsr & (1 << 28) != 0) and !(cpu.cpsr & (1 << 31) != 0));
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 2), cpu.regs[1]);
}

test "ARM BX enters Thumb and executes PUSH/POP/ADD" {
    // ARM: bx r0 (0xe12fff10)
    // Thumb at +4: push {r0, lr} (0xb501), adds r0, #5 (0x3005), pop {r1, pc} (0xbd02)
    const rom = [_]u8{
        0x10, 0xff, 0x2f, 0xe1,
        0x01, 0xb5, 0x05, 0x30,
        0x02, 0xbd,
    };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[0] = bus_mod.rom_base + 5;
    cpu.regs[14] = bus_mod.rom_base + 0x10;
    _ = try cpu.step();
    try std.testing.expect((cpu.cpsr & 0x20 != 0));
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    _ = try cpu.step(); // push {r0, lr}
    _ = try cpu.step(); // adds r0, #5
    try std.testing.expectEqual(bus_mod.rom_base + 10, cpu.regs[0]);
    _ = try cpu.step(); // pop {r1, pc}
    try std.testing.expectEqual(bus_mod.rom_base + 5, cpu.regs[1]);
    try std.testing.expectEqual(bus_mod.rom_base + 0x10, cpu.regs[15]);
}

test "Thumb BX returns to ARM and aligns the target" {
    // bx r0; padding; mov r2, #42 (ARM)
    const rom = [_]u8{ 0x00, 0x47, 0, 0, 0x2a, 0x20, 0xa0, 0xe3 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.setThumb(true);
    cpu.regs[0] = bus_mod.rom_base + 6;
    _ = try cpu.step();
    try std.testing.expect(!(cpu.cpsr & 0x20 != 0));
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 42), cpu.regs[2]);
}

test "ARM unaligned LDR rotates bytes and register shift reads PC+12" {
    // ldr r0, [r1] (0xe5910000); mov r2, r15, lsl r3 (0xe1a0231f)
    const rom = [_]u8{ 0x00, 0x00, 0x91, 0xe5, 0x1f, 0x23, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x0300_0000, 0x1122_3344);
    var cpu = Core.init(&bus);
    cpu.regs[1] = 0x0300_0001;
    cpu.regs[3] = 0;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x4411_2233), cpu.regs[0]);
    _ = try cpu.step();
    try std.testing.expectEqual(bus_mod.rom_base + 4 + 12, cpu.regs[2]);
}

test "ARM SMULL produces signed 64-bit product with flags" {
    // smulls r0, r1, r2, r3 (0xe0d1_0392)
    const rom = [_]u8{ 0x92, 0x03, 0xd1, 0xe0 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[2] = @bitCast(@as(i32, -0x1_0000));
    cpu.regs[3] = 0x2_0000;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expectEqual(@as(u32, 0xffff_fffe), cpu.regs[1]);
    try std.testing.expect((cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0));
}

test "the next instruction sees the DMA latch instead of open bus" {
    const rom = [_]u8{ 0x08, 0x68, 0x08, 0x68, 0x00, 0x20, 0x00, 0x40 }; // ldr twice
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.setThumb(true);
    cpu.regs[1] = 0x1000_0000;
    bus.dma_bus = 0xdead_0000;
    bus.dma_bus_pending = true;

    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0xdead_0000), cpu.regs[0]);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x4000_4000), cpu.regs[0]);
}

test "the instruction after LDM^ reads the OR of user and banked registers" {
    // ldm r1!, {r8, r9} ^ ; mla r2, r8, r9, r10 ; data
    const rom = [_]u8{
        0x00, 0x03, 0xf1, 0xe8, // ldmia r1!, {r8, r9}^
        0x98, 0xa9, 0x22, 0xe0, // mla r2, r8, r9, r10
        0x81, 0x24, 0, 0, // user r8 = 0x2481
        0x18, 0x42, 0, 0, // user r9 = 0x4218
    };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.switchMode(Core.fiq_mode);
    cpu.regs[1] = bus_mod.rom_base + 8;
    cpu.regs[8] = 0x1248;
    cpu.regs[9] = 0x8421;
    cpu.regs[10] = 0x0f;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x2481), cpu.inactive_high[0]);
    _ = try cpu.step();
    try std.testing.expectEqual(
        @as(u32, 0x36c9 * 0xc639 + 0x0f),
        cpu.regs[2],
    );
    // The glitch is transient: the banked values come back untouched.
    try std.testing.expectEqual(@as(u32, 0x1248), cpu.regs[8]);
    try std.testing.expectEqual(@as(u32, 0x8421), cpu.regs[9]);
}

test "swap after LDM^ swaps through the glitched address and value" {
    // ldm r1, {r8, r9, r10} ^ ; swp r10, r9, [r8]
    const rom = [_]u8{
        0x00, 0x07, 0xf1, 0xe8, // ldmia r1, {r8, r9, r10}^
        0x99, 0xa0, 0x08, 0xe1, // swp r10, r9, [r8]
        0x04, 0, 0, 0, // user r8 = 4
        0x08, 0, 0, 0, // user r9 = 8
        0x0c, 0, 0, 0, // user r10 = 0x0c
    };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    try bus.write(u32, 0x0300_0000, 1);
    try bus.write(u32, 0x0300_0004, 2);
    cpu.switchMode(Core.fiq_mode);
    cpu.regs[1] = bus_mod.rom_base + 8;
    cpu.regs[8] = 0x0300_0000;
    cpu.regs[9] = 3;
    cpu.regs[10] = 0x0300_0000;
    _ = try cpu.step();
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 1), try bus.read(u32, 0x0300_0000));
    try std.testing.expectEqual(@as(u32, 3), try bus.read(u32, 0x0300_0004));
    try std.testing.expectEqual(@as(u32, 2), cpu.regs[10]);
}

test "swap with Rm equal to PC stores the pipeline value" {
    const rom = [_]u8{ 0x9f, 0x20, 0x0b, 0xe1 }; // swp r2, r15, [r11]
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[11] = 0x0300_0000;
    cpu.regs[15] = bus_mod.rom_base;
    _ = try cpu.step();
    try std.testing.expectEqual(bus_mod.rom_base + 8, try bus.read(u32, 0x0300_0000));
}

test "a long multiply with equal destinations keeps the high word" {
    const rom = [_]u8{ 0x90, 0x10, 0x81, 0xe0 }; // umull r1, r1, r0, r0
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[0] = 3;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
}

test "data processing, flags, and the internal cycle" {
    const rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // mov r0, #1
        0x02, 0x00, 0x80, 0xe2, // add r0, r0, #2
        0x03, 0x00, 0x50, 0xe3, // cmp r0, #3
        0x00, 0x00, 0xa0, 0x03, // moveq r0, #0
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0800_0000;
    _ = try core.step();
    _ = try core.step();
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expect(core.cpsr & (1 << 30) != 0); // Z
    // Each instruction is one fetch access plus one internal cycle.
    try std.testing.expectEqual(@as(u32, bus.waitstates.seq(0x0800_0008, true) + 1), cycles);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0), core.regs[0]);
}

test "the Mode 3 draw address" {
    const program = [_]u8{
        0x70, 0x00, 0xa0, 0xe3, // mov r0, #112
        0x48, 0x10, 0xa0, 0xe3, // mov r1, #72
        0x06, 0xb4, 0xa0, 0xe3, // mov r11, #0x06000000
        0x83, 0x44, 0xa0, 0xe1, // mov r4, r3, lsl #9
        0x83, 0x42, 0x44, 0xe0, // sub r4, r4, r3, lsl #5
        0x82, 0x40, 0x84, 0xe0, // add r4, r4, r2, lsl #1
        0x0b, 0x40, 0x84, 0xe0, // add r4, r4, r11
    };
    var bus: Bus = .{ .rom = &program };
    var core = Core.init(&bus);
    _ = try core.step();
    _ = try core.step();
    _ = try core.step();
    core.regs[2] = core.regs[0];
    core.regs[3] = core.regs[1];
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x9000), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x8700), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x87e0), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0600_87e0), core.regs[4]);
}

test "shifted register operands" {
    const program = [_]u8{
        0x03, 0x42, 0xa0, 0xe1, // mov r4, r3, lsl #4
        0x03, 0x52, 0x44, 0xe0, // sub r5, r4, r3, lsl #4
    };
    var bus: Bus = .{ .rom = &program };
    var core = Core.init(&bus);
    core.regs[3] = 0x48;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x480), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0), core.regs[5]);
}

test "mov between registers" {
    const rom = [_]u8{ 0x0b, 0x40, 0xa0, 0xe1 }; // mov r4, r11
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[11] = 0x0600_0000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0600_0000), core.regs[4]);
}

test "cartridge handoff only delays a continuing prefetched burst" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    var cycles: u32 = 0;
    const rom = bus_mod.rom_base;
    core.cartHandoff(&cycles, rom - 8, rom + 8);
    bus.waitstates.adjust(0x4000);
    core.cartHandoff(&cycles, rom - 8, rom + 4);
    core.cartHandoff(&cycles, rom - 4, rom + 8);
    try std.testing.expectEqual(@as(u32, 0), cycles);
    core.cartHandoff(&cycles, rom - 8, rom + 8);
    try std.testing.expectEqual(@as(u32, 1), cycles);
    bus.waitstates.adjust(0x4010);
    core.cartHandoff(&cycles, rom - 4, rom + 8);
    try std.testing.expectEqual(@as(u32, 2), cycles);
}

test "LDM pc pays one ROM refill and resumes sequentially" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    try bus.write(u32, core.regs[15], 0xe8bd_8000); // ldmia sp!, {pc}
    try bus.write(u32, core.regs[13], bus_mod.rom_base);
    const refill = bus.waitstates.branch(bus_mod.rom_base, true);
    try std.testing.expectEqual(5 + refill, try core.step());
    try std.testing.expectEqual(bus_mod.rom_base, core.regs[15]);
    try std.testing.expectEqual(1 + bus.waitstates.seq(bus_mod.rom_base, true), try core.step());
}

test "ARM and Thumb LDM restart the burst on entering Game Pak ROM" {
    const rom = [_]u8{ 0x78, 0x56, 0x34, 0x12, 0xef, 0xcd, 0xab, 0x90 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x07ff_fffc, 0x1122_3344);
    for ([_]bool{ false, true }) |thumb| {
        var core = Core.init(&bus);
        core.setThumb(thumb);
        core.regs[15] = 0x0300_0000;
        core.regs[2] = 0x07ff_fffc;
        // ldmia r2!, {r3-r5}: OAM, first ROM word, sequential ROM word.
        try bus.write(u32, core.regs[15], if (thumb) 0xca38 else 0xe8b2_0038);
        const expected = 5 + bus.waitstates.nonseq(0x0800_0000, true) + bus.waitstates.seq(0x0800_0004, true);
        try std.testing.expectEqual(expected, try core.step());
        try std.testing.expectEqual(@as(u32, 0x0800_0008), core.regs[2]);
        try std.testing.expectEqual(@as(u32, 0x1122_3344), core.regs[3]);
        try std.testing.expectEqual(@as(u32, 0x1234_5678), core.regs[4]);
        try std.testing.expectEqual(@as(u32, 0x90ab_cdef), core.regs[5]);
    }
}

test "block transfers write and read back in order" {
    const program = [_]u8{
        0x03, 0x00, 0x2d, 0xe9, // stmfd sp!, {r0, r1}
        0x0f, 0x00, 0x00, 0xeb, // (placeholder, replaced below)
    };
    _ = program;
    var rom = [_]u8{
        0x03, 0x00, 0x2d, 0xe9, // stmfd sp!, {r0, r1}
        0x03, 0x00, 0xbd, 0xe8, // ldmfd sp!, {r0, r1}
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 0x1111_1111;
    core.regs[1] = 0x2222_2222;
    core.regs[13] = 0x0300_1000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0300_0ff8), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), try bus.read(u32, 0x0300_0ff8));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), try bus.read(u32, 0x0300_0ffc));
    core.regs[0] = 0;
    core.regs[1] = 0;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1111_1111), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x2222_2222), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x0300_1000), core.regs[13]);
}

test "multiply timing uses the original multiplier before writeback" {
    const rom = [_]u8{ 0x90, 0x01, 0x01, 0xe0 }; // mul r1, r0, r1
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 0;
    core.regs[1] = 0x1234_5678;
    try std.testing.expectEqual(bus.waitstates.nonseq(0x0800_0000, true) + 5, try core.step());
    try std.testing.expectEqual(@as(u32, 0), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 1), Core.multiplierCycles(0xffff_ff00, true));
    try std.testing.expectEqual(@as(u32, 4), Core.multiplierCycles(0xffff_ff00, false));
}

test "ARM LDR samples the timer before the data beat and load interlock" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    try bus.write(u32, core.regs[15], 0xe591_0000);
    bus.timers.writeControl(0, 0x80);
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 0x0080_0001), core.regs[0]);
    try std.testing.expectEqual(@as(u16, 3), bus.timers.channels[0].counter);
}

test "overlapping DMA waits for the resumed Thumb OAM load" {
    const rom = [_]u8{ 0x08, 0x88 }; // ldrh r0, [r1]
    var bus: Bus = .{ .rom = &rom, .code_thumb = true };
    bus.waitstates.adjust(0x4014);
    var core = Core.init(&bus);
    core.setThumb(true);
    core.regs[1] = 0x0700_0004;
    try bus.write(u32, core.regs[1], 0x0807_0605);
    try bus.write(u32, 0x0400_00bc, 0x0400_1000);
    try bus.write(u32, 0x0400_00c0, 0x0200_0000);
    try bus.write(u32, 0x0400_00c4, 0x8500_0001);
    _ = try bus.dma.runPendingWithCpu(&bus);
    _ = try core.step();
    try std.testing.expect(bus.dma.channels[1].pending);
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0x0807_0605), try bus.read(u32, 0x0200_0000));
}

test "empty Thumb PUSH stores PC plus six at the decremented stack pointer" {
    const rom = [_]u8{ 0, 0xb4, 1, 0xbc }; // push {}; pop {r0}
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.setThumb(true);
    const sp = core.regs[13];
    _ = try core.step();
    try std.testing.expectEqual(sp - 64, core.regs[13]);
    _ = try core.step();
    try std.testing.expectEqual(bus_mod.rom_base + 6, core.regs[0]);
}

test "Thumb LDRH samples TM0 before the data beat completes" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.setThumb(true);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    try bus.write(u16, core.regs[15], 0x8808); // ldrh r0, [r1]
    bus.timers.writeControl(0, 0x80);
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 1), core.regs[0]);
    try std.testing.expectEqual(@as(u16, 3), bus.timers.channels[0].counter);
}

test "taken Thumb branch pays the ROM non-sequential wait once" {
    const rom = [_]u8{ 0, 0xe0, 0, 0, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.setThumb(true);
    const n = bus.waitstates.nonseq(0x0800_0000, false);
    const seq = bus.waitstates.seq(0x0800_0004, false);
    try std.testing.expectEqual(3 + n + n + seq, try core.step());
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(1 + seq, try core.step());
}

test "IntrWait samples timer IRQs on consecutive IWRAM cycles" {
    var bus: Bus = .{ .rom = &.{}, .ie = 8, .ime = 1 };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 8;
    try bus.write(u32, core.regs[15], 0xef04_0000);
    bus.timers.writeReload(0, 0xfffe);
    bus.timers.writeControl(0, 0xc0);
    for (0..6) |_| {
        try std.testing.expectEqual(@as(u32, 1), try core.step());
        try std.testing.expectEqual(@as(u32, 0x0300_0000), core.regs[15]);
    }
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x0300_0004), core.regs[14]);
}

test "Thumb MUL interrupts ROM sequencing without prefetch" {
    const rom = [_]u8{ 0x48, 0x43, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.setThumb(true);
    _ = try core.step();
    try std.testing.expectEqual(bus.waitstates.nonseq(0x0800_0002, false) + 1, try core.step());
    try std.testing.expectEqual(bus.waitstates.seq(0x0800_0004, false) + 1, try core.step());
}

test "Thumb multiply uses the old destination as multiplier" {
    const rom = [_]u8{ 0x48, 0x43 }; // mul r0, r1
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    core.regs[0] = 0x1234;
    core.regs[1] = 1;
    try std.testing.expectEqual(bus.waitstates.nonseq(0x0800_0000, false) + 3, try core.step());
}

test "ARM multiply breaks ROM sequencing unless prefetch keeps running" {
    const rom = [_]u8{
        0x90, 0x01, 0x04, 0xe0, // mul r4, r0, r1
        0x00, 0x00, 0xa0, 0xe1, // nop
        0x00, 0x00, 0xa0, 0xe1, // nop
    };
    var bus: Bus = .{ .rom = &rom };
    for ([_]u16{ 0, 0x4000 }) |cnt| {
        bus.waitstates.adjust(cnt);
        var core = Core.init(&bus);
        core.regs[1] = 0x1234;
        _ = try core.step();
        const seq = bus.waitstates.seq(0x0800_0004, true);
        const wait = if (cnt == 0) bus.waitstates.nonseq(0x0800_0004, true) else seq - 2;
        try std.testing.expectEqual(wait + 1, try core.step());
        try std.testing.expectEqual(seq + 1, try core.step());
    }
}

test "multiply and the multiplier cycles" {
    const rom = [_]u8{ 0x90, 0x01, 0x04, 0xe0 }; // mul r4, r0, r1
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 7;
    core.regs[1] = 6;
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 42), core.regs[4]);
    // The first fetch after the reset is non-sequential, then the internal cycle
    // and one multiplier cycle per significant byte of r1.
    try std.testing.expectEqual(@as(u32, bus.waitstates.nonseq(0x0800_0000, true) + 1 + 1), cycles);
}

test "thumb arithmetic and a conditional branch" {
    const rom = [_]u8{
        0x01, 0x20, // mov r0, #1
        0x02, 0x21, // mov r1, #2
        0x40, 0x18, // add r0, r0, r1
        0x03, 0x28, // cmp r0, #3
        0x00, 0xd0, // beq +0 (Thumb PC is instruction + 4)
        0x09, 0x22, // mov r2, #9 (skipped)
        0x08, 0x23, // mov r3, #8
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    core.regs[15] = 0x0800_0000;
    for (0..5) |_| _ = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0), core.regs[2]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 8), core.regs[3]);
}

test "an interrupt vectors to 0x18 and banks the status" {
    var rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0800_0100;
    core.cpsr = 0x1f;
    bus.ime = 1;
    bus.ie = 0x1;
    bus.irq_flags = 0x1;
    // The first boundary arms the entry; the next one takes it.
    _ = try core.step();
    _ = try core.step();
    // Entry: vector, mode, I, T, SPSR, LR, and the banked stack.
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x12), core.cpsr & 0x1f);
    try std.testing.expect(core.cpsr & 0x80 != 0);
    try std.testing.expect(core.cpsr & 0x20 == 0);
    try std.testing.expectEqual(@as(u32, 0x1f), core.spsr);
    try std.testing.expectEqual(@as(u32, 0x0800_0108), core.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), core.banks[Core.Mode.user.bank()].sp);
    try std.testing.expectEqual(@as(u32, 0x0300_7fa0), core.regs[13]);
    // The dispatcher prologue records the acknowledged sources.
    try std.testing.expectEqual(@as(u16, 1), try bus.read(u16, 0x0300_7ff8));
}

test "an unimplemented supervisor call is reported" {
    const rom = [_]u8{ 0x00, 0x00, 0xff, 0xef }; // swi 0xff
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f;
    try std.testing.expectError(error.UnsupportedInstruction, core.step());
}

test "movs pc, lr returns from an interrupt" {
    // movs pc, lr at the interrupt vector slot.
    var rom = [_]u8{ 0x0e, 0xf0, 0xb0, 0xe1 }; // movs pc, lr
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0800_0100;
    core.regs[13] = 0x0300_7000;
    core.cpsr = 0x1f;
    bus.ime = 1;
    bus.ie = 0x1;
    bus.irq_flags = 0x1;
    var entered = false;
    for (0..4) |_| {
        _ = try core.step();
        if (core.cpsr & 0x1f == 0x12) {
            entered = true;
            break;
        }
    }
    try std.testing.expect(entered);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.banks[Core.Mode.user.bank()].sp);
    // Return through the vector slot (the fetch ignores the address).
    core.regs[15] = 0x0800_0000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1f), core.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x0800_0108), core.regs[15]);
}

test "the division service returns to the instruction after the SWI" {
    const rom = [_]u8{ 0x00, 0x00, 0x06, 0xef }; // swi 6
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 7;
    core.regs[1] = 2;
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 1), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    // The real SWI banks LR in SVC mode, so the caller's LR is untouched.
    try std.testing.expectEqual(@as(u32, 0), core.regs[14]);
    try std.testing.expect(cycles >= 4);
}

test "a timer sees the instruction's cycles in order" {
    const rom = [_]u8{ 0x00, 0x00, 0xa0, 0xe1 }; // mov r0, r0
    var bus: Bus = .{ .rom = &rom };
    // TM0 free-runs at the slowest prescaler through the data bus.
    try bus.write(u16, 0x0400_0100, 0);
    try bus.write(u16, 0x0400_0102, 0x0080);
    var core = Core.init(&bus);
    const cycles = try core.step();
    const counter = try bus.read(u16, 0x0400_0100);
    try std.testing.expect(counter == cycles or counter + 1 == cycles);
}

test "BIOS copies reject protected sources and zero-extend odd halfword reads" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    var cycles: u32 = 0;
    core.regs[1] = 0x0300_0040;
    core.regs[2] = 1;
    try bus.write(u32, core.regs[1], 0x1122_3344);
    try core.biosCall(0x0b, &cycles);
    try core.biosCall(0x0c, &cycles);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, core.regs[1]));
    try bus.write(u32, 0x0200_0000, 0xfe12_ab34);
    core.regs[0] = 0x0200_0001;
    core.regs[2] = 2;
    try core.biosCall(0x0b, &cycles);
    try std.testing.expectEqual(@as(u32, 0x00fe_00ab), try bus.read(u32, core.regs[1]));
}

test "BIOS math charges the caller's instruction width on both refills" {
    const rom = [_]u8{ 0, 0, 8, 0xef, 8, 0xdf };
    var bus: Bus = .{ .rom = &rom };
    for ([_]bool{ false, true }) |thumb| {
        var core = Core.init(&bus);
        core.setThumb(thumb);
        if (thumb) core.regs[15] +%= 4;
        core.regs[0] = 81;
        const pc = core.regs[15];
        const n = bus.waitstates.nonseq(pc, !thumb);
        const expected = n + 46 + 2 * n + bus.waitstates.seq(pc, false) + bios_mod.sqrt(81).cycles;
        try std.testing.expectEqual(expected, try core.step());
        try std.testing.expectEqual(@as(u32, 9), core.regs[0]);
    }
}

test "CpuSet can write HALTCNT and restores BIOS access on exit" {
    var bus: Bus = .{ .rom = &.{}, .ie = 1 };
    var core = Core.init(&bus);
    core.regs[0] = 0x0300_0010;
    core.regs[1] = 0x0400_0300;
    core.regs[2] = 1;
    var cycles: u32 = 0;
    try core.biosCall(0x0b, &cycles);
    try std.testing.expect(bus.halt_request);
    try std.testing.expect(!bus.in_bios_service);
    bus.halt_request = false;
    try bus.write(u16, core.regs[1], 0);
    try std.testing.expect(!bus.halt_request);
    bus.irq_flags = 1;
    try core.biosCall(0x0b, &cycles);
    try std.testing.expect(!bus.halt_request);
    try std.testing.expectError(error.UnsupportedInstruction, core.biosCall(0xff, &cycles));
    try std.testing.expect(!bus.in_bios_service);
}

test "CpuSet fills a halfword region" {
    var rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    try bus.write(u16, 0x0200_0000, 0xbeef);
    core.regs[0] = 0x0200_0000; // source of the fill value
    core.regs[1] = 0x0200_0100; // destination
    core.regs[2] = 0x0100_0004; // fill, 16-bit, four units
    core.regs[14] = 0x0800_0100;
    var cycles: u32 = 0;
    try core.biosCall(0x0b, &cycles);
    try std.testing.expectEqual(@as(u16, 0xbeef), try bus.read(u16, 0x0200_0104));
}

test "a PC-relative literal load sees PC plus eight" {
    var rom: [16]u8 = @splat(0);
    const program = [_]u32{
        0xe59f_0004, // ldr r0, [pc, #4]  -> 0x0800_000c
        0xe1a0_0000, // nop
        0xe1a0_0000, // nop
        0x1234_5678,
    };
    for (program, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), core.regs[0]);
}

test "reading the ARM PC register sees PC plus eight" {
    const rom = [_]u8{
        0x0f, 0x00, 0xa0, 0xe1, // mov r0, pc
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0008), core.regs[0]);
}

test "the HLE dispatcher saves, calls the guest handler, and returns" {
    var rom: [0x200]u8 = @splat(0);
    // Thumb handler at 0x0800_0040: bx lr (0x4770).
    std.mem.writeInt(u16, rom[0x40..][0..2], 0x4770, .little);
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f | 0x20; // system + Thumb
    core.regs[15] = 0x0800_0100;
    core.regs[13] = 0x0300_7000;
    core.regs[14] = 0x0300_1234;
    core.regs[0] = 0x1111_1111;
    core.regs[1] = 0x2222_2222;
    core.regs[2] = 0x3333_3333;
    core.regs[3] = 0x4444_4444;
    core.regs[12] = 0x5555_5555;
    try bus.write(u32, 0x0300_7ffc, 0x0800_0041); // guest handler, Thumb
    bus.ime = 1;
    bus.ie = 1;
    bus.irq_flags = 1;
    core.tick(4); // One cycle remains before the interrupted Thumb fetch.
    _ = try core.step();
    _ = try core.step();
    const irq_spsr = core.spsr;
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    // Prologue: push the six registers, jump to the handler, LR = 0x138.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0300_7f88), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), try bus.read(u32, 0x0300_7f88));
    try std.testing.expectEqual(@as(u32, 0x5555_5555), try bus.read(u32, 0x0300_7f98));
    try std.testing.expectEqual(@as(u32, 0x0800_0106), try bus.read(u32, 0x0300_7f9c));
    try std.testing.expectEqual(@as(u32, 0x0800_0040), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x138), core.regs[14]);
    try std.testing.expect(core.cpsr & 0x20 != 0); // handler runs in Thumb
    // The handler returns with bx lr, which lands on the ARM epilogue.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x138), core.regs[15]);
    try std.testing.expect(core.cpsr & 0x20 == 0);
    // Epilogue: pop, restore the caller's status and banks, drop the request.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0102), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1f | 0x20), core.cpsr);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x0300_1234), core.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x5555_5555), core.regs[12]);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    try std.testing.expectEqual(irq_spsr, @as(u32, 0x1f | 0x20));
}

test "VBlankIntrWait stays resident until the flag word reports the source" {
    const rom = [_]u8{ 0x05, 0xdf, 0x00, 0x47 }; // swi 5; nop
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f | 0x20;
    core.regs[15] = 0x0800_0000;
    core.regs[13] = 0x0300_7000;
    // The first call discards the pending VBlank bit and halts on the SWI.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0000), core.regs[15]);
    try std.testing.expectEqual(@as(u16, 1), bus.ime);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0000), core.regs[15]);
    // The dispatcher records VBlank in the flag word; the SWI now returns.
    try bus.write(u16, 0x0300_7ff8, 1);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0002), core.regs[15]);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0300_7ff8));
}

test "Thumb bx pc skips veneer padding and enters ARM code" {
    const rom = [_]u8{ 0x78, 0x47, 0xfd, 0xe7, 0x2a, 0, 0xa0, 0xe3 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1f), core.cpsr);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 42), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), core.regs[13]);
}

test "IWRAM stores cost a data beat and a timer write does not tick twice" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    core.regs[3] = 0x0080_0000;
    try bus.write(u32, 0x0300_0000, 0xe581_3000); // str r3,[r1]
    try bus.write(u32, 0x0300_0004, 0xe1c1_20b0); // strh r2,[r1]
    try bus.write(u32, 0x0300_0008, 0xe1d1_00b0); // ldrh r0,[r1]
    try std.testing.expectEqual(@as(u32, 2), try core.step());
    try std.testing.expectEqual(@as(u32, 2), try core.step());
    try std.testing.expectEqual(@as(u16, 1), bus.timers.channels[0].counter);
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 2), core.regs[0]);
    try std.testing.expectEqual(@as(u16, 4), bus.timers.channels[0].counter);
}

test "timer IRQ counts its overflow edge even inside a multi-cycle wait" {
    var bus: Bus = .{ .rom = &.{}, .ime = 1, .ie = 8 };
    var core = Core.init(&bus);
    bus.timers.writeReload(0, 0xfffd);
    bus.timers.writeControl(0, 0xc0);
    core.tick(6); // Overflow on cycle three, four active cycles so far.
    try std.testing.expectEqual(@as(?u32, 1), core.irq_delay);
    core.tick(1);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
}

test "IME unmask waits for two instructions across code regions" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe1, 0, 0, 0xa0, 0xe1 };
    for ([_]u32{ 0x0300_0000, 0x0200_0000, bus_mod.rom_base }) |pc| {
        var bus: Bus = .{ .rom = &rom, .ie = 1, .irq_flags = 1 };
        var core = Core.init(&bus);
        core.regs[15] = pc;
        try bus.write(u16, 0x0400_0208, 1);
        _ = try core.step();
        _ = try core.step();
        try std.testing.expectEqual(pc + 8, core.regs[15]);
        _ = try core.step();
        try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
        try std.testing.expectEqual(pc + 12, core.regs[14]);
    }
}

test "IRQ propagation counts bus cycles and cancels when IF clears" {
    var bus: Bus = .{ .rom = &.{}, .ime = 1, .ie = 1, .irq_flags = 1 };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.tick(4);
    try std.testing.expectEqual(@as(?u32, 1), core.irq_delay);
    bus.irq_flags = 0;
    _ = try core.step();
    try std.testing.expectEqual(@as(?u32, null), core.irq_delay);
    bus.irq_flags = 1;
    core.tick(5);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x0300_0008), core.regs[14]);
}

test "DISPSTAT samples HBlank at the load beat without committing video edges" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0300_0000, 0xe1d1_00b0); // ldrh r0, [r1]
    for ([_]u32{ video_mod.hblank_start - 2, video_mod.hblank_start - 1, video_mod.cycles_per_line - 1 }) |start| {
        var core = Core.init(&bus);
        core.regs[15] = 0x0300_0000;
        core.regs[1] = 0x0400_0004;
        bus.beginInstruction();
        bus.scheduler.now = start;
        const latched: u16 = if (start >= video_mod.hblank_start) 0x12 else 0x10;
        bus.dispstat = latched;
        _ = try core.step();
        const expected: u32 = if (start + 1 == video_mod.hblank_start) 0x12 else 0x10;
        try std.testing.expectEqual(expected, core.regs[0]);
        try std.testing.expectEqual(latched, bus.dispstat);
        try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
        try std.testing.expectEqual(latched, try bus.read(u16, 0x0400_0004));
    }
}

test "normal serial START stays asserted through divider startup and the bit clocks" {
    var bus: Bus = .{ .rom = &.{}, .data_cycle_paid = true };
    try bus.write(u16, 0x0400_0128, 0x4081);
    bus.tick(516);
    try std.testing.expect(try bus.read(u16, 0x0400_0128) & 0x80 != 0);
    try std.testing.expect(!bus.sio.takeIrq());
    bus.tick(1);
    try std.testing.expect(try bus.read(u16, 0x0400_0128) & 0x80 == 0);
    try std.testing.expect(bus.sio.takeIrq());
}

test "Halt polls stop at the serial and HBlank edges" {
    var bus: Bus = .{ .rom = &.{}, .ie = irq_mod.serial };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    try bus.write(u32, core.regs[15], 0xef02_0000);
    bus.sio.siocnt = 0x4083;
    bus.sio.remaining = 2;
    try std.testing.expectEqual(@as(u32, 2), try core.step());
    try std.testing.expect(bus.sio.takeIrq());
    bus.ie = irq_mod.hblank;
    bus.dispstat |= 0x10;
    bus.beginInstruction();
    bus.scheduler.now = video_mod.hblank_start - 3;
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 0x0300_0000), core.regs[15]);
}

test "prescaled timers share the clock phase across enable times" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    core.regs[3] = 0x0081_0000;
    try bus.write(u32, core.regs[15], 0xe581_3000);
    try bus.write(u32, core.regs[15] + 4, 0xe581_3004);
    bus.scheduler.now = 56;
    _ = try core.step();
    _ = try core.step();
    core.tick(3);
    try std.testing.expectEqual(@as(u16, 0), bus.timers.channels[0].counter);
    core.tick(1);
    try std.testing.expectEqual(@as(u16, 1), bus.timers.channels[0].counter);
    try std.testing.expectEqual(@as(u16, 1), bus.timers.channels[1].counter);
}

test "ARM Halt waits for enabled IF independently of IME" {
    const rom = [_]u8{ 0, 0, 2, 0xef };
    var bus: Bus = .{ .rom = &rom, .ie = 1, .irq_flags = 2 };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0000), core.regs[15]);
    bus.irq_flags |= 1;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
}

test "FIQ user-bank LDM exposes both banks for one instruction only" {
    const rom = [_]u8{
        0, 1, 0xd0, 0xe8, // ldmia r0, {r8}^
        8, 0x10, 0xa0, 0xe1, // mov r1, r8
        8, 0x20, 0xa0, 0xe1, // mov r2, r8
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.switchMode(Core.fiq_mode);
    core.regs[0] = 0x0300_0010;
    core.regs[8] = 0x40;
    try bus.write(u32, core.regs[0], 0x20);
    for (0..3) |_| _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x60), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x40), core.regs[2]);
    core.switchMode(0x1f);
    try std.testing.expectEqual(@as(u32, 0x20), core.regs[8]);
}

test "FIQ exception return restores system high registers and preserves the FIQ bank" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[8] = 32;
    core.regs[12] = 7;
    core.msr(0xe321_f011);
    core.regs[8] = 64;
    core.regs[12] = 9;
    core.regs[14] = 0x0800_0008;
    core.msr(0xe361_f01f);
    try core.dataProcessing(0xe25e_f004); // subs pc, lr, #4
    try std.testing.expectEqual(@as(u32, 32), core.regs[8]);
    try std.testing.expectEqual(@as(u32, 7), core.regs[12]);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    core.msr(0xe321_f011);
    try std.testing.expectEqual(@as(u32, 64), core.regs[8]);
    try std.testing.expectEqual(@as(u32, 9), core.regs[12]);
}

test "msr cpsr_c switches mode" {
    const rom = [_]u8{ 0x00, 0xf0, 0x21, 0xe1 }; // msr cpsr_c, r0
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f;
    core.regs[0] = 0x0000_00d3;
    core.regs[13] = 0x0300_7f00;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0000_00d3), core.cpsr);
    try std.testing.expectEqual(@as(u32, 0x0300_7fe0), core.regs[13]);
}

test "a libgba-style IRQ round trip restores the interrupted state" {
    var rom: [0x200]u8 = @splat(0);
    // Interrupted code at 0x0800_0040: mov r5, r5 (nop).
    std.mem.writeInt(u32, rom[0x40..][0..4], 0xE1A0_5005, .little);
    // Handler at 0x0800_0100: save the caller-saved set, switch IRQ -> System
    // and back, return through LR like libgba's dispatcher.
    const handler = [_]u32{
        0xE92D_400B, // stmfd sp!, {r0, r1, r3, lr}
        0xE14F_0000, // mrs r0, spsr
        0xE3A0_3000, // mov r3, #0
        0xE10F_0000, // mrs r0, cpsr
        0xE3C0_00DF, // bic r0, r0, #0xdf
        0xE380_001F, // orr r0, r0, #0x1f
        0xE121_F000, // msr cpsr_c, r0
        0xE52D_E004, // str lr, [sp, #-4]!
        0xE49D_E004, // ldr lr, [sp], #4
        0xE10F_0000, // mrs r0, cpsr
        0xE3C0_00DF, // bic r0, r0, #0xdf
        0xE380_0092, // orr r0, r0, #0x92
        0xE121_F000, // msr cpsr_c, r0
        0xE8BD_400B, // ldmfd sp!, {r0, r1, r3, lr}
        0xE12F_FF1E, // bx lr
    };
    for (handler, 0..) |word, i| std.mem.writeInt(u32, rom[0x100 + i * 4 ..][0..4], word, .little);

    var prng = std.Random.DefaultPrng.init(0x51ee_77aa);
    const random = prng.random();
    for (0..200) |_| {
        var bus: Bus = .{ .rom = &rom };
        var core = Core.init(&bus);
        try bus.write(u32, 0x0300_7ffc, 0x0800_0100); // ARM handler
        var regs: [16]u32 = undefined;
        for (0..16) |i| regs[i] = random.int(u32);
        regs[15] = 0x0800_0040;
        regs[13] = 0x0300_7e00;
        regs[14] = 0x0300_1234;
        const cpsr = 0x1f;
        core.regs = regs;
        core.cpsr = cpsr;
        core.sequential_fetch = false;
        bus.ime = 1;
        bus.ie = 1;
        bus.irq_flags = 1;
        _ = try core.step(); // arm the entry and run the nop
        _ = try core.step(); // enter the exception
        try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
        bus.irq_flags = 0; // the handler acknowledges VBlank
        var returned = false;
        for (0..200) |_| {
            _ = try core.step();
            if (core.cpsr & 0x1f == 0x1f and core.regs[15] == 0x0800_0044) {
                returned = true;
                break;
            }
        }
        try std.testing.expect(returned);
        try std.testing.expectEqual(cpsr, core.cpsr);
        try std.testing.expectEqual(regs[13], core.regs[13]);
        try std.testing.expectEqual(regs[14], core.regs[14]);
        for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }) |i| {
            try std.testing.expectEqual(regs[i], core.regs[i]);
        }
    }
}

test "thumb BL uses the first half's PC plus four" {
    // The pair at 0x08022a5a encodes `bl 0x0802ac58`; moved to the start of a
    // ROM the same encoding must land 0x81fe bytes later.
    const rom = [_]u8{ 0x08, 0xf0, 0xfd, 0xf8 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    _ = try core.step();
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_81fe), core.regs[15]);
}
