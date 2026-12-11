// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Global cycle clock shared by every component.
//!
//! Modelled on GBAHawk's `CycleCount`/`Next_Ready_Cycle` (and MesenCE's
//! scheduler): one absolute clock, components register their next ready cycle
//! and observe the clock at absolute times. The CPU advances the clock as it
//! runs; timers, DMA, the prefetch burst and the PPU all read the same value.
const std = @import("std");

pub const Scheduler = struct {
    /// Absolute cycle count since power on.
    now: u64 = 0,

    pub inline fn advance(self: *Scheduler, cycles: u32) void {
        self.now +%= cycles;
    }

    /// Absolute cycle of an event `delta` cycles from now.
    pub inline fn at(self: *const Scheduler, delta: u32) u64 {
        return self.now +| delta;
    }

    /// True when `deadline` has been reached.
    pub inline fn reached(self: *const Scheduler, deadline: u64) bool {
        return self.now >= deadline;
    }
};

test "the clock advances and reports absolute deadlines" {
    var s: Scheduler = .{};
    try std.testing.expectEqual(@as(u64, 0), s.at(0));
    s.advance(10);
    try std.testing.expectEqual(@as(u64, 10), s.now);
    try std.testing.expectEqual(@as(u64, 25), s.at(15));
    try std.testing.expect(!s.reached(25));
    s.advance(15);
    try std.testing.expect(s.reached(25));
}
