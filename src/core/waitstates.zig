// Copyright (c) 2026 LeafEvans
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

/// Cartridge prefetch buffer (WAITCNT bit 14). The cartridge fetches
/// sequentially ahead while the CPU executes; a fetch that lands inside the
/// buffered window costs no wait cycles. The window holds at most eight
/// halfwords ahead of the next fetch address, which bounds how much a long
/// instruction can pre-load.
pub const Prefetcher = struct {
    enabled: bool = false,
    /// Cartridge addresses the buffer holds; a fetch inside this half-open
    /// window costs no wait.
    ready_start: u32 = 0,
    ready_end: u32 = 0,
    /// Cartridge address up to which sequential loads have been prefetched,
    /// used by the data-access stall below.
    last_prefetched_pc: u32 = 0,

    pub fn reset(self: *Prefetcher) void {
        self.ready_start = 0;
        self.ready_end = 0;
        self.last_prefetched_pc = 0;
    }

    /// Adjust a data access's wait while the cartridge prefetches. The
    /// cartridge only hides sequential loads, so the access pays the
    /// non-sequential cost minus what the buffer covered.
    /// `seq16`/`nonseq16` are the executing code region's 16-bit wait cycles.
    pub fn stallData(self: *Prefetcher, pc: u32, wait: u32, seq16: u32, nonseq16: u32) i32 {
        if (!self.enabled) return @intCast(wait);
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
        const target: i32 = @intCast(wait);
        while (stall < target and loads < max_loads) {
            stall += s;
            loads += 1;
        }
        self.last_prefetched_pc = pc +% (@as(u32, @intCast(loads + previous_loads - 1)) * 2);
        var result = target;
        if (stall > result) result = stall;
        result -= @as(i32, @intCast(nonseq16)) - s;
        result -= stall;
        return result;
    }

    /// Wait cycles for fetching `bytes` at `pc`, given the region's sequential
    /// timing. A hit needs no wait: the cartridge loaded it during the previous
    /// instruction.
    pub fn fetchCost(self: *const Prefetcher, pc: u32, bytes: u32, seq: u32) u32 {
        if (self.enabled and pc >= self.ready_start and pc +| bytes <= self.ready_end) return 0;
        return seq;
    }

    /// Let the cartridge prefetch during `cycles` of execution, starting at the
    /// next fetch address `pc`: one halfword every `seq16 + 1` cycles, capped at
    /// eight halfwords. A fetch outside the current window refills from `pc`.
    pub fn advance(self: *Prefetcher, pc: u32, cycles: u32, seq16: u32) void {
        if (!self.enabled) return;
        if (!isCartridgeRom(pc)) {
            self.reset();
            return;
        }
        // The buffer only ever holds data ahead of the next fetch, so stale
        // bytes before it are dropped even when the window covers them.
        if (pc < self.ready_start or pc > self.ready_end) self.ready_end = pc;
        self.ready_start = pc;
        // The suite runs WAITCNT and the program counter at their extremes, so
        // every step saturates: the window still never exceeds eight halfwords.
        const per_slot: u64 = @max(@as(u64, seq16) + 1, 1);
        const slots: u64 = @min(@as(u64, cycles) / per_slot, 8);
        const span: u32 = @intCast(slots * 2);
        self.ready_end = @min(self.ready_end +| span, self.ready_start +| 16);
    }

    fn isCartridgeRom(address: u32) bool {
        return address >> 24 >= 0x08 and address >> 24 <= 0x0d;
    }
};

test "the prefetch stall refunds the sequential part a data access covered" {
    var prefetcher = Prefetcher{ .enabled = true };
    // A 32-bit cartridge read at WAITCNT 0: nine wait cycles, with sequential
    // and non-sequential 16-bit cycles of two and four.
    try std.testing.expectEqual(@as(i32, -2), prefetcher.stallData(0x0800_0000, 9, 2, 4));
    try std.testing.expectEqual(@as(u32, 0x0800_0006), prefetcher.last_prefetched_pc);
}

test "the prefetch stall leaves the wait alone when disabled" {
    var prefetcher: Prefetcher = .{};
    try std.testing.expectEqual(@as(i32, 9), prefetcher.stallData(0x0800_0000, 9, 2, 4));
}

test "prefetch serves sequential ROM fetches from the buffer" {
    var prefetcher = Prefetcher{ .enabled = true };
    // No buffer yet: the first fetch pays the region's sequential wait.
    try std.testing.expectEqual(@as(u32, 2), prefetcher.fetchCost(0x0800_0000, 2, 2));
    prefetcher.advance(0x0800_0000, 6, 2);
    // Six cycles at 3 cycles per halfword buffer two halfwords: 0x08000000..04.
    try std.testing.expectEqual(@as(u32, 0), prefetcher.fetchCost(0x0800_0000, 2, 2));
    try std.testing.expectEqual(@as(u32, 0), prefetcher.fetchCost(0x0800_0002, 2, 2));
    try std.testing.expectEqual(@as(u32, 2), prefetcher.fetchCost(0x0800_0004, 2, 2));
}

test "prefetch never serves non-ROM code and resets after leaving it" {
    var prefetcher = Prefetcher{ .enabled = true };
    prefetcher.advance(0x0800_0000, 6, 2);
    try std.testing.expectEqual(@as(u32, 0), prefetcher.fetchCost(0x0800_0000, 2, 2));
    prefetcher.advance(0x0300_0000, 32, 0);
    try std.testing.expectEqual(@as(u32, 5), prefetcher.fetchCost(0x0800_0000, 2, 5));
}

test "prefetch does not serve an address below the window" {
    var prefetcher = Prefetcher{ .enabled = true };
    prefetcher.advance(0x0800_0000, 6, 2);
    prefetcher.advance(0x0800_0004, 6, 2);
    try std.testing.expectEqual(@as(u32, 2), prefetcher.fetchCost(0x0800_0000, 2, 2));
}

test "prefetch survives extreme cycle and timing inputs" {
    var prefetcher = Prefetcher{ .enabled = true };
    // The timing suite runs WAITCNT and the program counter at their extremes;
    // the window must clamp instead of overflowing.
    prefetcher.advance(0x0800_0000, 0xffff_ffff, 0xffff_ffff);
    try std.testing.expect(prefetcher.ready_end - prefetcher.ready_start <= 16);
    // Leaving the cartridge window resets instead of carrying stale slots.
    prefetcher.advance(0xffff_fffe, 0xffff_ffff, 0);
    try std.testing.expectEqual(@as(u32, 0), prefetcher.ready_start);
}

test "prefetch stays off until WAITCNT enables it" {
    var prefetcher = Prefetcher{};
    prefetcher.advance(0x0800_0000, 64, 2);
    try std.testing.expectEqual(@as(u32, 2), prefetcher.fetchCost(0x0800_0000, 2, 2));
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
