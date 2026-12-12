// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Memory regions, alignment rules, and I/O needed by the GBA core.
const std = @import("std");
const dma_mod = @import("dma.zig");
const timers_mod = @import("timers.zig");
const sio_mod = @import("sio.zig");
const sound_mod = @import("sound.zig");
const save_mod = @import("save.zig");
const scheduler_mod = @import("scheduler.zig");
const waitstates_mod = @import("waitstates.zig");

pub const rom_base: u32 = 0x0800_0000;
pub const Error = error{UnmappedAddress};

/// Cycles between a timer overflow and the point where the CPU may enter the
/// interrupt. The request has to cross the bus and the ARM pipeline before it
/// becomes visible at an instruction boundary.
pub const irq_delivery_cycles: u64 = 7;
// Repeated overflows have a shorter delivery delay in the current timing model.
const timer_repeat_irq_cycles: u64 = 5;

/// Cartridge ROM is mirrored across the 32 MiB window above its base.
const rom_mirror_mask: u32 = 0x01ff_ffff;
const vram_bytes: usize = 0x18000;
/// OBJ tiles start here; 8-bit writes to that span are ignored.
const vram_object_base: usize = 0x10000;
/// Bit 13 ("area overflow") has no meaning for the text backgrounds, so reads
/// mask it off there; the affine backgrounds keep all 16 bits.
const bgcnt_text_read_mask: u16 = 0xdfff;
/// DMA3 keeps bit 11 in its control register; the other channels do not.
fn dma_control_mask(index: u2) u16 {
    return if (index == 3) 0xffe0 else 0xf7e0;
}

pub const Bus = struct {
    /// Optional BIOS image (16 KiB). Empty means the region reads as open bus.
    bios: []const u8 = &.{},
    rom: []const u8,
    ewram: [0x40000]u8 = @splat(0),
    iwram: [0x8000]u8 = @splat(0),
    palette: [0x400]u8 = @splat(0),
    vram: [vram_bytes]u8 = @splat(0),
    oam: [0x400]u8 = @splat(0),
    save: save_mod.Save = .{},
    dispcnt: u16 = 0x0080,
    green_swap: bool = false,
    /// Last value the CPU prefetched; read-only I/O registers report it as open
    /// bus, like hardware.
    open_bus: u16 = 0,
    /// The pipeline's second prefetched word. Where no memory unit drives the
    /// bus, hardware reports this word (GBATEK open bus).
    prefetch_word: u32 = 0,
    /// Last BIOS fetch word returned by protected reads in HLE mode.
    bios_prefetch: u32 = 0,

    dispstat: u16 = 0x0004,
    bgcnt: [4]u16 = @splat(0),
    bghofs: [4]u16 = @splat(0),
    bgvofs: [4]u16 = @splat(0),
    /// Affine parameters for BG2 (index 0) and BG3 (index 1).
    affine_matrix: [2][4]u16 = .{ .{ 0x100, 0, 0, 0x100 }, .{ 0x100, 0, 0, 0x100 } },
    affine_reference: [2][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 } },
    affine_cursor: [2][2]i32 = .{ .{ 0, 0 }, .{ 0, 0 } },
    mosaic: u16 = 0,
    window_bounds: [4]u16 = @splat(0), // WIN0H, WIN1H, WIN0V, WIN1V
    window_in: u16 = 0,
    window_out: u16 = 0,
    blend_control: u16 = 0,
    blend_alpha: u16 = 0,
    blend_y: u16 = 0,
    sound: sound_mod.Sound = .{},
    vcount: u16 = 0,
    keys: u10 = 0,
    sio: sio_mod.Sio = .{},
    ie: u16 = 0,
    irq_flags: u16 = 0,
    /// Display requests reach the CPU interrupt input before the IF read port.
    display_if_pending: u16 = 0,
    display_if_next: u16 = 0,
    irq_guest_ack: u16 = 0,
    ime: u16 = 0,
    dma: dma_mod.Dma = .{},
    timers: timers_mod.Timers = .{},
    waitstates: waitstates_mod.Waitstates = .{},
    /// Cartridge patches written by the cheat engine, applied on read.
    rom_patch_count: usize = 0,
    rom_patches: [16]RomPatch = @splat(.{}),
    /// Last value the DMA engine drove onto the 16-bit bus; an unmapped DMA
    /// read repeats it, which is what the suite's open-bus cases expect.
    dma_bus: u32 = 0,
    /// DMA leaves its final value visible to the first resumed CPU step.
    dma_bus_pending: bool = false,
    fifo_ready: [2]?u64 = @splat(null),
    /// Internal data bus driven by this CPU step, separate from instruction fetch.
    cpu_dma_sample: ?u32 = null,
    /// mGBA debug console: the guest enables it with 0xC0DE, writes text to
    /// 0x04FFF600 and then a level word to 0x04FFF700. Hosts may install a
    /// sink to receive the completed lines; tools use it to read test results.
    debug_enabled: bool = false,
    debug_text: [0x100]u8 = @splat(0),
    debug_length: usize = 0,
    debug_sink: ?*const fn (?*anyopaque, []const u8) void = null,
    debug_context: ?*anyopaque = null,
    /// Optional sink for every byte the guest writes to the save bus; tools use
    /// it to capture the test suite's numeric result log without truncation.
    save_sink: ?*const fn (?*anyopaque, u8) void = null,
    save_context: ?*anyopaque = null,
    /// Cycles of the current instruction already charged to the timers before
    /// its execution began (the fetch phase). The frame loop advances the rest
    /// after the instruction retires, so intra-instruction reads see them.
    timer_phase: u32 = 0,
    /// Code address and mode of the instruction being executed; a timer enabled
    /// by that instruction starts counting the refill fetch of the next one.
    code_addr: u32 = 0,
    code_thumb: bool = false,
    /// A timer register write lands after the store's first cycle, so one
    /// cycle is charged before the write and the rest after it.
    timer_write_charge: u32 = 0,
    /// The cycle core already elapsed the access before committing the store.
    data_cycle_paid: bool = false,
    /// Newly enabled channels load on the next clock edge, before counting.
    timer_start_pending: u4 = 0,
    /// Absolute emulator cycle at the start of the current instruction.
    /// Absolute cycle at the start of the current instruction. `scheduler` is
    /// the single clock the components are migrating onto (M1b); until every
    /// component reads it, the emulator keeps the two in sync.
    now: u64 = 0,
    scheduler: scheduler_mod.Scheduler = .{},
    /// Cycles of the current instruction that already reached the timer clock
    /// and the prefetch burst.
    ticked: u32 = 0,
    /// Absolute cycle at which each channel's pending timer interrupt becomes
    /// deliverable (zero when that channel has no request in flight).
    timer_irq_at: [4]u64 = @splat(0),
    /// True while a high-level BIOS service runs, which gates the halt registers.
    in_bios_service: bool = false,
    /// True while a DMA channel transfers; its writes reach the halt registers too.
    in_dma: bool = false,
    /// A BIOS-service write asked the CPU to halt.
    halt_request: bool = false,
    halt_from_dma: bool = false,
    /// An IME write unmasked a pending request; the CPU samples it at the next
    /// instruction boundaries, which hw-test's irq-delay case measures.
    ime_unmasked: bool = false,

    /// Earliest cycle at which an enabled timer request becomes deliverable.
    pub fn nextTimerDeadline(self: *const Bus) ?u64 {
        var best: ?u64 = null;
        for (self.timer_irq_at, 0..) |at, index| {
            if (at == 0) continue;
            if (self.ie & (@as(u16, 1) << @as(u4, @intCast(3 + index))) == 0) continue;
            best = if (best) |current| @min(current, at) else at;
        }
        return best;
    }

    pub fn advanceTimers(self: *Bus, start: u64, cycles: u32, skip: u4) void {
        self.irq_flags |= self.timers.advanceTimed(cycles, skip, start + timer_repeat_irq_cycles, &self.timer_irq_at);
        const wraps = self.timers.sound_overflows;
        self.sound.clockFifos(wraps);
        if (wraps[0] != 0 or wraps[1] != 0) {
            inline for (0..2) |fifo| {
                if (self.fifo_ready[fifo] == null and self.sound.refillEdge(fifo, wraps)) {
                    const fifo_start_cycles = 3;
                    self.fifo_ready[fifo] = start + cycles + fifo_start_cycles;
                }
            }
        }
    }

    /// Deliver FIFO clocks before mixing the sample at the end of each slice.
    pub fn advanceAudioTimers(self: *Bus, start: u64, cycles: u32, skip: u4) void {
        if (cycles == 0) return;
        if (self.timers.enabledMask() == 0) {
            self.sound.advance(cycles);
            return;
        }
        var elapsed: u32 = 0;
        while (elapsed < cycles) {
            const slice = @min(cycles - elapsed, self.sound.cyclesToSample());
            self.advanceTimers(start + elapsed, slice, skip);
            self.sound.advance(slice);
            elapsed += slice;
        }
    }

    fn acknowledgeIrqs(self: *Bus, bits: u16) void {
        self.irq_guest_ack |= bits & self.irq_flags;
        self.irq_flags &= ~bits;
        self.display_if_pending &= ~bits;
        self.display_if_next &= ~bits;
        var timers: u4 = @truncate(bits >> 3);
        while (timers != 0) {
            self.timer_irq_at[@ctz(timers)] = 0;
            timers &= timers - 1;
        }
    }

    /// The EEPROM owns 0x0D000000 unless a cartridge marker named another
    /// device, which is how a markerless ROM still autodetects.
    fn routesEeprom(self: *const Bus, aligned: u32) bool {
        return aligned >> 24 == 0x0d and (self.save.kind == .eeprom or !self.save.marker_hit);
    }

    /// Byte on the 8-bit save bus for the active device.
    fn saveByte(self: *const Bus, offset: u32) u8 {
        return switch (self.save.kind) {
            .sram => self.save.readSram(offset),
            .eeprom => 0xff,
            .flash_64k, .flash_128k => self.save.readFlash(offset),
        };
    }

    pub inline fn clock(self: *const Bus) u64 {
        return self.scheduler.now;
    }

    /// Start the per-instruction cycle clock.
    pub inline fn beginInstruction(self: *Bus) void {
        self.ticked = 0;
    }

    /// Track elapsed bus cycles so retirement charges only the remainder.
    pub fn tick(self: *Bus, cycles: u32) void {
        if (cycles == 0) return;
        const start = self.clock() + self.ticked;
        if (self.timer_start_pending != 0) {
            self.advanceAudioTimers(start, 1, self.timer_start_pending);
            self.timer_start_pending = 0;
            if (cycles > 1) self.advanceAudioTimers(start + 1, cycles - 1, 0);
        } else self.advanceAudioTimers(start, cycles, 0);
        self.sio.advance(cycles);
        self.ticked +|= cycles;
    }

    /// Instruction cycles that have not been ticked yet.
    pub inline fn unticked(self: *const Bus, cycles: u32) u32 {
        return cycles -| self.ticked;
    }

    fn timerStartOffset(self: *const Bus) i32 {
        const wide = !self.code_thumb;
        const seq = self.waitstates.seq(self.code_addr, wide);
        if (self.waitstates.prefetch) {
            // The cycle-level unit accounts its own start phase; the legacy
            // credit model needs the one-cycle head start it was tuned with.
            return if (seq > 0) -1 else 0;
        }
        return @as(i32, @intCast(self.waitstates.nonseq(self.code_addr, wide))) - @as(i32, @intCast(seq));
    }

    fn writeSaveByte(self: *Bus, offset: u32, byte: u8) void {
        // The suite's result log is a text buffer in SRAM written byte by byte,
        // so a host can reconstruct it even when the final image is truncated.
        if (self.save_sink) |sink| sink(self.save_context, byte);
        switch (self.save.kind) {
            .sram => self.save.writeSram(offset, byte),
            .eeprom => {},
            .flash_64k, .flash_128k => self.save.writeFlash(offset, byte),
        }
    }

    /// One bit of an EEPROM request. DMA passes how many bits are left in the
    /// burst; a CPU access always looks like a single-bit transfer.
    pub fn writeEepromHalf(self: *Bus, value: u16, remaining: usize) Error!void {
        self.save.writeEeprom(value, remaining);
    }

    pub fn readEepromHalf(self: *Bus) Error!u16 {
        return self.save.readEeprom();
    }

    pub const RomPatch = struct { address: u32 = 0, value: u16 = 0 };

    /// Patch one cartridge halfword; a cheat engine's ROM patch replaces the
    /// data the guest reads without touching the cartridge bytes themselves.
    pub fn patchRomHalf(self: *Bus, address: u32, value: u16) void {
        for (self.rom_patches[0..self.rom_patch_count]) |*patch| {
            if (patch.address == address) {
                patch.value = value;
                return;
            }
        }
        if (self.rom_patch_count == self.rom_patches.len) return;
        self.rom_patches[self.rom_patch_count] = .{ .address = address, .value = value };
        self.rom_patch_count += 1;
    }

    /// Replace the patched byte lanes inside a cartridge read.
    fn applyRomPatches(self: *const Bus, comptime T: type, address: u32, value: T) T {
        var word: u32 = value;
        const end = address + @sizeOf(T);
        for (self.rom_patches[0..self.rom_patch_count]) |patch| {
            inline for (0..2) |lane| {
                const at = patch.address + lane;
                if (at >= address and at < end) {
                    const byte: u8 = @truncate(patch.value >> (lane * 8));
                    const shift: u5 = @intCast((at - address) * 8);
                    word = (word & ~(@as(u32, 0xff) << shift)) | (@as(u32, byte) << shift);
                }
            }
        }
        return @truncate(word);
    }

    /// Read a value of type T (u8, u16, or u32) from the guest bus.
    /// Halfword and word reads align the address down; ARM7TDMI rotates
    /// unaligned word reads (handled by the CPU for LDR, or here if needed).
    pub fn read(self: *Bus, comptime T: type, address: u32) Error!T {
        const aligned = address & ~@as(u32, @sizeOf(T) - 1);
        if (self.routesEeprom(aligned)) return @truncate(try self.readEepromHalf());
        if (aligned >= rom_base and aligned < 0x0e00_0000) {
            const offset = (aligned - rom_base) & rom_mirror_mask;
            if (offset + @sizeOf(T) <= self.rom.len) {
                const value = std.mem.readInt(T, self.rom[offset..][0..@sizeOf(T)], .little);
                if (self.rom_patch_count == 0) return value;
                return self.applyRomPatches(T, aligned, value);
            }
            // Beyond the chip the Game Pak drives no data. Its data lines share
            // the low address lines, so a read returns the halfword address,
            // (A >> 1) per lane, and never faults (GBATEK).
            return gamePakAddressPattern(T, aligned);
        }
        if (aligned >> 24 == 4) {
            var value: T = 0;
            inline for (0..@sizeOf(T)) |i| {
                const addr = aligned + @as(u32, @intCast(i));
                const half = try self.ioRead(addr & ~@as(u32, 1));
                const byte: u8 = @truncate(half >> @as(u4, @intCast((addr & 1) * 8)));
                value |= @as(T, byte) << (i * 8);
            }
            return value;
        }
        // The BIOS and unmapped regions read as open bus when no image is
        // loaded, and never fault the guest either way.
        if (aligned >> 24 <= 1) {
            const index: usize = aligned;
            if (self.bios.len >= @sizeOf(T) and index <= self.bios.len - @sizeOf(T)) {
                return std.mem.readInt(T, self.bios[index..][0..@sizeOf(T)], .little);
            }
            if (aligned < 0x4000) return prefetchRead(T, self.bios_prefetch, aligned);
            return self.badReadValue(T, aligned);
        }

        if (isSram(address)) {
            // The 8-bit save bus returns the byte selected by the address,
            // replicated across the requested width.
            const byte = self.saveByte(address & 0xffff);
            var value: T = 0;
            inline for (0..@sizeOf(T)) |i| value |= @as(T, byte) << (i * 8);
            return value;
        }
        if (aligned >> 24 == 6 and self.vramUnmapped(aligned)) return 0;
        const slice = self.ramSliceConst(aligned) catch return self.badReadValue(T, aligned);
        return std.mem.readInt(T, slice[0..@sizeOf(T)], .little);
    }

    pub fn readCpuHalf(self: *Bus, address: u32) Error!u16 {
        const value = try self.read(u16, address);
        switch (address >> 24) {
            3 => {
                const shift: u5 = @intCast((address & 2) * 8);
                self.cpu_dma_sample = (self.dma_bus & ~(@as(u32, 0xffff) << shift)) | (@as(u32, value) << shift);
            },
            7 => self.cpu_dma_sample = try self.read(u32, address),
            else => {},
        }
        return value;
    }

    pub fn unmappedDmaIo(address: u32) bool {
        return address >= 0x0400_0400 and address < 0x04ff_0000;
    }

    /// One DMA unit read. With no BIOS image the region returns open bus, and
    /// during a transfer that is the last value the DMA engine put on the bus,
    /// not the CPU's prefetch slot.
    pub fn readDma(self: *Bus, comptime T: type, address: u32) Error!T {
        if (self.dmaOpenBus(T, address)) {
            return switch (T) {
                u32 => self.dma_bus,
                u16 => @truncate(self.dma_bus),
                u8 => @truncate(self.dma_bus),
                else => unreachable,
            };
        }
        return self.read(T, address);
    }

    /// True when a DMA read of this address finds no memory and repeats the
    /// bus latch. Such a read does not itself change the latch.
    pub fn dmaOpenBus(self: *const Bus, comptime T: type, address: u32) bool {
        const aligned = address & ~@as(u32, @sizeOf(T) - 1);
        if (unmappedDmaIo(aligned)) return true;
        if (aligned >> 24 > 1) return false;
        const index: usize = aligned;
        return self.bios.len < @sizeOf(T) or index > self.bios.len - @sizeOf(T);
    }

    /// Write a value of type T (u8, u16, or u32) to the guest bus.
    /// Halfword and word writes force-align the address down.
    pub fn write(self: *Bus, comptime T: type, address: u32, value: T) Error!void {
        const aligned = address & ~@as(u32, @sizeOf(T) - 1);
        if (self.routesEeprom(aligned)) {
            try self.writeEepromHalf(@truncate(value), 1);
            return;
        }
        if (isSram(address)) {
            // The 8-bit save bus writes only the byte selected by the address.
            const shift = (address & (@sizeOf(T) - 1)) * 8;
            self.writeSaveByte(address & 0xffff, @truncate(@as(u32, value) >> @as(u5, @intCast(shift))));
            return;
        }
        // Cartridge ROM is read-only: writes are ignored, not faults.
        if (aligned >= rom_base and aligned < 0x0e00_0000) return;
        // Writes to the BIOS area and to the unmapped 0x0000_4000-0x01ff_ffff
        // range are ignored by hardware; the suite uses them to check that.
        if (aligned >> 24 <= 1) return;
        // Debug console: text buffer, completion word, and enable magic.
        if (aligned >= 0x04ff_f600 and aligned <= 0x04ff_f6ff) {
            const offset = aligned - 0x04ff_f600;
            inline for (0..@sizeOf(T)) |i| {
                const at = offset + i;
                if (at < self.debug_text.len) {
                    self.debug_text[at] = @truncate(@as(u32, value) >> @as(u5, @intCast(i * 8)));
                    self.debug_length = @max(self.debug_length, at + 1);
                }
            }
            return;
        }
        if (aligned == 0x04ff_f700) {
            const flags: u32 = @as(u32, value);
            if (self.debug_enabled and (flags & 0x100) != 0 and (flags & 0x7) <= 4) {
                // The formatted string ends with a NUL; stop the line there.
                const length = std.mem.indexOfScalar(u8, self.debug_text[0..self.debug_length], 0) orelse self.debug_length;
                if (self.debug_sink) |sink| sink(self.debug_context, self.debug_text[0..length]);
                if (flags & 0x7 == 0) self.debug_enabled = false;
                self.debug_length = 0;
            }
            return;
        }
        if (aligned == 0x04ff_f780) {
            if (@as(u16, @truncate(value)) == 0xc0de) self.debug_enabled = true;
            return;
        }
        if (aligned >> 24 == 4) {
            if (sio_mod.isRegister(aligned)) {
                const was_busy = self.sio.busy();
                self.writeSio(T, aligned, value);
                if (self.data_cycle_paid and !was_busy and self.sio.busy()) {
                    self.sio.remaining += sio_mod.Sio.startup_after_write;
                }
                return;
            }
            switch (aligned) {
                0x0400_0000, 0x0400_0001 => {
                    if (T == u32) self.green_swap = value & (1 << 16) != 0;
                    const previous = self.dispcnt;
                    self.dispcnt = if (T != u8) @truncate(value) else if (aligned & 1 == 0)
                        (previous & 0xff00) | value
                    else
                        (previous & 0x00ff) | (@as(u16, value) << 8);
                    return;
                },
                0x0400_0002 => {
                    self.green_swap = value & 1 != 0;
                    return;
                },
                0x0400_0004, 0x0400_0005 => {
                    const next: u16 = if (T == u8)
                        (if (aligned & 1 == 0) (self.dispstat & 0xff00) | value else (self.dispstat & 0x00ff) | (@as(u16, value) << 8))
                    else
                        @truncate(value);
                    self.dispstat = (self.dispstat & 7) | (next & 0xff38);
                    self.updateVcountMatch();
                    return;
                },
                0x0400_0006, 0x0400_0007 => return, // VCOUNT is read-only.
                0x0400_0008...0x0400_000e => {
                    const idx: u2 = @truncate((aligned - 0x0400_0008) >> 1);
                    if (T == u32) {
                        // A word write fills two consecutive BG control registers.
                        self.bgcnt[idx] = @truncate(value);
                        self.bgcnt[idx | 1] = @truncate(value >> 16);
                    } else {
                        self.bgcnt[idx] = mergeHalf(self.bgcnt[idx], T, aligned & 1, value);
                    }
                    return;
                },
                0x0400_0010...0x0400_001e => {
                    const rel = aligned - 0x0400_0010;
                    const idx: u2 = @truncate(rel >> 2);
                    const is_vertical = (rel & 2) != 0;
                    if (T == u32 and !is_vertical) {
                        self.bghofs[idx] = @as(u16, @truncate(value)) & 0x01ff;
                        self.bgvofs[idx] = @as(u16, @truncate(value >> 16)) & 0x01ff;
                    } else if (is_vertical) {
                        self.bgvofs[idx] = mergeHalf(self.bgvofs[idx], T, aligned & 1, value) & 0x01ff;
                    } else {
                        self.bghofs[idx] = mergeHalf(self.bghofs[idx], T, aligned & 1, value) & 0x01ff;
                    }
                    return;
                },
                // The suite writes to the debug log even if its handshake fails.
                sound_mod.Sound.base...sound_mod.Sound.last => {
                    // A word write covers two registers, and the FIFO ports
                    // consume both halves as sample bytes.
                    if (T == u32) {
                        self.sound.writeHalf(aligned, @truncate(value));
                        self.sound.writeHalf(aligned + 2, @truncate(value >> 16));
                    } else {
                        self.sound.writeHalf(aligned, @truncate(value));
                    }
                    return;
                },
                0x04ff_f600...0x04ff_f701, 0x04ff_f780, 0x04ff_f781 => return,
                0x0400_0200 => {
                    if (T == u32) {
                        self.ie = @truncate(value);
                        self.acknowledgeIrqs(@truncate(value >> 16));
                    } else if (T == u16) {
                        self.ie = value;
                    } else {
                        self.ie = (self.ie & 0xff00) | value;
                    }
                    return;
                },
                0x0400_0202 => {
                    self.acknowledgeIrqs(if (T == u8) value else @truncate(value));
                    return;
                },
                0x0400_0203 => {
                    self.acknowledgeIrqs(@as(u16, @as(u8, @truncate(value))) << 8);
                    return;
                },
                0x0400_0204 => {
                    self.waitstates.adjust(@truncate(value));
                    return;
                },
                0x0400_0208 => {
                    const next: u16 = @as(u16, @truncate(value)) & 1;
                    if (self.ime == 0 and next != 0) {
                        self.ime_unmasked = self.ie & self.irq_flags != 0;
                    }
                    self.ime = next;
                    return;
                },
                0x0400_0300, 0x0400_0301 => {
                    if (self.in_bios_service or self.in_dma) {
                        // A service that writes zero to HALTCNT asks for a halt;
                        // bit 7 would request stop instead.
                        const halt_cnt: ?u8 = switch (T) {
                            u8 => if (aligned == 0x0400_0301) @truncate(value) else null,
                            else => @truncate(@as(u32, @truncate(value)) >> 8),
                        };
                        if (halt_cnt) |byte| {
                            if (byte & 0x80 == 0) {
                                self.halt_request = true;
                                self.halt_from_dma = self.in_dma;
                            }
                        }
                    }
                    return;
                },
                0x0400_00b0...0x0400_00de => {
                    const rel = aligned - 0x0400_00b0;
                    const idx: u2 = @truncate(rel / 12);
                    const reg = rel % 12;
                    switch (reg) {
                        0 => self.dma.writeSad(idx, if (T == u32) value else (self.dma.channels[idx].sad & 0xffff_0000) | value),
                        2 => self.dma.writeSad(idx, (self.dma.channels[idx].sad & 0x0000_ffff) | (@as(u32, @truncate(value)) << 16)),
                        4 => self.dma.writeDad(idx, if (T == u32) value else (self.dma.channels[idx].dad & 0xffff_0000) | value),
                        6 => self.dma.writeDad(idx, (self.dma.channels[idx].dad & 0x0000_ffff) | (@as(u32, @truncate(value)) << 16)),
                        8 => {
                            if (T == u32) {
                                self.dma.writeCount(idx, @truncate(value));
                                self.dma.writeControl(idx, @truncate(value >> 16));
                            } else {
                                self.dma.writeCount(idx, @truncate(value));
                            }
                        },
                        10 => self.dma.writeControl(idx, @truncate(value)),
                        else => {},
                    }
                    return;
                },
                0x0400_0100...0x0400_010e => {
                    if (!self.data_cycle_paid and self.timer_write_charge == 0) {
                        self.advanceAudioTimers(self.clock(), 1, 0);
                        self.timer_write_charge = 1;
                    }
                    const idx: u2 = @truncate((aligned - 0x0400_0100) >> 2);
                    const is_control = (aligned & 2) != 0;
                    const was_enabled = self.timers.channels[idx].enabled();
                    if (T == u32 and !is_control) {
                        self.timers.writeReload(idx, @truncate(value));
                        self.timers.writeControl(idx, @truncate(value >> 16));
                        self.irq_flags |= self.timers.takeEdgeIrq();
                    } else if (is_control) {
                        self.timers.writeControl(idx, @truncate(value));
                        self.irq_flags |= self.timers.takeEdgeIrq();
                    } else {
                        self.timers.writeReload(idx, @truncate(value));
                    }
                    if (!was_enabled and self.timers.channels[idx].enabled()) {
                        if (self.data_cycle_paid) {
                            // The prescaler runs even while its channel is disabled.
                            const channel = &self.timers.channels[idx];
                            const mask = (@as(u32, 1) << channel.prescalerShift()) - 1;
                            channel.prescaler_cycles = @as(u32, @truncate(self.clock() + self.ticked + 1)) & mask;
                            self.timer_start_pending |= @as(u4, 1) << idx;
                        } else self.timers.advanceChannel(idx, self.timerStartOffset());
                        // A freshly started channel raises its first interrupt after
                        // (0x10000 - reload) ticks; after that the request needs the
                        // fixed delivery latency before the CPU can take it.
                        const ch = self.timers.channels[idx];
                        if (ch.irqEnabled() and (idx == 0 or !ch.cascade())) {
                            const ticks = (@as(u64, 0x1_0000) - ch.reload) << ch.prescalerShift();
                            self.timer_irq_at[idx] = self.now +% ticks +% irq_delivery_cycles;
                        }
                    } else if (was_enabled and !self.timers.channels[idx].enabled()) {
                        self.timer_start_pending &= ~(@as(u4, 1) << idx);
                        self.timer_irq_at[idx] = 0;
                    }
                    return;
                },
                0x0400_0020...0x0400_003f => {
                    // BG2 uses 0x20-0x2F, BG3 uses 0x30-0x3F.
                    const offset = aligned - 0x0400_0020;
                    const group: u1 = @intCast(offset / 0x10);
                    const within = offset % 0x10;
                    if (within < 8) {
                        const i = within / 2;
                        self.affine_matrix[group][i] = mergeHalf(self.affine_matrix[group][i], T, aligned & 1, value);
                        if (T == u32) self.affine_matrix[group][i + 1] = @truncate(value >> 16);
                    } else {
                        const i = (within - 8) / 4;
                        const shift: u5 = @intCast((aligned & 3) * 8);
                        const mask = @as(u32, std.math.maxInt(T)) << shift;
                        self.affine_reference[group][i] = ((self.affine_reference[group][i] & ~mask) | (@as(u32, value) << shift)) & 0x0fff_ffff;
                        self.affine_cursor[group][i] = @as(i28, @bitCast(@as(u28, @truncate(self.affine_reference[group][i]))));
                    }
                    return;
                },
                0x0400_0040...0x0400_0047 => {
                    const idx: usize = (aligned - 0x0400_0040) / 2;
                    self.window_bounds[idx] = mergeHalf(self.window_bounds[idx], T, aligned & 1, value);
                    if (T == u32) self.window_bounds[idx + 1] = @truncate(value >> 16);
                    return;
                },
                0x0400_0048, 0x0400_0049 => {
                    self.window_in = mergeHalf(self.window_in, T, aligned & 1, value) & 0x3f3f;
                    if (T == u32) self.window_out = @as(u16, @truncate(value >> 16)) & 0x3f3f;
                    return;
                },
                0x0400_004a, 0x0400_004b => {
                    self.window_out = mergeHalf(self.window_out, T, aligned & 1, value) & 0x3f3f;
                    return;
                },
                0x0400_0054...0x0400_0057 => {
                    if (aligned == 0x0400_0054) self.blend_y = @as(u16, @truncate(value)) & 31;
                    return;
                },
                0x0400_0050...0x0400_0053 => {
                    if (T == u32) {
                        self.blend_control = @as(u16, @truncate(value)) & 0x3fff;
                        self.blend_alpha = @as(u16, @truncate(value >> 16)) & 0x1f1f;
                    } else if (aligned & 2 == 0) {
                        self.blend_control = mergeHalf(self.blend_control, T, aligned & 1, value) & 0x3fff;
                    } else {
                        self.blend_alpha = mergeHalf(self.blend_alpha, T, aligned & 1, value) & 0x1f1f;
                    }
                    return;
                },
                0x0400_004c, 0x0400_004d => {
                    self.mosaic = mergeHalf(self.mosaic, T, aligned & 1, value);
                    return;
                },
                // Unimplemented I/O ignores writes, like hardware.
                else => return,
            }
        }

        const region = aligned >> 24;
        // 8-bit writes to Palette RAM and VRAM duplicate the byte into the aligned halfword;
        // 8-bit writes to OAM are ignored by hardware.
        if (T == u8) {
            switch (region) {
                5 => {
                    const offset = aligned & 0x3fe;
                    self.palette[offset] = value;
                    self.palette[offset + 1] = value;
                    return;
                },
                6 => {
                    if (self.vramUnmapped(aligned)) return;
                    const offset = vramOffset(aligned) & ~@as(usize, 1);
                    // A byte write duplicates into both halves of the BG
                    // halfword; the OBJ span ignores byte writes entirely.
                    if (offset < vram_object_base) {
                        self.vram[offset] = value;
                        self.vram[offset + 1] = value;
                    }
                    return;
                },
                7 => return,
                else => {},
            }
        }

        // Unmapped space ignores the store; hardware does not fault.
        if (region == 6 and self.vramUnmapped(aligned)) return;
        const slice = self.ramSlice(aligned) catch return;
        std.mem.writeInt(T, slice[0..@sizeOf(T)], value, .little);
    }

    // Display status bits 0-2 map to IF bits 0-2 and enables 3-5.
    pub fn setDisplayStatus(self: *Bus, bit: u3, active: bool) void {
        const mask = @as(u16, 1) << bit;
        if (active) {
            if (self.dispstat & mask == 0 and self.dispstat & (mask << 3) != 0) self.irq_flags |= mask;
            self.dispstat |= mask;
        } else {
            self.dispstat &= ~mask;
        }
    }

    pub fn updateVcountMatch(self: *Bus) void {
        self.setDisplayStatus(2, self.vcount == self.dispstat >> 8);
    }

    fn ioRead(self: *Bus, address: u32) Error!u16 {
        return switch (address) {
            0x0400_0000 => self.dispcnt,
            0x0400_0002 => @intFromBool(self.green_swap),
            0x0400_0004 => blk: {
                // The video loop commits edges after retirement. Sample HBlank
                // at the data beat without raising IRQ or scheduling DMA twice.
                if (!self.data_cycle_paid or self.in_dma) break :blk self.dispstat;
                const video = @import("video.zig");
                const phase = (self.clock() + (self.ticked -| 1)) % video.cycles_per_line;
                break :blk if (phase >= video.hblank_status_cycle) self.dispstat | 2 else self.dispstat & ~@as(u16, 2);
            },
            0x0400_0006 => self.vcount,
            0x0400_0008...0x0400_000e => blk: {
                const idx: u2 = @truncate((address - 0x0400_0008) >> 1);
                // Bit 13 reads as zero for the two text backgrounds.
                break :blk self.bgcnt[idx] & (if (idx < 2) bgcnt_text_read_mask else 0xffff);
            },
            // Scroll, affine, window-bounds, mosaic, and brightness writes are
            // not readable; hardware returns the prefetched value.
            0x0400_0010...0x0400_003f, 0x0400_0040...0x0400_0047, 0x0400_004c, 0x0400_0054...0x0400_0055 => self.open_bus,
            0x0400_00b0...0x0400_00de => blk: {
                const rel = address - 0x0400_00b0;
                const idx: u2 = @truncate(rel / 12);
                const reg = rel % 12;
                break :blk switch (reg) {
                    // Source and destination are write-only.
                    0, 2, 4, 6 => self.open_bus,
                    // The count register reads as zero.
                    8 => 0,
                    10 => self.dma.channels[idx].control & dma_control_mask(idx),
                    else => self.open_bus,
                };
            },
            0x0400_0100...0x0400_010e => {
                const idx: u2 = @truncate((address - 0x0400_0100) >> 2);
                return self.timers.readHalfPhase(idx, (address & 2) != 0, self.timer_phase);
            },
            0x0400_0048 => self.window_in,
            0x0400_004a => self.window_out,
            0x0400_0050 => self.blend_control,
            0x0400_0052 => self.blend_alpha,
            0x0400_0130 => @as(u16, ~self.keys),
            0x0400_0132 => 0,
            sio_mod.io_first...sio_mod.io_data_last, sio_mod.io_rcnt_first...sio_mod.io_last => self.sio.readHalf(address),
            0x0400_0200 => self.ie,
            0x0400_0202 => self.irq_flags & ~self.display_if_pending,
            0x0400_0204 => self.waitstates.raw,
            0x0400_0208 => self.ime,
            0x0400_020a => 0,
            sound_mod.Sound.base...sound_mod.Sound.last => self.sound.readHalf(address, self.open_bus),
            0x04ff_fa00...0x04ff_fa06 => 0, // Debug ports absent.
            // These holes read as zero instead of open bus.
            0x04ff_f780 => if (self.debug_enabled) 0x1dea else 0,
            0x0400_0206, 0x0400_0302 => 0,
            // POSTFLG reports the boot flag; HALTCNT is write-only.
            0x0400_0300 => 1,
            else => if (self.dma_bus_pending and unmappedDmaIo(address))
                prefetchRead(u16, self.dma_bus, address)
            else
                self.open_bus,
        };
    }

    fn writeSio(self: *Bus, comptime T: type, aligned: u32, value: anytype) void {
        switch (T) {
            u32 => {
                self.sio.writeHalf(aligned, @truncate(value));
                self.sio.writeHalf(aligned + 2, @truncate(value >> 16));
            },
            u16 => self.sio.writeHalf(aligned, @truncate(value)),
            u8 => {
                // Merge into the stored register, not the masked read view.
                const half = aligned & ~@as(u32, 1);
                self.sio.writeHalf(half, mergeHalf(self.sio.storedHalf(half), T, aligned & 1, value));
            },
            else => unreachable,
        }
    }

    /// Read with no memory behind the address: hardware repeats what the
    /// 16-bit bus last carried. Writes to the same space are ignored.
    /// Data returned where no chip drives the Game Pak bus: the halfword
    /// address pattern (A >> 1), split into the low and next halfword.
    fn gamePakAddressPattern(comptime T: type, address: u32) T {
        const low: u32 = (address >> 1) & 0xffff;
        const high: u32 = ((address +% 2) >> 1) & 0xffff;
        const word = low | (high << 16);
        return switch (T) {
            u32 => word,
            u16 => @truncate(word),
            u8 => @truncate(word >> @as(u5, @intCast((address & 3) * 8))),
            else => unreachable,
        };
    }

    /// Read where no memory unit drives the bus. A transfer latches a value
    /// that the instruction right after it also reads; otherwise the pipeline's
    /// second prefetched word is reported.
    fn badReadValue(self: *const Bus, comptime T: type, address: u32) T {
        if (self.dma_bus_pending) return prefetchRead(T, self.dma_bus, address);
        const word = if (self.code_thumb) self.prefetch_word *% 0x0001_0001 else self.prefetch_word;
        return prefetchRead(T, word, address);
    }

    /// Split a word over the requested byte lanes (GBATEK open bus).
    fn prefetchRead(comptime T: type, word: u32, address: u32) T {
        return switch (T) {
            u32 => word,
            u16 => @truncate(word >> @as(u5, @intCast((address & 2) * 8))),
            u8 => @truncate(word >> @as(u5, @intCast((address & 3) * 8))),
            else => unreachable,
        };
    }

    fn isSram(address: u32) bool {
        return address >> 24 == 0x0e or address >> 24 == 0x0f;
    }

    fn vramOffset(address: u32) usize {
        const offset = address & 0x1ffff;
        return if (offset >= 0x18000) offset - 0x8000 else offset;
    }

    /// In the bitmap modes the 0x18000-0x1BFFF span is not connected; the
    /// 0x1C000-0x1FFFF span still mirrors the object tiles (hw-test
    /// vram-mirror, and the mapping mGBA applies through DISPCNT mode).
    fn vramUnmapped(self: *const Bus, address: u32) bool {
        return self.dispcnt & 7 >= 3 and (address & 0x1c000) == 0x18000;
    }

    fn ramSliceConst(self: *const Bus, address: u32) Error![]const u8 {
        return switch (address >> 24) {
            2 => self.ewram[address & 0x3ffff ..],
            3 => self.iwram[address & 0x7fff ..],
            5 => self.palette[address & 0x3ff ..],
            6 => self.vram[vramOffset(address)..],
            7 => self.oam[address & 0x3ff ..],
            else => error.UnmappedAddress,
        };
    }

    fn ramSlice(self: *Bus, address: u32) Error![]u8 {
        return switch (address >> 24) {
            2 => self.ewram[address & 0x3ffff ..],
            3 => self.iwram[address & 0x7fff ..],
            5 => self.palette[address & 0x3ff ..],
            6 => self.vram[vramOffset(address)..],
            7 => self.oam[address & 0x3ff ..],
            else => error.UnmappedAddress,
        };
    }
};

/// Merge a register write into a 16-bit I/O register.
/// Byte writes replace one half; wider writes replace the whole register.
fn mergeHalf(current: u16, comptime T: type, byte_index: u32, value: anytype) u16 {
    if (T != u8) return @truncate(value);
    const byte: u8 = @truncate(value);
    return if (byte_index == 0)
        (current & 0xff00) | byte
    else
        (current & 0x00ff) | (@as(u16, byte) << 8);
}

test "a primed sound FIFO keeps its first refill deadline across repeated wraps" {
    var bus: Bus = .{ .rom = &.{} };
    bus.sound.writeHalf(0x0400_0084, 0x80);
    bus.sound.writeHalf(0x0400_00a0, 0x1234);
    bus.sound.writeHalf(0x0400_00a0, 0x5678);
    bus.timers.writeReload(0, 0xffff);
    bus.timers.writeControl(0, 0x80);
    bus.tick(1);
    try std.testing.expectEqual(@as(?u64, 4), bus.fifo_ready[0]);
    bus.tick(1);
    try std.testing.expectEqual(@as(?u64, 4), bus.fifo_ready[0]);
    try std.testing.expectEqual(@as(?u64, null), bus.fifo_ready[1]);
}

test "unmapped IO reads both lanes of the pending DMA word" {
    var bus: Bus = .{ .rom = &.{}, .dma_bus = 0x1234_abcd, .dma_bus_pending = true, .open_bus = 0x5555 };
    try std.testing.expectEqual(@as(u32, 0x1234_abcd), try bus.read(u32, 0x0400_1000));
    bus.dma_bus_pending = false;
    try std.testing.expectEqual(@as(u32, 0x5555_5555), try bus.read(u32, 0x0400_1000));
}

test "direct sound consumes every timer overflow across a long clock advance" {
    var bus: Bus = .{ .rom = &.{} };
    bus.sound.writeHalf(0x0400_0082, 0x0400);
    bus.sound.writeHalf(0x0400_00a0, 0x0201);
    bus.sound.writeHalf(0x0400_00a0, 0x0403);
    bus.timers.writeReload(0, 0xfffe);
    bus.timers.writeControl(0, 0x80);
    bus.tick(7);
    try std.testing.expectEqual(@as(usize, 1), bus.sound.fifo[0].count);
    try std.testing.expectEqual(@as(i8, 3), bus.sound.fifo[0].current);
}

test "cascaded direct sound emits the same samples in bulk and single cycles" {
    var bus: Bus = .{ .rom = &.{} };
    var expected: [4]i16 = undefined;
    for ([_]u32{ 1, 1024 }) |stride| {
        bus.sound = .{};
        bus.timers = .{};
        bus.beginInstruction();
        bus.sound.writeHalf(0x0400_0084, 0x0080);
        bus.sound.writeHalf(0x0400_0082, 0x064c);
        bus.sound.writeHalf(0x0400_00a0, 0xc040);
        bus.timers.writeReload(0, 0xff00);
        bus.timers.writeControl(0, 0x80);
        bus.timers.writeReload(1, 0xfffe);
        bus.timers.writeControl(1, 0x84);
        for (0..1024 / stride) |_| bus.tick(stride);
        var samples: [4]i16 = undefined;
        try std.testing.expectEqual(samples.len, bus.sound.readSamples(&samples));
        try std.testing.expect(samples[0] > 0 and samples[2] < 0);
        if (stride == 1) expected = samples else try std.testing.expectEqualSlices(i16, &expected, &samples);
    }
}

test "BG control and scroll registers accept halfword, byte, and word writes" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0400_0008, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), try bus.read(u16, 0x0400_0008));
    try bus.write(u8, 0x0400_0009, 0x56);
    try std.testing.expectEqual(@as(u16, 0x5634), try bus.read(u16, 0x0400_0008));
    try bus.write(u32, 0x0400_000c, 0x1111_2222); // BG2 and BG3 control
    try std.testing.expectEqual(@as(u16, 0x2222), try bus.read(u16, 0x0400_000c));
    try std.testing.expectEqual(@as(u16, 0x1111), try bus.read(u16, 0x0400_000e));
    try bus.write(u16, 0x0400_0014, 0x01ff); // BG1HOFS keeps only 9 bits
    try std.testing.expectEqual(@as(u16, 0x01ff), bus.bghofs[1]);
    try std.testing.expectEqual(@as(u16, 0), bus.bgvofs[1]);
    // Scrolling is write-only, so reading it returns open bus.
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0014));
}

test "VRAM byte writes duplicate in BG memory and are ignored for OBJ" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0600_0000, 0x0000);
    try bus.write(u8, 0x0600_0001, 0xab);
    try std.testing.expectEqual(@as(u16, 0xabab), try bus.read(u16, 0x0600_0000));

    try bus.write(u16, 0x0601_0000, 0x1122);
    try bus.write(u8, 0x0601_0001, 0xcd);
    try std.testing.expectEqual(@as(u16, 0x1122), try bus.read(u16, 0x0601_0000));
}

test "an out-of-range BIOS read does not fault or wrap" {
    var bios: [0x4000]u8 = @splat(0);
    var bus: Bus = .{ .rom = &.{}, .bios = &bios };
    // Region 1 mirrors the BIOS window but lies past the image; the bounds
    // check must not overflow into a valid range.
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x01ff_fffc));
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0000_3ffe));
}

test "SRAM reads replicate the byte selected by the address" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u8, 0x0e00_0000, 'G');
    try bus.write(u8, 0x0e00_0002, 'm');
    try std.testing.expectEqual(@as(u32, 0x4747_4747), try bus.read(u32, 0x0e00_0000));
    try std.testing.expectEqual(@as(u32, 0x6d6d_6d6d), try bus.read(u32, 0x0e00_0002));
    try std.testing.expectEqual(@as(u16, 0x6d6d), try bus.read(u16, 0x0e00_0002));
}

test "bitmap modes leave the 0x18000 span unconnected" {
    var bus: Bus = .{ .rom = &.{} };
    // Text mode: the whole 0x18000-0x1FFFF range mirrors the object tiles.
    try bus.write(u32, 0x0601_8000, 0xabad_1dea);
    try std.testing.expectEqual(@as(u32, 0xabad_1dea), try bus.read(u32, 0x0601_0000));
    // Mode 3: 0x18000 reads zero and drops writes; 0x1C000 still mirrors.
    try bus.write(u16, 0x0400_0000, 3);
    try bus.write(u32, 0x0601_8000, 0xdead_beef);
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0601_8000));
    try std.testing.expectEqual(@as(u32, 0xabad_1dea), try bus.read(u32, 0x0601_0000));
    try bus.write(u32, 0x0601_c000, 0x8765_4321);
    try std.testing.expectEqual(@as(u32, 0x8765_4321), try bus.read(u32, 0x0601_4000));
}

test "a loaded BIOS image supplies the BIOS region" {
    var bios: [0x4000]u8 = @splat(0x9a);
    bios[0x100] = 0x12;
    bios[0x101] = 0x34;
    var bus: Bus = .{ .rom = &.{}, .bios = &bios };
    try std.testing.expectEqual(@as(u16, 0x3412), try bus.read(u16, 0x0000_0100));
    // Past the image the region still reads as open bus.
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0000_8000));
}

test "ROM writes are ignored and the BIOS region reads as open bus" {
    const rom = [_]u8{ 0x12, 0x34, 0x56, 0x78 };
    var bus: Bus = .{ .rom = &rom };
    // Cartridge ROM ignores writes instead of faulting.
    try bus.write(u32, rom_base, 0xdead_beef);
    try std.testing.expectEqual(@as(u32, 0x7856_3412), try bus.read(u32, rom_base));
    // Without a BIOS image the region reports open bus and ignores writes.
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0000_0000));
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0000_3ff8));
    try bus.write(u32, 0x0000_3ff8, 0x1111_2222);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0000_3ff8));
}

test "unmapped space reads as open bus and ignores writes" {
    var bus: Bus = .{ .rom = &.{} };
    // 0x1000_0000 and above has no memory behind it; hardware does not fault.
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x1000_0000));
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x1000_0000));
    try bus.write(u32, 0x1000_0000, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x1000_0000));
}

test "sound registers keep their writable bits" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0400_0060, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x007f), try bus.read(u16, 0x0400_0060));
    try bus.write(u16, 0x0400_0084, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x0080), try bus.read(u16, 0x0400_0084));
    try bus.write(u16, 0x0400_0090, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), try bus.read(u16, 0x0400_0090));
    // FIFO ports are write-only.
    try bus.write(u16, 0x0400_00a0, 0x1234);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_00a0));
}

test "write-only PPU registers read as open bus" {
    var bus: Bus = .{ .rom = &.{}, .open_bus = 0xdead };
    try bus.write(u16, 0x0400_0024, 0x1234); // BG2PC
    try std.testing.expectEqual(@as(u16, 0xdead), try bus.read(u16, 0x0400_0024));
    try bus.write(u16, 0x0400_0012, 0x01ff); // BG0VOFS
    try std.testing.expectEqual(@as(u16, 0xdead), try bus.read(u16, 0x0400_0012));
    try bus.write(u16, 0x0400_0042, 0x0a14); // WIN1 bounds
    try std.testing.expectEqual(@as(u16, 0xdead), try bus.read(u16, 0x0400_0042));
    try bus.write(u16, 0x0400_0054, 0x001f); // BLDY
    try std.testing.expectEqual(@as(u16, 0xdead), try bus.read(u16, 0x0400_0054));
}

test "background control reports the writable bits" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0400_0008, 0xffff); // text background
    try std.testing.expectEqual(@as(u16, 0xdfff), try bus.read(u16, 0x0400_0008));
    try bus.write(u16, 0x0400_000c, 0xffff); // affine background
    try std.testing.expectEqual(@as(u16, 0xffff), try bus.read(u16, 0x0400_000c));
}

test "the post boot flag reads as set and cannot be cleared" {
    var bus: Bus = .{ .rom = &.{} };
    try std.testing.expectEqual(@as(u16, 1), try bus.read(u16, 0x0400_0300));
    try bus.write(u16, 0x0400_0300, 0);
    try std.testing.expectEqual(@as(u16, 1), try bus.read(u16, 0x0400_0300));
}

test "a prescaled timer starts and overflows on the documented cycles" {
    const cases = [_]struct { prescale: u2, div: u32 }{
        .{ .prescale = 0, .div = 1 },
        .{ .prescale = 1, .div = 64 },
        .{ .prescale = 2, .div = 256 },
        .{ .prescale = 3, .div = 1024 },
    };
    for (cases) |case| {
        var bus: Bus = .{ .rom = &.{} };
        const period: u32 = 0x1000;
        try bus.write(u16, 0x0400_0100, @intCast(0x1_0000 - period));
        try bus.write(u16, 0x0400_0102, 0x0080 | @as(u16, case.prescale));
        const channel = &bus.timers.channels[0];
        try std.testing.expectEqual(@as(u16, 0x1_0000 - period), channel.counter);
        var first_tick: u32 = 0;
        var overflow: u32 = 0;
        var cycles: u32 = 0;
        while (cycles < case.div * (period + 2)) : (cycles += 1) {
            bus.advanceTimers(bus.clock(), 1, 0);
            bus.now += 1;
            if (first_tick == 0 and channel.counter != 0x1_0000 - period) first_tick = cycles + 1;
            if (first_tick != 0 and channel.counter == 0x1_0000 - period) {
                overflow = cycles + 1;
                break;
            }
        }
        // The first tick lands one prescaler period after enable, and the wrap
        // after a full period of counts.
        try std.testing.expectEqual(case.div, first_tick);
        try std.testing.expectEqual(case.div * period, overflow);
    }
}

test "the next timer deadline follows the enabled request" {
    var bus: Bus = .{ .rom = &.{}, .ie = (1 << 3) | (1 << 4) };
    bus.timer_irq_at[0] = 500;
    bus.timer_irq_at[1] = 300;
    try std.testing.expectEqual(@as(?u64, 300), bus.nextTimerDeadline());
    bus.ie = 0;
    try std.testing.expectEqual(@as(?u64, null), bus.nextTimerDeadline());
}

test "an IME write remembers a pending unmasked request" {
    var bus: Bus = .{ .rom = &.{}, .ie = 1 };
    bus.irq_flags = 1;
    try bus.write(u16, 0x0400_0208, 1);
    try std.testing.expect(bus.ime_unmasked);
    bus.ime = 0;
    bus.irq_flags = 0;
    try bus.write(u16, 0x0400_0208, 1);
    try std.testing.expect(!bus.ime_unmasked);
}

test "only a BIOS service can request a halt through its registers" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0400_0300, 0);
    try std.testing.expect(!bus.halt_request);
    bus.in_bios_service = true;
    try bus.write(u32, 0x0400_0300, 0);
    try std.testing.expect(bus.halt_request);
    // Bit 7 selects stop, which this model leaves alone.
    bus.halt_request = false;
    try bus.write(u16, 0x0400_0300, 0x8000);
    try std.testing.expect(!bus.halt_request);
}

test "unimplemented I/O reads as open bus and ignores writes" {
    var bus: Bus = .{ .rom = &.{} };
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0180));
    try bus.write(u16, 0x0400_0180, 0x1234);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0180));
    // SOUNDCNT_X exposes only its enable bit, so the written value reads as 0.
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0400_0084));
}

var debug_capture: [0x100]u8 = @splat(0);
var debug_capture_length: usize = 0;

fn captureDebug(_: ?*anyopaque, text: []const u8) void {
    @memcpy(debug_capture[0..text.len], text);
    debug_capture_length = text.len;
}

test "the debug console handshakes and delivers completed lines" {
    var bus: Bus = .{ .rom = &.{}, .debug_sink = captureDebug };
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x04ff_f780));
    try bus.write(u16, 0x04ff_f780, 0xc0de);
    try std.testing.expectEqual(@as(u16, 0x1dea), try bus.read(u16, 0x04ff_f780));

    const text = "PASS: sample line";
    for (text, 0..) |character, i| {
        try bus.write(u8, 0x04ff_f600 + @as(u32, @intCast(i)), character);
    }
    try bus.write(u16, 0x04ff_f700, 0x0103); // INFO, line complete
    try std.testing.expectEqualStrings(text, debug_capture[0..debug_capture_length]);
}

test "IME supports the IRQ handler's word read" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0400_0208, 0xffff_ffff);
    try std.testing.expectEqual(@as(u32, 1), try bus.read(u32, 0x0400_0208));
}

test "a timer IRQ is scheduled from the channel's first overflow" {
    var bus: Bus = .{ .rom = &.{} };
    bus.now = 1000;
    // TM0: reload 0xFFFB, prescaler 1, IRQ and enable. The first overflow comes
    // five ticks later; the request needs the delivery latency after that.
    try bus.write(u32, 0x0400_0100, 0x00c4fffb); // TM0 has no cascade input.
    try std.testing.expectEqual(1000 + 5 + irq_delivery_cycles, bus.timer_irq_at[0]);
    // Stopping the channel withdraws the pending request.
    try bus.write(u16, 0x0400_0102, 0x0000);
    try std.testing.expectEqual(@as(u64, 0), bus.timer_irq_at[0]);
}

test "word and halfword IF acknowledgements discard the matching deadline" {
    var bus: Bus = .{ .rom = &.{} };
    bus.irq_flags = 0x18;
    bus.timer_irq_at = .{ 10, 20, 0, 0 };
    try bus.write(u32, 0x0400_0200, 0x0008_0018);
    try std.testing.expectEqual(@as(u16, 0x18), bus.ie);
    try std.testing.expectEqual(@as(u16, 0x10), bus.irq_flags);
    try std.testing.expectEqual([4]u64{ 0, 20, 0, 0 }, bus.timer_irq_at);
    try bus.write(u16, 0x0400_0202, 0x10);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    try std.testing.expectEqual([4]u64{ 0, 0, 0, 0 }, bus.timer_irq_at);

    bus.timers.writeReload(0, 0xffff);
    bus.timers.writeControl(0, 0x00c0);
    bus.advanceTimers(30, 1, 0);
    try std.testing.expectEqual(@as(u16, 8), bus.irq_flags);
    try std.testing.expectEqual(@as(u64, 36), bus.timer_irq_at[0]);
}

test "cartridge SRAM mirrors an erased 32 KiB byte bus" {
    var bus: Bus = .{ .rom = &.{} };
    const base = 0x0e00_0000;
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), try bus.read(u32, base));
    try bus.write(u32, base, 0x1122_3344);
    try std.testing.expectEqual(@as(u16, 0x4444), try bus.read(u16, 0x0f00_8000));
    try bus.write(u32, base + 3, 0xaabb_ccdd);
    try bus.write(u16, base + 1, 0x1234);
    try std.testing.expectEqual(@as(u8, 0x12), try bus.read(u8, base + 1));
    try std.testing.expectEqual(@as(u8, 0xff), try bus.read(u8, base + 2));
    try std.testing.expectEqual(@as(u32, 0xaaaa_aaaa), try bus.read(u32, base + 3));
    try bus.write(u8, base + 0x8000, 0x57);
    try std.testing.expectEqual(@as(u8, 0x57), try bus.read(u8, base));
}

test "WAITCNT bit 14 enables the prefetch buffer" {
    const rom: [0xc0]u8 = @splat(0);
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u16, 0x0400_0204, 0x4000);
    try std.testing.expect(bus.waitstates.prefetch);
    try std.testing.expect(bus.waitstates.prefetch);
    try bus.write(u16, 0x0400_0204, 0x0000);
    try std.testing.expect(!bus.waitstates.prefetch);
}

test "WAITCNT reprograms the ROM window and reads back" {
    const rom: [0xc0]u8 = @splat(0);
    var bus: Bus = .{ .rom = &rom };
    // WS0 first access = 3 wait states, second access = 2.
    try bus.write(u16, 0x0400_0204, 0x000c);
    try std.testing.expectEqual(@as(u16, 0x000c), try bus.read(u16, 0x0400_0204));
    try std.testing.expectEqual(@as(u32, 8), bus.waitstates.nonseq(0x0800_0000, false));
    try std.testing.expectEqual(@as(u32, 2), bus.waitstates.seq(0x0800_0000, false));
    // 32-bit timing derives from the 16-bit values.
    try std.testing.expectEqual(@as(u32, 11), bus.waitstates.nonseq(0x0800_0000, true));
    try std.testing.expectEqual(@as(u32, 5), bus.waitstates.seq(0x0800_0000, true));
}

test "RCNT accepts the suite startup write and masks reserved bits" {
    var bus: Bus = .{ .rom = &.{} };
    const address = 0x0400_0134;
    // GPIO mode (bit 15) reads the low nine bits as ones.
    try std.testing.expectEqual(@as(u16, 0x81ff), try bus.read(u16, address));
    // Normal 8-bit mode clears the reserved bits 1 and 3.
    try bus.write(u16, address, 0);
    try std.testing.expectEqual(@as(u16, 0x01f5), try bus.read(u16, address));
    // JOY bus mode (bit 14) clears bits 0 and 1 instead.
    try bus.write(u16, address, 0xffff);
    try std.testing.expectEqual(@as(u16, 0xc1fc), try bus.read(u16, address));
    try bus.write(u8, address + 1, 0x80);
    try bus.write(u8, address, 0x12);
    try std.testing.expectEqual(@as(u16, 0x81ff), try bus.read(u16, address));
}

test "KEYINPUT reports pressed buttons as zero bits" {
    var bus: Bus = .{ .rom = &.{}, .keys = 1 << 4 };
    try std.testing.expectEqual(@as(u16, 0x03ef), try bus.read(u16, 0x0400_0130));
    try std.testing.expectEqual(@as(u8, 0x03), try bus.read(u8, 0x0400_0131));
}

test "VRAM is little endian and mirrors its upper 32 KiB" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0601_0000, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), try bus.read(u16, 0x0601_8000));
    try std.testing.expectEqual(@as(u8, 0x34), try bus.read(u8, 0x0601_0000));
}

test "Palette and OAM support aligned writes and hardware 8-bit quirks" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u8, 0x0500_0001, 0xab);
    try std.testing.expectEqual(@as(u16, 0xabab), try bus.read(u16, 0x0500_0000));
    try bus.write(u16, 0x0700_0000, 0x1234);
    try bus.write(u8, 0x0700_0000, 0xff); // Ignored on OAM
    try std.testing.expectEqual(@as(u16, 0x1234), try bus.read(u16, 0x0700_0000));
}

test "DMA3 immediate 32-bit transfer copies words, clears enable, and raises IRQ" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0200_0000, 0x1122_3344);
    try bus.write(u32, 0x0200_0004, 0x5566_7788);

    // DMA3SAD = 0x02000000, DMA3DAD = 0x03000000, count = 2, 32-bit + IRQ + Enable
    try bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try bus.write(u32, 0x0400_00d8, 0x0300_0000);
    try bus.write(u32, 0x0400_00dc, (@as(u32, 0xc400) << 16) | 2);

    const irq = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 1 << 11), irq);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0300_0000));
    try std.testing.expectEqual(@as(u32, 0x5566_7788), try bus.read(u32, 0x0300_0004));
    try std.testing.expectEqual(@as(u16, 0x4400), try bus.read(u16, 0x0400_00de));
}

test "EEPROM autodetects on a markerless cartridge access" {
    var bus: Bus = .{ .rom = &.{} };
    try std.testing.expectEqual(save_mod.Type.sram, bus.save.kind);
    try bus.write(u16, 0x0d00_0000, 1); // the start bit promotes the part
    try std.testing.expectEqual(save_mod.Type.eeprom, bus.save.kind);
    // With no read request pending the bus idles high.
    try std.testing.expectEqual(@as(u16, 1), try bus.read(u16, 0x0d00_0000));
}

test "DMA drives the EEPROM bit stream" {
    var bus: Bus = .{ .rom = &.{} };
    bus.save.kind = .eeprom;
    const block = [_]u8{ 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0 };
    // Build the write request: start, write, six address bits, 64 data bits, end.
    var bits: [73]u16 = undefined;
    bits[0] = 1;
    bits[1] = 0;
    for (0..6) |i| bits[2 + i] = 0;
    for (0..64) |i| bits[8 + i] = (block[i / 8] >> @intCast(7 - (i % 8))) & 1;
    bits[72] = 0;
    for (bits, 0..) |bit, i| try bus.write(u16, 0x0200_0000 + @as(u32, @intCast(i * 2)), bit);
    try bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try bus.write(u32, 0x0400_00d8, 0x0d00_0000);
    try bus.write(u32, 0x0400_00dc, (@as(u32, 0x8000) << 16) | bits.len);
    _ = try bus.dma.runPending(&bus);
    for (block, 0..) |byte, i| try std.testing.expectEqual(byte, bus.save.data[i]);
}
