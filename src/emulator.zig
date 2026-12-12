// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Guest machine: the CPU, bus, and video pipeline wired into a frame loop.
const std = @import("std");
const bus_mod = @import("core/bus.zig");
const cheat_mod = @import("core/cheat.zig");

const save_mod = @import("core/save.zig");
const cpu_mod = @import("core/cpu.zig");
const irq_mod = @import("core/irq.zig");
const timers_mod = @import("core/timers.zig");
const video_mod = @import("core/video.zig");

/// Cycles a halted DMA leaves for the service after a timer wakes the CPU.
const dma_halt_resume_cycles: u32 = 41;

pub const max_rom_size = 32 * 1024 * 1024;

pub const Emulator = struct {
    bus: bus_mod.Bus,
    cpu: cpu_mod.Core,
    video: video_mod.Video,
    fault: ?Fault,
    dma_stall: u32,
    deferred_dma: u32,
    /// Guest cycles retired so far; used by the tracing tools.
    total_cycles: u64,
    dma_irq: u16,
    /// GameShark codes the host supplied; evaluated whenever the guest reaches
    /// the hook address the list names. Empty until a host loads one.
    cheats: cheat_mod.Cheat = .{},
    /// Development hook: called before each guest instruction when set. Used by
    /// the headless tools to dump timelines; the core never sets it.
    hook: ?*const fn (*const Emulator) void = null,

    pub const Fault = struct { pc: u32, instruction: ?u32 };

    /// Start at the cartridge entry point without a BIOS. ROM bytes are borrowed
    /// and must remain readable and unchanged for the life of the emulator.
    pub fn init(self: *Emulator, rom: []const u8) error{InvalidRomSize}!void {
        if (rom.len < 0xc0 or rom.len > max_rom_size) return error.InvalidRomSize;
        // Assigning a fresh default instance resets every modelled register;
        // only the save device needs the cartridge bytes to pick its type.
        // HLE skips the BIOS boot code and starts with its post-boot fetch latch.
        self.bus = .{ .rom = rom, .bios_prefetch = 0xe129_f000 };
        const detected = save_mod.Save.detect(rom);
        self.bus.save = .{ .kind = detected orelse .sram, .marker_hit = detected != null };
        self.cpu = .init(&self.bus);
        self.video = .{};
        @memset(&self.video.frame, 0x7fff);
        self.fault = null;
        self.dma_stall = 0;
        self.deferred_dma = 0;
        self.total_cycles = 0;
        self.dma_irq = 0;
        self.cheats = .{};
        self.hook = null;
    }

    /// Install a decrypted GameShark code list.
    pub fn loadCheats(self: *Emulator, text: []const u8) !void {
        try self.cheats.parse(text);
    }

    /// Set a pressed-button bit mask in KEYINPUT order (bit 0 = A).
    pub fn setKeys(self: *Emulator, pressed: u10) void {
        self.bus.keys = pressed;
    }

    /// Execute guest instructions until the next frame boundary. On error,
    /// fault contains the guest PC and, if fetched, the instruction encoding.
    pub fn runFrame(self: *Emulator) cpu_mod.Error!void {
        return self.runToBoundary(false);
    }

    /// Run until the next VBlank entry, when the visible frame is complete.
    pub fn runToVBlank(self: *Emulator) cpu_mod.Error!void {
        return self.runToBoundary(true);
    }

    fn runToBoundary(self: *Emulator, comptime vblank: bool) cpu_mod.Error!void {
        self.fault = null;
        while (true) {
            const pc = self.cpu.regs[15];
            if (self.cheats.hook) |at| {
                if (pc == at) self.cheats.apply(&self.bus, self.bus.keys);
            }
            if (self.hook) |hook| hook(self);
            self.bus.now = self.total_cycles;
            self.bus.scheduler.now = self.total_cycles;
            const old_line = self.bus.vcount;
            const stalled = self.dma_stall != 0;
            const cycles = if (stalled)
                @min(self.dma_stall, video_mod.cycles_per_line - self.video.cycle % video_mod.cycles_per_line)
            else
                self.cpu.step() catch |err| {
                    self.noteFault(pc);
                    return err;
                };
            self.total_cycles += cycles;
            // Timer writes charge their first cycle before changing registers.
            const ticked = self.bus.ticked;
            self.bus.ticked = 0;
            const unticked_cycles = cycles -| ticked;
            const charge = self.bus.timer_write_charge;
            self.bus.timer_write_charge = 0;
            self.bus.timer_phase = 0;
            // CPU steps already advanced their devices; DMA stalls leave a remainder.
            if (unticked_cycles != 0) {
                self.bus.advanceAudioTimers(self.bus.clock() + ticked + charge, unticked_cycles -| charge, 0);
                self.bus.sio.advance(unticked_cycles);
            }
            if (self.bus.sio.takeIrq()) self.bus.irq_flags |= irq_mod.serial;
            inline for (0..2) |fifo| {
                if (self.bus.fifo_ready[fifo]) |at| {
                    if (self.total_cycles >= at) {
                        self.bus.fifo_ready[fifo] = null;
                        self.bus.dma.requestFifo(fifo);
                    }
                } else if (self.bus.sound.fifoNeedsRefill(fifo)) self.bus.dma.requestFifo(fifo);
            }
            const wrapped = self.video.advance(&self.bus, cycles);
            if (stalled) {
                self.dma_stall -= cycles;
                if (self.dma_stall == 0) {
                    self.bus.irq_flags |= self.dma_irq;
                    self.dma_irq = 0;
                }
            }
            if (self.deferred_dma != 0) {
                self.dma_stall = self.deferred_dma;
                self.deferred_dma = 0;
            } else if (self.dma_stall == 0 and (self.bus.dma.pending != 0 or self.bus.halt_request)) {
                const completion = self.bus.dma.runFrameGrant(&self.bus) catch |err| {
                    self.noteFault(pc);
                    return err;
                };
                if (completion.defer_stall and !stalled and !self.bus.halt_request) {
                    self.deferred_dma = completion.cycles;
                } else self.dma_stall = completion.cycles;
                if (self.bus.halt_request) {
                    self.bus.halt_request = false;
                    if (self.bus.nextTimerDeadline()) |at| {
                        // The DMA already retired; the CPU is halted until the
                        // request becomes deliverable at the absolute deadline.
                        const remaining = at -| self.total_cycles;
                        // A direct BIOS write still needs the CPU sampling beat;
                        // DMA has already retired that beat during bus handoff.
                        const sample: u32 = @intFromBool(!self.bus.halt_from_dma);
                        self.dma_stall = @as(u32, @intCast(remaining)) + dma_halt_resume_cycles + sample;
                    }
                }
                if (completion.cycles == 0) {
                    self.bus.irq_flags |= completion.irq_mask;
                } else {
                    self.dma_irq = completion.irq_mask;
                }
            }
            if (if (vblank) old_line < video_mod.screen_height and self.bus.vcount == video_mod.screen_height else wrapped) break;
        }
    }

    /// Record where a guest fault happened.
    fn noteFault(self: *Emulator, pc: u32) void {
        const instruction = self.cpu.instruction;
        self.fault = .{ .pc = pc, .instruction = instruction };
    }

    /// The save device the cartridge markers asked for.
    pub fn saveType(self: *const Emulator) save_mod.Type {
        return self.bus.save.kind;
    }

    /// The active save region (SRAM 32 KiB, EEPROM 512 B or 8 KiB, or a 64/128 KiB
    /// FLASH). Hosts persist these bytes verbatim.
    pub fn saveBytes(self: *Emulator) []u8 {
        return self.bus.save.data[0..self.bus.save.regionSize()];
    }

    /// Restore a save file. Bytes beyond the region, or a longer file than the
    /// device holds, are rejected so a mismatch cannot silently truncate.
    pub fn loadSave(self: *Emulator, bytes: []const u8) bool {
        const region = self.saveBytes();
        if (bytes.len > region.len) return false;
        @memcpy(region[0..bytes.len], bytes);
        return true;
    }

    /// Copy interleaved stereo 16-bit samples at 32768 Hz out of the mixer and
    /// report how many were written.
    pub fn readAudio(self: *Emulator, out: []i16) usize {
        return self.bus.sound.readSamples(out);
    }

    /// Borrow the current 240x160 frame in row-major GBA RGB555 (red in bits 0-4).
    /// Visible rows are overwritten as the next runFrame call advances.
    pub fn framebuffer(self: *const Emulator) *const video_mod.Frame {
        return &self.video.frame;
    }
};

test "cycle core applies cheats at the active instruction address" {
    var rom: [0xc0]u8 = @splat(0);
    rom[0..8].* = .{ 0, 0, 0xa0, 0xe1, 0xfe, 0xff, 0xff, 0xea };
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    try emu.loadCheats("F8000004 00000101\n02000000 0000007E\n");
    try emu.runToVBlank();
    try std.testing.expectEqual(@as(u8, 0x7e), try emu.bus.read(u8, 0x0200_0000));
}

test "Thumb POP pc with an even address stays in Thumb state" {
    var rom: [0xc0]u8 = @splat(0);
    rom[0..8].* = .{ 0, 0xbd, 0, 0, 0x2a, 0x20, 0xfe, 0xe7 };
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    emu.cpu.cpsr |= 0x20;
    try emu.bus.write(u32, emu.cpu.regs[13], 0x0800_0004);
    _ = try emu.cpu.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), emu.cpu.regs[15]);
    try std.testing.expect(emu.cpu.cpsr & 0x20 != 0);
    _ = try emu.cpu.step();
    try std.testing.expectEqual(@as(u32, 42), emu.cpu.regs[0]);
}

test "cartridge markers select the save device and saves round-trip" {
    var rom: [0x100]u8 = @splat(0);
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea };
    @memcpy(rom[0x40..][0..8], "SRAM_V12");
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    try std.testing.expectEqual(save_mod.Type.sram, emu.saveType());
    try std.testing.expectEqual(@as(usize, 0x8000), emu.saveBytes().len);

    emu.saveBytes()[7] = 0x5a;
    var copy: [0x8000]u8 = undefined;
    @memcpy(&copy, emu.saveBytes());
    emu.saveBytes()[7] = 0;
    try std.testing.expect(emu.loadSave(&copy));
    try std.testing.expectEqual(@as(u8, 0x5a), emu.saveBytes()[7]);

    var too_long: [0x8001]u8 = @splat(0);
    try std.testing.expect(!emu.loadSave(&too_long));

    @memcpy(rom[0x40..][0..8], "EEPROM_V");
    try emu.init(&rom);
    try std.testing.expectEqual(save_mod.Type.eeprom, emu.saveType());
    try std.testing.expectEqual(@as(usize, 512), emu.saveBytes().len);
}

test "HBlank DMA completes before the next guest instruction" {
    var rom: [0xc0]u8 = @splat(0);
    // nop; ldr r0, [r1]; b .
    rom[0..12].* = .{ 0, 0, 0xa0, 0xe1, 0, 0, 0x91, 0xe5, 0xfe, 0xff, 0xff, 0xea };
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    emu.video.cycle = video_mod.hblank_start - 1;
    emu.cpu.regs[1] = 0x0300_0000;
    try emu.bus.write(u32, 0x0200_0000, 0x1234_5678);
    try emu.bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try emu.bus.write(u32, 0x0400_00d8, 0x0300_0000);
    try emu.bus.write(u32, 0x0400_00dc, 0xa400_0001);
    try emu.runFrame();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), emu.cpu.regs[0]);
}

test "timer reads see the cycles retired before the read" {
    var rom: [0xc0]u8 = @splat(0);
    // ldr r0, =0x04000100; ldr r1, =0x00800000; str r1, [r0]; nop;
    // ldrh r2, [r0]; b .
    const code = [_]u32{
        0xe59f0010, 0xe59f1010, 0xe5801000, 0xe1a00000,
        0xe1d020b0, 0xeafffffe, 0x04000100, 0x00800000,
    };
    for (code, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    try emu.runFrame();
    // The timer starts on the store and must have counted by the read.
    try std.testing.expect(emu.cpu.regs[2] >= 2);
}

test "HBlank DMA IRQ is taken at the next guest instruction boundary" {
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    var rom: [0xc0]u8 = @splat(0);
    // Entry: b . ; IRQ handler at 0x0800_0040: movs r5, #1; b .
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea };
    rom[0x40..0x44].* = .{ 0x01, 0x25, 0xfe, 0xe7 };
    try emu.init(&rom);

    // Give IWRAM handler pointer priority over the ROM handler.
    try emu.bus.write(u32, 0x0300_7ffc, 0x0800_0041);
    try emu.bus.write(u32, 0x0200_0000, 0x1234_5678);
    try emu.bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try emu.bus.write(u32, 0x0400_00d8, 0x0300_0000);
    // DMA3: enable, IRQ, HBlank start, 32-bit, count 1.
    try emu.bus.write(u32, 0x0400_00dc, 0xe400_0001);
    try emu.bus.write(u16, 0x0400_0200, 1 << 11); // IE: DMA3
    try emu.bus.write(u16, 0x0400_0208, 1); // IME

    emu.video.cycle = video_mod.hblank_start - 1;
    try emu.runFrame();

    try std.testing.expectEqual(@as(u32, 1), emu.cpu.regs[5]);
    try std.testing.expectEqual(@as(u32, 0x12), emu.cpu.cpsr & 0x1f);
}

test "A masked HBlank DMA IRQ keeps its flag and does not interrupt" {
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    var rom: [0xc0]u8 = @splat(0);
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea };
    rom[0x40..0x44].* = .{ 0x01, 0x25, 0xfe, 0xe7 };
    try emu.init(&rom);

    try emu.bus.write(u32, 0x0300_7ffc, 0x0800_0041);
    try emu.bus.write(u32, 0x0200_0000, 0x1234_5678);
    try emu.bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try emu.bus.write(u32, 0x0400_00d8, 0x0300_0000);
    try emu.bus.write(u32, 0x0400_00dc, 0xe400_0001);
    try emu.bus.write(u16, 0x0400_0200, 1 << 11);
    try emu.bus.write(u16, 0x0400_0208, 0); // IME off

    emu.video.cycle = video_mod.hblank_start - 1;
    try emu.runFrame();

    try std.testing.expectEqual(@as(u32, 0), emu.cpu.regs[5]);
    try std.testing.expectEqual(@as(u32, 0x1f), emu.cpu.cpsr & 0x1f);
    try std.testing.expect(emu.bus.irq_flags & (1 << 11) != 0);
}

test "TM0 enabled by a word write counts at /1" {
    // ldr r1,[pc,#0x18]; ldr r2,[pc,#0x18]; str r2,[r1]; strh r3,[r1]; ldrh r0,[r1]; b .
    const code = [_]u32{ 0xe59f1018, 0xe59f2018, 0xe5812000, 0xe1c130b0, 0xe1d100b0, 0xeafffffe };
    var rom: [0xc0]u8 = @splat(0);
    for (code, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
    // 0x0400_0100: TM0CNT_L = 0xFFFF, TM0CNT_H = 0x00C0 (enable, IRQ, /1).
    std.mem.writeInt(u32, rom[0x20..0x24], 0x0400_0100, .little);
    std.mem.writeInt(u32, rom[0x24..0x28], 0x00c0_ffff, .little);

    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    try emu.runFrame();

    // Enabling loads FFFF; the reload write of 0 makes the next tick wrap, so
    // the read must leave a small counter instead of staying at 0xFFFF. ROM
    // fetch waits put the read a few cycles in.
    try std.testing.expect(emu.cpu.regs[0] != 0xffff);
    try std.testing.expect(emu.cpu.regs[0] < 0x100);
    try std.testing.expect(emu.bus.irq_flags & (1 << 3) != 0);
}

test {
    std.testing.refAllDecls(@This());
    _ = bus_mod;
    _ = cpu_mod;
    _ = timers_mod;
    _ = video_mod;
}
