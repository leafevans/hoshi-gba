// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const bus_mod = @import("../bus.zig");
const Core = @import("../cpu.zig").Core;
const Error = @import("../cpu.zig").Error;
const alu = @import("alu.zig");
const registers = @import("registers.zig");
const exception = @import("exception.zig");

pub fn thumbStep(self: *Core) Error!u32 {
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
    try thumbExecute(self, op, &cycles);
    return cycles;
}

pub fn thumbExecute(self: *Core, op: u16, cycles: *u32) Error!void {
    const top5 = op >> 11;
    switch (top5) {
        0b00000, 0b00001, 0b00010 => { // shift by immediate
            const kind: u2 = @truncate(op >> 11);
            const rd: u4 = @truncate(op & 0x7);
            const rs: u4 = @truncate((op >> 3) & 0x7);
            const amount: u5 = @intCast((op >> 6) & 0x1f);
            const shifted = alu.shift(self.regs[rs], kind, amount, false, self.cpsr & (1 << 29) != 0);
            self.regs[rd] = shifted.value;
            alu.setNzCarry(self, shifted.value, shifted.carry);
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
                alu.setFlags(self, a -% operand, a >= operand, ((a ^ operand) & (a ^ (a -% operand)) & 0x8000_0000) != 0);
            } else {
                const wide = @as(u64, a) + @as(u64, operand);
                self.regs[rd] = @truncate(wide);
                alu.setFlags(self, @truncate(wide), wide > 0xffff_ffff, (~(a ^ operand) & (a ^ @as(u32, @truncate(wide))) & 0x8000_0000) != 0);
            }
        },
        0b00100, 0b00101, 0b00110, 0b00111 => { // move/compare/add/subtract immediate
            const kind: u2 = @truncate(op >> 11);
            const rd: u4 = @truncate((op >> 8) & 0x7);
            const imm: u32 = op & 0xff;
            switch (kind) {
                0 => {
                    self.regs[rd] = imm;
                    alu.setNzResult(self, imm);
                },
                1 => {
                    const difference = self.regs[rd] -% imm;
                    alu.setFlags(self, difference, self.regs[rd] >= imm, ((self.regs[rd] ^ imm) & (self.regs[rd] ^ difference) & 0x8000_0000) != 0);
                },
                2 => {
                    const a = self.regs[rd];
                    const wide = @as(u64, a) + imm;
                    self.regs[rd] = @truncate(wide);
                    alu.setFlags(self, @truncate(wide), wide > 0xffff_ffff, (~(a ^ imm) & (a ^ @as(u32, @truncate(wide))) & 0x8000_0000) != 0);
                },
                else => {
                    const a = self.regs[rd];
                    const result = a -% imm;
                    self.regs[rd] = result;
                    alu.setFlags(self, result, a >= imm, ((a ^ imm) & (a ^ result) & 0x8000_0000) != 0);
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
                    self.exchange(registers.readReg(self, rs), cycles);
                    return;
                }
                const a = registers.readReg(self, rd);
                const b = registers.readReg(self, rs);
                switch (action) {
                    0 => self.regs[rd] = a +% b,
                    1 => {
                        const difference = a -% b;
                        alu.setFlags(self, difference, a >= b, ((a ^ b) & (a ^ difference) & 0x8000_0000) != 0);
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
                    alu.setNzResult(self, self.regs[rd]);
                },
                0x1 => {
                    self.regs[rd] = a ^ b;
                    alu.setNzResult(self, self.regs[rd]);
                },
                0x2, 0x3, 0x4 => {
                    const shifted = alu.shift(a, @truncate(subop - 2), @truncate(b), true, self.cpsr & (1 << 29) != 0);
                    self.regs[rd] = shifted.value;
                    alu.setNzCarry(self, shifted.value, shifted.carry);
                },
                0x5 => { // ADC
                    const carry_in = self.cpsr & (1 << 29) != 0;
                    const wide = @as(u64, a) + @as(u64, b) + @as(u64, @intFromBool(carry_in));
                    const result = @as(u32, @truncate(wide));
                    self.regs[rd] = result;
                    alu.setFlags(self, result, wide > 0xffff_ffff, (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0);
                },
                0x6 => { // SBC
                    const borrow: u64 = @intFromBool(self.cpsr & (1 << 29) == 0);
                    const wide = @as(u64, a) -% @as(u64, b) -% borrow;
                    const result = @as(u32, @truncate(wide));
                    self.regs[rd] = result;
                    alu.setFlags(self, result, @as(u64, a) >= @as(u64, b) + borrow, ((a ^ b) & (a ^ result) & 0x8000_0000) != 0);
                },
                0x7 => { // ROR
                    // A zero low byte leaves the value and flags alone; a
                    // multiple of 32 rotates by none but sets C from bit 31.
                    const s: u8 = @truncate(b);
                    const s5: u5 = @truncate(s);
                    const rotated = if (s == 0) a else std.math.rotr(u32, a, s5);
                    self.regs[rd] = rotated;
                    alu.setNzResult(self, rotated);
                    if (s != 0) {
                        const carry = if (s5 == 0) a >> 31 != 0 else rotated >> 31 != 0;
                        alu.setCarry(self, carry);
                    }
                },
                0x8 => alu.setNzResult(self, a & b), // TST
                0x9 => { // NEG
                    const negative = 0 -% b;
                    self.regs[rd] = negative;
                    alu.setFlags(self, negative, b == 0, (b & negative & 0x8000_0000) != 0);
                },
                0xa => { // CMP
                    const difference = a -% b;
                    alu.setFlags(self, difference, a >= b, ((a ^ b) & (a ^ difference) & 0x8000_0000) != 0);
                },
                0xb => { // CMN
                    const wide = @as(u64, a) + @as(u64, b);
                    const result = @as(u32, @truncate(wide));
                    alu.setFlags(self, result, wide > 0xffff_ffff, (~(a ^ b) & (a ^ result) & 0x8000_0000) != 0);
                },
                0xc => {
                    self.regs[rd] = a | b;
                    alu.setNzResult(self, self.regs[rd]);
                },
                0xd => {
                    self.chargeMultiply(cycles, alu.multiplierCycles(a, true));
                    self.regs[rd] = a *% b;
                    alu.setNzResult(self, self.regs[rd]);
                },
                0xe => {
                    self.regs[rd] = a & ~b;
                    alu.setNzResult(self, self.regs[rd]);
                },
                else => {
                    self.regs[rd] = ~b;
                    alu.setNzResult(self, self.regs[rd]);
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
        0b01010, 0b01011 => try thumbLoadStoreRegister(self, op, cycles),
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
                self.regs[rd] = try self.loadData(addr, if (byte_mode) .byte else .word);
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
        0b10110, 0b10111 => try thumbMisc(self, op, cycles),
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
        0b11010, 0b11011 => try thumbConditionalBranch(self, op, cycles),
        0b11100 => try thumbBranch(self, op, cycles),
        0b11110, 0b11111 => try thumbBl(self, op, cycles),
        else => return error.UnsupportedInstruction,
    }
}

pub fn thumbLoadStoreRegister(self: *Core, op: u16, cycles: *u32) Error!void {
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
            1 => self.regs[rd] = try self.loadData(addr, .signed_byte),
            2 => self.regs[rd] = try self.loadData(addr, .half),
            3 => self.regs[rd] = try self.loadData(addr, .signed_half),
        }
        if (kind != 0) self.chargeInternal(cycles, 1);
        return;
    }
    const load = op & (1 << 11) != 0;
    const byte_mode = op & (1 << 10) != 0;
    self.chargeData(cycles, addr, 1 + self.bus.waitstates.nonseq(addr, !byte_mode));
    if (load) {
        self.regs[rd] = try self.loadData(addr, if (byte_mode) .byte else .word);
        self.chargeInternal(cycles, 1);
    } else {
        if (byte_mode) try self.bus.write(u8, addr, @truncate(self.regs[rd])) else try self.bus.write(u32, addr, self.regs[rd]);
    }
}

pub fn thumbMisc(self: *Core, op: u16, cycles: *u32) Error!void {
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

pub fn thumbBranch(self: *Core, op: u16, cycles: *u32) Error!void {
    const raw: i11 = @bitCast(@as(u11, @truncate(op)));
    // Thumb PC reads as `instruction + 4`; `regs[15]` is `instruction + 2`.
    const target = self.regs[15] +% 2 +% @as(u32, @bitCast(@as(i32, raw) * 2));
    self.charge(cycles, 2 + self.bus.waitstates.branch(target, false));
    self.regs[15] = target;
    self.fetch_overlap = 0;
    self.sequential_fetch = true;
}

pub fn thumbConditionalBranch(self: *Core, op: u16, cycles: *u32) Error!void {
    const cond: u4 = @truncate((op >> 8) & 0xf);
    if (cond == 0xf) {
        try exception.biosCall(self, @truncate(op & 0xff), cycles);
        return;
    }
    if (!alu.condition(self, cond)) return;
    const raw: i8 = @bitCast(@as(u8, @truncate(op)));
    const target = self.regs[15] +% 2 +% @as(u32, @bitCast(@as(i32, raw) * 2));
    self.charge(cycles, 2 + self.bus.waitstates.branch(target, false));
    self.regs[15] = target;
    self.fetch_overlap = 0;
    self.sequential_fetch = true;
}

pub fn thumbBl(self: *Core, op: u16, cycles: *u32) Error!void {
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
