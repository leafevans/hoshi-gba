// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Shared display dimensions and pixel decoding.
const std = @import("std");
const Bus = @import("bus.zig").Bus;

pub const screen_width = 240;
pub const screen_height = 160;

pub fn bgMosaicSize(bus: *const Bus, enabled: bool) [2]u32 {
    if (!enabled) return .{ 1, 1 };
    return .{ (@as(u32, bus.mosaic) & 0xf) + 1, ((@as(u32, bus.mosaic) >> 4) & 0xf) + 1 };
}

pub fn readHalf(bytes: []const u8, offset: u32) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

pub fn paletteColor(bus: *const Bus, index: u16) u16 {
    return readHalf(&bus.palette, @as(u32, index) * 2) & 0x7fff;
}
