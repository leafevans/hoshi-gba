// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const Core = @import("../cpu.zig").Core;

pub const Shifted = struct { value: u32, carry: bool };
pub fn condition(self: *Core, cond: u4) bool {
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

pub fn setFlags(self: *Core, result: u32, carry: bool, overflow: bool) void {
    var cpsr = self.cpsr & ~@as(u32, 0xf000_0000);
    if (result & 0x8000_0000 != 0) cpsr |= 1 << 31;
    if (result == 0) cpsr |= 1 << 30;
    if (carry) cpsr |= 1 << 29;
    if (overflow) cpsr |= 1 << 28;
    self.cpsr = cpsr;
}

pub fn setNzResult(self: *Core, result: u32) void {
    setNZ(self, result & 0x8000_0000 != 0, result == 0);
}

pub fn setCarry(self: *Core, carry: bool) void {
    self.cpsr = (self.cpsr & ~@as(u32, 0x2000_0000)) | (if (carry) @as(u32, 0x2000_0000) else 0);
}

pub fn setNzCarry(self: *Core, result: u32, carry: bool) void {
    const v = self.cpsr & 0x1000_0000;
    setFlags(self, result, carry, false);
    self.cpsr = (self.cpsr & ~@as(u32, 0x1000_0000)) | v;
}

pub fn shift(value: u32, kind: u2, raw_amount: u8, by_reg: bool, carry_in: bool) Shifted {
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

pub fn multiplierCycles(value: u32, signed: bool) u32 {
    // Short and signed-long products terminate on either zero or sign extension.
    const significant = if (signed) @min(value, ~value) else value;
    if (significant <= 0xff) return 1;
    if (significant <= 0xffff) return 2;
    if (significant <= 0xffffff) return 3;
    return 4;
}

pub fn setNZ(self: *Core, negative: bool, zero: bool) void {
    self.cpsr = (self.cpsr & ~@as(u32, 0xc000_0000)) |
        (if (negative) @as(u32, 1) << 31 else 0) |
        (if (zero) @as(u32, 1) << 30 else 0);
}
