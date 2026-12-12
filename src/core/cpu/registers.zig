// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const Core = @import("../cpu.zig").Core;

pub const Mode = enum(u5) {
    user = 0x10,
    fiq = 0x11,
    irq = 0x12,
    supervisor = 0x13,
    abort = 0x17,
    undefined_instruction = 0x1b,
    system = 0x1f,

    pub fn bank(self: Mode) usize {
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
pub const Bank = struct { sp: u32 = 0, lr: u32 = 0, spsr: u32 = 0 };
pub const fiq_mode: u5 = @backingInt(Mode.fiq);
pub fn initialBanks() [6]Bank {
    var banks: [6]Bank = @splat(.{});
    banks[Mode.system.bank()].sp = 0x0300_7f00;
    banks[Mode.irq.bank()].sp = 0x0300_7fa0;
    banks[Mode.supervisor.bank()].sp = 0x0300_7fe0;
    return banks;
}

pub fn readReg(self: *const Core, index: u4) u32 {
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

pub fn mrs(self: *Core, word: u32) void {
    const use_spsr = word & (1 << 22) != 0;
    const rd: u4 = @truncate(word >> 12);
    if (rd == 15) return; // Unpredictable; do not branch.
    self.regs[rd] = if (use_spsr) self.spsr else self.cpsr;
}

pub fn msr(self: *Core, word: u32) void {
    const immediate = word & (1 << 25) != 0;
    const use_spsr = word & (1 << 22) != 0;
    const value: u32 = if (immediate) blk: {
        const rot: u5 = @intCast(((word >> 8) & 0xf) * 2);
        break :blk std.math.rotr(u32, word & 0xff, rot);
    } else readReg(self, @as(u4, @truncate(word)));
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
            switchMode(self, target);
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

pub fn switchMode(self: *Core, new_mode: u5) void {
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

pub fn setThumb(self: *Core, thumb: bool) void {
    if (thumb) self.cpsr |= 0x20 else self.cpsr &= ~@as(u32, 0x20);
}
