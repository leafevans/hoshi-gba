// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Text background sampling and tile lookahead.
const std = @import("std");
const Bus = @import("bus.zig").Bus;
const format = @import("video_format.zig");
const screen_width = format.screen_width;
const readHalf = format.readHalf;
const paletteColor = format.paletteColor;

pub const TextLine = struct {
    enabled: bool = false,
    drawn: bool = false,
    prefetched: bool = false,
    first: usize = 0,
    horizontal: u32 = 0,
    map_width: u32 = 256,
    mosaic_x: u32 = 1,
    fetcher: TextFetcher = undefined,
    colors: [screen_width]u16 = undefined,
    orders: [screen_width]u8 = @splat(0),

    pub fn advance(self: *TextLine, bus: *const Bus, bg: u2, line: usize, begin: usize, end: usize, row: *[screen_width]u8) void {
        var start = begin;
        if (!self.enabled) {
            if (begin != 0 or !self.prefetched) self.configure(bus, bg, line);
            // Approximate the shifter restart; exact line-start timing is unresolved.
            self.first = if (begin == 0) 0 else (begin / 8) * 8 + 2;
            if (!self.drawn and begin < 8) start = 0;
            self.enabled = true;
            self.drawn = true;
        }
        self.fetcher.bus = bus;
        const offset = if (self.first == 0) 0 else (self.first + self.horizontal) & 7;
        const next_tile = self.first + 8 - offset;
        const order = @as(u8, @truncate(bus.bgcnt[bg] & 3)) * 5 + 1 + bg;
        for (start..end) |x| {
            if (x >= self.first) {
                const sx = self.sourceX(x, offset, next_tile);
                row[x] = @intCast(self.fetcher.pixel(sx));
                if (x + 1 < screen_width) {
                    const next = self.sourceX(x + 1, offset, next_tile);
                    if (next >> 3 != sx >> 3) self.fetcher.fetchMap(next);
                }
            }
            const index = row[x];
            self.orders[x] = if (index == 0) 0 else order;
            self.colors[x] = paletteColor(bus, index);
        }
    }

    pub fn configure(self: *TextLine, bus: *const Bus, bg: u2, line: usize) void {
        const control = bus.bgcnt[bg];
        const size = control >> 14;
        self.horizontal = bus.bghofs[bg] & 0x01ff;
        self.map_width = if (size & 1 != 0) 512 else 256;
        const map_height: u32 = if (size & 2 != 0) 512 else 256;
        const mosaic = format.bgMosaicSize(bus, control & 0x40 != 0);
        self.mosaic_x = mosaic[0];
        self.fetcher = .{
            .bus = bus,
            .char_base = @as(u32, (control >> 2) & 3) * 0x4000,
            .screen_base = @as(u32, (control >> 8) & 0x1f) * 0x800,
            .blocks_per_row = self.map_width / 256,
            .sy = (@as(u32, @intCast(line - line % mosaic[1])) + (bus.bgvofs[bg] & 0x01ff)) % map_height,
            .eight_bpp = control & 0x80 != 0,
        };
    }

    fn sourceX(self: *const TextLine, x: usize, offset: usize, next_tile: usize) u32 {
        const shifted = if (x < next_tile) x -| offset else x;
        const sample = shifted - shifted % self.mosaic_x;
        return (@as(u32, @intCast(sample)) + self.horizontal) % self.map_width;
    }
};

/// Keep the lookahead map entry separate from the current tile data.
const TextFetcher = struct {
    bus: *const Bus,
    char_base: u32,
    screen_base: u32,
    blocks_per_row: u32,
    sy: u32,
    eight_bpp: bool,
    row: [8]u16 = @splat(0),
    row_tile: u32 = std.math.maxInt(u32),
    map_tile: u32 = std.math.maxInt(u32),
    map_entry: u16 = 0,

    fn pixel(self: *TextFetcher, sx: u32) u16 {
        if (sx >> 3 != self.row_tile) self.fetch(sx);
        return self.row[sx & 7];
    }

    pub fn fetchMap(self: *TextFetcher, sx: u32) void {
        if (self.map_tile == sx >> 3) return;
        const tile_x = sx & 0xff;
        const tile_y = self.sy & 0xff;
        const block = sx / 256 + (self.sy / 256) * self.blocks_per_row;
        self.map_entry = readHalf(&self.bus.vram, self.screen_base + block * 0x800 + (tile_y >> 3) * 64 + (tile_x >> 3) * 2);
        self.map_tile = sx >> 3;
    }

    pub fn fetch(self: *TextFetcher, sx: u32) void {
        self.fetchMap(sx);
        const tile_y = self.sy & 0xff;
        const entry = self.map_entry;
        const tile: u32 = entry & 0x03ff;
        const py: u32 = if (entry & 0x0800 != 0) 7 - (tile_y & 7) else tile_y & 7;
        const bank: u16 = if (self.eight_bpp) 0 else (@as(u16, entry >> 12) & 0x0f) * 16;
        if (self.eight_bpp) {
            const base = self.char_base + tile * 64 + py * 8;
            for (0..8) |i| self.row[i] = self.bus.vram[base + i];
        } else {
            const base = self.char_base + tile * 32 + py * 4;
            for (0..4) |i| {
                const byte = self.bus.vram[base + i];
                const low = byte & 0x0f;
                const high = byte >> 4;
                self.row[i * 2] = if (low == 0) 0 else bank + low;
                self.row[i * 2 + 1] = if (high == 0) 0 else bank + high;
            }
        }
        if (entry & 0x0400 != 0) std.mem.reverse(u16, &self.row);
        self.row_tile = sx >> 3;
    }
};

test "serial text fetch matches per-pixel sampling" {
    var bus: Bus = .{ .rom = &.{} };
    var seed: u32 = 0x1234_5678;
    for (0..0x4000) |i| {
        seed = seed *% 1664525 +% 1013904223;
        bus.vram[i] = @truncate(seed >> 24);
    }
    for ([_]u16{ 0x0000, 0x0401, 0x0802, 0x0c03, 0x2004, 0x2405 }, 0..) |entry, i| {
        try bus.write(u16, 0x0600_0800 + @as(u32, @intCast(i * 2)), entry);
    }
    for (0..6) |tile| {
        for (0..8) |py| {
            for (0..8) |px| {
                const byte: u8 = @truncate((tile * 31 + py * 7 + px) * 13);
                try bus.write(u8, 0x0600_0000 + @as(u32, @intCast(tile * 64 + py * 8 + px)), byte);
            }
        }
    }
    const sy: u32 = 3;
    for ([_]bool{ false, true }) |eight_bpp| {
        var fetcher = TextFetcher{
            .bus = &bus,
            .char_base = 0,
            .screen_base = 0x0800,
            .blocks_per_row = 1,
            .sy = sy,
            .eight_bpp = eight_bpp,
        };
        for (0..240) |x| {
            const sx: u32 = @intCast(x);
            const tile_x = sx & 0xff;
            const entry = readHalf(&bus.vram, 0x0800 + (sy >> 3) * 64 + (tile_x >> 3) * 2);
            const tile: u32 = entry & 0x03ff;
            const px: u32 = if (entry & 0x0400 != 0) 7 - (tile_x & 7) else tile_x & 7;
            const py: u32 = if (entry & 0x0800 != 0) 7 - (sy & 7) else sy & 7;
            const expected: u16 = if (eight_bpp)
                bus.vram[0 + tile * 64 + py * 8 + px]
            else blk: {
                const byte = bus.vram[tile * 32 + py * 4 + px / 2];
                const nibble = if (px & 1 == 0) byte & 0x0f else byte >> 4;
                break :blk if (nibble == 0) 0 else (entry >> 12) * 16 + nibble;
            };
            try std.testing.expectEqual(expected, fetcher.pixel(sx));
        }
    }
}
