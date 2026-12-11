// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cycle-level cartridge prefetch, ported from ares' `cpu/prefetch.cpp`.
//!
//! The unit keeps an eight-halfword slot buffer. `load` is the address it is
//! filling, `addr` the address the CPU consumes, and `wait` the cycles until
//! the next halfword lands. Cycles the CPU does not use the cartridge bus are
//! handed to `step`, which fills the buffer with sequential timing until it is
//! full (the unit then stops until drained) or reaches a 0x20000 boundary.
const std = @import("std");

pub const FetchUnit = struct {
    pub const capacity: usize = 8;

    stopped: bool = true,
    ahead: bool = false,
    /// Next cartridge address the unit loads into the buffer.
    load: u32 = 0,
    /// Next cartridge address the CPU reads from the buffer.
    addr: u32 = 0,
    /// Cycles until the next halfword lands.
    wait: u32 = 0,
    slot: [capacity]u16 = @splat(0),

    pub fn empty(self: *const FetchUnit) bool {
        return self.addr == self.load;
    }

    pub fn full(self: *const FetchUnit) bool {
        return self.load -% self.addr >= @as(u32, capacity) * 2;
    }

    /// A cartridge fetch missed the buffer: restart the refill behind the
    /// fetched instructions (ares `prefetchSync`). `size` is 2 or 4.
    pub fn sync(self: *FetchUnit, address: u32, size: u32, seq_wait: u32) void {
        self.stopped = false;
        self.ahead = false;
        self.addr = address + size;
        self.load = address + size;
        self.wait = seq_wait;
    }

    /// ares `prefetchReset`: drop the buffer and stop the unit.
    pub fn reset(self: *FetchUnit) void {
        self.stopped = true;
        self.ahead = false;
        self.wait = 0;
        self.addr = 0;
        self.load = 0;
    }

    /// ares `prefetchStep`: advance the refill by `clocks` cycles. `seq_wait`
    /// reports the cartridge sequential wait for an address.
    pub fn step(self: *FetchUnit, clocks: u32, ctx: anytype) void {
        if (!ctx.prefetchEnabled() or self.stopped) return;
        var left = clocks;
        while (left != 0) : (left -= 1) {
            if (self.full()) {
                self.stopped = true;
                self.ahead = false;
                break;
            }
            self.ahead = true;
            if (self.wait > 0) {
                self.wait -= 1;
                if (self.wait != 0) continue;
            }
            // Loading stops at a 0x20000 boundary; the next access restarts it.
            if ((self.load & 0x1_fffe) != 0) {
                self.slot[(self.load >> 1) & (capacity - 1)] = ctx.readRomHalf(self.load);
                self.load +%= 2;
            }
            self.wait = ctx.prefetchSeqWait(self.load);
        }
    }

    /// ares `prefetchRead`: pop one buffered halfword, blocking when empty.
    /// `ctx` supplies the enabled flag and the cartridge waits.
    pub fn read(self: *FetchUnit, ctx: anytype) u32 {
        var blocked: u32 = 0;
        if (self.stopped and self.empty()) {
            self.stopped = false;
            self.wait = ctx.prefetchNonseqWait(self.load);
        }
        if (self.empty()) {
            blocked = self.wait;
            self.step(blocked, ctx);
        }
        const half = self.slot[(self.addr >> 1) & (capacity - 1)];
        self.addr +%= 2;
        ctx.pushPrefetched(half);
        return blocked;
    }

    /// True when an instruction fetch at `address` can come from the buffer
    /// (ares checks the same three conditions in `getBus`).
    pub fn hit(self: *const FetchUnit, address: u32, prefetch_enabled: bool) bool {
        return prefetch_enabled and (address & 0x1_fffe) != 0 and
            address == self.addr and (!self.empty() or self.ahead);
    }
};

test "a full buffer stops the unit until it drains" {
    const Ctx = struct {
        fn prefetchEnabled(_: @This()) bool {
            return true;
        }
        fn prefetchSeqWait(_: @This(), _: u32) u32 {
            return 1;
        }
        fn prefetchNonseqWait(_: @This(), _: u32) u32 {
            return 3;
        }
        fn readRomHalf(_: @This(), _: u32) u16 {
            return 0;
        }
        fn pushPrefetched(_: @This(), _: u16) void {}
    };
    var unit: FetchUnit = .{};
    unit.sync(0x0800_0000, 2, 1);
    const ctx: Ctx = .{};
    unit.step(8, ctx);
    try std.testing.expectEqual(@as(u32, 0x0800_0012), unit.load);
    try std.testing.expect(!unit.stopped);
    unit.step(1, ctx);
    try std.testing.expect(unit.stopped);
}

test "a hit is reported for the next buffered halfword" {
    const Ctx = struct {
        fn prefetchEnabled(_: @This()) bool {
            return true;
        }
        fn prefetchSeqWait(_: @This(), _: u32) u32 {
            return 1;
        }
        fn prefetchNonseqWait(_: @This(), _: u32) u32 {
            return 3;
        }
        fn readRomHalf(_: @This(), _: u32) u16 {
            return 0;
        }
        fn pushPrefetched(_: @This(), _: u16) void {}
    };
    var unit: FetchUnit = .{};
    unit.sync(0x0800_0000, 2, 1);
    const ctx: Ctx = .{};
    unit.step(4, ctx);
    try std.testing.expect(unit.hit(0x0800_0002, true));
    try std.testing.expect(!unit.hit(0x0800_0008, true));
}

test "reads pop the buffer and block when empty" {
    const Ctx = struct {
        var last: u16 = 0;
        fn prefetchEnabled(_: @This()) bool {
            return true;
        }
        fn prefetchSeqWait(_: @This(), _: u32) u32 {
            return 1;
        }
        fn prefetchNonseqWait(_: @This(), _: u32) u32 {
            return 3;
        }
        fn readRomHalf(_: @This(), _: u32) u16 {
            return 0;
        }
        fn pushPrefetched(_: @This(), half: u16) void {
            last = half;
        }
    };
    var unit: FetchUnit = .{};
    unit.sync(0x0800_0000, 2, 1);
    const ctx: Ctx = .{};
    unit.step(8, ctx);
    _ = unit.read(ctx);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), unit.addr);
    // Drain and block on the next read.
    while (!unit.empty()) _ = unit.read(ctx);
    _ = unit.read(ctx);
    try std.testing.expect(unit.addr > 0x0800_000e);
}
