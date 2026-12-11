// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cartridge prefetch timing. The unit models time, not data: the CPU reads the
//! opcode from the cartridge either way, and the buffer only decides what that
//! fetch costs.
//!
//! A fetch of the first buffered opcode costs one cycle; a fetch of the opcode
//! being filled waits out its countdown; anything else stops the stream, pays
//! the cartridge's access time and re-engages the unit, which then fills at the
//! sequential time of the opcode width (eight halfwords in Thumb, four words in
//! ARM) as the clock advances.
const std = @import("std");

pub const FetchUnit = struct {
    /// Opcodes buffered ahead of the CPU.
    count: u32 = 0,
    capacity: u32 = 0,
    /// Sequential time of one opcode of the current width.
    duty: u32 = 0,
    /// Cycles until the opcode being filled becomes available.
    countdown: u32 = 0,
    /// Next address the CPU takes from the buffer.
    first_address: u32 = 0,
    /// Address the unit is filling.
    last_address: u32 = 0,
    /// Opcode width of the stream: 4 bytes in ARM, 2 in Thumb.
    width: u32 = 2,
    active: bool = false,

    pub const Probe = union(enum) {
        hit,
        pending: u32,
        miss,
    };

    /// What a code fetch at `address` finds in the buffer.
    pub fn probe(self: *FetchUnit, address: u32) Probe {
        if (self.active) {
            if (self.count != 0 and address == self.first_address) {
                self.count -= 1;
                self.first_address +%= self.width;
                return .hit;
            }
            if (self.countdown > 0 and address == self.last_address) {
                const wait = self.countdown;
                self.first_address = self.last_address;
                self.count = 0;
                return .{ .pending = wait };
            }
        }
        return .miss;
    }

    /// Start a stream behind `address`. `duty` is the sequential time of one
    /// opcode of this width; the first opcode lands after one duty.
    pub fn engage(self: *FetchUnit, address: u32, wide: bool, duty: u32) void {
        self.active = true;
        self.width = if (wide) 4 else 2;
        self.capacity = if (wide) 4 else 8;
        self.duty = @max(duty, 1);
        self.count = 0;
        self.countdown = self.duty;
        self.last_address = address +% self.width;
        self.first_address = self.last_address;
    }

    /// End the stream: a data access, a fetch outside the cartridge, or a
    /// WAITCNT change.
    pub fn reset(self: *FetchUnit) void {
        self.active = false;
        self.count = 0;
        self.countdown = 0;
        self.first_address = 0;
        self.last_address = 0;
    }

    /// Fill the buffer as the clock advances.
    pub fn step(self: *FetchUnit, cycles: u32) void {
        if (!self.active or cycles == 0) return;
        var remaining = cycles;
        while (remaining != 0 and self.count < self.capacity) {
            if (remaining < self.countdown) {
                self.countdown -= remaining;
                return;
            }
            remaining -= self.countdown;
            self.count += 1;
            self.countdown = self.duty;
            if (self.count < self.capacity) self.last_address +%= self.width;
        }
    }
};

test "a miss engages the stream and a buffered opcode costs one cycle" {
    var unit: FetchUnit = .{};
    try std.testing.expect(unit.probe(0x0800_0000) == .miss);
    unit.engage(0x0800_0000, false, 2);
    unit.step(2);
    try std.testing.expectEqual(@as(u32, 1), unit.count);
    try std.testing.expect(unit.probe(0x0800_0002) == .hit);
    try std.testing.expectEqual(@as(u32, 0), unit.count);
}

test "the stream ends on a data access and refills afterwards" {
    var unit: FetchUnit = .{};
    unit.engage(0x0800_0000, true, 4);
    unit.step(4);
    try std.testing.expectEqual(@as(u32, 1), unit.count);
    unit.reset();
    try std.testing.expect(!unit.active);
    try std.testing.expect(unit.probe(0x0800_0004) == .miss);
}
