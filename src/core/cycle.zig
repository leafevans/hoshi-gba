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
const Bus = bus_mod.Bus;

pub const Error = bus_mod.Error || error{UnsupportedInstruction};

pub const Core = struct {
    regs: [16]u32 = @splat(0),
    /// Only the condition flags and the mode bits are modelled so far.
    cpsr: u32 = 0x1f,
    /// The fetch after a branch is non-sequential.
    sequential_fetch: bool = false,
    bus: *Bus,

    pub fn init(bus: *Bus) Core {
        var core: Core = .{ .bus = bus };
        // The BIOS hands control to the cartridge at 0x08000000.
        core.regs[15] = 0x0800_0000;
        return core;
    }

    /// Execute one instruction and return the cycles it took.
    pub fn step(self: *Core) Error!u32 {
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

        const cond: u4 = @truncate(word >> 28);
        if (!self.condition(cond)) return cycles;

        // Halfword transfers share the data-processing encoding.
        if (word & 0x0e00_0000 == 0 and word & 0x90 == 0x90) {
            try self.halfTransfer(word, &cycles);
            return cycles;
        }
        switch ((word >> 25) & 0x7) {
            0, 1 => try self.dataProcessing(word),
            2, 3 => try self.singleTransfer(word, &cycles),
            5 => try self.branch(word, &cycles),
            else => return error.UnsupportedInstruction,
        }
        return cycles;
    }

    /// Charge cycles to the bus clock and to this instruction.
    fn charge(self: *Core, cycles: *u32, wait: u32) void {
        self.bus.tick(wait);
        cycles.* += wait;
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
            else => return error.UnsupportedInstruction,
        }
        if (set_flags) self.setFlags(result, carry, overflow);
        if (op != 0x8 and op != 0x9 and op != 0xa and op != 0xb) self.regs[rd] = result;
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
