// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Scanline timing, layer composition, and bitmap/tile rendering.
const std = @import("std");
const Bus = @import("bus.zig").Bus;

const TextLine = @import("text_bg.zig").TextLine;
const format = @import("video_format.zig");
const bgMosaicSize = format.bgMosaicSize;
const readHalf = format.readHalf;
const paletteColor = format.paletteColor;

pub const screen_width = format.screen_width;
pub const screen_height = format.screen_height;
pub const Frame = [screen_width * screen_height]u16;
pub const cycles_per_line = 1232;
/// Drawing lasts 1008 cycles (240 pixels plus the PPU's pipeline delay), then
/// HBlank holds the remaining 224 cycles of the 1232-cycle line.
pub const hblank_start = 1008;
pub const hblank_status_cycle = hblank_start - 1;
const hblank_dma_cycle = hblank_start + 2;
const display_dma_delay = 2;
const vblank_dma_cycle = display_dma_delay;
const capture_request_cycle = 3;
const capture_grant_cycle = capture_request_cycle + display_dma_delay;
const capture_first_line = 2;
const capture_end_line = capture_first_line + screen_height;
const bg_enable_latch_cycle = 40;
const pixel_output_start_cycle = 46;
const cycles_per_pixel = 4;
const first_text_map_cycle = pixel_output_start_cycle - cycles_per_pixel;
const first_text_data_cycle = first_text_map_cycle + 2;
pub const lines_per_frame = 228;
pub const cycles_per_frame = cycles_per_line * lines_per_frame;

pub const Video = struct {
    cycle: u32 = 0,
    hblank_irq_pending: bool = false,
    capture_armed: bool = false,
    window_y_active: [2]bool = @splat(false),
    window_y_initialized: bool = false,
    bg_enable_latch: [3]u16 = @splat(0),
    text: [4]TextLine = @splat(.{}),
    text_backdrop: [screen_width]u16 = @splat(0),
    text_backdrop_end: usize = 0,
    green_pairs: GreenPairs = 0,
    /// Retained text samples are palette indices, independent of composition.
    bg_row: [4][screen_width]u8 = @splat(@splat(0)),
    obj_scanline: [0x400]u8 = @splat(0),
    obj_scanline_valid: bool = false,
    frame: Frame = @splat(0),

    const pair_count = screen_width / 2;
    const GreenPairs = u120;
    comptime {
        std.debug.assert(@bitSizeOf(GreenPairs) == pair_count);
    }

    // Latch a pair when its second pixel reaches the output stage.
    fn completedPairs(cycle: u32) GreenPairs {
        const count = @min(pair_count, (cycle -| pixel_output_start_cycle) / (2 * cycles_per_pixel));
        if (count == pair_count) return ~@as(GreenPairs, 0);
        return (@as(GreenPairs, 1) << @intCast(count)) - 1;
    }

    /// Advance guest time and report when the next frame begins.
    pub fn advance(self: *Video, bus: *Bus, cycles: u32) bool {
        var remaining = cycles;
        var wrapped = false;
        if (!self.window_y_initialized and cycles != 0) {
            self.latchWindowY(bus, @intCast(self.cycle / cycles_per_line));
            self.bg_enable_latch = @splat(bus.dispcnt);
            self.window_y_initialized = true;
        }
        while (remaining != 0) {
            const line = self.cycle / cycles_per_line;
            const line_cycle = self.cycle % cycles_per_line;
            const boundary: u32 = if (line_cycle == 0)
                1 // The comparator samples VCOUNT one clock after line start.
            else if (line == screen_height and line_cycle < vblank_dma_cycle)
                vblank_dma_cycle
            else if (self.capture_armed and line >= capture_first_line and line < capture_end_line and line_cycle < capture_request_cycle)
                capture_request_cycle
            else if (self.capture_armed and line >= capture_first_line and line < capture_end_line and line_cycle < capture_grant_cycle)
                capture_grant_cycle
            else if (line_cycle < bg_enable_latch_cycle)
                bg_enable_latch_cycle
            else if (line_cycle < hblank_status_cycle)
                hblank_status_cycle
            else if (line_cycle < hblank_start)
                hblank_start
            else if (line_cycle < hblank_dma_cycle and line < screen_height)
                hblank_dma_cycle
            else
                cycles_per_line;
            const elapsed = @min(remaining, boundary - line_cycle);
            if (line < screen_height and line_cycle >= bg_enable_latch_cycle and line_cycle < hblank_start) {
                if (bus.green_swap) {
                    self.green_pairs |= completedPairs(line_cycle + elapsed) ^ completedPairs(line_cycle);
                }
                self.advanceText(bus, line, line_cycle, line_cycle + elapsed);
            }
            if (bus.display_if_pending != 0) {
                bus.display_if_pending = if (elapsed == 1) bus.display_if_next else 0;
                bus.display_if_next = 0;
            }
            self.cycle += elapsed;
            remaining -= elapsed;
            if (line_cycle + elapsed != boundary) break;

            if (boundary == 1) {
                const before = bus.irq_flags;
                bus.updateVcountMatch();
                const raised = bus.irq_flags & ~before;
                bus.display_if_pending |= raised;
                bus.display_if_next |= raised;
            } else if (boundary == vblank_dma_cycle) {
                bus.dma.grantDisplay();
            } else if (boundary == capture_request_cycle) {
                bus.dma.requestDisplay(.capture);
            } else if (boundary == capture_grant_cycle) {
                bus.dma.grantDisplay();
            } else if (boundary == bg_enable_latch_cycle) {
                self.bg_enable_latch = .{ self.bg_enable_latch[1], self.bg_enable_latch[2], bus.dispcnt };
            } else if (boundary == hblank_status_cycle) {
                self.hblank_irq_pending = bus.dispstat & 0x10 != 0;
                bus.dispstat |= 2;
            } else if (boundary == hblank_start) {
                if (self.hblank_irq_pending) {
                    const flag = @import("irq.zig").hblank;
                    bus.display_if_pending |= flag & ~bus.irq_flags;
                    bus.irq_flags |= flag;
                }
                self.hblank_irq_pending = false;
                if (line < screen_height) {
                    bus.dma.requestDisplay(.hblank);
                    self.renderLine(bus, line);
                }
                if (line + 1 < screen_height or line == lines_per_frame - 1) {
                    self.obj_scanline = bus.oam;
                    self.obj_scanline_valid = true;
                }
            } else if (boundary == hblank_dma_cycle) {
                bus.dma.grantDisplay();
            } else {
                if (self.cycle == cycles_per_frame) {
                    self.cycle = 0;
                    wrapped = true;
                    for (&bus.affine_cursor, bus.affine_reference) |*cursor, reference| {
                        cursor[0] = @as(i28, @bitCast(@as(u28, @truncate(reference[0]))));
                        cursor[1] = @as(i28, @bitCast(@as(u28, @truncate(reference[1]))));
                    }
                } else {
                    const mode = bus.dispcnt & 7;
                    // Mode 1 drives BG2; mode 2 drives both affine backgrounds.
                    const affine_count: usize = if (mode == 2) 2 else if (mode == 1) 1 else 0;
                    for (0..affine_count) |bg| {
                        bus.affine_cursor[bg][0] +%= @as(i16, @bitCast(bus.affine_matrix[bg][1]));
                        bus.affine_cursor[bg][1] +%= @as(i16, @bitCast(bus.affine_matrix[bg][3]));
                    }
                }
                bus.vcount = @intCast(self.cycle / cycles_per_line);
                if (bus.vcount == screen_height) bus.dma.requestDisplay(.vblank);
                self.text = @splat(.{});
                self.text_backdrop_end = 0;
                self.green_pairs = 0;
                self.latchWindowY(bus, bus.vcount);
                bus.setDisplayStatus(1, false);
                const before = bus.irq_flags;
                bus.setDisplayStatus(0, bus.vcount >= screen_height and bus.vcount < lines_per_frame - 1);
                const raised = bus.irq_flags & ~before;
                bus.display_if_pending |= raised;
                bus.display_if_next |= raised;
                const capture = &bus.dma.channels[3];
                if (bus.vcount == capture_end_line and self.capture_armed) {
                    if (capture.enabled() and capture.startTiming() == 3) {
                        bus.dma.writeControl(3, capture.control & ~@as(u16, 1 << 15));
                    }
                    self.capture_armed = false;
                }
                // Sample DMA3 at the end of line 162 for the following frame.
                if (line == capture_end_line) {
                    self.capture_armed = capture.enabled() and capture.startTiming() == 3;
                }
            }
        }
        return wrapped;
    }

    /// A vertical comparator changes state only on a matching scanline.
    /// An end past the last line is never seen, even across a frame wrap.
    fn latchWindowY(self: *Video, bus: *const Bus, line: u16) void {
        for (&self.window_y_active, bus.window_bounds[2..]) |*active, bounds| {
            if (line == bounds >> 8) active.* = true;
            if (line == bounds & 0xff) active.* = false;
        }
    }

    fn renderLine(self: *Video, bus: *const Bus, line: usize) void {
        if (!self.obj_scanline_valid) self.obj_scanline = bus.oam;
        const start = line * screen_width;
        const pixels = self.frame[start..][0..screen_width];
        if (bus.dispcnt & 0x80 != 0) {
            @memset(pixels, 0x7fff);
            return;
        }
        switch (bus.dispcnt & 7) {
            0, 1 => self.renderText(bus, line, pixels),
            2 => self.renderAffine(bus, line, pixels),
            3, 4, 5 => self.renderBitmap(bus, line, pixels),
            else => @memset(pixels, 0),
        }
        var pairs = self.green_pairs;
        while (pairs != 0) : (pairs &= pairs - 1) {
            const x = @as(usize, @ctz(pairs)) * 2;
            const green_mask = 0x03e0;
            const delta = (pixels[x] ^ pixels[x + 1]) & green_mask;
            pixels[x] ^= delta;
            pixels[x + 1] ^= delta;
        }
    }

    /// Modes 3-5: the bitmap is BG2, and sprites, windows, and color effects
    /// apply on top of it like any other layer. BG2CNT still selects its
    /// priority, but its tile and map fields are unused.
    fn renderBitmap(self: *Video, bus: *const Bus, line: usize, pixels: []u16) void {
        var layers: [screen_width]PixelLayers = @splat(.{ .top = backdropLayer(bus) });
        var masks: [screen_width]u8 = @splat(0x3f);
        applyWindows(bus, &self.obj_scanline, line, self.window_y_active, &layers, &masks);
        const mode = bus.dispcnt & 7;
        if (self.bg_enable_latch[0] & bus.dispcnt & 0x0400 != 0 and (mode != 5 or line < 128)) {
            const control = bus.bgcnt[2];
            const order: u8 = @as(u8, @truncate(control & 3)) * 5 + 1 + 2;
            const page: usize = if (bus.dispcnt & 0x0010 != 0) 0xa000 else 0;
            for (&layers, masks, 0..) |*pair, mask, x| {
                if (mask & 0x04 == 0) continue;
                const color: u16 = switch (mode) {
                    3 => readHalf(&bus.vram, @intCast(line * screen_width * 2 + x * 2)) & 0x7fff,
                    4 => blk: {
                        const index = bus.vram[page + line * screen_width + x];
                        if (index == 0) continue;
                        break :blk paletteColor(bus, index);
                    },
                    5 => blk: {
                        if (x >= 160) continue;
                        break :blk readHalf(&bus.vram, @intCast(page + line * 160 * 2 + x * 2)) & 0x7fff;
                    },
                    else => unreachable,
                };
                pair.insert(.{ .color = color, .layer = 2, .order = order });
            }
        }
        if (bus.dispcnt & 0x1000 != 0) renderObjects(false, bus, &self.obj_scanline, line, &layers, &masks);
        composite(bus, pixels, layers, masks);
    }

    /// Mode 0/1: text backgrounds plus, in mode 1, the affine BG2.
    fn renderText(self: *Video, bus: *const Bus, line: usize, pixels: []u16) void {
        var layers: [screen_width]PixelLayers = @splat(.{ .top = backdropLayer(bus) });
        for (layers[0..self.text_backdrop_end], self.text_backdrop[0..self.text_backdrop_end]) |*pair, color| pair.top.color = color;
        var masks: [screen_width]u8 = @splat(0x3f);
        applyWindows(bus, &self.obj_scanline, line, self.window_y_active, &layers, &masks);
        const mode1 = bus.dispcnt & 7 == 1;
        for (&self.text, 0..) |*state, bg| {
            if (bg >= 2 and mode1) break;
            for (&layers, masks, &state.orders, 0..) |*pair, mask, order, x| {
                if (order != 0 and mask & (@as(u8, 1) << @as(u2, @intCast(bg))) != 0) {
                    pair.insert(.{ .color = state.colors[x], .layer = @intCast(bg), .order = order });
                }
            }
        }
        if (mode1 and self.bg_enable_latch[0] & bus.dispcnt & 0x0400 != 0) renderAffineBackground(bus, 0, line, &layers, &masks);
        if (bus.dispcnt & 0x1000 != 0) renderObjects(false, bus, &self.obj_scanline, line, &layers, &masks);
        composite(bus, pixels, layers, masks);
    }

    /// Mode 2: affine BG2 and BG3, no text backgrounds.
    fn renderAffine(self: *Video, bus: *const Bus, line: usize, pixels: []u16) void {
        var layers: [screen_width]PixelLayers = @splat(.{ .top = backdropLayer(bus) });
        var masks: [screen_width]u8 = @splat(0x3f);
        applyWindows(bus, &self.obj_scanline, line, self.window_y_active, &layers, &masks);
        if (self.bg_enable_latch[0] & bus.dispcnt & 0x0400 != 0) renderAffineBackground(bus, 0, line, &layers, &masks);
        if (self.bg_enable_latch[0] & bus.dispcnt & 0x0800 != 0) renderAffineBackground(bus, 1, line, &layers, &masks);
        if (bus.dispcnt & 0x1000 != 0) renderObjects(false, bus, &self.obj_scanline, line, &layers, &masks);
        composite(bus, pixels, layers, masks);
    }

    fn advanceText(self: *Video, bus: *const Bus, line: usize, from: u32, to: u32) void {
        const mode = bus.dispcnt & 7;
        if (mode > 1 or bus.dispcnt & 0x80 != 0) return;
        const begin = @min(screen_width, (from -| pixel_output_start_cycle + cycles_per_pixel - 1) / cycles_per_pixel);
        const end = @min(screen_width, (to -| pixel_output_start_cycle + cycles_per_pixel - 1) / cycles_per_pixel);
        const prefetch = from <= first_text_map_cycle and to > first_text_map_cycle;
        const read_data = from <= first_text_data_cycle and to > first_text_data_cycle;
        if (begin == end and !prefetch and !read_data and from >= pixel_output_start_cycle) return;
        if (begin != end) {
            @memset(self.text_backdrop[self.text_backdrop_end..end], paletteColor(bus, 0));
            self.text_backdrop_end = end;
        }
        const live = (self.bg_enable_latch[0] & bus.dispcnt) >> 8;
        for (self.text[0..if (mode == 1) @as(usize, 2) else 4], 0..) |*state, bg| {
            if (live & (@as(u16, 1) << @as(u4, @intCast(bg))) == 0) {
                state.enabled = false;
                state.prefetched = false;
                continue;
            }
            if (prefetch) {
                state.configure(bus, @intCast(bg), line);
                state.fetcher.fetchMap(state.horizontal);
                state.prefetched = true;
            }
            if (read_data and state.prefetched) {
                state.fetcher.bus = bus;
                state.fetcher.fetch(state.horizontal);
            }
            if (begin != end) state.advance(bus, @intCast(bg), line, begin, end, &self.bg_row[bg]);
        }
    }
};

fn backdropLayer(bus: *const Bus) LayerPixel {
    return .{ .color = paletteColor(bus, 0), .layer = 5, .order = 32 };
}

fn composite(bus: *const Bus, pixels: []u16, layers: [screen_width]PixelLayers, masks: [screen_width]u8) void {
    const effects = ColorEffects.init(bus);
    for (pixels, layers, masks) |*pixel, pair, mask| pixel.* = effects.resolve(pair, mask & 0x20 != 0);
}

/// Window masks start from WINOUT and let the higher-priority windows override
/// the lower ones. Inactive windows leave 0x3F, which enables every layer.
fn applyWindows(bus: *const Bus, oam: *const [0x400]u8, line: usize, window_y_active: [2]bool, layers: *[screen_width]PixelLayers, masks: *[screen_width]u8) void {
    if (bus.dispcnt & 0xe000 == 0) return;
    @memset(masks, @truncate(bus.window_out));
    // Window-mode sprites come from the same sprite pass as visible sprites, so
    // the OBJ layer must be displayed for the window to be cut (DISPCNT bit 12).
    if (bus.dispcnt & 0x9000 == 0x9000) renderObjects(true, bus, oam, line, layers, masks);
    for ([_]u1{ 1, 0 }) |window| {
        const shift: u4 = @as(u4, window) * 8;
        if (bus.dispcnt & (@as(u16, 0x2000) << window) == 0 or
            !window_y_active[window]) continue;
        for (masks, 0..) |*mask, x| {
            if (inWindowRange(x, bus.window_bounds[window])) mask.* = @truncate(bus.window_in >> shift);
        }
    }
}

fn objMosaicSize(bus: *const Bus, enabled: bool) [2]u32 {
    if (!enabled) return .{ 1, 1 };
    return .{ ((@as(u32, bus.mosaic) >> 8) & 0xf) + 1, ((@as(u32, bus.mosaic) >> 12) & 0xf) + 1 };
}

/// Mode 1/2 affine background. bg selects BG2 (0) or BG3 (1); the reference
/// cursor is advanced once per line by PB/PD, so it already covers this line.
fn renderAffineBackground(bus: *const Bus, bg: u1, line: usize, layers: *[screen_width]PixelLayers, masks: *const [screen_width]u8) void {
    const control = bus.bgcnt[2 + @as(usize, bg)];
    const size: i32 = @as(i32, 128) << @as(u2, @truncate(control >> 14));
    const wrap = control & 0x2000 != 0;
    const map = @as(usize, (control >> 8) & 31) * 0x800;
    const tiles = @as(usize, (control >> 2) & 3) * 0x4000;
    const matrix = bus.affine_matrix[bg];
    const pa: i32 = @as(i16, @bitCast(matrix[0]));
    const pb: i32 = @as(i16, @bitCast(matrix[1]));
    const pc: i32 = @as(i16, @bitCast(matrix[2]));
    const pd: i32 = @as(i16, @bitCast(matrix[3]));
    const cursor = bus.affine_cursor[bg];
    const mosaic_size = bgMosaicSize(bus, control & 0x40 != 0);
    const line_offset: i32 = @intCast(line % mosaic_size[1]);
    const layer: u3 = @as(u3, 2) + @as(u3, bg);
    const order = @as(u8, @truncate(control & 3)) * 5 + 1 + @as(u8, layer);
    const mask_bit: u8 = @as(u8, 1) << layer;

    for (layers, masks, 0..) |*pair, mask, x| {
        if (mask & mask_bit == 0) continue;
        const sample_x: i32 = @intCast(x - x % mosaic_size[0]);
        var sx = (cursor[0] +% (sample_x * pa) -% (line_offset * pb)) >> 8;
        var sy = (cursor[1] +% (sample_x * pc) -% (line_offset * pd)) >> 8;
        if (wrap) {
            sx = @mod(sx, size);
            sy = @mod(sy, size);
        } else if (sx < 0 or sy < 0 or sx >= size or sy >= size) continue;
        const ux: usize = @intCast(sx);
        const uy: usize = @intCast(sy);
        const tile_x: usize = ux / 8;
        const tile_y: usize = uy / 8;
        // Affine maps above 128x128 are stored as 2x2 (or 4x4) blocks of
        // 32x32 tile entries, so a plain row-major walk would misplace them.
        const tile_index: usize = if (size == 128) blk: {
            break :blk tile_y * 16 + tile_x;
        } else blk: {
            const tiles_per_side: usize = @intCast(size >> 3);
            const blocks_per_row = tiles_per_side / 32;
            const block = (tile_y / 32) * blocks_per_row + tile_x / 32;
            break :blk block * 1024 + (tile_y % 32) * 32 + (tile_x % 32);
        };
        const tile = bus.vram[(map + tile_index) & 0xffff];
        const index = bus.vram[tiles + @as(usize, tile) * 64 + (uy & 7) * 8 + (ux & 7)];
        if (index == 0) continue;
        pair.insert(.{ .color = paletteColor(bus, index), .layer = layer, .order = order });
    }
}

fn renderObjects(comptime window_pass: bool, bus: *const Bus, oam: *const [0x400]u8, line: usize, layers: *[screen_width]PixelLayers, masks: *[screen_width]u8) void {
    const dimensions = [3][4][2]u32{
        .{ .{ 8, 8 }, .{ 16, 16 }, .{ 32, 32 }, .{ 64, 64 } },
        .{ .{ 16, 8 }, .{ 32, 8 }, .{ 32, 16 }, .{ 64, 32 } },
        .{ .{ 8, 16 }, .{ 8, 32 }, .{ 16, 32 }, .{ 32, 64 } },
    };
    var obj_priority: [screen_width]u8 = @splat(4);
    var objects: [screen_width]LayerPixel = undefined;
    const linear = bus.dispcnt & 0x0040 != 0;
    for (0..128) |slot| {
        const offset: u32 = @intCast(slot * 8);
        const attr0 = readHalf(oam, offset);
        const affine = attr0 & 0x0100 != 0;
        const object_mode = (attr0 >> 10) & 3;
        if ((if (window_pass) object_mode != 2 else object_mode >= 2) or
            (!affine and attr0 & 0x0200 != 0)) continue;
        const shape = attr0 >> 14;
        if (shape == 3) continue;
        const attr1 = readHalf(oam, offset + 2);
        const width, const height = dimensions[shape][attr1 >> 14];
        const double = affine and attr0 & 0x0200 != 0;
        const area_width = if (double) width * 2 else width;
        const area_height = if (double) height * 2 else height;
        const y: u8 = @as(u8, @intCast(line)) -% @as(u8, @truncate(attr0));
        if (y >= area_height) continue;
        const matrix = if (affine) readObjMatrix(oam, @truncate(attr1 >> 9)) else null;
        const attr2 = readHalf(oam, offset + 4);
        // In bitmap modes the first 512 OBJ tiles overlap the bitmap VRAM, so
        // sprites that use them are not drawn.
        const mode = bus.dispcnt & 7;
        if (mode >= 3 and mode <= 5 and (attr2 & 0x03ff) < 512) continue;
        const priority: u8 = @intCast((attr2 >> 10) & 3);
        const eight_bpp = attr0 & 0x2000 != 0;
        const units: u32 = if (eight_bpp) 2 else 1;
        const tile_base: u32 = (attr2 & 0x03ff) & ~(if (linear) @as(u32, 0) else units - 1);
        const origin: u9 = @truncate(attr1);
        const mosaic_size = objMosaicSize(bus, attr0 & 0x1000 != 0);
        // Mosaic blocks are anchored to the screen, so the sample is the first
        // pixel of the block that contains this position, clamped into the
        // sprite.
        const mosaic_x = mosaic_size[0];
        const mosaic_y = mosaic_size[1];
        for (0..area_width) |local_x| {
            const x = origin +% @as(u9, @intCast(local_x));
            // OBJ is above BG on ties; earlier OAM entries win OBJ ties.
            if (x >= screen_width) continue;
            if (!window_pass and (masks[x] & 0x10 == 0 or priority >= obj_priority[x])) continue;
            // Block-start position relative to the sprite; the transform needs
            // the unclamped value (a double-size sprite leaves the base area),
            // while texel sampling clamps into the sprite.
            const block_x = @as(i32, @intCast(local_x)) - @as(i32, @intCast(@as(u32, x) % mosaic_x));
            const block_y = @as(i32, @intCast(y)) - @as(i32, @intCast(@as(u32, @intCast(line)) % mosaic_y));
            const sample_x: usize = @intCast(std.math.clamp(block_x, 0, @as(i32, @intCast(width - 1))));
            const sample_y: usize = @intCast(std.math.clamp(block_y, 0, @as(i32, @intCast(height - 1))));
            const px, const py = if (matrix) |m| coords: {
                const dx = block_x - @as(i32, @intCast(area_width / 2));
                const dy = block_y - @as(i32, @intCast(area_height / 2));
                const sx = ((m[0] * dx + m[1] * dy) >> 8) + @as(i32, @intCast(width / 2));
                const sy = ((m[2] * dx + m[3] * dy) >> 8) + @as(i32, @intCast(height / 2));
                if (sx < 0 or sy < 0 or sx >= width or sy >= height) continue;
                break :coords .{ @as(u32, @intCast(sx)), @as(u32, @intCast(sy)) };
            } else .{
                if (attr1 & 0x1000 != 0) width - 1 - @as(u32, @intCast(sample_x)) else @as(u32, @intCast(sample_x)),
                if (attr1 & 0x2000 != 0) height - 1 - @as(u32, @intCast(sample_y)) else @as(u32, @intCast(sample_y)),
            };
            const tile_x = (px / 8) * units;
            const tile = if (linear)
                tile_base + (py / 8) * (width / 8) * units + tile_x
            else
                (tile_base & ~@as(u32, 31)) + (py / 8) * 32 + ((tile_base + tile_x) & 31);
            const row_offset = ((tile & 1023) * 32) + (py & 7) * 4 * units;
            const byte = bus.vram[0x10000 + row_offset + (px & 7) * units / 2];
            const index = if (eight_bpp) byte else if (px & 1 == 0) byte & 15 else byte >> 4;
            if (index == 0) continue;
            if (window_pass) {
                masks[x] = @truncate(bus.window_out >> 8);
                continue;
            }
            const bank: u16 = if (eight_bpp) 0 else (attr2 >> 12) * 16;
            objects[x] = .{ .color = paletteColor(bus, 256 + bank + index), .layer = 4, .order = priority * 5, .semi = object_mode == 1 };
            obj_priority[x] = priority;
        }
    }

    // Resolve the winning OBJ first; overlapping sprites never blend together.
    if (window_pass) return;
    for (layers, obj_priority, 0..) |*pair, priority, x| {
        if (priority != 4) pair.insert(objects[x]);
    }
}

const LayerPixel = struct {
    color: u16,
    layer: u3,
    order: u8,
    semi: bool = false,
};

const PixelLayers = struct {
    top: LayerPixel,
    bottom: ?LayerPixel = null,

    fn insert(self: *PixelLayers, pixel: LayerPixel) void {
        if (pixel.order < self.top.order) {
            self.bottom = self.top;
            self.top = pixel;
        } else if (self.bottom == null or pixel.order < self.bottom.?.order) {
            self.bottom = pixel;
        }
    }
};

const ColorEffects = struct {
    control: u16,
    eva: u16,
    evb: u16,
    evy: u16,

    fn init(bus: *const Bus) ColorEffects {
        return .{
            .control = bus.blend_control,
            .eva = @min(bus.blend_alpha & 31, 16),
            .evb = @min((bus.blend_alpha >> 8) & 31, 16),
            .evy = @min(bus.blend_y, 16),
        };
    }

    fn resolve(self: ColorEffects, layers: PixelLayers, allowed: bool) u16 {
        const top = layers.top;
        const first = allowed and self.control & (@as(u16, 1) << top.layer) != 0;
        const mode = (self.control >> 6) & 3;
        if (top.semi or (first and mode == 1)) {
            if (layers.bottom) |bottom| {
                if (self.control & (@as(u16, 0x100) << bottom.layer) != 0)
                    return alphaBlend(top.color, bottom.color, self.eva, self.evb);
            }
        }
        if (!first or mode < 2) return top.color;
        var result: u16 = 0;
        inline for (.{ 0, 5, 10 }) |shift| {
            const value = (top.color >> shift) & 31;
            const adjusted = if (mode == 2)
                value + (((31 - value) * self.evy) >> 4)
            else
                value - ((value * self.evy) >> 4);
            result |= adjusted << shift;
        }
        return result;
    }
};

fn alphaBlend(top: u16, bottom: u16, eva: u16, evb: u16) u16 {
    var result: u16 = 0;
    inline for (.{ 0, 5, 10 }) |shift| {
        const a = (top >> shift) & 31;
        const b = (bottom >> shift) & 31;
        const channel: u16 = @min((a * eva + b * evb) >> 4, 31);
        result |= channel << shift;
    }
    return result;
}

fn readObjMatrix(oam: *const [0x400]u8, index: u5) [4]i32 {
    const base = @as(u32, index) * 32 + 6;
    var matrix: [4]i32 = undefined;
    for (&matrix, 0..) |*value, i| {
        value.* = @as(i16, @bitCast(readHalf(oam, base + @as(u32, @intCast(i)) * 8)));
    }
    return matrix;
}

fn inWindowRange(position: usize, bounds: u16) bool {
    const start = bounds >> 8;
    const end = bounds & 0xff;
    // The ending coordinate is excluded; an inverted range crosses zero.
    return if (start <= end) position >= start and position < end else position >= start or position < end;
}

test "GREEN_SWAP changes affect only pairs output while enabled" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0403);
    for (0..3) |i| try bus.write(u32, 0x0600_0000 + @as(u32, @intCast(i * 4)), 0x03e0_001f);
    const pair_cycles = 2 * cycles_per_pixel;
    _ = video.advance(&bus, pixel_output_start_cycle + pair_cycles);
    try bus.write(u16, 0x0400_0002, 1);
    _ = video.advance(&bus, pair_cycles);
    try bus.write(u16, 0x0400_0002, 0);
    _ = video.advance(&bus, hblank_start - video.cycle);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x03e0, 0x03ff, 0, 0x001f, 0x03e0 }, video.frame[0..6]);
    _ = video.advance(&bus, cycles_per_line - hblank_start);
    try std.testing.expectEqual(@as(Video.GreenPairs, 0), video.green_pairs);
}

test "GREEN_SWAP exchanges only adjacent green components after composition" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u32, 0x0400_0000, 0x0001_0403);
    try bus.write(u32, 0x0600_0000, 0x03e0_001f);
    try bus.write(u32, 0x0600_0000 + screen_width * 2, 0x03e0_001f);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x03ff), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0), video.frame[1]);
    try bus.write(u16, 0x0400_0002, 0);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[screen_width]);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[screen_width + 1]);
}

test "scanline counter reaches VBlank and wraps without losing cycles" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{ .cycle = 160 * cycles_per_line - 1 };
    try std.testing.expect(!video.advance(&bus, 2));
    try std.testing.expectEqual(@as(u16, 160), bus.vcount);
    video.cycle = cycles_per_frame - 1;
    try std.testing.expect(video.advance(&bus, 3));
    try std.testing.expectEqual(@as(u16, 0), bus.vcount);
    try std.testing.expectEqual(@as(u32, 2), video.cycle);
}

test "enabling DMA3 after the capture latch skips the next frame" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    _ = video.advance(&bus, (capture_end_line + 1) * cycles_per_line);
    bus.dma.writeCount(3, 1);
    bus.dma.writeControl(3, 0xb000);
    _ = video.advance(&bus, cycles_per_frame - video.cycle + capture_first_line * cycles_per_line + capture_grant_cycle);
    try std.testing.expect(!bus.dma.isPending(3));
    _ = video.advance(&bus, cycles_per_frame);
    try std.testing.expect(bus.dma.isPending(3));
}

test "video capture requests only DMA3 for 160 lines starting at line two" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    bus.dma.writeControl(1, 0xb200);
    bus.dma.writeSad(3, 0x0300_0000);
    bus.dma.writeDad(3, 0x0200_0000);
    bus.dma.writeCount(3, 1);
    bus.dma.writeControl(3, 0xb200);
    try std.testing.expect(video.advance(&bus, cycles_per_frame));
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u4, 0), bus.dma.pending);
    for (0..screen_height) |_| {
        _ = video.advance(&bus, cycles_per_line - video.cycle % cycles_per_line);
        try std.testing.expectEqual(@as(u4, 0), bus.dma.pending);
        _ = video.advance(&bus, capture_request_cycle);
        try std.testing.expectEqual(@as(u4, 0), bus.dma.pending);
        _ = video.advance(&bus, display_dma_delay);
        try std.testing.expectEqual(@as(u4, 8), bus.dma.pending);
        _ = try bus.dma.runPending(&bus);
    }
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expect(!bus.dma.channels[3].enabled());
    try std.testing.expect(bus.dma.channels[1].enabled());
    try std.testing.expectEqual(@as(u4, 0), bus.dma.pending);
}

test "VBlank grant ignores channels enabled or rearmed after the request" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{ .cycle = screen_height * cycles_per_line - 1 };
    bus.dma.writeControl(0, 0x9000);
    bus.dma.writeControl(1, 0x9000);
    _ = video.advance(&bus, 1);
    bus.dma.writeControl(0, 0);
    bus.dma.writeControl(0, 0x9000);
    bus.dma.writeControl(2, 0x9000);
    _ = video.advance(&bus, vblank_dma_cycle);
    try std.testing.expectEqual(@as(u4, 0b0010), bus.dma.pending);
}

test "HBlank DMA runs once per visible line and reloads its destination" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0200_0000, 0x2222_1111);
    try bus.write(u16, 0x0200_0004, 0x3333);
    try bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try bus.write(u32, 0x0400_00d8, 0x0300_0000);
    try bus.write(u32, 0x0400_00dc, 0xa260_0001);

    var video: Video = .{ .cycle = 158 * cycles_per_line + hblank_status_cycle - 1 };
    bus.vcount = 158;
    _ = video.advance(&bus, hblank_start - hblank_status_cycle + 1);
    try std.testing.expect(bus.dispstat & 2 != 0);
    try std.testing.expect(!bus.dma.isPending(3));
    _ = video.advance(&bus, hblank_dma_cycle - hblank_start - 1);
    try std.testing.expect(!bus.dma.isPending(3));
    _ = video.advance(&bus, 1);
    try std.testing.expect(bus.dma.isPending(3));
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 0x1111), try bus.read(u16, 0x0300_0000));
    _ = video.advance(&bus, cycles_per_line);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0x2222), try bus.read(u32, 0x0300_0000));
    _ = video.advance(&bus, cycles_per_line);
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u16, 0x2222), try bus.read(u16, 0x0300_0000));
}

test "display IF reads preserve older flags while adjacent requests propagate" {
    var bus: Bus = .{ .rom = &.{}, .dispstat = (screen_height << 8) | 0x28, .irq_flags = 8 };
    var video: Video = .{ .cycle = screen_height * cycles_per_line - 1 };
    const if_addr = 0x0400_0202;
    for ([_]u16{ 8, 8, 9, 13 }) |expected| {
        _ = video.advance(&bus, 1);
        try std.testing.expectEqual(expected, try bus.read(u16, if_addr));
    }
}

test "HBlank status leads the latched IRQ request by one cycle" {
    var bus: Bus = .{ .rom = &.{}, .dispstat = 0x10 };
    var video: Video = .{};
    _ = video.advance(&bus, hblank_status_cycle);
    try std.testing.expect(bus.dispstat & 2 != 0);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    try bus.write(u16, 0x0400_0004, 0);
    _ = video.advance(&bus, 1);
    try std.testing.expectEqual(@as(u16, 2), bus.irq_flags);
}

test "DISPSTAT raises display IRQs on status edges" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0004, 0x01ff);
    try std.testing.expectEqual(@as(u16, 0x0138), try bus.read(u16, 0x0400_0004));
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 2), bus.irq_flags);
    try bus.write(u16, 0x0400_0202, 2);
    _ = video.advance(&bus, 1);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    _ = video.advance(&bus, cycles_per_line - hblank_start - 1);
    try std.testing.expectEqual(@as(u32, 0x0001_0138), try bus.read(u32, 0x0400_0004));
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    _ = video.advance(&bus, 1);
    try std.testing.expectEqual(@as(u16, 4), bus.irq_flags);
    try std.testing.expectEqual(@as(u32, 0x0001_013c), try bus.read(u32, 0x0400_0004));
    try bus.write(u16, 0x0400_0202, 7);
    try bus.write(u8, 0x0400_0005, 2);
    try bus.write(u8, 0x0400_0005, 1);
    try std.testing.expectEqual(@as(u16, 4), bus.irq_flags);
    _ = video.advance(&bus, (screen_height - 1) * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 7), bus.irq_flags);
    try std.testing.expectEqual(@as(u16, 1), bus.dispstat & 7);
    try bus.write(u16, 0x0400_0202, 7);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 2), bus.irq_flags);
    _ = video.advance(&bus, (lines_per_frame - 1 - screen_height) * cycles_per_line - hblank_start);
    try std.testing.expectEqual(@as(u16, 0), bus.dispstat & 7);
}

test "Mode 3 VRAM writes after HBlank do not change the line already drawn" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0403 };
    var video: Video = .{};
    const vram = 0x0600_0000;
    try bus.write(u16, vram, 0x001f);
    _ = video.advance(&bus, hblank_start);
    try bus.write(u16, vram, 0x03e0);
    try bus.write(u16, vram + screen_width * 2, 0x7c00);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[screen_width]);
}

test "Mode 3 draws OBJ over the bitmap" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0500_0000, 0x7c00); // backdrop blue
    try bus.write(u16, 0x0400_0000, 0x1403); // mode 3, BG2 and OBJ on
    try bus.write(u16, 0x0600_0000, 0x03e0); // bitmap green at (0, 0)
    try bus.write(u16, 0x0600_0010, 0x03e0); // and at (8, 0)
    // OBJ palette entry 1 is red; tile 0 has one red pixel at its origin.
    try bus.write(u16, 0x0500_0200 + 2, 0x001f);
    // Bitmap modes reserve tiles 0-511 for the bitmap, so use tile 512.
    try bus.write(u16, 0x0601_4000, 0x0001);
    try bus.write(u16, 0x0700_0004, 512);
    for (1..128) |slot| {
        try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    }
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[8]);

    // Tile 0 lives in the bitmap's VRAM, so bitmap modes hide the sprite.
    try bus.write(u16, 0x0700_0004, 0);
    try bus.write(u16, 0x0600_0000 + screen_width * 2, 0x7c00);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[screen_width]);
}

test "OBJ mosaic blocks are anchored to the screen" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x1000); // mode 0, OBJ on
    try bus.write(u16, 0x0500_0000, 0x7c00);
    try bus.write(u16, 0x0400_004c, 0x1100); // OBJ mosaic 2x2
    // 8bpp 8x8 sprite at (1, 1); texel index = row * 8 + column + 1.
    for (0..8) |row| {
        for (0..4) |pair| {
            const low: u16 = @intCast(row * 8 + pair * 2 + 1);
            const high: u16 = @intCast(row * 8 + pair * 2 + 2);
            try bus.write(u16, 0x0601_0000 + @as(u32, @intCast(row * 8 + pair * 2)), (high << 8) | low);
        }
    }
    for (1..65) |index| {
        try bus.write(u16, 0x0500_0200 + @as(u32, @intCast(index * 2)), 0x001f + @as(u16, @intCast(index)));
    }
    try bus.write(u16, 0x0700_0000, 0x3001); // 8bpp, mosaic, y = 1
    try bus.write(u16, 0x0700_0002, 0x0001); // x = 1
    for (1..128) |slot| {
        try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    }
    _ = video.advance(&bus, hblank_start);
    _ = video.advance(&bus, cycles_per_line); // line 1
    try std.testing.expectEqual(@as(u16, 0x001f + 2), video.frame[screen_width + 2]);
    _ = video.advance(&bus, cycles_per_line); // line 2
    try std.testing.expectEqual(@as(u16, 0x001f + 10), video.frame[2 * screen_width + 2]);
}

test "Mode 4 shows the backdrop when BG2 is disabled" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0500_0000, 0x7c00); // backdrop blue
    try bus.write(u16, 0x0400_0000, 0x0004); // mode 4 with BG2 off
    try bus.write(u16, 0x0600_0000, 0x001f);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[0]);
}

test "Mode 4 uses BG palette indices and shows a VBlank page flip on the next frame" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    const dispcnt = 0x0400_0000;
    const palette = 0x0500_0000;
    const page0 = 0x0600_0000;
    const page1 = 0x0600_a000;
    try bus.write(u16, dispcnt, 0x0404);
    try bus.write(u16, palette, 0x7c00); // Backdrop
    try bus.write(u16, palette + 2, 0x801f); // Bit 15 is ignored.
    try bus.write(u16, palette + 255 * 2, 0x03e0);
    try bus.write(u16, page0, 0xff01);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x03e0, 0x7c00 }, video.frame[0..3]);

    // A byte write to bitmap BG VRAM fills both pixel bytes in the halfword.
    try bus.write(u8, page1 + 1, 255);
    try std.testing.expectEqual(@as(u16, 0xffff), try bus.read(u16, page1));
    const last_row = (screen_height - 1) * screen_width;
    try bus.write(u16, page0 + last_row, 0x0101);
    try bus.write(u16, page1 + last_row, 0xffff);
    _ = video.advance(&bus, screen_height * cycles_per_line - hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[last_row]);
    try bus.write(u8, dispcnt, 0x14); // Select page 1 without changing BG2 enable.
    try std.testing.expect(video.advance(&bus, (lines_per_frame - screen_height) * cycles_per_line));
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x03e0, 0x03e0, 0x7c00 }, video.frame[0..3]);
    _ = video.advance(&bus, (screen_height - 1) * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[last_row]);
}

test "Mode 0 draws 4bpp tiles with a palette bank over the backdrop" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0100); // Mode 0, BG0 enabled
    try bus.write(u16, 0x0400_0008, 0x0100); // screen base block 1, char base 0, 4bpp
    try std.testing.expectEqual(@as(u16, 0x0100), try bus.read(u16, 0x0400_0008));
    try bus.write(u16, 0x0500_0000, 0x7c00); // Backdrop
    try bus.write(u16, 0x0500_0000 + 17 * 2, 0x001f);
    try bus.write(u16, 0x0600_0800, 3 | (1 << 12)); // Tile 3, palette bank 1
    for (0..16) |i| try bus.write(u16, 0x0600_0060 + @as(u32, @intCast(i)) * 2, 0x1111);

    _ = video.advance(&bus, hblank_start);
    for (video.frame[0..8]) |pixel| try std.testing.expectEqual(@as(u16, 0x001f), pixel);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[8]);
}

test "Mode 0 resolves 8bpp tiles and honours horizontal scroll" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0100); // Mode 0, BG0 enabled
    try bus.write(u16, 0x0400_0008, 0x0180); // screen base block 1, 8bpp
    try bus.write(u16, 0x0500_0000, 0x7c00);
    try bus.write(u16, 0x0500_0000 + 5 * 2, 0x03e0);
    try bus.write(u16, 0x0600_0800, 1); // Tile 1
    for (0..32) |i| try bus.write(u16, 0x0600_0040 + @as(u32, @intCast(i)) * 2, 0x0505);

    _ = video.advance(&bus, hblank_start);
    for (video.frame[0..8]) |pixel| try std.testing.expectEqual(@as(u16, 0x03e0), pixel);

    try bus.write(u16, 0x0400_0010, 232); // BG0HOFS past the only populated tile
    try std.testing.expectEqual(@as(u16, 232), bus.bghofs[0]);
    _ = video.advance(&bus, cycles_per_line);
    for (video.frame[screen_width..][0..8]) |pixel| try std.testing.expectEqual(@as(u16, 0x7c00), pixel);
}

test "Mode 0 layers backgrounds by priority and breaks ties on BG number" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0300); // Mode 0, BG0 and BG1 enabled
    try bus.write(u16, 0x0400_0008, 0x0101); // BG0: screen block 1, priority 1
    try bus.write(u16, 0x0400_000a, 0x0200); // BG1: screen block 2, priority 0
    try bus.write(u16, 0x0500_0000, 0x7c00);
    try bus.write(u16, 0x0500_0000 + 17 * 2, 0x001f);
    try bus.write(u16, 0x0500_0000 + 34 * 2, 0x03e0); // Palette bank 2, index 2
    try bus.write(u16, 0x0600_0800, 3 | (1 << 12)); // BG0 map: tile 3, bank 1
    try bus.write(u16, 0x0600_1000, 5 | (2 << 12)); // BG1 map: tile 5, bank 2
    for (0..16) |i| try bus.write(u16, 0x0600_0060 + @as(u32, @intCast(i)) * 2, 0x1111);
    for (0..16) |i| try bus.write(u16, 0x0600_00a0 + @as(u32, @intCast(i)) * 2, 0x2222);

    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[0]); // BG1 has priority 0

    try bus.write(u16, 0x0400_0008, 0x0100); // BG0 now also priority 0
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[screen_width]); // Lower BG wins the tie
}

test "Mode 0 OBJ uses its own palette and composites with BG and OAM priority" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x1100); // BG0 and OBJ
    try bus.write(u16, 0x0400_0008, 0x0101);
    try bus.write(u16, 0x0500_0002, 0x7c00);
    try bus.write(u16, 0x0600_0000, 0x1111);
    try bus.write(u16, 0x0500_0200 + 17 * 2, 0x001f);
    try bus.write(u16, 0x0500_0200 + 2 * 2, 0x03e0);
    try bus.write(u16, 0x0601_0000, 0x0010); // Transparent x=0; red x=1.
    try bus.write(u16, 0x0601_0020, 0x0222);
    try bus.write(u16, 0x0700_0004, 0x1400); // OBJ0: bank 1, priority 1
    try bus.write(u16, 0x0700_000c, 0x0401); // OBJ1: tile 1, priority 1
    for (2..128) |slot| {
        // Zero-filled OAM entries are enabled sprites, not empty slots.
        try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    }
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x03e0, 0x001f, 0x03e0, 0x7c00 }, video.frame[0..4]);

    try bus.write(u16, 0x0400_0008, 0x0100); // BG0 now in front.
    try bus.write(u16, 0x0600_0004, 0x1111);
    try bus.write(u16, 0x0601_0004, 0x0010);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[screen_width + 1]);
}

test "Mode 0 8bpp OBJ selects the correct tile row for both mappings" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x1000);
    try bus.write(u16, 0x0700_0000, 0x20f8); // y=-8, 8bpp
    try bus.write(u16, 0x0700_0002, 0x51ff); // x=-1, H-flip, 16x16
    try bus.write(u16, 0x0700_0004, 1); // 8bpp aligns tile number down.
    try bus.write(u16, 0x0500_0202, 0x001f);
    try bus.write(u16, 0x0500_0204, 0x03e0);
    try bus.write(u16, 0x0601_0446, 1); // 2D: tile 34, row 0, column 6
    try bus.write(u16, 0x0601_00ee, 2); // 1D: tile 7, row 1, column 6
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    try bus.write(u16, 0x0400_0000, 0x1040);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[screen_width]);
}

test "Mode 0 affine OBJ samples identity, rotation and double-size scaling" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0400_0000, 0x1040);
    for (1..128) |slot| try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    try bus.write(u16, 0x0700_0000, 0x0100);
    try bus.write(u16, 0x0500_0202, 0x001f);
    try bus.write(u16, 0x0601_0000 + 4 * 4, 0x0100); // Source pixel (2,4).
    try bus.write(u16, 0x0700_0006, 0x0100);
    try bus.write(u16, 0x0700_001e, 0x0100);
    var video: Video = .{};
    _ = video.advance(&bus, 4 * cycles_per_line + hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0x001f, 0 }, video.frame[4 * screen_width + 1 ..][0..3]);

    try bus.write(u16, 0x0700_0006, 0);
    try bus.write(u16, 0x0700_000e, 0x0100);
    try bus.write(u16, 0x0700_0016, 0xff00);
    try bus.write(u16, 0x0700_001e, 0);
    video = .{};
    _ = video.advance(&bus, 2 * cycles_per_line + hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0x001f, 0 }, video.frame[2 * screen_width + 3 ..][0..3]);

    try bus.write(u16, 0x0700_0000, 0x0300);
    try bus.write(u16, 0x0700_0006, 0x0080);
    try bus.write(u16, 0x0700_000e, 0);
    try bus.write(u16, 0x0700_0016, 0);
    try bus.write(u16, 0x0700_001e, 0x0080);
    video = .{};
    _ = video.advance(&bus, 9 * cycles_per_line + hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0x001f, 0x001f, 0 }, video.frame[9 * screen_width + 3 ..][0..4]);
}

test "Mode 0 semi-transparent OBJ blends only with the visible selected background" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x1100);
    try bus.write(u16, 0x0400_0008, 0x0101);
    try bus.write(u16, 0x0500_0000, 0x03e0); // Green backdrop.
    try bus.write(u16, 0x0500_0002, 0x7c00); // Blue BG0.
    try bus.write(u16, 0x0500_0202, 0x001f); // Red OBJ.
    try bus.write(u32, 0x0600_0000, 0x11111101); // Transparent BG at x=1.
    try bus.write(u32, 0x0601_0000, 0x00111111);
    try bus.write(u16, 0x0700_0000, 0x0400);
    for (1..128) |slot| try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);

    // Only BG0 is a second target; semi-transparent OBJ forces alpha mode.
    try bus.write(u32, 0x0400_0050, 0x0808_0100);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x3c0f, 0x001f, 0x3c0f }, video.frame[0..3]);

    try bus.write(u32, 0x0600_0004, 0x11111101);
    try bus.write(u32, 0x0601_0004, 0x00111111);
    try bus.write(u16, 0x0400_0050, 0x2000); // Backdrop only; don't skip BG0.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x01ef, 0x001f }, video.frame[screen_width..][0..3]);
    try bus.write(u32, 0x0600_0008, 0x11111101);
    try bus.write(u32, 0x0601_0008, 0x00111111);
    try bus.write(u32, 0x0601_0028, 0x00222222);
    try bus.write(u16, 0x0500_0204, 0x7c00); // Blue OBJ behind the red OBJ.
    try bus.write(u16, 0x0700_0008, 0);
    try bus.write(u16, 0x0700_000c, 0x0401);
    try bus.write(u32, 0x0400_0050, 0x1f1f_3000); // OBJ + backdrop; coefficients clamp to 16.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[2 * screen_width]); // BG0 blocks blending.
    try std.testing.expectEqual(@as(u16, 0x03ff), video.frame[2 * screen_width + 1]); // Blend with backdrop, never the other OBJ.
    try std.testing.expectEqual(@as(u16, 0x001f), alphaBlend(0x001f, 0x001f, 16, 16));
}

test "OBJ window needs the OBJ layer to be displayed" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    // Mode 0, BG0 on, OBJ window on, OBJ display off.
    try bus.write(u16, 0x0400_0000, 0x8100);
    try bus.write(u16, 0x0400_0008, 0x0101);
    try bus.write(u16, 0x0500_0000, 0x7c00); // Backdrop
    try bus.write(u16, 0x0500_0002, 0x03e0); // BG0 color
    try bus.write(u16, 0x0600_0000, 0x1111);
    // WINOUT: BG0 outside the OBJ window, nothing inside it.
    try bus.write(u16, 0x0400_004a, 0x0001);
    // One window-mode sprite covers the top-left 8x8 pixels.
    for (1..128) |slot| {
        try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    }
    try bus.write(u16, 0x0700_0000, 0x0800); // OBJ mode 2 (window)
    try bus.write(u16, 0x0601_0000, 0x1111);
    _ = video.advance(&bus, hblank_start);
    // The hidden OBJ layer does not cut the window, so BG0 shows everywhere.
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[8]);
}

test "Mode 0 OBJ window uses nonzero texels to select visibility without drawing the mask" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x9100);
    try bus.write(u16, 0x0400_0008, 0x0101);
    try bus.write(u16, 0x0500_0000, 0x03e0); // Green backdrop.
    try bus.write(u16, 0x0500_0002, 0x7c00); // Blue BG0.
    try bus.write(u16, 0x0500_0202, 0x001f); // Red OBJ.
    try bus.write(u16, 0x0700_0000, 0x0800); // Window OBJ.
    try bus.write(u16, 0x0700_0008, 0x0400); // Semi-transparent OBJ.
    try bus.write(u16, 0x0700_000c, 1);
    for (2..128) |slot| try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    for (0..3) |row| {
        const offset: u32 = @intCast(row * 4);
        try bus.write(u16, 0x0600_0000 + offset, 0x1111);
        try bus.write(u16, 0x0601_0000 + offset, 0x0010); // Mask only at x=1.
        try bus.write(u16, 0x0601_0020 + offset, 0x0111);
    }
    try bus.write(u8, 0x0400_004a, 0xc1); // Outside: BG0 only.
    try bus.write(u8, 0x0400_004b, 0xd0); // Inside: OBJ only, effects disabled.
    try std.testing.expectEqual(@as(u16, 0x1001), try bus.read(u16, 0x0400_004a));
    try bus.write(u32, 0x0400_0050, 0x0808_2000); // Blend with backdrop.
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x7c00, 0x01ef, 0x7c00 }, video.frame[0..3]);

    try bus.write(u8, 0x0400_004b, 0); // Hide both layers inside the window.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x7c00, 0x03e0, 0x7c00 }, video.frame[screen_width..][0..3]);

    try bus.write(u16, 0x0400_0000, 0x1100); // Window disabled: ignore WINOUT.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x001f, 0x001f }, video.frame[2 * screen_width ..][0..3]);
}

test "Mode 0 rectangular windows override OBJ coverage and wrap across zero" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0xf100); // WIN0, WIN1, OBJ window, OBJ, BG0.
    try bus.write(u16, 0x0400_0008, 0x0101);
    try bus.write(u16, 0x0500_0000, 0x03e0);
    try bus.write(u16, 0x0500_0002, 0x7c00);
    try bus.write(u16, 0x0500_0202, 0x001f);
    try bus.write(u16, 0x0700_0000, 0x0800); // OBJ window over x=0..7.
    try bus.write(u16, 0x0700_000c, 1); // Red OBJ over the same area.
    for (2..128) |slot| try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    for (0..3) |row| {
        const offset: u32 = @intCast(row * 4);
        try bus.write(u32, 0x0600_0000 + offset, 0x11111111);
        try bus.write(u32, 0x0601_0000 + offset, 0x11111111);
        try bus.write(u32, 0x0601_0020 + offset, 0x11111111);
    }
    try bus.write(u32, 0x0400_0040, 0x0206_0405); // WIN1 x=[2,6), WIN0 x=[4,5).
    try bus.write(u32, 0x0400_0044, 0x0002_0001); // WIN1 y=[0,2), WIN0 y=[0,1).
    try bus.write(u32, 0x0400_0048, 0x1000_0001); // OBJ window shows OBJ; WIN0 shows BG0.
    try std.testing.expectEqual(@as(u32, 0x1000_0001), try bus.read(u32, 0x0400_0048));
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x001f, 0x03e0, 0x03e0, 0x7c00, 0x03e0, 0x001f, 0x001f, 0x03e0 }, video.frame[0..9]);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[screen_width + 4]);

    try bus.write(u16, 0x0400_0040, 0xee02); // x=[238,240) or [0,2).
    try bus.write(u16, 0x0400_0044, 0xe003); // y wraps from VBlank into [0,3).
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expect(!video.window_y_active[0]);
    _ = video.advance(&bus, cycles_per_frame);
    try std.testing.expectEqualSlices(u16, &.{ 0x7c00, 0x7c00, 0x001f }, video.frame[2 * screen_width ..][0..3]);
    try std.testing.expectEqualSlices(u16, &.{ 0x03e0, 0x7c00, 0x7c00 }, video.frame[3 * screen_width - 3 ..][0..3]);
}

test "early BG restart cannot repaint pixels already output with the backdrop" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u32, 0x0600_0000, 0x1111_1111);
    try bus.write(u32, 0x0600_0004, 0x2222_2222);
    try bus.write(u16, 0x0500_0000, 0x7fff);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    _ = video.advance(&bus, cycles_per_line);
    try bus.write(u16, 0x0400_0000, 0);
    const on = pixel_output_start_cycle + 2 * cycles_per_pixel;
    _ = video.advance(&bus, on);
    try bus.write(u16, 0x0400_0000, 0x0100);
    _ = video.advance(&bus, hblank_start - on);
    try std.testing.expectEqualSlices(u16, &.{ 0x7fff, 0x7fff, 0x03e0 }, video.frame[screen_width..][0..3]);
}

test "late text BG re-enable delays the first tile without shifting the next" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u32, 0x0600_0000, 0x8765_4321);
    for (1..9) |i| {
        try bus.write(u16, 0x0500_0000 + @as(u32, @intCast(i * 2)), @intCast(i));
    }
    _ = video.advance(&bus, bg_enable_latch_cycle);
    bus.now = bg_enable_latch_cycle;
    try bus.write(u16, 0x0400_0000, 0);
    const on_cycle = pixel_output_start_cycle + 2 * cycles_per_pixel;
    _ = video.advance(&bus, on_cycle - bg_enable_latch_cycle);
    bus.now = on_cycle;
    try bus.write(u16, 0x0400_0000, 0x0100);
    _ = video.advance(&bus, hblank_start - on_cycle);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 1, 2, 3, 4, 5, 6, 1, 2 }, video.frame[0..10]);
}

test "text BG preserves multiple visible spans in one scanline" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u32, 0x0600_0000, 0x1111_1111);
    try bus.write(u16, 0x0500_0002, 0x001f);
    for ([_]u32{ 8, 16, 24, 32 }, 0..) |x, i| {
        const at = pixel_output_start_cycle + x * cycles_per_pixel;
        _ = video.advance(&bus, at - video.cycle);
        bus.now = at;
        try bus.write(u8, 0x0400_0001, if (i & 1 == 0) 0 else 1);
    }
    _ = video.advance(&bus, hblank_start - video.cycle);
    for (video.frame[0..screen_width], 0..) |color, x| {
        const visible = x < 8 or (x >= 18 and x < 24) or x >= 34;
        try std.testing.expectEqual(@as(u16, if (visible) 0x001f else 0), color);
    }
}

test "text composition samples backdrop and priority during drawing" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0300 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u16, 0x0400_000a, 0x0201);
    try bus.write(u16, 0x0600_0800, 1);
    try bus.write(u16, 0x0600_1000, 2);
    try bus.write(u32, 0x0600_0020, 0x1100_1100);
    try bus.write(u32, 0x0600_0040, 0x2200_2200);
    try bus.write(u16, 0x0500_0000, 0x7fff);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    const boundary = pixel_output_start_cycle + 4 * cycles_per_pixel;
    _ = video.advance(&bus, boundary);
    try bus.write(u16, 0x0400_0008, 0x0102);
    try bus.write(u16, 0x0500_0000, 0x7c00);
    _ = video.advance(&bus, hblank_start - boundary);
    try std.testing.expectEqualSlices(u16, &.{ 0x7fff, 0x7fff, 0x001f, 0x001f, 0x7c00, 0x7c00, 0x03e0, 0x03e0 }, video.frame[0..8]);
}

test "text BG latches its first map entry before visible output" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u16, 0x0600_0800, 1);
    try bus.write(u32, 0x0600_0020, 0x1111_1111);
    try bus.write(u32, 0x0600_0040, 0x3333_3333);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    try bus.write(u16, 0x0500_0006, 0x7c00);
    _ = video.advance(&bus, first_text_data_cycle);
    try bus.write(u16, 0x0600_0800, 2);
    try bus.write(u32, 0x0600_0020, 0x2222_2222);
    _ = video.advance(&bus, pixel_output_start_cycle - first_text_data_cycle);
    try bus.write(u32, 0x0600_0020, 0x3333_3333);
    try bus.write(u16, 0x0500_0004, 0x4210);
    _ = video.advance(&bus, hblank_start - pixel_output_start_cycle);
    try std.testing.expectEqualSlices(u16, &@as([8]u16, @splat(0x4210)), video.frame[0..8]);
}

test "disabling text BG before output invalidates its first map prefetch" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u16, 0x0600_0800, 1);
    try bus.write(u32, 0x0600_0020, 0x1111_1111);
    try bus.write(u32, 0x0600_0040, 0x2222_2222);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    _ = video.advance(&bus, first_text_map_cycle + 1);
    try bus.write(u8, 0x0400_0001, 0);
    _ = video.advance(&bus, 1);
    try bus.write(u16, 0x0600_0800, 2);
    try bus.write(u8, 0x0400_0001, 1);
    _ = video.advance(&bus, hblank_start - video.cycle);
    try std.testing.expectEqualSlices(u16, &@as([8]u16, @splat(0x03e0)), video.frame[0..8]);
}

test "text BG reads the next map entry before its tile data" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u16, 0x0600_0802, 1);
    try bus.write(u32, 0x0600_0020, 0x1111_1111);
    try bus.write(u32, 0x0600_0040, 0x3333_3333);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    try bus.write(u16, 0x0500_0006, 0x7c00);
    const boundary = pixel_output_start_cycle + 8 * cycles_per_pixel;
    _ = video.advance(&bus, boundary);
    try bus.write(u16, 0x0600_0802, 2);
    try bus.write(u32, 0x0600_0020, 0x2222_2222);
    _ = video.advance(&bus, hblank_start - boundary);
    try std.testing.expectEqualSlices(u16, &@as([8]u16, @splat(0x03e0)), video.frame[8..16]);
}

test "text BG samples VRAM and palette before HBlank" {
    var bus: Bus = .{ .rom = &.{}, .dispcnt = 0x0100 };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0008, 0x0100);
    try bus.write(u32, 0x0600_0000, 0x1111_1111);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x7c00);
    const boundary = pixel_output_start_cycle + 4 * cycles_per_pixel;
    _ = video.advance(&bus, boundary);
    try bus.write(u32, 0x0600_0000, 0x2222_2222);
    try bus.write(u16, 0x0500_0002, 0x03e0);
    _ = video.advance(&bus, hblank_start - boundary);
    try std.testing.expectEqualSlices(u16, &.{ 0x1f, 0x1f, 0x1f, 0x1f, 0x3e0, 0x3e0, 0x3e0, 0x3e0, 0x7c00 }, video.frame[0..9]);
}

test "vertical window ends only when VCOUNT reaches the end" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u32, 0x0400_0044, 0x50e4_50e3); // Same start, ends 227 and 228.
    _ = video.advance(&bus, 80 * cycles_per_line);
    try std.testing.expectEqual([2]bool{ true, true }, video.window_y_active);
    _ = video.advance(&bus, (lines_per_frame - 80) * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0), bus.vcount);
    try std.testing.expectEqual([2]bool{ false, true }, video.window_y_active);

    // Bounds written after line zero began do not re-run its comparator.
    try bus.write(u16, 0x0400_0046, 0x5000);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expect(video.window_y_active[1]);
}

test "Mode 0 normal OBJ alpha requires window permission and first-target selection" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x3000); // OBJ and WIN0.
    try bus.write(u16, 0x0400_0040, 0x0001); // WIN0 covers x=0 only.
    try bus.write(u16, 0x0400_0044, 0x0003);
    try bus.write(u32, 0x0400_0048, 0x0030_0010); // OBJ both sides; effects only outside.
    try bus.write(u16, 0x0500_0000, 0x7c00);
    try bus.write(u16, 0x0500_0202, 0x001f);
    for (1..128) |slot| try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    for (0..3) |row| try bus.write(u16, 0x0601_0000 + @as(u32, @intCast(row * 4)), 0x0011);

    try bus.write(u32, 0x0400_0050, 0x0808_2050); // OBJ first, backdrop second, alpha mode.
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x3c0f, 0x7c00 }, video.frame[0..3]);

    try bus.write(u16, 0x0400_0050, 0x2040); // Clear OBJ first-target bit.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x001f }, video.frame[screen_width..][0..2]);

    try bus.write(u16, 0x0400_0050, 0x2010); // Disable alpha mode.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x001f }, video.frame[2 * screen_width ..][0..2]);
}

test "Mode 0 background alpha uses the next visible layer without skipping targets" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0700);
    try bus.write(u32, 0x0400_0008, 0x0200_0100);
    try bus.write(u16, 0x0400_000c, 0x0300);
    try bus.write(u16, 0x0600_0800, 1);
    try bus.write(u16, 0x0600_1000, 2);
    try bus.write(u16, 0x0600_1800, 3);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    try bus.write(u16, 0x0500_0006, 0x7c00);
    try bus.write(u16, 0x0600_0020, 0x0011);
    try bus.write(u16, 0x0600_0040, 0x0002); // BG1 covers x=0 only.
    try bus.write(u16, 0x0600_0060, 0x0033);
    try bus.write(u32, 0x0400_0050, 0x0808_0441); // BG0 first target, BG2 second target.
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x3c0f }, video.frame[0..2]);
}

test "Mode 0 brightness respects window effects and clamps BLDY" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x2000); // WIN0 over backdrop.
    try bus.write(u16, 0x0400_0040, 0x0001);
    try bus.write(u16, 0x0400_0044, 0x0004);
    try bus.write(u32, 0x0400_0048, 0x0020_0000);
    try bus.write(u16, 0x0500_0000, 0x001f);
    try bus.write(u16, 0x0400_0050, 0x00a0); // Brighten backdrop.
    try bus.write(u8, 0x0400_0054, 8);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x3dff }, video.frame[0..2]);

    try bus.write(u16, 0x0400_0050, 0x00e0); // Darken backdrop.
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x0010 }, video.frame[screen_width..][0..2]);

    try bus.write(u32, 0x0400_0054, 31);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0 }, video.frame[2 * screen_width ..][0..2]);
}

test "Mode 1 affine BG2 samples identity, rotation, and signed wrapping" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0401);
    try bus.write(u16, 0x0400_000c, 0x0100);
    try bus.write(u16, 0x0500_0002, 0x001f);
    try bus.write(u16, 0x0500_0004, 0x03e0);
    try bus.write(u16, 0x0600_0800, 0x0001);
    try bus.write(u16, 0x0600_080e, 0x0100);
    try bus.write(u16, 0x0600_0040, 0x0201);
    try bus.write(u16, 0x0600_0048, 0x0002);
    try bus.write(u16, 0x0600_0046, 0x0100);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x03e0 }, video.frame[0..2]);

    try bus.write(u32, 0x0400_0020, 0xff00_0000);
    try bus.write(u32, 0x0400_0024, 0x0000_0100);
    try bus.write(u32, 0x0400_0028, 0);
    try bus.write(u32, 0x0400_002c, 0);
    _ = video.advance(&bus, cycles_per_line - hblank_start);
    try bus.write(u32, 0x0400_0028, 0);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x001f, 0x03e0 }, video.frame[screen_width..][0..2]);

    _ = video.advance(&bus, cycles_per_line - hblank_start);
    try bus.write(u32, 0x0400_0028, 0x0fff_ff00);
    try bus.write(u16, 0x0400_000c, 0x2100);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[2 * screen_width]);

    _ = video.advance(&bus, cycles_per_line - hblank_start);
    try bus.write(u16, 0x0400_000c, 0x0100); // Same negative origin without wrap.
    try bus.write(u32, 0x0400_0028, 0x0fff_ff00);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0), video.frame[3 * screen_width]);

    _ = video.advance(&bus, cycles_per_line - hblank_start);
    try bus.write(u32, 0x0400_0020, 0x0000_0100);
    try bus.write(u32, 0x0400_0024, 0x0100_0000);
    try bus.write(u32, 0x0400_0028, 0x100); // Translate source one pixel right.
    try bus.write(u32, 0x0400_002c, 0);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[4 * screen_width]);
}

test "Mode 1 orders text BG and OBJ against affine BG2" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x1501);
    try bus.write(u16, 0x0400_0008, 0x0201);
    try bus.write(u16, 0x0400_000c, 0x0101);
    try bus.write(u16, 0x0600_0800, 1);
    try bus.write(u16, 0x0600_0040, 0x0202);
    try bus.write(u16, 0x0600_0000, 0x0001);
    try bus.write(u16, 0x0601_0000, 0x0010);
    try bus.write(u16, 0x0500_0002, 0x03e0);
    try bus.write(u16, 0x0500_0004, 0x7c00);
    try bus.write(u16, 0x0500_0202, 0x001f);
    for (1..128) |slot| try bus.write(u16, 0x0700_0000 + @as(u32, @intCast(slot * 8)), 0x0200);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqualSlices(u16, &.{ 0x03e0, 0x001f }, video.frame[0..2]);
    try bus.write(u16, 0x0400_000c, 0x0100);
    for (1..3) |row| {
        const delta: u32 = @intCast(row * 4);
        try bus.write(u16, 0x0600_0040 + 2 * delta, 0x0202);
        try bus.write(u16, 0x0600_0000 + delta, 0x0001);
        try bus.write(u16, 0x0601_0000 + delta, 0x0010);
    }
    try bus.write(u16, 0x0700_0004, 0x0400);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x7c00, 0x001f }, video.frame[screen_width..][0..2]);
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqualSlices(u16, &.{ 0x7c00, 0x7c00 }, video.frame[2 * screen_width ..][0..2]);
}

test "VBlank transition triggers VBlank DMA" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0200_0000, 0xdead_beef);
    try bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try bus.write(u32, 0x0400_00d8, 0x0300_0000);
    // Start timing = 1 (VBlank), 32-bit, Enable
    try bus.write(u32, 0x0400_00dc, (@as(u32, 0x9400) << 16) | 1);

    var video: Video = .{ .cycle = screen_height * cycles_per_line - 1 };
    _ = video.advance(&bus, 1);
    try std.testing.expect(bus.dispstat & 1 != 0);
    _ = video.advance(&bus, vblank_dma_cycle - 1);
    try std.testing.expect(!bus.dma.isPending(3));
    _ = video.advance(&bus, 1);
    try std.testing.expect(bus.dma.isPending(3));
    _ = try bus.dma.runPending(&bus);
    try std.testing.expectEqual(@as(u32, 0xdead_beef), try bus.read(u32, 0x0300_0000));
}
test "Mode 2 composes two affine backgrounds with their own matrices" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0c02); // mode 2, BG2 and BG3 on
    try bus.write(u16, 0x0500_000a, 0x001f); // palette[5] red
    try bus.write(u16, 0x0500_0012, 0x03e0); // palette[9] green
    try bus.write(u16, 0x0400_000c, 0x0180); // BG2: map 1, 8bpp, priority 0
    try bus.write(u16, 0x0400_000e, 0x0280); // BG3: map 2, 8bpp, priority 0
    for (0..64) |i| {
        try bus.write(u8, 0x0600_0000 + @as(u32, @intCast(i)), 5); // tile 0
        try bus.write(u8, 0x0600_0040 + @as(u32, @intCast(i)), 9); // tile 1
    }
    try bus.write(u8, 0x0600_0800, 0); // BG2 map entry 0 -> tile 0
    try bus.write(u8, 0x0600_1000, 1); // BG3 map entry 0 -> tile 1

    _ = video.advance(&bus, hblank_start);
    // Equal priority: BG2 has the lower layer, so it wins the tie.
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);

    try bus.write(u16, 0x0400_000c, 0x0181); // BG2 priority 1
    _ = video.advance(&bus, cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[screen_width]);
}

test "512-wide affine maps place tiles in 32x32 blocks" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0402); // mode 2, BG2 only
    try bus.write(u16, 0x0400_000c, 0x8180); // size 512, map 1, 8bpp
    try bus.write(u16, 0x0500_000e, 0x03e0); // palette[7] green
    try bus.write(u8, 0x0600_0040, 7); // tile 1, pixel 0
    // The tile at map coordinate (33, 0) lives at entry 1024 + 1.
    try bus.write(u8, 0x0600_0800 + 1025, 1);
    // Start the reference at x = 33 tiles * 8 pixels.
    try bus.write(u32, 0x0400_0028, 264 * 256);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[0]);
}

test "Mode 5 shows the 160x128 bitmap page with the backdrop outside" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0500_0000, 0x7c00); // backdrop blue
    try bus.write(u16, 0x0400_0000, 0x0405); // mode 5, BG2 on, page 0
    try bus.write(u16, 0x0600_0000, 0x001f);
    try bus.write(u16, 0x0600_0000 + (10 * 160 + 20) * 2, 0x03e0);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[160]);
    _ = video.advance(&bus, 10 * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x03e0), video.frame[10 * screen_width + 20]);
    _ = video.advance(&bus, 120 * cycles_per_line);
    try std.testing.expectEqual(@as(u16, 0x7c00), video.frame[130 * screen_width]);

    try bus.write(u16, 0x0600_a000, 0x7c1f); // page 1
    try bus.write(u8, 0x0400_0000, 0x15); // select page 1
    _ = video.advance(&bus, (lines_per_frame - 130) * cycles_per_line);
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x7c1f), video.frame[0]);
}

test "BG mosaic samples the top-left pixel of each block" {
    var bus: Bus = .{ .rom = &.{} };
    var video: Video = .{};
    try bus.write(u16, 0x0400_0000, 0x0100); // mode 0, BG0 on
    try bus.write(u16, 0x0400_0008, 0x01c0); // BG0: map 1, 8bpp, mosaic
    try bus.write(u16, 0x0400_004c, 3); // 4x1 mosaic
    // VRAM byte writes repeat the byte across the halfword, so store one
    // halfword per pixel pair: indices run 1..8 across the tile.
    for (0..8) |py| {
        for (0..4) |half| {
            const low: u16 = @intCast(2 * half + 1);
            const high: u16 = @intCast(2 * half + 2);
            try bus.write(u16, 0x0600_0000 + @as(u32, @intCast(py * 8 + half * 2)), (high << 8) | low);
        }
    }
    try bus.write(u8, 0x0600_0800, 0); // map entry 0 -> tile 0
    for (0..8) |i| try bus.write(u16, 0x0500_0000 + @as(u32, @intCast((i + 1) * 2)), 0x001f + @as(u16, @intCast(i)));
    _ = video.advance(&bus, hblank_start);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[0]);
    try std.testing.expectEqual(@as(u16, 0x001f), video.frame[3]);
    try std.testing.expectEqual(@as(u16, 0x0023), video.frame[4]);
}
