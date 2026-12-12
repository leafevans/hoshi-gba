// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const bus_mod = @import("../bus.zig");
const arm_mul = @import("../arm_mul.zig");
const Core = @import("../cpu.zig").Core;
const Error = @import("../cpu.zig").Error;
const alu = @import("alu.zig");
const registers = @import("registers.zig");
const exception = @import("exception.zig");

pub fn step(self: *Core) Error!u32 {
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
    if (!alu.condition(self, cond)) return cycles;

    // Halfword transfers, multiplies, and block transfers share the
    // data-processing encoding and are told apart by their fixed bits.
    // Multiplies share the bit pattern of halfword transfers and are told
    // apart by bits 6:5, which are zero for a multiply.
    if (word & 0x0fc0_00f0 == 0x0000_0090) {
        try multiply(self, word, &cycles);
        return cycles;
    }
    if (word & 0x0f80_00f0 == 0x0080_0090) {
        try longMultiply(self, word, &cycles);
        return cycles;
    }
    if (word & 0x0fb0_0ff0 == 0x0100_0090) {
        try swap(self, word, &cycles);
        return cycles;
    }
    if (word & 0x0e00_0000 == 0 and word & 0x90 == 0x90) {
        try halfTransfer(self, word, &cycles);
        return cycles;
    }
    // SWI runs the BIOS service directly; without a BIOS image the vector
    // would fault.
    if (word & 0x0f00_0000 == 0x0f00_0000) {
        try exception.biosCall(self, @truncate(word >> 16), &cycles);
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
        registers.mrs(self, word);
        return cycles;
    }
    if (word & 0x0fb0_fff0 == 0x0120_f000 or word & 0x0fb0_f000 == 0x0320_f000) {
        registers.msr(self, word);
        return cycles;
    }
    if (word & 0x0fff_fff0 == 0x012f_ff30) {
        exception.undefinedInstruction(self, &cycles);
        return cycles;
    }
    if (word & 0x0fff_fff0 == 0x012f_ff10) {
        const rm: u4 = @truncate(word);
        self.exchange(registers.readReg(self, rm), &cycles);
        return cycles;
    }
    switch ((word >> 25) & 0x7) {
        0, 1 => {
            try dataProcessing(self, word);
            if (!self.sequential_fetch) self.charge(&cycles, 2 + self.bus.waitstates.branch(self.regs[15], self.cpsr & 0x20 == 0));
        },
        2, 3 => try singleTransfer(self, word, &cycles),
        4 => try blockTransfer(self, word, &cycles),
        5 => try branch(self, word, &cycles),
        else => exception.undefinedInstruction(self, &cycles),
    }
    return cycles;
}

pub fn operand2(self: *Core, word: u32, carry_in: bool) alu.Shifted {
    if (word & (1 << 25) != 0) {
        const imm = word & 0xff;
        const rot: u5 = @intCast(((word >> 8) & 0xf) * 2);
        const value = std.math.rotr(u32, imm, rot);
        return .{ .value = value, .carry = if (rot == 0) carry_in else value >> 31 != 0 };
    }
    const rm: u4 = @truncate(word);
    const value = registers.readReg(self, rm);
    if (word & (1 << 4) != 0) {
        // Register-specified shift.
        const rs: u4 = @truncate(word >> 8);
        return alu.shift(if (rm == 15) value +% 4 else value, @truncate(word >> 5), @truncate(registers.readReg(self, rs)), true, carry_in);
    }
    // Immediate shift amount is bits 11:7.
    return alu.shift(value, @truncate(word >> 5), @truncate((word >> 7) & 0x1f), false, carry_in);
}

pub fn dataProcessing(self: *Core, word: u32) Error!void {
    const op: u4 = @truncate(word >> 21);
    const set_flags = word & (1 << 20) != 0;
    const rn: u4 = @truncate(word >> 16);
    const rd: u4 = @truncate(word >> 12);
    const carry_in = self.cpsr & (1 << 29) != 0;
    const operand = operand2(self, word, carry_in);
    const reg_shift = word & (1 << 25) == 0 and word & (1 << 4) != 0;
    const a = if (reg_shift and rn == 15) self.regs[15] +% 8 else registers.readReg(self, rn);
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
            alu.setNzCarry(self, result, operand.carry);
            exception.restoreSpsrForCompare(self, rd);
            return;
        },
        0x9 => { // TEQ
            result = a ^ b;
            alu.setNzCarry(self, result, operand.carry);
            exception.restoreSpsrForCompare(self, rd);
            return;
        },
        0xa => { // CMP
            result = a -% b;
            carry = a >= b;
            overflow = ((a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            alu.setFlags(self, result, carry, overflow);
            exception.restoreSpsrForCompare(self, rd);
            return;
        },
        0xb => { // CMN
            const wide = @as(u64, a) + @as(u64, b);
            result = @truncate(wide);
            carry = wide > 0xffff_ffff;
            overflow = (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0;
            alu.setFlags(self, result, carry, overflow);
            exception.restoreSpsrForCompare(self, rd);
            return;
        },
        0xc => result = a | b, // ORR
        0xd => result = b, // MOV
        0xe => result = a & ~b, // BIC
        0xf => result = ~b, // MVN
    }
    if (set_flags) switch (op) {
        0x0, 0x1, 0xc, 0xd, 0xe, 0xf => alu.setNzCarry(self, result, operand.carry),
        else => alu.setFlags(self, result, carry, overflow),
    };
    if (op != 0x8 and op != 0x9 and op != 0xa and op != 0xb) {
        if (rd == 15) {
            self.regs[15] = result;
            self.sequential_fetch = false;
            if (set_flags) exception.returnFromException(self);
        } else {
            self.regs[rd] = result;
        }
    }
}

pub fn swap(self: *Core, word: u32, cycles: *u32) Error!void {
    const rn: u4 = @truncate(word >> 16);
    const rd: u4 = @truncate(word >> 12);
    const rm: u4 = @truncate(word);
    if (rn == 15 or rd == 15) return error.UnsupportedInstruction;
    const address = registers.readReg(self, rn);
    const value = if (rm == 15) registers.readReg(self, rm) else self.regs[rm];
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

pub fn singleTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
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
        const value = registers.readReg(self, @as(u4, @truncate(word)));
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
    const base = registers.readReg(self, rn);
    const adjusted = if (up) base +% offset else base -% offset;
    const address = if (pre) adjusted else base;
    const wide = !byte_mode;
    self.chargeData(cycles, address, self.bus.waitstates.nonseq(address, wide) + @as(u32, @intFromBool(!load)));
    if (load) {
        const value = try self.loadData(address, if (byte_mode) .byte else .word);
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

pub fn halfTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
    const pre = word & (1 << 24) != 0;
    const up = word & (1 << 23) != 0;
    const immediate = word & (1 << 22) != 0;
    const writeback = word & (1 << 21) != 0;
    const load = word & (1 << 20) != 0;
    const rn: u4 = @truncate(word >> 16);
    const rd: u4 = @truncate(word >> 12);
    const sh: u2 = @truncate(word >> 5);
    const high: u32 = (word >> 4) & 0xf0;
    const offset = if (immediate) high | (word & 0xf) else registers.readReg(self, @as(u4, @truncate(word)));
    const base = registers.readReg(self, rn);
    const adjusted = if (up) base +% offset else base -% offset;
    const address = if (pre) adjusted else base;
    // Sample the load at the beginning of its data beat. Stores commit at the end.
    self.chargeData(cycles, address, self.bus.waitstates.nonseq(address, false) + @as(u32, @intFromBool(!load)));
    if (load) {
        const value = try self.loadData(address, switch (sh) {
            1 => .half,
            2 => .signed_byte,
            3 => .signed_half,
            else => return error.UnsupportedInstruction,
        });
        if (!pre or writeback) self.regs[rn] = adjusted;
        self.regs[rd] = value;
        self.chargeInternal(cycles, 2); // data beat and load interlock
        if (rd == 15) self.sequential_fetch = false;
    } else {
        if (sh != 1) return exception.undefinedInstruction(self, cycles);
        const value = if (rd == 15) self.regs[15] +% 8 else self.regs[rd];
        try self.bus.write(u16, address, @truncate(value));
        if (!pre or writeback) self.regs[rn] = adjusted;
    }
}

pub fn blockTransfer(self: *Core, word: u32, cycles: *u32) Error!void {
    const pre = word & (1 << 24) != 0;
    const up = word & (1 << 23) != 0;
    const psr_user = word & (1 << 22) != 0;
    const writeback = word & (1 << 21) != 0;
    const load = word & (1 << 20) != 0;
    const rn: u4 = @truncate(word >> 16);
    const list: u16 = @truncate(word);
    const empty = list == 0;
    const count: u32 = if (empty) 16 else @popCount(list);
    const base = registers.readReg(self, rn);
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
        registers.switchMode(self, 0x10);
    }
    defer if (user_bank and @as(u5, @truncate(self.cpsr)) != saved_mode) {
        registers.switchMode(self, saved_mode);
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
            exception.returnFromException(self);
        }
        // LDM^ restores the instruction set before fetching the return target.
        const thumb = self.cpsr & 0x20 != 0;
        self.regs[15] &= if (thumb) @as(u32, 0xffff_fffe) else @as(u32, 0xffff_fffc);
        self.charge(cycles, 2 + self.bus.waitstates.branch(self.regs[15], !thumb));
        self.fetch_overlap = 0;
        self.sequential_fetch = true;
    }
}

pub fn multiply(self: *Core, word: u32, cycles: *u32) Error!void {
    const accumulate = word & (1 << 21) != 0;
    const set_flags = word & (1 << 20) != 0;
    const rd: u4 = @truncate(word >> 16);
    const rn: u4 = @truncate(word >> 12);
    const rs: u4 = @truncate(word >> 8);
    const rm: u4 = @truncate(word);
    const multiplier = registers.readReg(self, rs);
    // The flag behaviour (including the C carry-out) follows the hardware
    // multiplier model the aggregate core uses.
    const product = if (accumulate)
        arm_mul.mla(registers.readReg(self, rm), multiplier, registers.readReg(self, rn))
    else
        arm_mul.mul(registers.readReg(self, rm), multiplier);
    self.regs[rd] = @truncate(product.value);
    if (set_flags) {
        alu.setNzResult(self, self.regs[rd]);
        alu.setCarry(self, product.carry);
    }
    self.chargeMultiply(cycles, alu.multiplierCycles(multiplier, true) + @as(u32, @intFromBool(accumulate)));
}

pub fn longMultiply(self: *Core, word: u32, cycles: *u32) Error!void {
    const signed = word & (1 << 22) != 0;
    const accumulate = word & (1 << 21) != 0;
    const set_flags = word & (1 << 20) != 0;
    const hi: u4 = @truncate(word >> 16);
    const lo: u4 = @truncate(word >> 12);
    const rs: u4 = @truncate(word >> 8);
    const rm: u4 = @truncate(word);
    const m_val = registers.readReg(self, rm);
    const s_val = registers.readReg(self, rs);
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
        alu.setNZ(self, product.value >> 63 != 0, product.value == 0);
        alu.setCarry(self, product.carry);
    }
    self.chargeMultiply(cycles, alu.multiplierCycles(s_val, signed) + 1 + @as(u32, @intFromBool(accumulate)));
}

pub fn branch(self: *Core, word: u32, cycles: *u32) Error!void {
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
