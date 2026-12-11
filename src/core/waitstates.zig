// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cartridge and memory wait states, derived from WAITCNT (0x0400_0204).
//!
//! Each table entry is the number of wait cycles for one access to an address
//! region; the region is the top byte of the address, so the tables are indexed
//! by `address >> 24`. Values follow the GBA memory controller: BIOS, IWRAM,
//! I/O, palette, VRAM, and OAM are fixed, while the three ROM windows and the
//! save bus are programmed through WAITCNT.
const std = @import("std");

/// Wait cycles per region for a 16-bit non-sequential access, at WAITCNT = 0.
const base_nonseq16 = [16]u8{ 0, 0, 2, 0, 0, 0, 0, 0, 4, 4, 4, 4, 4, 4, 4, 4 };
/// 16-bit sequential accesses; ROM windows are halved by WAITCNT's seq bits.
const base_seq16 = [16]u8{ 0, 0, 2, 0, 0, 0, 0, 0, 2, 2, 4, 4, 8, 8, 4, 4 };
const base_nonseq32 = [16]u8{ 0, 0, 5, 0, 0, 1, 1, 0, 7, 7, 9, 9, 13, 13, 9, 9 };
const base_seq32 = [16]u8{ 0, 0, 5, 0, 0, 1, 1, 0, 5, 5, 9, 9, 17, 17, 9, 9 };

const rom_nonseq = [4]u8{ 4, 3, 2, 8 };
const rom_seq = [6]u8{ 2, 1, 4, 1, 8, 1 };

const region_rom0: usize = 0x08;
const region_rom1: usize = 0x0a;
const region_rom2: usize = 0x0c;
const region_sram: usize = 0x0e;
const region_sram_mirror: usize = 0x0f;

pub const Waitstates = struct {
    nonseq16: [16]u8 = base_nonseq16,
    seq16: [16]u8 = base_seq16,
    nonseq32: [16]u8 = base_nonseq32,
    seq32: [16]u8 = base_seq32,
    /// Cartridge prefetch bit; the buffer itself lives in Prefetcher.
    prefetch: bool = false,
    /// Last value written to WAITCNT, reported back to the guest.
    raw: u16 = 0,

    /// Reprogram the cartridge and save-bus windows from a WAITCNT value.
    pub fn adjust(self: *Waitstates, waitcnt: u16) void {
        self.raw = waitcnt;
        const sram = waitcnt & 0x3;
        const ws0 = (waitcnt >> 2) & 0x3;
        const ws0seq = (waitcnt >> 4) & 0x1;
        const ws1 = (waitcnt >> 5) & 0x3;
        const ws1seq = (waitcnt >> 7) & 0x1;
        const ws2 = (waitcnt >> 8) & 0x3;
        const ws2seq = (waitcnt >> 10) & 0x1;
        self.prefetch = waitcnt & 0x4000 != 0;

        self.setSave(sram);
        self.setRom(region_rom0, rom_nonseq[ws0], rom_seq[ws0seq]);
        self.setRom(region_rom1, rom_nonseq[ws1], rom_seq[2 + ws1seq]);
        self.setRom(region_rom2, rom_nonseq[ws2], rom_seq[4 + ws2seq]);
    }

    fn setSave(self: *Waitstates, sram: u16) void {
        const half = rom_nonseq[sram];
        const word = 2 * half + 1;
        self.nonseq16[region_sram] = half;
        self.seq16[region_sram] = half;
        self.nonseq32[region_sram] = word;
        self.seq32[region_sram] = word;
        self.nonseq16[region_sram_mirror] = half;
        self.seq16[region_sram_mirror] = half;
        self.nonseq32[region_sram_mirror] = word;
        self.seq32[region_sram_mirror] = word;
    }

    /// A ROM window covers two address regions: the window and its mirror.
    fn setRom(self: *Waitstates, first: usize, nonseq16: u8, seq16: u8) void {
        const nonseq32 = nonseq16 + 1 + seq16;
        const seq32 = 2 * seq16 + 1;
        inline for (0..2) |offset| {
            const index = first + offset;
            self.nonseq16[index] = nonseq16;
            self.seq16[index] = seq16;
            self.nonseq32[index] = nonseq32;
            self.seq32[index] = seq32;
        }
    }

    /// Wait cycles for a non-sequential access to `address`.
    pub fn nonseq(self: *const Waitstates, address: u32, wide: bool) u32 {
        const table = if (wide) self.nonseq32 else self.nonseq16;
        return table[@as(usize, @truncate(address >> 24)) & 0xf];
    }

    /// Wait cycles for a sequential access to `address`.
    pub fn seq(self: *const Waitstates, address: u32, wide: bool) u32 {
        const table = if (wide) self.seq32 else self.seq16;
        return table[@as(usize, @truncate(address >> 24)) & 0xf];
    }

    /// Extra cycles for a data access at `address` made by an instruction
    /// fetched from `pc`: the non-sequential cost of the access, plus the
    /// difference between the code region's non-sequential and sequential
    /// timings (the fetch already paid the sequential part).
    pub fn data(self: *const Waitstates, pc: u32, address: u32, wide: bool) u32 {
        return self.nonseq(address, wide) + (self.nonseq(pc, wide) - self.seq(pc, wide));
    }

    /// Extra cycles for a branch to `target`: the refill refetches non-sequentially.
    pub fn branch(self: *const Waitstates, target: u32, wide: bool) u32 {
        return self.nonseq(target, wide) + self.seq(target, wide);
    }
};

/// Cartridge prefetch (WAITCNT bit 14). Instruction fetches always pay their
/// region's wait; the cartridge uses the cycles of multi-cycle instructions and
/// data accesses to fetch ahead, which shortens those accesses. The model keeps
/// the address up to which it has fetched and derives the stall from it.
pub const Prefetcher = struct {
    enabled: bool = false,
    /// Cartridge address up to which sequential loads have been prefetched.
    last_prefetched_pc: u32 = 0,

    pub fn reset(self: *Prefetcher) void {
        self.last_prefetched_pc = 0;
    }

    /// Adjust a wait while the cartridge prefetches: the cartridge fills its
    /// buffer during the wait, and the sequential loads it completed then come
    /// out of the wait entirely. `pc` is the pipeline PC (current instruction
    /// plus the pipeline offset); `seq16`/`nonseq16` are the executing code
    /// region's 16-bit wait cycles. Returns the adjusted wait, which can be
    /// negative because the prefetched loads also cancel the instruction's own
    /// non-sequential cycle.
    pub fn stallData(self: *Prefetcher, pc: u32, wait_input: i32, seq16: u32, nonseq16: u32) i32 {
        if (!self.enabled) return wait_input;
        var wait = wait_input;
        const dist = self.last_prefetched_pc -% pc;
        var previous_loads: i32 = 0;
        var max_loads: i32 = 8;
        if (dist < 16) {
            previous_loads = @intCast(dist >> 1);
            max_loads -= previous_loads;
        }
        const s: i32 = @intCast(seq16);
        var stall: i32 = s + 1;
        var loads: i32 = 1;
        while (stall < wait and loads < max_loads) {
            stall += s;
            loads += 1;
        }
        self.last_prefetched_pc = pc +% (@as(u32, @intCast(loads + previous_loads - 1)) * 2);
        if (stall > wait) wait = stall;
        wait -= @as(i32, @intCast(nonseq16)) - s;
        wait -= stall;
        return wait;
    }
};

test "the prefetch stall takes the covered sequential loads off the wait" {
    var prefetcher = Prefetcher{ .enabled = true };
    // A two-cycle wait with two-cycle sequential code timing: the cartridge has
    // one load in flight, so the wait becomes the internal cycle minus the
    // non-sequential penalty and the covered load.
    try std.testing.expectEqual(@as(i32, -2), prefetcher.stallData(0x0800_0008, 2, 2, 4));
    try std.testing.expectEqual(@as(u32, 0x0800_0008), prefetcher.last_prefetched_pc);
}

test "the prefetch stall leaves the wait alone when disabled" {
    var prefetcher: Prefetcher = .{};
    try std.testing.expectEqual(@as(i32, 2), prefetcher.stallData(0x0800_0008, 2, 2, 4));
}

test "WAITCNT programs the ROM windows and the save bus" {
    var waitstates = Waitstates{};
    // Sequenced windows: WS0=3 non-sequenced, WS0=1 sequenced, SRAM=2.
    waitstates.adjust(0x0000 | (3 << 2) | (1 << 4) | (2 << 0));
    try std.testing.expectEqual(@as(u32, 8), waitstates.nonseq(0x0800_0000, false));
    try std.testing.expectEqual(@as(u32, 1), waitstates.seq(0x0800_0000, false));
    // 32-bit ROM timing follows from the 16-bit values.
    try std.testing.expectEqual(@as(u32, 8 + 1 + 1), waitstates.nonseq(0x0800_0000, true));
    try std.testing.expectEqual(@as(u32, 2 * 1 + 1), waitstates.seq(0x0800_0000, true));
    try std.testing.expectEqual(@as(u32, 2), waitstates.nonseq(0x0e00_0000, false));
}

test "IWRAM and I/O cost no extra cycles" {
    const waitstates = Waitstates{};
    try std.testing.expectEqual(@as(u32, 0), waitstates.data(0x0300_0000, 0x0400_0000, false));
    try std.testing.expectEqual(@as(u32, 0), waitstates.branch(0x0300_0000, true));
    try std.testing.expectEqual(@as(u32, 0), waitstates.seq(0x0300_0000, true));
}
