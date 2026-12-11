// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! ARM7TDMI multiplier model.
//!
//! The ARM7TDMI multiplies with a radix-4 Booth multiplier: four 8-bit
//! iterations feed carry-save adders, and the C flag ends up holding the
//! carry-out of the barrel shifter that rotates the partial products. That
//! makes the flag deterministic but implementation-specific, which the test
//! suite checks; this module reproduces it.
//!
//! Ported from the reverse-engineering in
//! https://bmchtech.github.io/post/multiply/ (C source:
//! https://github.com/zaydlang/multiplication-algorithm, MIT).
const std = @import("std");

pub const Flavor = enum { short, long_signed, long_unsigned };

pub const Output = struct { value: u64, carry: bool };

const Csa = struct { output: u64, carry: u64 };
const Booth = struct { output: u64, carry: bool };

fn bit(value: u64, index: u6) u64 {
    return (value >> index) & 1;
}

fn mask(lo: u7, hi: u7) u64 {
    const size: u7 = hi - lo;
    if (size == 64) return ~@as(u64, 0);
    return ((@as(u64, 1) << @intCast(size)) - 1) << @intCast(lo);
}

fn signExtend(value: u64, from: u7, to: u7) u64 {
    if (bit(value, @intCast(from - 1)) != 0) return value | mask(from, to);
    return value;
}

fn asr(value: u64, shift: u32, size: u7) u64 {
    const extended: i64 = @bitCast(signExtend(value, size, 64));
    return @as(u64, @bitCast(extended >> @intCast(shift))) & mask(0, size);
}

const U128 = struct {
    lo: u64,
    hi: u64,

    fn ror(self: U128, shift: u6) U128 {
        const low: u6 = @intCast(shift);
        const high: u6 = @intCast(64 - @as(u7, low));
        return .{
            .lo = (self.lo >> low) | (self.hi << high),
            .hi = (self.hi >> low) | (self.lo << high),
        };
    }
};

fn boothRecode(input: u64, chunk: u3) Booth {
    const recoded: u64 = switch (chunk) {
        0, 7 => 0,
        1, 2 => input,
        3 => 2 * input,
        4 => ~(2 * input),
        5, 6 => ~input,
    };
    const carry = chunk == 4 or chunk == 5 or chunk == 6;
    return .{ .output = recoded & 0x3_ffff_ffff, .carry = carry };
}

fn recodedMultiplicands(multiplicand: u64, multiplier: u64) [4]Booth {
    var addends: [4]Booth = undefined;
    for (0..4) |i| {
        addends[i] = boothRecode(multiplicand, @truncate((multiplier >> @intCast(2 * i)) & 7));
    }
    return addends;
}

fn performCsa(a: u64, b: u64, c: u64) Csa {
    return .{ .output = a ^ b ^ c, .carry = (a & b) | (b & c) | (c & a) };
}

fn performCsaArray(acc_shift: *u64, partial_sum: u64, partial_carry: u64, addends: [4]Booth) Csa {
    var csa: Csa = .{ .output = partial_sum, .carry = partial_carry };
    var final: Csa = .{ .output = 0, .carry = 0 };
    for (0..4) |i| {
        const slot: u5 = @intCast(2 * i);
        csa.output &= 0x1_ffff_ffff;
        csa.carry &= 0x1_ffff_ffff;
        var result = performCsa(csa.output, addends[i].output & 0x1_ffff_ffff, csa.carry);
        result.carry = (result.carry << 1) | @intFromBool(addends[i].carry);
        final.output |= (result.output & 3) << slot;
        final.carry |= (result.carry & 3) << slot;
        result.output >>= 2;
        result.carry >>= 2;
        const magic = bit(acc_shift.*, 0) + (1 - bit(csa.carry, 32)) + (1 - bit(addends[i].output, 33));
        result.output |= magic << 31;
        result.carry |= (1 - bit(acc_shift.*, 1)) << 32;
        acc_shift.* >>= 2;
        csa = result;
    }
    final.output |= csa.output << 8;
    final.carry |= csa.carry << 8;
    return final;
}

fn oneCycle(acc_shift: *u64, previous: Csa, multiplicand: u64, multiplier: u64) Csa {
    const addends = recodedMultiplicands(multiplicand, multiplier);
    return performCsaArray(acc_shift, previous.output, previous.carry, addends);
}

fn signed(flavor: Flavor) bool {
    return flavor != .long_unsigned;
}

fn long(flavor: Flavor) bool {
    return flavor != .short;
}

fn terminates(multiplier: u64, flavor: Flavor) bool {
    if (signed(flavor)) return multiplier == 0x1_ffff_ffff or multiplier == 0;
    return multiplier == 0;
}

fn add(a: u32, b: u32, carry_in: bool) struct { output: u32, carry: bool } {
    const wide: u64 = @as(u64, a) + @as(u64, b) + @intFromBool(carry_in);
    const output: u32 = @truncate(wide);
    return .{ .output = output, .carry = output != wide };
}

pub fn multiply(flavor: Flavor, multiplicand: u32, multiplier: u32, accumulator: u64) Output {
    var csa: Csa = .{ .output = 0, .carry = 0 };
    const alu_carry_in = multiplier & 1 != 0;
    var mc: u64 = multiplicand;
    var mp: u64 = multiplier;
    if (signed(flavor)) {
        mc = signExtend(mc, 32, 34);
        mp = signExtend(mp, 32, 34);
    } else {
        mc &= 0x1_ffff_ffff;
        mp &= 0x1_ffff_ffff;
    }

    csa.carry = if (mp & 1 != 0) ~mc else 0;
    csa.output = accumulator;
    var acc_shift: u64 = accumulator >> 34;

    var partial_sum: U128 = .{ .lo = csa.output & 1, .hi = 0 };
    var partial_carry: U128 = .{ .lo = csa.carry & 1, .hi = 0 };
    csa.output >>= 1;
    csa.carry >>= 1;
    partial_sum = partial_sum.ror(1);
    partial_carry = partial_carry.ror(1);

    var iterations: u32 = 0;
    while (true) {
        csa = oneCycle(&acc_shift, csa, mc, mp);
        partial_sum.lo |= csa.output & 0xff;
        partial_carry.lo |= csa.carry & 0xff;
        csa.output >>= 8;
        csa.carry >>= 8;
        partial_sum = partial_sum.ror(8);
        partial_carry = partial_carry.ror(8);
        mp = asr(mp, 8, 33);
        iterations += 1;
        if (terminates(mp, flavor)) break;
    }
    partial_sum.lo |= csa.output;
    partial_carry.lo |= csa.carry;

    const correction_ror: u6 = switch (iterations) {
        1 => 23,
        2 => 15,
        3 => 7,
        4 => 31,
        else => unreachable,
    };
    partial_sum = partial_sum.ror(correction_ror);
    partial_carry = partial_carry.ror(correction_ror);

    if (long(flavor)) {
        if (iterations == 4) {
            const low = add(@truncate(partial_sum.hi), @truncate(partial_carry.hi), alu_carry_in);
            const high = add(@truncate(partial_sum.hi >> 32), @truncate(partial_carry.hi >> 32), low.carry);
            return .{
                .value = (@as(u64, high.output) << 32) | low.output,
                .carry = bit(partial_carry.hi, 63) != 0,
            };
        }
        const low = add(@truncate(partial_sum.hi >> 32), @truncate(partial_carry.hi >> 32), alu_carry_in);
        const shift: u6 = @intCast(1 + 8 * iterations + 1);
        partial_carry.lo = signExtend(partial_carry.lo, @intCast(shift), 64);
        partial_sum.lo |= acc_shift << @intCast(shift);
        const high = add(@truncate(partial_sum.lo), @truncate(partial_carry.lo), low.carry);
        return .{
            .value = (@as(u64, high.output) << 32) | low.output,
            .carry = bit(partial_carry.hi, 63) != 0,
        };
    }
    if (iterations == 4) {
        const result = add(@truncate(partial_sum.hi), @truncate(partial_carry.hi), alu_carry_in);
        return .{ .value = result.output, .carry = bit(partial_carry.hi, 31) != 0 };
    }
    const result = add(@truncate(partial_sum.hi >> 32), @truncate(partial_carry.hi >> 32), alu_carry_in);
    return .{ .value = result.output, .carry = bit(partial_carry.hi, 63) != 0 };
}

pub fn mul(rm: u32, rs: u32) Output {
    return multiply(.short, rm, rs, 0);
}

pub fn mla(rm: u32, rs: u32, rn: u32) Output {
    return multiply(.short, rm, rs, rn);
}

pub fn umull(rm: u32, rs: u32) Output {
    return multiply(.long_unsigned, rm, rs, 0);
}

pub fn smull(rm: u32, rs: u32) Output {
    return multiply(.long_signed, rm, rs, 0);
}

pub fn umlal(rd_lo: u32, rd_hi: u32, rm: u32, rs: u32) Output {
    return multiply(.long_unsigned, rm, rs, (@as(u64, rd_hi) << 32) | rd_lo);
}

pub fn smlal(rd_lo: u32, rd_hi: u32, rm: u32, rs: u32) Output {
    return multiply(.long_signed, rm, rs, (@as(u64, rd_hi) << 32) | rd_lo);
}

test "plain multiplies keep their products" {
    try std.testing.expectEqual(@as(u64, 6), mul(2, 3).value);
    try std.testing.expectEqual(@as(u64, 10), mla(2, 3, 4).value);
    try std.testing.expectEqual(@as(u64, 0xffff_fffe_0000_0001), umull(0xffff_ffff, 0xffff_ffff).value);
    try std.testing.expect(umull(0xffff_ffff, 0xffff_ffff).carry);
    try std.testing.expect(!smull(0xffff_ffff, 0xffff_ffff).carry);
}

test "matches the suite multiply-long vectors" {
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000000, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000000, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000000, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000000, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000001, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000001, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000001, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000001, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0xffffffff, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0xffffffff, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0xffffffff, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0xffffffff, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x7fffffff, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x7fffffff, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x7fffffff, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x7fffffff, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x80000000, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000000, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x80000000, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x80000000, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x80000001, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000001, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x80000001, 0x00000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x80000001, 0x00000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000000, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000000, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000000, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000000, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000001), smull(0x00000001, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000001, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000001), umull(0x00000001, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000001, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffffffffffff), smull(0xffffffff, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0xffffffff, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x00000000ffffffff), umull(0xffffffff, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0xffffffff, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x000000007fffffff), smull(0x7fffffff, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x7fffffff, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x000000007fffffff), umull(0x7fffffff, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x7fffffff, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffff80000000), smull(0x80000000, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000000, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000080000000), umull(0x80000000, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x80000000, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffff80000001), smull(0x80000001, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000001, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000080000001), umull(0x80000001, 0x00000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x80000001, 0x00000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000000, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000000, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000000, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000000, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffffffffffff), smull(0x00000001, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000001, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x00000000ffffffff), umull(0x00000001, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000001, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000001), smull(0xffffffff, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0xffffffff, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0xfffffffe00000001), umull(0xffffffff, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, true), umull(0xffffffff, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffff80000001), smull(0x7fffffff, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x7fffffff, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x7ffffffe80000001), umull(0x7fffffff, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x7fffffff, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000080000000), smull(0x80000000, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000000, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x7fffffff80000000), umull(0x80000000, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x80000000, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x000000007fffffff), smull(0x80000001, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000001, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x800000007fffffff), umull(0x80000001, 0xffffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x80000001, 0xffffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000000, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000000, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000000, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000000, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x000000007fffffff), smull(0x00000001, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x00000001, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x000000007fffffff), umull(0x00000001, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000001, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffff80000001), smull(0xffffffff, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, true), smull(0xffffffff, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x7ffffffe80000001), umull(0xffffffff, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, true), umull(0xffffffff, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff00000001), smull(0x7fffffff, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x7fffffff, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff00000001), umull(0x7fffffff, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x7fffffff, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0xc000000080000000), smull(0x80000000, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x80000000, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff80000000), umull(0x80000000, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x80000000, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0xc0000000ffffffff), smull(0x80000001, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x80000001, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffffffffffff), umull(0x80000001, 0x7fffffff).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x80000001, 0x7fffffff).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000000, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x00000000, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000000, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000000, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffff80000000), smull(0x00000001, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x00000001, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000080000000), umull(0x00000001, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000001, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000080000000), smull(0xffffffff, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0xffffffff, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x7fffffff80000000), umull(0xffffffff, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, true), umull(0xffffffff, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0xc000000080000000), smull(0x7fffffff, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x7fffffff, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff80000000), umull(0x7fffffff, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x7fffffff, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x4000000000000000), smull(0x80000000, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000000, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x4000000000000000), umull(0x80000000, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x80000000, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff80000000), smull(0x80000001, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000001, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x4000000080000000), umull(0x80000001, 0x80000000).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x80000001, 0x80000000).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), smull(0x00000000, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x00000000, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000000000000), umull(0x00000000, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000000, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0xffffffff80000001), smull(0x00000001, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x00000001, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x0000000080000001), umull(0x00000001, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x00000001, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x000000007fffffff), smull(0xffffffff, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0xffffffff, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x800000007fffffff), umull(0xffffffff, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, true), umull(0xffffffff, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0xc0000000ffffffff), smull(0x7fffffff, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, true), smull(0x7fffffff, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffffffffffff), umull(0x7fffffff, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, false), umull(0x7fffffff, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff80000000), smull(0x80000000, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000000, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x4000000080000000), umull(0x80000000, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x80000000, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x3fffffff00000001), smull(0x80000001, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, false), smull(0x80000001, 0x80000001).carry);
    try std.testing.expectEqual(@as(u64, 0x4000000100000001), umull(0x80000001, 0x80000001).value);
    try std.testing.expectEqual(@as(bool, true), umull(0x80000001, 0x80000001).carry);
}
