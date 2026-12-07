//! ARM7TDMI interpreter for the ARM instruction subset used by the Mode 3 fixture.
const std = @import("std");
const Bus = @import("bus.zig").Bus;
const bus_mod = @import("bus.zig");

pub const Error = bus_mod.Error || error{UnsupportedInstruction};

pub const Cpu = struct {
    regs: [16]u32 = @splat(0),
    n: bool = false,
    z: bool = false,
    c: bool = false,
    v: bool = false,
    thumb: bool = false,
    instruction: ?u32 = null,

    pub fn init() Cpu {
        var cpu: Cpu = .{};
        cpu.regs[13] = 0x0300_7f00;
        cpu.regs[15] = bus_mod.rom_base;
        return cpu;
    }

    pub fn step(self: *Cpu, bus: *Bus) Error!u32 {
        const pc = self.regs[15];
        self.instruction = null;
        // BX changes execution state, but Thumb decoding is outside this milestone.
        if (self.thumb) {
            self.instruction = try bus.read(u16, pc);
            return error.UnsupportedInstruction;
        }
        const word = try bus.read(u32, pc);
        self.instruction = word;
        if (word >> 28 == 15) return error.UnsupportedInstruction;
        if (!self.condition(@truncate(word >> 28))) {
            self.regs[15] = pc +% 4;
            return 1;
        }
        if (word & 0x0fff_fff0 == 0x012f_ff10) {
            const destination = self.reg(@truncate(word));
            self.thumb = destination & 1 != 0;
            self.regs[15] = destination & (if (self.thumb) @as(u32, 0xffff_fffe) else 0xffff_fffc);
            return 3;
        }
        if (word & 0x0e00_0000 == 0x0a00_0000) {
            const offset: i24 = @bitCast(@as(u24, @truncate(word)));
            if (word & (1 << 24) != 0) self.regs[14] = pc +% 4;
            self.regs[15] = pc +% 8 +% @as(u32, @bitCast(@as(i32, offset) * 4));
            return 3;
        }
        const cycles = if (word & 0x0e40_0090 == 0x0040_0090 and word & 0x60 == 0x20)
            try self.transfer(bus, word, .half)
        else if (word & 0x0e00_0000 == 0x0400_0000)
            try self.transfer(bus, word, if (word & (1 << 22) != 0) .byte else .word)
        else if (word & 0x0c00_0000 == 0 and (word & (1 << 25) != 0 or word & 0x10 == 0))
            try self.dataProcessing(word)
        else
            return error.UnsupportedInstruction;
        self.regs[15] = pc +% 4;
        return cycles;
    }

    fn reg(self: *const Cpu, index: u4) u32 {
        return self.regs[index] +% (if (index == 15) @as(u32, 8) else 0);
    }

    fn condition(self: *const Cpu, cond: u4) bool {
        const yes = switch (@as(u3, @truncate(cond >> 1))) {
            0 => self.z,
            1 => self.c,
            2 => self.n,
            3 => self.v,
            4 => self.c and !self.z,
            5 => self.n == self.v,
            6 => !self.z and self.n == self.v,
            7 => true,
        };
        return yes != (cond & 1 != 0);
    }

    const Operand = struct { value: u32, carry: bool };

    fn operand(self: *const Cpu, word: u32) Operand {
        if (word & (1 << 25) != 0) {
            const rotation: u5 = @as(u5, @truncate(word >> 8)) *% 2;
            const result = std.math.rotr(u32, word & 0xff, rotation);
            return .{ .value = result, .carry = if (rotation == 0) self.c else result >> 31 != 0 };
        }
        const value = self.reg(@truncate(word));
        const amount: u5 = @truncate(word >> 7);
        const sign = value >> 31 != 0;
        return switch (@as(u2, @truncate(word >> 5))) {
            0 => if (amount == 0) .{ .value = value, .carry = self.c } else .{ .value = value << amount, .carry = value >> (0 -% amount) & 1 != 0 },
            1 => if (amount == 0) .{ .value = 0, .carry = sign } else .{ .value = value >> amount, .carry = value >> (amount - 1) & 1 != 0 },
            2 => if (amount == 0) .{ .value = if (sign) 0xffff_ffff else 0, .carry = sign } else .{ .value = @bitCast(@as(i32, @bitCast(value)) >> amount), .carry = value >> (amount - 1) & 1 != 0 },
            3 => if (amount == 0) .{ .value = value >> 1 | (@as(u32, @intFromBool(self.c)) << 31), .carry = value & 1 != 0 } else .{ .value = std.math.rotr(u32, value, amount), .carry = value >> (amount - 1) & 1 != 0 },
        };
    }

    fn dataProcessing(self: *Cpu, word: u32) Error!u32 {
        const op: u4 = @truncate(word >> 21);
        const flags = word & (1 << 20) != 0;
        const rd: u4 = @truncate(word >> 12);
        const writes_result = op != 8 and op != 10;
        if ((writes_result and rd == 15) or (!writes_result and (!flags or rd != 0))) return error.UnsupportedInstruction;
        const a = self.reg(@truncate(word >> 16));
        const shifted = self.operand(word);
        const b = shifted.value;
        const result = switch (op) {
            0, 8 => a & b,
            1 => a ^ b,
            2, 10 => a -% b,
            4 => a +% b,
            12 => a | b,
            13 => b,
            14 => a & ~b,
            15 => ~b,
            else => return error.UnsupportedInstruction,
        };
        if (writes_result) self.regs[rd] = result;
        if (flags) {
            self.n = result >> 31 != 0;
            self.z = result == 0;
            switch (op) {
                2, 10 => {
                    self.c = a >= b;
                    self.v = ((a ^ b) & (a ^ result)) >> 31 != 0;
                },
                4 => {
                    self.c = result < a;
                    self.v = (~(a ^ b) & (a ^ result)) >> 31 != 0;
                },
                else => self.c = shifted.carry,
            }
        }
        return 1;
    }

    const Width = enum { byte, half, word };

    fn transfer(self: *Cpu, bus: *Bus, word: u32, width: Width) Error!u32 {
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const pre = word & (1 << 24) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        if (rd == 15 or (!pre and writeback) or ((!pre or writeback) and (rn == 15 or (load and rn == rd)))) return error.UnsupportedInstruction;
        const offset = if (width == .half) ((word >> 4) & 0xf0) | (word & 0xf) else word & 0xfff;
        const base = self.reg(rn);
        const adjusted = if (word & (1 << 23) != 0) base +% offset else base -% offset;
        const address = if (pre) adjusted else base;
        if (load) {
            self.regs[rd] = switch (width) {
                .byte => try bus.read(u8, address),
                .half => try bus.read(u16, address),
                .word => try bus.read(u32, address),
            };
        } else {
            switch (width) {
                .byte => try bus.write(u8, address, @truncate(self.regs[rd])),
                .half => try bus.write(u16, address, @truncate(self.regs[rd])),
                .word => try bus.write(u32, address, self.regs[rd]),
            }
        }
        if (!pre or writeback) self.regs[rn] = adjusted;
        return if (load) 3 else 2;
    }
};

test "ARM ADD wraps and sets flags followed by a conditional MOV" {
    // adds r0, r0, #1; movne r1, #1; moveq r1, #2
    const rom = [_]u8{ 1, 0, 0x90, 0xe2, 1, 0x10, 0xa0, 0x13, 2, 0x10, 0xa0, 0x03 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[0] = 0xffff_ffff;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expect(cpu.z and cpu.c and !cpu.v and !cpu.n);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 2), cpu.regs[1]);
}

test "ARM BX selects Thumb state and aligns its target" {
    const rom = [_]u8{ 0x10, 0xff, 0x2f, 0xe1, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[0] = bus_mod.rom_base + 5;
    _ = try cpu.step(&bus);
    try std.testing.expect(cpu.thumb);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try std.testing.expectError(error.UnsupportedInstruction, cpu.step(&bus));
}
