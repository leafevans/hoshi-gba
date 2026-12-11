// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cycle-level cartridge fetch unit: the 8-halfword prefetch buffer, its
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
    /// Valid halfwords after the head.
    count: u8 = 0,
    /// Absolute cycle at which the next halfword lands in the buffer.
    next_fill: u64 = 0,
    /// The unit stopped because the buffer filled or hit the boundary.
    paused: bool = true,

    pub fn reset(addr: u32) FetchUnit {
        return .{ .head = addr, .count = 0, .paused = true };
    }

    /// Cost in cycles of fetching from the cartridge at `pc`.
    pub fn fetch(self: *FetchUnit, pc: u32, thumb: bool, now: u64, nonseq16: u32) u32 {
        const wide = !thumb;
        if (pc == self.head and self.count >= (if (wide) @as(u8, 2) else 1)) {
            return if (wide) 2 else 1;
        }
        const width: u32 = if (wide) 4 else 2;
        const cost: u32 = nonseq16 * (if (wide) @as(u32, 2) else 1);
        self.head = (pc + width) & ~@as(u32, 1);
        self.count = 0;
        self.paused = false;
        self.next_fill = now + cost + 1;
        return cost;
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
            self.next_fill += seq16;
        }
    }

    /// The CPU consumed a buffered instruction; a drained buffer restarts.
    pub fn consume(self: *FetchUnit, wide: bool) void {
        self.head +%= if (wide) 4 else 2;
        self.count -|= if (wide) 2 else 1;
        if (self.count == 0) self.paused = false;
    }
};

test "a buffered fetch costs one cycle per halfword" {
    var unit = FetchUnit.reset(0x0800_0000);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(1000, 1);
    try std.testing.expectEqual(@as(u8, 8), unit.count);
    const cost = unit.fetch(0x0800_0000, true, 1000, 3);
    try std.testing.expectEqual(@as(u32, 1), cost);
    unit.consume(false);
    try std.testing.expectEqual(@as(u32, 0x0800_0002), unit.head);
}

test "a branch pays a non-sequential access and refills behind it" {
    var unit = FetchUnit.reset(0x0800_0000);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(1000, 1);
    const cost = unit.fetch(0x0800_0100, true, 2000, 3);
    try std.testing.expectEqual(@as(u32, 3), cost);
    try std.testing.expectEqual(@as(u8, 0), unit.count);
    unit.advance(2007, 1);
    try std.testing.expect(unit.count >= 1);
}

test "the unit pauses when full and restarts after draining" {
    var unit = FetchUnit.reset(0x0800_0000);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(2000, 1);
    try std.testing.expectEqual(@as(u8, 8), unit.count);
    unit.advance(3000, 1);
    try std.testing.expectEqual(@as(u8, 8), unit.count);
}

test "the unit stops at a 0x20000 boundary" {
    var unit = FetchUnit.reset(0x0801_fff8);
    unit.paused = false;
    unit.next_fill = 0;
    unit.advance(9000, 1);
    try std.testing.expect(unit.paused);
    try std.testing.expectEqual(@as(u8, 4), unit.count);
}
