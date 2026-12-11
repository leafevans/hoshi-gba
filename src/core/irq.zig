// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Interrupt source bits as they appear in IE, IF, and the BIOS flag word.
const std = @import("std");

pub const vblank: u16 = 1 << 0;
pub const hblank: u16 = 1 << 1;
pub const vcount: u16 = 1 << 2;
pub const timer0: u16 = 1 << 3;
pub const timer1: u16 = 1 << 4;
pub const timer2: u16 = 1 << 5;
pub const timer3: u16 = 1 << 6;
pub const serial: u16 = 1 << 7;
pub const dma0: u16 = 1 << 8;
pub const dma1: u16 = 1 << 9;
pub const dma2: u16 = 1 << 10;
pub const dma3: u16 = 1 << 11;
pub const keypad: u16 = 1 << 12;
pub const gamepak: u16 = 1 << 13;

pub fn timer(index: u2) u16 {
    const shift: u4 = @intCast(3 + @as(u32, index));
    return @as(u16, 1) << shift;
}

pub fn dma(index: u2) u16 {
    const shift: u4 = @intCast(8 + @as(u32, index));
    return @as(u16, 1) << shift;
}

test "each timer and DMA channel owns its own bit" {
    try std.testing.expectEqual(@as(u16, 0x0008), timer(0));
    try std.testing.expectEqual(@as(u16, 0x0040), timer(3));
    try std.testing.expectEqual(@as(u16, 0x0100), dma(0));
    try std.testing.expectEqual(@as(u16, 0x0800), dma(3));
    try std.testing.expectEqual(@as(u16, 0x0080), serial);
}
