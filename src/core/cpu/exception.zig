// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const irq_mod = @import("../irq.zig");
const video_mod = @import("../video.zig");
const bios_mod = @import("../bios.zig");
const Core = @import("../cpu.zig").Core;
const Error = @import("../cpu.zig").Error;
const registers = @import("registers.zig");

/// BIOS flag word: registers the acknowledged interrupt sources.
pub const bios_flag_word: u32 = 0x0300_7ff8;
/// Where the guest installs its IRQ handler.
pub const bios_irq_handler: u32 = 0x0300_7ffc;
/// Interrupt vector and the dispatcher's epilogue slot. The real BIOS
/// prologue runs at 0x128 and sets LR to 0x138 before calling the handler.
pub const irq_vector: u32 = 0x0000_0018;
pub const bios_irq_return: u32 = 0x0000_0138;
/// Cycles the HLE dispatcher charges for its prologue and epilogue.
pub const bios_entry_cycles: u32 = 17;
// HLE estimates for unwinding the BIOS wait loops, excluding charged fetches.
pub const halt_resume_cycles: u32 = 32 - 3;
pub const intr_wait_resume_cycles: u32 = 40;
pub const bios_exit_cycles: u32 = 8 + 3;

pub fn sampleIrq(self: *Core) void {
    if (self.bus.ime & 1 == 0 or self.bus.ie & self.bus.irq_flags == 0) {
        self.irq_delay = null;
    } else if (self.irq_delay == null) self.irq_delay = 5;
}

pub fn undefinedInstruction(self: *Core, cycles: *u32) void {
    enterException(self, Core.undefined_vector, self.regs[15], @backingInt(Core.Mode.undefined_instruction), cycles);
}

pub fn biosCall(self: *Core, comment: u8, cycles: *u32) Error!void {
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
            if (!try biosIntrWait(self, discard, mask, cycles)) {
                // Still halted: keep the SWI resident so it re-executes
                // after the interrupt acknowledges the requested source.
                self.regs[15] = return_pc -% (if (thumb) @as(u32, 2) else @as(u32, 4));
                return;
            }
        },
        0x0b, 0x0c => {
            try biosCopy(self, comment == 0x0c, cycles);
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
                    // Video commits edges at retirement, so include the fetch in the window.
                    const phase: u32 = @intCast(bus.clock() % video_mod.cycles_per_line);
                    const until_edge = if (phase < video_mod.hblank_start)
                        video_mod.hblank_start - phase
                    else
                        video_mod.cycles_per_line - phase + video_mod.hblank_start;
                    wait = @min(wait, until_edge -| bus.ticked);
                }
                self.charge(cycles, wait);
                return;
            }
            // The serial HLE round-trip estimate already includes divider
            // startup. Do not bill it twice when waking on serial completion.
            const serial_wake = self.bus.ie & self.bus.irq_flags == irq_mod.serial;
            const startup = if (serial_wake) @import("../sio.zig").Sio.startup_after_write else 0;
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

pub fn biosCopy(self: *Core, fast: bool, cycles: *u32) Error!void {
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

pub fn biosIntrWait(self: *Core, discard: bool, mask: u16, cycles: *u32) Error!bool {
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

pub fn biosIrqStub(self: *Core, pc: u32, cycles: *u32) Error!void {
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
            registers.setThumb(self, thumb);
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
    returnFromException(self);
    self.regs[15] = ret_pc;
    self.sequential_fetch = false;
    self.bus.bios_prefetch = 0xe55e_c002;
    self.charge(cycles, bios_exit_cycles);
}

pub fn enterException(self: *Core, vector: u32, return_address: u32, target_mode: u5, cycles: *u32) void {
    const saved = self.cpsr;
    registers.switchMode(self, target_mode);
    self.cpsr |= 0x80;
    self.spsr = saved;
    self.regs[14] = return_address;
    self.regs[15] = vector;
    self.sequential_fetch = false;
    registers.setThumb(self, false);
    self.charge(cycles, 3);
}

pub fn returnFromException(self: *Core) void {
    const saved = self.spsr;
    registers.switchMode(self, @truncate(saved));
    self.cpsr = saved;
    self.sequential_fetch = false;
}

pub fn restoreSpsrForCompare(self: *Core, rd: u4) void {
    if (rd != 15) return;
    const mode = @as(u5, @truncate(self.cpsr));
    if (mode == 0x1f or mode == 0x10) return;
    returnFromException(self);
}
