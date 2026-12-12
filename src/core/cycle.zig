// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cycle-stepped ARM7TDMI core.
//!
//! Unlike the aggregate core, every access is charged as it happens: the fetch
//! pays its region's sequential (or non-sequential, after a branch) time plus
//! the pipeline's internal cycle, a load or store pays the target region's
//! non-sequential time before the data lands, and a branch pays the refill. The
//! clock advances through the bus, so timers, serial, and the prefetch countdown
//! see each cycle in order.
//!
//! The instruction set starts with the subset the Mode 3 fixture needs: data
//! processing (immediate and shifted register), single and halfword transfers,
//! and branches. Anything else reports `UnsupportedInstruction` instead of
//! guessing.
const std = @import("std");
const bus_mod = @import("bus.zig");
const bios_mod = @import("bios.zig");
const Bus = bus_mod.Bus;

pub const Error = bus_mod.Error || error{UnsupportedInstruction};

pub const Core = struct {
    regs: [16]u32 = @splat(0),
    /// Only the condition flags and the mode bits are modelled so far.
    cpsr: u32 = 0x1f,
    /// The fetch after a branch is non-sequential.
    sequential_fetch: bool = false,
    /// BL's first-half target, until the second half completes the branch.
    bl_base: ?u32 = null,
    /// Saved program status of the current mode.
    spsr: u32 = 0,
    /// Banked stack and link registers for the two modes the core enters.
    irq_sp: u32 = 0x0300_7fa0,
    irq_lr: u32 = 0,
    irq_spsr: u32 = 0,
    svc_sp: u32 = 0x0300_7fe0,
    svc_lr: u32 = 0,
    svc_spsr: u32 = 0,
    /// The user/system stack and link registers, saved when an exception
    /// switches away from them.
    user_sp: u32 = 0x0300_7f00,
    user_lr: u32 = 0,
    /// Pending interrupt sample, so the entry is not taken twice.
    irq_pending_entry: bool = false,
    /// Cycles left before a pending request is entered; the entry is not
    /// instantaneous, and this is what lets the aggregate core and this one
    /// stay instruction-aligned while a request is pending.
    irq_delay: u32 = 0,
    bus: *Bus,

    pub fn init(bus: *Bus) Core {
        var core: Core = .{ .bus = bus };
        // The BIOS hands control to the cartridge at 0x08000000 with the
        // system stack already pointing into IWRAM.
        core.regs[15] = 0x0800_0000;
        core.regs[13] = 0x0300_7f00;
        return core;
    }

    /// Execute one instruction and return the cycles it took.
    pub fn step(self: *Core) Error!u32 {
        // An interrupt is sampled between instructions, but the entry takes a
        // few cycles: the request arms a countdown and the boundary after it
        // expires enters. Instructions executed meanwhile subtract from it.
        const pending = self.cpsr & 0x80 == 0 and self.bus.ime != 0 and self.bus.ie & self.bus.irq_flags != 0;
        if (pending) {
            if (self.irq_delay == 0) {
                self.irq_delay = 1;
            } else if (self.irq_delay <= 1) {
                var cycles: u32 = 0;
                self.irq_delay = 0;
                self.irq_pending_entry = true;
                self.enterException(0x18, self.regs[15] +% 4, 0x12, &cycles);
                return cycles;
            }
        } else {
            self.irq_delay = 0;
        }
        self.irq_pending_entry = false;
        if (self.cpsr & 0x20 != 0) return self.thumbStep();
        const pc = self.regs[15] & 0xffff_fffc;
        var cycles: u32 = 0;
        // A fetch right after a branch is non-sequential; otherwise the stream
        // continues.
        const fetch_wait = if (!self.sequential_fetch and (pc >> 24) >= 0x08)
            self.bus.waitstates.nonseq(pc, true)
        else
            self.bus.waitstates.seq(pc, true);
        self.charge(&cycles, fetch_wait);
        const word = try self.bus.read(u32, pc);
        // The pipeline's internal cycle.
        self.charge(&cycles, 1);
        self.regs[15] = pc +% 4;
        self.sequential_fetch = true;

        if (self.irq_delay > 1) self.irq_delay -= 1;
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
        if (word & 0x0e00_0000 == 0 and word & 0x90 == 0x90) {
            try self.halfTransfer(word, &cycles);
            return cycles;
        }
        // SWI runs the BIOS service directly; without a BIOS image the vector
        // would fault.
        if (word & 0x0f00_0000 == 0x0f00_0000) {
            try self.biosCall(@truncate(word & 0xff), &cycles);
            return cycles;
        }
        // BX and BLX share the data-processing space.
        if (word & 0x0fff_fff0 == 0x012f_ff10 or word & 0x0fff_fff0 == 0x012f_ff30) {
            const rm: u4 = @truncate(word);
            const target = self.regs[rm];
            self.setThumb(target & 1 != 0);
            self.charge(&cycles, self.bus.waitstates.branch(target & ~@as(u32, 1), !(target & 1 != 0)));
            self.regs[15] = target & ~@as(u32, 1);
            self.sequential_fetch = false;
            return cycles;
        }
        switch ((word >> 25) & 0x7) {
            0, 1 => try self.dataProcessing(word),
            2, 3 => try self.singleTransfer(word, &cycles),
            4 => try self.blockTransfer(word, &cycles),
            5 => try self.branch(word, &cycles),
            else => return error.UnsupportedInstruction,
        }
        return cycles;
    }

    /// Charge cycles to the bus clock and to this instruction.
    fn charge(self: *Core, cycles: *u32, wait: u32) void {
        self.bus.tick(wait);
        cycles.* += wait;
        self.runDma(cycles);
    }

    /// A transfer that became due during the charged cycles starts now: its
    /// duration is CPU stall time, and the clock advances through it so timers
    /// and the prefetch unit keep moving.
    fn runDma(self: *Core, cycles: *u32) void {
        const completion = self.bus.dma.runPendingWithCpu(self.bus) catch return;
        if (completion.cycles == 0) {
            self.bus.irq_flags |= completion.irq_mask;
            return;
        }
        self.bus.irq_flags |= completion.irq_mask;
        self.bus.tick(completion.cycles);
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
        const value = self.regs[rm];
        if (word & (1 << 4) != 0) {
            // Register-specified shift.
            const rs: u4 = @truncate(word >> 8);
            return shift(value, @truncate(word >> 5), @truncate(self.regs[rs]), true, carry_in);
        }
        // Immediate shift amount is bits 11:7.
        return shift(value, @truncate(word >> 5), @truncate((word >> 7) & 0x1f), false, carry_in);
    }

    fn dataProcessing(self: *Core, word: u32) Error!void {
        const op: u4 = @truncate(word >> 21);
        const set_flags = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const carry_in = self.cpsr & (1 << 29) != 0;
        const operand = self.operand2(word, carry_in);
        const a = self.regs[rn];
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
                const wide = @as(u64, a) - @as(u64, b) - borrow;
                result = @truncate(wide);
                carry = @as(u64, a) >= @as(u64, b) + borrow;
                overflow = ((a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            },
            0x7 => { // RSC
                const borrow: u64 = @intFromBool(!carry_in);
                const wide = @as(u64, b) - @as(u64, a) - borrow;
                result = @truncate(wide);
                carry = @as(u64, b) >= @as(u64, a) + borrow;
                overflow = ((b ^ a) & (b ^ result) & 0x8000_0000) != 0;
            },
            0x8 => { // TST
                result = a & b;
                self.setFlags(result, operand.carry, false);
                return;
            },
            0x9 => { // TEQ
                result = a ^ b;
                self.setFlags(result, operand.carry, false);
                return;
            },
            0xa => { // CMP
                result = a -% b;
                carry = a >= b;
                overflow = ((a ^ b) & (a ^ result) & 0x8000_0000) != 0;
                self.setFlags(result, carry, overflow);
                return;
            },
            0xb => { // CMN
                const wide = @as(u64, a) + @as(u64, b);
                result = @truncate(wide);
                carry = wide > 0xffff_ffff;
                overflow = (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0;
                self.setFlags(result, carry, overflow);
                return;
            },
            0xc => result = a | b, // ORR
            0xd => result = b, // MOV
            0xe => result = a & ~b, // BIC
            0xf => result = ~b, // MVN
        }
        if (set_flags) self.setFlags(result, carry, overflow);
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

    fn singleTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
        const load = word & (1 << 20) != 0;
        const byte_mode = word & (1 << 22) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const offset = if (word & (1 << 25) != 0)
            self.operand2(word, self.cpsr & (1 << 29) != 0).value
        else
            word & 0xfff;
        const base = self.regs[rn];
        const address = if (word & (1 << 23) != 0) base +% offset else base -% offset;
        const wide = !byte_mode;
        const wait = self.bus.waitstates.nonseq(address, wide);
        // The access happens before the value is used.
        self.charge(cycles, wait);
        if (load) {
            self.regs[rd] = if (byte_mode) try self.bus.read(u8, address) else try self.bus.read(u32, address);
            // Loads spend one internal cycle before the value is available.
            self.charge(cycles, 1);
        } else {
            if (byte_mode) try self.bus.write(u8, address, @truncate(self.regs[rd])) else try self.bus.write(u32, address, self.regs[rd]);
        }
        if (word & (1 << 21) != 0) self.regs[rn] = address;
    }

    fn halfTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const immediate = word & (1 << 22) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const high: u32 = (word >> 4) & 0xf0;
        const offset = if (immediate) high | (word & 0xf) else self.regs[@as(u4, @truncate(word))];
        const base = self.regs[rn];
        const address = if (!pre) base else if (up) base +% offset else base -% offset;
        const wait = self.bus.waitstates.nonseq(address, false);
        self.charge(cycles, wait);
        const signed = word & (1 << 6) != 0;
        const wide_load = word & (1 << 5) != 0;
        if (load) {
            if (signed) {
                self.regs[rd] = if (wide_load)
                    @bitCast(@as(i32, @as(i16, @bitCast(try self.bus.read(u16, address)))))
                else
                    @bitCast(@as(i32, @as(i8, @bitCast(try self.bus.read(u8, address)))));
            } else {
                self.regs[rd] = try self.bus.read(u16, address);
            }
            self.charge(cycles, 1);
        } else {
            try self.bus.write(u16, address, @truncate(self.regs[rd]));
        }
        if (!pre) {
            const updated = if (up) base +% offset else base -% offset;
            self.regs[rn] = updated;
        } else if (word & (1 << 21) != 0) {
            self.regs[rn] = address;
        }
    }

    /// Run a BIOS service and return to the caller. Only the services the core
    /// can execute are accepted; anything else is reported instead of guessed.
    fn biosCall(self: *Core, comment: u8, cycles: *u32) Error!void {
        // The SWI link register is the instruction after the call.
        self.regs[14] = self.regs[15];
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
                self.bus.halt_request = true;
                self.charge(cycles, 3);
            },
            0x0b => { // CpuSet
                const control = self.regs[2];
                const count: u32 = control & 0x1f_ffff;
                const wide = control & 0x0400_0000 != 0;
                const fill = control & 0x0100_0000 != 0;
                const unit: u32 = if (wide) 4 else 2;
                const transfer = count * unit;
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    if (wide) {
                        const value = if (fill) try self.bus.read(u32, self.regs[0]) else try self.bus.read(u32, self.regs[0] +% i * 4);
                        try self.bus.write(u32, self.regs[1] +% i * 4, value);
                    } else {
                        const value = if (fill) try self.bus.read(u16, self.regs[0]) else try self.bus.read(u16, self.regs[0] +% i * 2);
                        try self.bus.write(u16, self.regs[1] +% i * 2, value);
                    }
                }
                self.charge(cycles, transfer + 16);
            },
            0x0c => { // CpuFastSet
                const control = self.regs[2];
                const count: u32 = control & 0x1f_ffff;
                const fill = control & 0x0100_0000 != 0;
                const words = (count + 7) & ~@as(u32, 7);
                var i: u32 = 0;
                while (i < words) : (i += 1) {
                    const value = if (fill) try self.bus.read(u32, self.regs[0]) else try self.bus.read(u32, self.regs[0] +% i * 4);
                    try self.bus.write(u32, self.regs[1] +% i * 4, value);
                }
                self.charge(cycles, (words * 4) + 16);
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
            else => return error.UnsupportedInstruction,
        }
        self.regs[15] = self.regs[14] & ~@as(u32, 1);
        self.setThumb(self.regs[14] & 1 != 0);
        self.sequential_fetch = false;
    }

    /// Enter an exception: bank the current mode's stack and link registers,
    /// save the status, switch mode with interrupts disabled, and vector.
    fn enterException(self: *Core, vector: u32, return_address: u32, target_mode: u5, cycles: *u32) void {
        const saved = self.cpsr;
        const from = saved & 0x1f;
        if (from == 0x1f or from == 0x10) {
            self.user_sp = self.regs[13];
            self.user_lr = self.regs[14];
        } else if (from == 0x12) {
            self.irq_sp = self.regs[13];
            self.irq_lr = self.regs[14];
            self.irq_spsr = self.spsr;
        } else if (from == 0x13) {
            self.svc_sp = self.regs[13];
            self.svc_lr = self.regs[14];
            self.svc_spsr = self.spsr;
        }
        self.cpsr = (saved & ~@as(u32, 0x1f)) | target_mode | 0x80;
        self.spsr = saved;
        if (target_mode == 0x12) {
            self.regs[13] = self.irq_sp;
        } else if (target_mode == 0x13) {
            self.regs[13] = self.svc_sp;
        }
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
        const mode = saved & 0x1f;
        const current = self.cpsr & 0x1f;
        if (current == 0x12) {
            self.irq_sp = self.regs[13];
            self.irq_lr = self.regs[14];
            self.irq_spsr = self.spsr;
        } else if (current == 0x13) {
            self.svc_sp = self.regs[13];
            self.svc_lr = self.regs[14];
            self.svc_spsr = self.spsr;
        }
        self.cpsr = saved;
        self.sequential_fetch = false;
        if (mode == 0x1f or mode == 0x10) {
            self.regs[13] = self.user_sp;
            self.regs[14] = self.user_lr;
        } else if (mode == 0x12) {
            self.regs[13] = self.irq_sp;
            self.regs[14] = self.irq_lr;
            self.spsr = self.irq_spsr;
        } else if (mode == 0x13) {
            self.regs[13] = self.svc_sp;
            self.regs[14] = self.svc_lr;
            self.spsr = self.svc_spsr;
        }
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
        self.charge(&cycles, fetch_wait);
        const op = try self.bus.read(u16, pc);
        self.charge(&cycles, 1);
        self.regs[15] = pc +% 2;
        self.sequential_fetch = true;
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
                self.setFlags(shifted.value, shifted.carry, false);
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
                        self.setFlags(imm, self.cpsr & (1 << 29) != 0, false);
                    },
                    1 => {
                        const difference = self.regs[rd] -% imm;
                        self.setFlags(difference, self.regs[rd] >= imm, ((self.regs[rd] ^ imm) & (self.regs[rd] ^ difference) & 0x8000_0000) != 0);
                    },
                    2 => {
                        const wide = @as(u64, self.regs[rd]) + imm;
                        self.regs[rd] = @truncate(wide);
                        self.setFlags(@truncate(wide), wide > 0xffff_ffff, false);
                    },
                    else => {
                        const wide = self.regs[rd] -% imm;
                        self.regs[rd] = wide;
                        self.setFlags(wide, self.regs[rd] >= imm, ((self.regs[rd] ^ imm) & (self.regs[rd] ^ wide) & 0x8000_0000) != 0);
                    },
                }
            },
            0b01000 => { // ALU operations, or the hi-register group
                if (op & 0xfc00 == 0x4400) {
                    const action: u2 = @truncate(op >> 8);
                    const rs: u4 = (@as(u4, @truncate((op >> 3) & 0x7))) | (@as(u4, @truncate((op >> 6) & 1)) << 3);
                    const rd: u4 = (@as(u4, @truncate(op & 0x7))) | (@as(u4, @truncate((op >> 7) & 1)) << 3);
                    if (action == 3) { // BX
                        const target = self.regs[rs];
                        self.setThumb(target & 1 != 0);
                        self.regs[15] = target & ~@as(u32, 1);
                        self.charge(cycles, self.bus.waitstates.branch(self.regs[15], target & 1 == 0));
                        self.sequential_fetch = false;
                        return;
                    }
                    const a = self.regs[rd];
                    const b = self.regs[rs];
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
                    0x0 => self.regs[rd] = a & b,
                    0x1 => self.regs[rd] = a ^ b,
                    0x2, 0x3, 0x4 => {
                        const shifted = shift(a, @truncate(subop - 2), @truncate(b), true, self.cpsr & (1 << 29) != 0);
                        self.regs[rd] = shifted.value;
                        self.setFlags(shifted.value, shifted.carry, false);
                    },
                    0x5 => {
                        const wide = @as(u64, a) + @as(u64, b) + @as(u64, @intFromBool(self.cpsr & (1 << 29) != 0));
                        self.regs[rd] = @truncate(wide);
                        self.setFlags(@truncate(wide), wide > 0xffff_ffff, false);
                    },
                    0x6 => {
                        const borrow: u64 = @intFromBool(self.cpsr & (1 << 29) == 0);
                        const wide = @as(u64, a) - @as(u64, b) - borrow;
                        self.regs[rd] = @truncate(wide);
                        self.setFlags(@truncate(wide), a >= b, false);
                    },
                    0x7 => {
                        const amount: u5 = @intCast(b & 0x1f);
                        const rotated = std.math.rotr(u32, a, amount);
                        self.regs[rd] = rotated;
                        self.setFlags(rotated, rotated >> 31 != 0, false);
                    },
                    0x8 => self.setFlags(a & b, self.cpsr & (1 << 29) != 0, false),
                    0x9 => {
                        const negative = 0 -% b;
                        self.regs[rd] = negative;
                        self.setFlags(negative, b == 0, (b & 0x8000_0000) != 0);
                    },
                    0xa => {
                        const difference = a -% b;
                        self.setFlags(difference, a >= b, ((a ^ b) & (a ^ difference) & 0x8000_0000) != 0);
                    },
                    0xb => {
                        const wide = @as(u64, a) + @as(u64, b);
                        self.setFlags(@truncate(wide), wide > 0xffff_ffff, false);
                    },
                    0xc => self.regs[rd] = a | b,
                    0xd => self.regs[rd] = a *% b,
                    0xe => self.regs[rd] = a & ~b,
                    else => {
                        self.regs[rd] = ~b;
                        self.setFlags(~b, self.cpsr & (1 << 29) != 0, false);
                    },
                }
            },
            0b01001 => { // ldr rd, [pc, #imm]
                const rd: u4 = @truncate((op >> 8) & 0x7);
                const addr = ((self.regs[15] +% 2) & 0xffff_fffc) +% (@as(u32, op & 0xff) * 4);
                self.charge(cycles, self.bus.waitstates.nonseq(addr, true));
                self.regs[rd] = try self.bus.read(u32, addr);
                self.charge(cycles, 1);
            },
            0b01010, 0b01011 => try self.thumbLoadStoreRegister(op, cycles),
            0b01100, 0b01101, 0b01110, 0b01111 => { // ldr/str immediate, word
                const word_op = op & 0x0800 != 0;
                const load = op & 0x0800 != 0;
                const byte_mode = op & 0x1000 == 0;
                const imm5: u32 = (op >> 6) & 0x1f;
                const rb: u4 = @truncate((op >> 3) & 0x7);
                const rd: u4 = @truncate(op & 0x7);
                const addr = self.regs[rb] +% (if (byte_mode) imm5 else imm5 * 4);
                const wide = !byte_mode;
                self.charge(cycles, self.bus.waitstates.nonseq(addr, wide));
                if (load) {
                    self.regs[rd] = if (byte_mode) try self.bus.read(u8, addr) else try self.bus.read(u32, addr);
                    self.charge(cycles, 1);
                } else {
                    if (byte_mode) try self.bus.write(u8, addr, @truncate(self.regs[rd])) else try self.bus.write(u32, addr, self.regs[rd]);
                }
                _ = word_op;
            },
            0b10000, 0b10001 => { // ldrh/strh immediate
                const load = op & 0x0800 != 0;
                const imm5: u32 = (op >> 6) & 0x1f;
                const rb: u4 = @truncate((op >> 3) & 0x7);
                const rd: u4 = @truncate(op & 0x7);
                const addr = self.regs[rb] +% (imm5 * 2);
                self.charge(cycles, self.bus.waitstates.nonseq(addr, false));
                if (load) {
                    self.regs[rd] = try self.bus.read(u16, addr);
                    self.charge(cycles, 1);
                } else {
                    try self.bus.write(u16, addr, @truncate(self.regs[rd]));
                }
            },
            0b10010, 0b10011 => { // ldr/str sp-relative
                const load = op & 0x0800 != 0;
                const rd: u4 = @truncate((op >> 8) & 0x7);
                const addr = self.regs[13] +% (@as(u32, op & 0xff) * 4);
                self.charge(cycles, self.bus.waitstates.nonseq(addr, true));
                if (load) {
                    self.regs[rd] = try self.bus.read(u32, addr);
                    self.charge(cycles, 1);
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
                var addr = self.regs[rb];
                var first = true;
                var i: u4 = 0;
                while (i < 8) : (i += 1) {
                    if (list & (@as(u8, 1) << @as(u3, @intCast(i))) == 0) continue;
                    const wait = if (first) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
                    self.charge(cycles, wait);
                    first = false;
                    if (load) {
                        self.regs[i] = try self.bus.read(u32, addr);
                    } else {
                        try self.bus.write(u32, addr, self.regs[i]);
                    }
                    addr +%= 4;
                }
                if (load) self.charge(cycles, 1);
                if (!load) self.regs[rb] = addr;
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
        self.charge(cycles, self.bus.waitstates.nonseq(addr, true));
        self.regs[rd] = try self.bus.read(u32, addr);
        self.charge(cycles, 1);
        const kind: u2 = @truncate(op >> 9);
        _ = kind;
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
            var addr = self.regs[13] -% (count * 4);
            self.regs[13] = addr;
            var first = true;
            var i: u4 = 0;
            while (i < 8) : (i += 1) {
                if (list & (@as(u8, 1) << @as(u3, @intCast(i))) == 0) continue;
                const wait = if (first) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
                self.charge(cycles, wait);
                first = false;
                try self.bus.write(u32, addr, self.regs[i]);
                addr +%= 4;
            }
            if (lr) {
                const wait = if (first) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
                self.charge(cycles, wait);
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
                const wait = if (first) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
                self.charge(cycles, wait);
                first = false;
                self.regs[i] = try self.bus.read(u32, addr);
                addr +%= 4;
            }
            if (pc_bit) {
                const wait = if (first) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
                self.charge(cycles, wait);
                const target = try self.bus.read(u32, addr);
                // A Thumb pop that loads the PC also selects the instruction
                // set from the loaded address's low bit.
                self.setThumb(target & 1 != 0);
                self.regs[15] = target & 0xffff_fffe;
                self.charge(cycles, 1);
                self.sequential_fetch = false;
            }
            self.regs[13] = self.regs[13] +% (count * 4);
            return;
        }
        return error.UnsupportedInstruction;
    }

    fn thumbBranch(self: *Core, op: u16, cycles: *u32) Error!void {
        var offset: i32 = @as(i32, @bitCast(@as(u32, op & 0x7ff) << 21)) >> 20;
        offset = (offset << 1);
        const target = self.regs[15] +% @as(u32, @bitCast(offset));
        self.charge(cycles, self.bus.waitstates.branch(target, false));
        self.regs[15] = target;
        self.sequential_fetch = false;
    }

    fn thumbConditionalBranch(self: *Core, op: u16, cycles: *u32) Error!void {
        const cond: u4 = @truncate((op >> 8) & 0xf);
        if (cond == 0xf) {
            try self.biosCall(@truncate(op & 0xff), cycles);
            return;
        }
        if (!self.condition(cond)) return;
        const raw: i8 = @bitCast(@as(u8, @truncate(op)));
        const target = self.regs[15] +% @as(u32, @bitCast(@as(i32, raw) * 2));
        self.charge(cycles, self.bus.waitstates.branch(target, false));
        self.regs[15] = target;
        self.sequential_fetch = false;
    }

    fn thumbBl(self: *Core, op: u16, cycles: *u32) Error!void {
        if (op & 0x0800 == 0) {
            // First half: the high offset is applied to the next instruction.
            var high: i32 = @intCast(op & 0x7ff);
            if (high & 0x400 != 0) high -= 0x800;
            // The PC reads as `first half + 4`; `regs[15]` is already past the
            // first half, so the remaining two bytes are added here.
            self.bl_base = self.regs[15] +% 2 +% @as(u32, @bitCast(high << 12));
            return;
        }
        const low: u32 = @as(u32, op & 0x7ff) << 1;
        const target = (self.bl_base orelse self.regs[15]) +% low;
        self.regs[14] = self.regs[15] | 1;
        self.charge(cycles, self.bus.waitstates.branch(target, false));
        self.regs[15] = target;
        self.sequential_fetch = false;
        self.bl_base = null;
    }

    /// Block transfer: the first unit pays its region's non-sequential time and
    /// each following unit the sequential time; a load adds the internal cycle
    /// after the last unit.
    fn blockTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const load = word & (1 << 20) != 0;
        const writeback = word & (1 << 21) != 0;
        const rn: u4 = @truncate(word >> 16);
        const list: u16 = @truncate(word);
        const count: u32 = if (list == 0) 16 else @popCount(list);
        const base = self.regs[rn];
        const total = count * 4;
        const pre_bump: u32 = if (pre) 4 else 0;
        const post_bump: u32 = if (pre) 0 else 4;
        var addr: u32 = if (up) base +% pre_bump else base -% total +% post_bump;
        var first = true;
        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const bit = @as(u16, 1) << @as(u4, @intCast(i));
            if (list & bit == 0) continue;
            const register: u4 = @intCast(i);
            const wait = if (first) self.bus.waitstates.nonseq(addr, true) else self.bus.waitstates.seq(addr, true);
            self.charge(cycles, wait);
            first = false;
            if (load) {
                self.regs[register] = try self.bus.read(u32, addr);
            } else {
                try self.bus.write(u32, addr, self.regs[register]);
            }
            addr +%= 4;
        }
        if (load) self.charge(cycles, 1);
        if (writeback) self.regs[rn] = if (up) base +% total else base -% total;
    }

    /// Cycles a multiply spends on its multiplier operand: one internal cycle
    /// per significant byte, plus the accumulate and long-result cycles.
    fn multiplierCycles(value: u32) u32 {
        return 1 +
            @as(u32, @intFromBool(value > 0xff)) +
            @as(u32, @intFromBool(value > 0xffff)) +
            @as(u32, @intFromBool(value > 0xffffff));
    }

    fn multiply(self: *Core, word: u32, cycles: *u32) Error!void {
        const accumulate = word & (1 << 21) != 0;
        const set_flags = word & (1 << 20) != 0;
        const rd: u4 = @truncate(word >> 16);
        const rn: u4 = @truncate(word >> 12);
        const rs: u4 = @truncate(word >> 8);
        const rm: u4 = @truncate(word);
        const result = self.regs[rm] *% self.regs[rs] +% (if (accumulate) self.regs[rn] else 0);
        self.regs[rd] = result;
        if (set_flags) self.setMultiplicationFlags(result, self.cpsr);
        self.charge(cycles, multiplierCycles(self.regs[rs]) + @as(u32, @intFromBool(accumulate)));
    }

    fn longMultiply(self: *Core, word: u32, cycles: *u32) Error!void {
        const signed = word & (1 << 22) != 0;
        const accumulate = word & (1 << 21) != 0;
        const set_flags = word & (1 << 20) != 0;
        const hi: u4 = @truncate(word >> 16);
        const lo: u4 = @truncate(word >> 12);
        const rs: u4 = @truncate(word >> 8);
        const rm: u4 = @truncate(word);
        var wide: i64 = if (signed)
            @as(i64, @as(i32, @bitCast(self.regs[rm]))) * @as(i64, @as(i32, @bitCast(self.regs[rs])))
        else
            @as(i64, self.regs[rm]) * @as(i64, self.regs[rs]);
        if (accumulate) {
            const existing = (@as(u64, self.regs[hi]) << 32) | self.regs[lo];
            wide +%= @bitCast(existing);
        }
        self.regs[lo] = @truncate(@as(u64, @bitCast(wide)));
        self.regs[hi] = @truncate(@as(u64, @bitCast(wide)) >> 32);
        if (set_flags) {
            const negative = self.regs[hi] & 0x8000_0000 != 0;
            self.setNZ(negative, self.regs[hi] == 0 and self.regs[lo] == 0);
        }
        self.charge(cycles, multiplierCycles(self.regs[rs]) + 1 + @as(u32, @intFromBool(accumulate)));
    }

    fn setNZ(self: *Core, negative: bool, zero: bool) void {
        self.cpsr = (self.cpsr & ~@as(u32, 0xc000_0000)) |
            (if (negative) @as(u32, 1) << 31 else 0) |
            (if (zero) @as(u32, 1) << 30 else 0);
    }

    fn setMultiplicationFlags(self: *Core, result: u32, _: u32) void {
        self.setNZ(result & 0x8000_0000 != 0, result == 0);
    }

    fn branch(self: *Core, word: u32, cycles: *u32) Error!void {
        const link = word & (1 << 24) != 0;
        const offset: i32 = @as(i32, @bitCast(word << 8)) >> 6;
        if (link) self.regs[14] = self.regs[15];
        // The PC reads as `pc + 8`, and `regs[15]` is already `pc + 4`.
        const target = self.regs[15] +% 4 +% @as(u32, @bitCast(offset));
        const refill = self.bus.waitstates.branch(target, true);
        self.charge(cycles, refill);
        self.regs[15] = target;
        self.sequential_fetch = false;
    }
};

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
        0x01, 0xd0, // beq +2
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
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x12), core.cpsr & 0x1f);
    try std.testing.expect(core.cpsr & 0x80 != 0);
    try std.testing.expectEqual(@as(u32, 0x1f), core.spsr);
    try std.testing.expectEqual(@as(u32, 0x0800_0108), core.regs[14]);
}

test "an unimplemented supervisor call is reported" {
    const rom = [_]u8{ 0xff, 0x00, 0x00, 0xef }; // swi 0xff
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
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.user_sp);
    // Return through the vector slot (the fetch ignores the address).
    core.regs[15] = 0x0800_0000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1f), core.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x0800_0108), core.regs[15]);
}

test "the division service returns through the link register" {
    const rom = [_]u8{ 0x06, 0x00, 0x00, 0xef }; // swi 6
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 7;
    core.regs[1] = 2;
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 1), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[14]);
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
