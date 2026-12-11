// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cycle-level cartridge fetch unit: the eight halfword prefetch buffer, its
//! sequential refill, the pause when it fills or reaches a 0x20000 boundary,
//! and the non-sequential access a branch pays.
const std = @import("std");

pub const FetchUnit = struct {
    /// Halfwords the prefetch buffer holds.
    pub const capacity: u8 = 8;
    /// Address span after which the unit stops like a full buffer.
    pub const boundary: u32 = 0x2_0000;

    /// Address of the next halfword the CPU consumes.
    head: u32 = 0,
    /// Valid halfwords from `head` onwards.
    count: u8 = 0,
    /// Absolute cycle at which the next halfword lands in the buffer.
    next_fill: u64 = 0,
    /// The unit stopped because the buffer filled or hit the boundary.
    paused: bool = true,

    pub fn invalidate(self: *FetchUnit, addr: u32) void {
        self.head = addr & ~@as(u32, 1);
        self.count = 0;
        self.paused = true;
    }

    /// Extra wait cycles a fetch at `pc` pays on top of its base access. A
    /// buffered halfword needs one cycle in total, so it adds none; a miss pays
    /// the region's non-sequential timing and restarts the refill behind it.
    pub fn fetchWait(
        self: *FetchUnit,
        pc: u32,
        thumb: bool,
        now: u64,
        seq16: u32,
        nonseq16: u32,
    ) u32 {
        const wide = !thumb;
        const width: u32 = if (wide) 4 else 2;
        const want: u8 = if (wide) 2 else 1;
        if (pc == self.head and self.count >= want) {
            self.consume(wide);
            return if (wide) 1 else 0;
        }
        self.head = (pc +% width) & ~@as(u32, 1);
        self.count = 0;
        self.paused = false;
        // Both halves of a word transfer, then the refill behind it.
        self.next_fill = now + (1 + nonseq16) + (if (wide) 1 + seq16 else 0) + (1 + seq16);
        return if (wide) nonseq16 + 1 + seq16 else nonseq16;
    }

    /// Advance the refill to `now`, stopping at the capacity or the boundary.
    pub fn advance(self: *FetchUnit, now: u64, seq16: u32) void {
        while (!self.paused) {
            if (self.next_fill > now) return;
            if (self.count == capacity) {
                self.paused = true;
                return;
            }
            const target = self.head + @as(u32, self.count) * 2;
            if (target != self.head and (target & (boundary - 1)) == 0) {
                self.paused = true;
                return;
            }
            self.count += 1;
            self.next_fill += 1 + seq16;
        }
    }

    fn consume(self: *FetchUnit, wide: bool) void {
        self.head +%= if (wide) 4 else 2;
        self.count -|= if (wide) @as(u8, 2) else 1;
        if (self.count == 0) self.paused = false;
    }
};

test "a buffered halfword adds no wait" {
    var unit: FetchUnit = .{};
    unit.invalidate(0x0800_0000);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(1000, 1);
    try std.testing.expectEqual(@as(u8, 8), unit.count);
    try std.testing.expectEqual(@as(u32, 0), unit.fetchWait(0x0800_0000, true, 1000, 1, 3));
    try std.testing.expectEqual(@as(u32, 0x0800_0002), unit.head);
}

test "a word fetch from the buffer adds one wait" {
    var unit: FetchUnit = .{};
    unit.invalidate(0x0800_0000);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(1000, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.fetchWait(0x0800_0000, false, 1000, 1, 3));
    try std.testing.expectEqual(@as(u32, 0x0800_0004), unit.head);
}

test "a branch pays the non-sequential timing" {
    var unit: FetchUnit = .{};
    unit.invalidate(0x0800_0000);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(1000, 1);
    try std.testing.expectEqual(@as(u32, 3), unit.fetchWait(0x0800_0100, true, 2000, 1, 3));
    try std.testing.expectEqual(@as(u8, 0), unit.count);
    unit.advance(3000, 1);
    try std.testing.expect(unit.count > 0);
}

test "the unit pauses when full or at a boundary" {
    var full: FetchUnit = .{};
    full.invalidate(0x0800_0000);
    full.paused = false;
    full.next_fill = 0;
    full.advance(9000, 1);
    try std.testing.expectEqual(@as(u8, 8), full.count);
    try std.testing.expect(full.paused);
    var edge: FetchUnit = .{};
    edge.invalidate(0x0801_fff0);
    edge.paused = false;
    edge.next_fill = 0;
    edge.advance(9000, 1);
    try std.testing.expectEqual(@as(u8, 8), edge.count);
    try std.testing.expect(edge.paused);
}
