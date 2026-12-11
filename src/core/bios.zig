// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GBA BIOS software interrupts implemented in high-level emulation:
//! fixed-point math services, the RAM reset, affine setup, and the
//! decompression routines. Nothing here reads host state or allocates; the
//! caller passes the guest bus so every access keeps the memory map rules.
const std = @import("std");
const bus_mod = @import("bus.zig");
const Bus = bus_mod.Bus;

const Error = bus_mod.Error;

/// Result of SWI 0x06/0x07 (Div/DivArm), with the register layout the BIOS uses.
pub const DivResult = struct {
    quot: i32,
    rem: i32,
    /// |quot|, as the BIOS leaves it in r3.
    magnitude: u32,
    cycles: u32,
};

pub fn div(num: i32, den: i32) DivResult {
    var result: DivResult = .{ .quot = 0, .rem = 0, .magnitude = 0, .cycles = 0 };
    if (den == 0) {
        // Hardware hangs unless |num| <= 1; report the documented register
        // state instead of hanging an emulated title forever.
        result.quot = if (num < 0) -1 else 1;
        result.rem = num;
        result.magnitude = 1;
    } else if (num == std.math.minInt(i32) and den == -1) {
        result.quot = std.math.minInt(i32);
        result.rem = 0;
        result.magnitude = 0x8000_0000;
    } else {
        result.quot = @divTrunc(num, den);
        result.rem = @rem(num, den);
        const quot = result.quot;
        result.magnitude = if (quot < 0) @as(u32, @bitCast(-%quot)) else @intCast(quot);
    }
    const num_bits: u32 = 32 - @as(u32, @clz(@as(u32, @bitCast(num))));
    const den_bits: u32 = 32 - @as(u32, @clz(@as(u32, @bitCast(den))));
    const loops: u32 = if (den_bits >= num_bits) 1 else num_bits - den_bits;
    result.cycles = 4 + 13 * loops + 7;
    return result;
}

fn mulWait(value: i32) u32 {
    const bits: u32 = @bitCast(value);
    if ((bits & 0xffff_ff00) == 0xffff_ff00 or (bits & 0xffff_ff00) == 0) return 1;
    if ((bits & 0xffff_0000) == 0xffff_0000 or (bits & 0xffff_0000) == 0) return 2;
    if ((bits & 0xff00_0000) == 0xff00_0000 or (bits & 0xff00_0000) == 0) return 3;
    return 4;
}

/// SWI 0x08.
pub const UnaryResult = struct { value: u32, cycles: u32 };

pub fn sqrt(value: u32) UnaryResult {
    if (value == 0) return .{ .value = 0, .cycles = 53 };
    var cycles: u32 = 15;
    var lower: u32 = 0;
    var upper: u32 = value;
    var bound: u32 = 1;
    while (bound < upper) {
        upper >>= 1;
        bound <<= 1;
        cycles += 6;
    }
    while (true) {
        cycles += 6;
        upper = value;
        var accum: u32 = 0;
        lower = bound;
        while (true) {
            cycles += 5;
            const old_lower = lower;
            if (lower <= upper >> 1) lower <<= 1;
            if (old_lower >= upper >> 1) break;
        }
        while (true) {
            cycles += 8;
            accum <<= 1;
            if (upper >= lower) {
                accum += 1;
                upper -= lower;
            }
            if (lower == bound) break;
            lower >>= 1;
        }
        const old_bound = bound;
        bound += accum;
        bound >>= 1;
        if (bound >= old_bound) {
            bound = old_bound;
            break;
        }
    }
    return .{ .value = bound, .cycles = cycles };
}

/// SWI 0x09. The BIOS leaves the polynomial intermediates in r1 and r3.
pub const ArcTanResult = struct { value: i16, r1: i32, r3: i32, cycles: u32 };

pub fn arcTan(i: i32) ArcTanResult {
    var cycles: u32 = 37;
    const a = -((i *% i) >> 14);
    cycles += mulWait(i *% i);
    var b: i32 = ((0xA9 *% a) >> 14) + 0x390;
    cycles += mulWait(0xA9 *% a);
    cycles += mulWait(b *% a);
    b = ((b *% a) >> 14) + 0x91C;
    cycles += mulWait(b *% a);
    b = ((b *% a) >> 14) + 0xFB6;
    cycles += mulWait(b *% a);
    b = ((b *% a) >> 14) + 0x16AA;
    cycles += mulWait(b *% a);
    b = ((b *% a) >> 14) + 0x2081;
    cycles += mulWait(b *% a);
    b = ((b *% a) >> 14) + 0x3651;
    cycles += mulWait(b *% a);
    b = ((b *% a) >> 14) + 0xA2F9;
    cycles += mulWait(b *% a);
    return .{ .value = @truncate((i *% b) >> 16), .r1 = a, .r3 = b, .cycles = cycles };
}

/// SWI 0x0A. r1 receives the polynomial intermediate when the angle is derived
/// from a slope; the axis and quadrant cases leave it untouched.
pub const ArcTan2Result = struct { value: u16, r1: ?i32, cycles: u32 };

fn shl14(value: i32) i32 {
    return @bitCast(@as(u32, @bitCast(value)) << 14);
}

fn angle(raw: i32) u16 {
    return @truncate(@as(u32, @bitCast(raw)));
}

pub fn arcTan2(x: i32, y: i32) ArcTan2Result {
    if (y == 0) return .{ .value = if (x >= 0) 0 else 0x8000, .r1 = null, .cycles = 11 };
    if (x == 0) return .{ .value = if (y >= 0) 0x4000 else 0xC000, .r1 = null, .cycles = 11 };
    if (y >= 0) {
        if (x >= 0) {
            if (x >= y) {
                const t = arcTan(@divTrunc(shl14(y), x));
                return .{ .value = angle(t.value), .r1 = t.r1, .cycles = t.cycles };
            }
        } else if (-x >= y) {
            const t = arcTan(@divTrunc(shl14(y), x));
            return .{ .value = angle(@as(i32, t.value) +% 0x8000), .r1 = t.r1, .cycles = t.cycles };
        }
        const t = arcTan(@divTrunc(shl14(x), y));
        return .{ .value = angle(0x4000 -% @as(i32, t.value)), .r1 = t.r1, .cycles = t.cycles };
    }
    if (x <= 0) {
        if (-x > -y) {
            const t = arcTan(@divTrunc(shl14(y), x));
            return .{ .value = angle(@as(i32, t.value) +% 0x8000), .r1 = t.r1, .cycles = t.cycles };
        }
    } else if (x >= -y) {
        const t = arcTan(@divTrunc(shl14(y), x));
        return .{ .value = angle(@as(i32, t.value) +% 0x1_0000), .r1 = t.r1, .cycles = t.cycles };
    }
    const t = arcTan(@divTrunc(shl14(x), y));
    return .{ .value = angle(0xC000 -% @as(i32, t.value)), .r1 = t.r1, .cycles = t.cycles };
}

/// SWI 0x01. Clears the regions selected by the flags and returns the modelled
/// registers to their reset values.
pub fn registerRamReset(bus: *Bus, flags: u16) Error!void {
    // DISPCNT is forced to blank on every path.
    try bus.write(u16, 0x0400_0000, 0x0080);
    if (flags & 0x01 != 0) @memset(&bus.ewram, 0);
    if (flags & 0x02 != 0) @memset(bus.iwram[0 .. 0x8000 - 0x200], 0);
    if (flags & 0x04 != 0) @memset(&bus.palette, 0);
    if (flags & 0x08 != 0) @memset(&bus.vram, 0);
    if (flags & 0x10 != 0) @memset(&bus.oam, 0);
    if (flags & 0x20 != 0) {
        try bus.write(u16, 0x0400_0128, 0); // SIOCNT
        try bus.write(u16, 0x0400_0134, 0x8000); // RCNT
        try bus.write(u16, 0x0400_012a, 0); // SIOMLT_SEND
        try bus.write(u16, 0x0400_0140, 0); // JOYCNT
        try bus.write(u32, 0x0400_0150, 0);
        try bus.write(u32, 0x0400_0154, 0);
    }
    if (flags & 0x40 != 0) {
        var address: u32 = 0x0400_0060;
        while (address <= 0x0400_0084) : (address += 2) try bus.write(u16, address, 0);
        try bus.write(u16, 0x0400_0088, 0x0200); // SOUNDBIAS
    }
    if (flags & 0x80 != 0) {
        try bus.write(u16, 0x0400_0004, 0); // DISPSTAT
        var address: u32 = 0x0400_0008;
        while (address <= 0x0400_000e) : (address += 2) try bus.write(u16, address, 0);
        address = 0x0400_0010;
        while (address <= 0x0400_001e) : (address += 2) try bus.write(u16, address, 0);
        for ([_]u32{ 0x0400_0020, 0x0400_0030 }) |base| {
            try bus.write(u16, base, 0x0100);
            try bus.write(u16, base + 2, 0);
            try bus.write(u16, base + 4, 0);
            try bus.write(u16, base + 6, 0x0100);
        }
        address = 0x0400_0028;
        while (address <= 0x0400_003c) : (address += 4) try bus.write(u32, address, 0);
        address = 0x0400_0040;
        while (address <= 0x0400_0054) : (address += 2) try bus.write(u16, address, 0);
        address = 0x0400_00b0;
        while (address <= 0x0400_00de) : (address += 4) try bus.write(u32, address, 0);
        address = 0x0400_0100;
        while (address <= 0x0400_010e) : (address += 2) try bus.write(u16, address, 0);
        try bus.write(u16, 0x0400_0200, 0); // IE
        try bus.write(u16, 0x0400_0202, 0xffff); // IF acknowledges all sources
        try bus.write(u16, 0x0400_0204, 0); // WAITCNT
        try bus.write(u16, 0x0400_0208, 0); // IME
    }
}

/// A decompression cursor: the BIOS leaves the advanced source and destination
/// pointers in r0 and r1.
pub const Cursor = struct { source: u32, dest: u32 };

/// SWI 0x0E. One 20-byte source record per background affine transform.
pub fn bgAffineSet(bus: *Bus, source_addr: u32, dest_addr: u32, count: u32) Error!void {
    var source = source_addr;
    var dest = dest_addr;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ox: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(try bus.read(u32, source))))) / 256.0;
        const oy: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(try bus.read(u32, source + 4))))) / 256.0;
        const cx: f32 = @floatFromInt(@as(i16, @bitCast(try bus.read(u16, source + 8))));
        const cy: f32 = @floatFromInt(@as(i16, @bitCast(try bus.read(u16, source + 10))));
        const sx: f32 = @as(f32, @floatFromInt(@as(i16, @bitCast(try bus.read(u16, source + 12))))) / 256.0;
        const sy: f32 = @as(f32, @floatFromInt(@as(i16, @bitCast(try bus.read(u16, source + 14))))) / 256.0;
        const theta = @as(f32, @floatFromInt((try bus.read(u16, source + 16)) >> 8)) / 128.0 * std.math.pi;
        source += 20;

        const a = @cos(theta) * sx;
        const b = -@sin(theta) * sx;
        const c = @sin(theta) * sy;
        const d = @cos(theta) * sy;
        const rx = ox - (a * cx + b * cy);
        const ry = oy - (c * cx + d * cy);

        try bus.write(u16, dest, fixed16(a));
        try bus.write(u16, dest + 2, fixed16(b));
        try bus.write(u16, dest + 4, fixed16(c));
        try bus.write(u16, dest + 6, fixed16(d));
        try bus.write(u32, dest + 8, fixed24(rx));
        try bus.write(u32, dest + 12, fixed24(ry));
        dest += 16;
    }
}

/// SWI 0x0F. One 8-byte source record per sprite; `stride` is 8 or 16.
pub fn objAffineSet(bus: *Bus, source_addr: u32, dest_addr: u32, count: u32, stride: u32) Error!void {
    var source = source_addr;
    var dest = dest_addr;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const sx: f32 = @as(f32, @floatFromInt(@as(i16, @bitCast(try bus.read(u16, source))))) / 256.0;
        const sy: f32 = @as(f32, @floatFromInt(@as(i16, @bitCast(try bus.read(u16, source + 2))))) / 256.0;
        const theta = @as(f32, @floatFromInt((try bus.read(u16, source + 4)) >> 8)) / 128.0 * std.math.pi;
        source += 8;

        const a = @cos(theta) * sx;
        const b = -@sin(theta) * sx;
        const c = @sin(theta) * sy;
        const d = @cos(theta) * sy;

        try bus.write(u16, dest, fixed16(a));
        try bus.write(u16, dest + stride, fixed16(b));
        try bus.write(u16, dest + stride * 2, fixed16(c));
        try bus.write(u16, dest + stride * 3, fixed16(d));
        dest += stride * 4;
    }
}

/// 8.8 fixed point stored as a halfword; hardware truncates toward zero and
/// wraps the low 16 bits.
fn fixed16(value: f32) u16 {
    const scaled = value * 256.0;
    if (scaled >= 2147483647.0) return 0x7fff;
    if (scaled <= -2147483648.0) return 0x8000;
    return @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(scaled)))));
}

/// 24.8 fixed point stored as a word.
fn fixed24(value: f32) u32 {
    const scaled = value * 256.0;
    if (scaled >= 2147483647.0) return 0x7fff_ffff;
    if (scaled <= -2147483648.0) return 0x8000_0000;
    return @bitCast(@as(i32, @intFromFloat(scaled)));
}

/// SWI 0x10. Expands each source field to the requested destination width and
/// adds the bias when the field is non-zero or the sign bit says to always add.
pub fn bitUnPack(bus: *Bus, source_addr: u32, dest_addr: u32, info_addr: u32) Error!Cursor {
    var source = source_addr;
    var dest = dest_addr;
    var remaining: u32 = try bus.read(u16, info_addr);
    const source_width_raw = try bus.read(u8, info_addr + 2);
    const dest_width_raw = try bus.read(u8, info_addr + 3);
    const bias = try bus.read(u32, info_addr + 4);
    if (source_width_raw != 1 and source_width_raw != 2 and source_width_raw != 4 and source_width_raw != 8) {
        return .{ .source = source, .dest = dest };
    }
    if (dest_width_raw != 1 and dest_width_raw != 2 and dest_width_raw != 4 and
        dest_width_raw != 8 and dest_width_raw != 16 and dest_width_raw != 32)
    {
        return .{ .source = source, .dest = dest };
    }
    const source_width: u4 = @intCast(source_width_raw);
    const dest_width: u6 = @intCast(dest_width_raw);

    var source_byte: u8 = 0;
    var bits_left: u4 = 0;
    var out: u32 = 0;
    var bits_eaten: u6 = 0;
    while (remaining > 0 or bits_left != 0) {
        if (bits_left == 0) {
            source_byte = try bus.read(u8, source);
            source +%= 1;
            bits_left = 8;
            remaining -|= 1;
        }
        const mask: u8 = @truncate((@as(u16, 1) << source_width) - 1);
        var scaled: u32 = source_byte & mask;
        source_byte >>= @intCast(source_width);
        if (scaled != 0 or (bias & 0x8000_0000) != 0) scaled += bias & 0x7fff_ffff;
        bits_left -= source_width;
        out |= scaled << @intCast(bits_eaten);
        bits_eaten += dest_width;
        if (bits_eaten >= 32) {
            try bus.write(u32, dest, out);
            dest +%= 4;
            out = 0;
            bits_eaten = 0;
        }
    }
    // The last unit is written even when it is only partly filled.
    if (bits_eaten != 0) {
        try bus.write(u32, dest, out);
        dest +%= 4;
    }
    return .{ .source = source, .dest = dest };
}

/// Writes one decompressed byte, keeping VRAM's 16-bit lane rule.
fn writeDecompressedByte(bus: *Bus, dest: *u32, byte: u8, vram: bool, stage: *u16) Error!void {
    if (!vram) {
        try bus.write(u8, dest.*, byte);
        dest.* +%= 1;
        return;
    }
    if (dest.* & 1 != 0) {
        stage.* |= @as(u16, byte) << 8;
        try bus.write(u16, dest.* ^ 1, stage.*);
    } else {
        stage.* = byte;
    }
    dest.* +%= 1;
}

/// SWI 0x11/0x12. LZ77 with a 24-bit length after the 0x10 signature byte.
pub fn lz77(bus: *Bus, source_addr: u32, dest_addr: u32, vram: bool) Error!Cursor {
    var source = source_addr;
    var dest = dest_addr;
    var remaining: i32 = @intCast((try bus.read(u32, source)) >> 8);
    source += 4;
    var header: u8 = 0;
    var blocks_left: u4 = 0;
    var stage: u16 = 0;
    while (remaining > 0) {
        if (blocks_left == 0) {
            header = try bus.read(u8, source);
            source += 1;
            blocks_left = 8;
        }
        if (header & 0x80 != 0) {
            const first = try bus.read(u8, source);
            const second = try bus.read(u8, source + 1);
            source += 2;
            const block: u16 = (@as(u16, first) << 8) | second;
            var disp: u32 = dest -% (block & 0x0fff) - 1;
            var count: u32 = (block >> 12) + 3;
            while (count > 0 and remaining > 0) : (count -= 1) {
                remaining -= 1;
                const byte = try bus.read(u8, disp);
                try writeDecompressedByte(bus, &dest, byte, vram, &stage);
                disp +%= 1;
            }
        } else {
            const byte = try bus.read(u8, source);
            source += 1;
            try writeDecompressedByte(bus, &dest, byte, vram, &stage);
            remaining -= 1;
        }
        header <<= 1;
        blocks_left -= 1;
    }
    return .{ .source = source, .dest = dest };
}

/// SWI 0x13. Canonical Huffman: the tree is stored as offset/terminal bytes.
pub fn huffman(bus: *Bus, source_addr: u32, dest_addr: u32) Error!Cursor {
    var source = source_addr & 0xffff_fffc;
    var dest = dest_addr;
    const header = try bus.read(u32, source);
    var remaining: i32 = @intCast(header >> 8);
    const bits: u5 = @intCast(header & 0xf);
    const bits_wide: u32 = bits;
    if (bits == 0 or 32 % bits_wide != 0 or bits == 1) return .{ .source = source, .dest = dest };
    const tree_size: u32 = (@as(u32, try bus.read(u8, source + 4)) << 1) + 1;
    const tree_base = source + 5;
    source += 5 + tree_size;
    var node_pointer = tree_base;
    var node = try bus.read(u8, node_pointer);
    var block: u32 = 0;
    var bits_seen: u6 = 0;
    while (remaining > 0) {
        var stream = try bus.read(u32, source);
        source += 4;
        var bits_remaining: u6 = 32;
        while (bits_remaining > 0 and remaining > 0) : (bits_remaining -= 1) {
            const next = (node_pointer & ~@as(u32, 1)) + @as(u32, node & 0x3f) * 2 + 2;
            var value: u8 = 0;
            if (stream & 0x8000_0000 != 0) {
                if (node & 0x40 != 0) {
                    value = try bus.read(u8, next + 1);
                } else {
                    node_pointer = next + 1;
                    node = try bus.read(u8, node_pointer);
                    stream <<= 1;
                    continue;
                }
            } else {
                if (node & 0x80 != 0) {
                    value = try bus.read(u8, next);
                } else {
                    node_pointer = next;
                    node = try bus.read(u8, node_pointer);
                    stream <<= 1;
                    continue;
                }
            }
            block |= @as(u32, value & @as(u8, @truncate((@as(u32, 1) << bits) - 1))) << @intCast(bits_seen);
            bits_seen += bits;
            node_pointer = tree_base;
            node = try bus.read(u8, node_pointer);
            if (bits_seen >= 32) {
                try bus.write(u32, dest, block);
                dest += 4;
                remaining -= 4;
                block = 0;
                bits_seen = 0;
            }
            stream <<= 1;
        }
    }
    return .{ .source = source, .dest = dest };
}

/// SWI 0x14/0x15. Run-length, with the 4-byte alignment padding the BIOS adds.
pub fn rle(bus: *Bus, source_addr: u32, dest_addr: u32, vram: bool) Error!Cursor {
    var source = source_addr & 0xffff_fffc;
    var dest = dest_addr;
    var remaining: i32 = @intCast((try bus.read(u32, source)) >> 8);
    const padding: u32 = (4 -% @as(u32, @intCast(remaining))) & 0x3;
    source += 4;
    var stage: u16 = 0;
    while (remaining > 0) {
        const header = try bus.read(u8, source);
        source += 1;
        if (header & 0x80 != 0) {
            const run: u32 = (header & 0x7f) + 3;
            const byte = try bus.read(u8, source);
            source += 1;
            var count: u32 = 0;
            while (count < run and remaining > 0) : (count += 1) {
                remaining -= 1;
                try writeDecompressedByte(bus, &dest, byte, vram, &stage);
            }
        } else {
            var count: u32 = 0;
            while (count <= header and remaining > 0) : (count += 1) {
                remaining -= 1;
                const byte = try bus.read(u8, source);
                source += 1;
                try writeDecompressedByte(bus, &dest, byte, vram, &stage);
            }
        }
    }
    var pad = padding;
    if (vram) {
        if (dest & 1 != 0) {
            pad -|= 1;
            dest +%= 1;
        }
        while (pad >= 2) : (pad -= 2) {
            try bus.write(u16, dest, 0);
            dest +%= 2;
        }
    } else {
        while (pad > 0) : (pad -= 1) {
            try bus.write(u8, dest, 0);
            dest +%= 1;
        }
    }
    return .{ .source = source, .dest = dest };
}

/// SWI 0x16/0x17/0x18. The data is delta-encoded; each unit adds the previous.
pub fn diffFilter(bus: *Bus, source_addr: u32, dest_addr: u32, in_width: u8, out_width: u8) Error!Cursor {
    var source = source_addr & 0xffff_fffc;
    var dest = dest_addr;
    var remaining: i32 = @intCast((try bus.read(u32, source)) >> 8);
    source += 4;
    var older: u16 = 0;
    var stage: u16 = 0;
    const in_step: u32 = if (in_width == 1) 1 else 2;
    const out_step: u32 = out_width;
    while (remaining > 0) {
        const incoming: u16 = if (in_width == 1)
            try bus.read(u8, source)
        else
            try bus.read(u16, source);
        const value = incoming +% older;
        if (out_width > in_width) {
            stage = (stage >> 8) | (value << 8);
            if (source & 1 != 0) {
                try bus.write(u16, dest, stage);
                dest +%= out_step;
                remaining -= @intCast(out_step);
            }
        } else if (out_step == 1) {
            try bus.write(u8, dest, @truncate(value));
            dest +%= out_step;
            remaining -= @intCast(out_step);
        } else {
            try bus.write(u16, dest, value);
            dest +%= out_step;
            remaining -= @intCast(out_step);
        }
        older = value;
        source += @intCast(in_step);
    }
    return .{ .source = source, .dest = dest };
}

/// SWI 0x1F. The base frequency comes from the wave data at `wave_data + 4`.
pub fn midiKey2Freq(bus: *Bus, wave_data: u32, key: u32, fine: u32) Error!u32 {
    const base = try bus.read(u32, wave_data + 4);
    const semitones = (180.0 - @as(f32, @floatFromInt(key)) - @as(f32, @floatFromInt(fine)) / 256.0) / 12.0;
    const divisor: f32 = std.math.exp2(semitones);
    if (!(divisor > 0)) return 0;
    return @intFromFloat(@as(f32, @floatFromInt(base)) / divisor);
}

test "ArcTan and ArcTan2 reproduce the hardware vectors" {
    const zero = arcTan(0);
    try std.testing.expectEqual(@as(i16, 0), zero.value);
    try std.testing.expectEqual(@as(i32, 0), zero.r1);
    try std.testing.expectEqual(@as(i32, 0xA2F9), zero.r3);

    const quarter = arcTan(0x3FFF);
    try std.testing.expectEqual(@as(i16, 0x1FFF), quarter.value);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0xFFFF_C002))), quarter.r1);
    try std.testing.expectEqual(@as(i32, 0x8001), quarter.r3);

    const half = arcTan(0x8000);
    try std.testing.expectEqual(@as(i16, 0x16A2), half.value);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0xFFFF_0000))), half.r1);
    try std.testing.expectEqual(@as(i32, 0x2_2D45), half.r3);

    const axis_y = arcTan2(0, 1);
    try std.testing.expectEqual(@as(u16, 0x4000), axis_y.value);
    try std.testing.expectEqual(@as(?i32, null), axis_y.r1);

    const diagonal = arcTan2(1, 1);
    try std.testing.expectEqual(@as(u16, 0x2000), diagonal.value);
    try std.testing.expectEqual(@as(?i32, @bitCast(@as(u32, 0xFFFF_C000))), diagonal.r1);

    const negative = arcTan2(@bitCast(@as(u32, 0xFFFF_0000)), 0);
    try std.testing.expectEqual(@as(u16, 0x8000), negative.value);
}

test "Sqrt and Div follow the BIOS register contract" {
    try std.testing.expectEqual(@as(u32, 0), sqrt(0).value);
    try std.testing.expectEqual(@as(u32, 1), sqrt(1).value);
    try std.testing.expectEqual(@as(u32, 0x8000), sqrt(0x4000_0000).value);
    try std.testing.expectEqual(@as(u32, 0xFFFF), sqrt(0xFFFF_FFFF).value);

    const exact = div(100, 7);
    try std.testing.expectEqual(@as(i32, 14), exact.quot);
    try std.testing.expectEqual(@as(i32, 2), exact.rem);
    try std.testing.expectEqual(@as(u32, 14), exact.magnitude);

    const negative = div(-23, 5);
    try std.testing.expectEqual(@as(i32, -4), negative.quot);
    try std.testing.expectEqual(@as(i32, -3), negative.rem);
    try std.testing.expectEqual(@as(u32, 4), negative.magnitude);

    const by_zero = div(5, 0);
    try std.testing.expectEqual(@as(i32, 1), by_zero.quot);
    try std.testing.expectEqual(@as(i32, 5), by_zero.rem);
    try std.testing.expectEqual(@as(u32, 1), by_zero.magnitude);
}

test "BitUnPack widens fields and stops at the source length" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u16, 0x0200_0000, 1); // one source byte
    try bus.write(u8, 0x0200_0002, 4); // source width
    try bus.write(u8, 0x0200_0003, 8); // destination width
    try bus.write(u32, 0x0200_0004, 0); // bias
    try bus.write(u8, 0x0200_0010, 0x21);
    _ = try bitUnPack(&bus, 0x0200_0010, 0x0200_0020, 0x0200_0000);
    try std.testing.expectEqual(@as(u8, 1), try bus.read(u8, 0x0200_0020));
    try std.testing.expectEqual(@as(u8, 2), try bus.read(u8, 0x0200_0021));
}

test "LZ77 decodes literals and back references" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    // Six output bytes: literal A, literal B, then a four-byte copy two back.
    try bus.write(u32, 0x0200_0000, 0x10 | (6 << 8));
    try bus.write(u8, 0x0200_0004, 0x20); // blocks: literal, literal, compressed
    try bus.write(u8, 0x0200_0005, 'A');
    try bus.write(u8, 0x0200_0006, 'B');
    try bus.write(u8, 0x0200_0007, 0x10); // length 4, displacement 2
    try bus.write(u8, 0x0200_0008, 0x01);
    const cursor = try lz77(&bus, 0x0200_0000, 0x0200_0100, false);
    try std.testing.expectEqualStrings("ABABAB", bus.ewram[0x100..0x106]);
    try std.testing.expectEqual(@as(u32, 0x0200_0106), cursor.dest);
}

test "RLE expands runs and pads to four bytes" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x0200_0000, 0x30 | (6 << 8));
    try bus.write(u8, 0x0200_0004, 0x80 | 3); // run of six bytes
    try bus.write(u8, 0x0200_0005, 0x55);
    const cursor = try rle(&bus, 0x0200_0000, 0x0200_0100, false);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0, 0 }, bus.ewram[0x100..0x108]);
    try std.testing.expectEqual(@as(u32, 0x0200_0108), cursor.dest);
}

test "Difference filters accumulate the previous unit" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x0200_0000, 0x08 | (4 << 8));
    try bus.write(u8, 0x0200_0004, 1);
    try bus.write(u8, 0x0200_0005, 1);
    try bus.write(u8, 0x0200_0006, 1);
    try bus.write(u8, 0x0200_0007, 1);
    _ = try diffFilter(&bus, 0x0200_0000, 0x0200_0100, 1, 1);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3, 4 }, bus.ewram[0x100..0x104]);

    try bus.write(u32, 0x0200_0000, 0x08 | (4 << 8));
    try bus.write(u16, 0x0200_0004, 0x0100);
    try bus.write(u16, 0x0200_0006, 0x0100);
    _ = try diffFilter(&bus, 0x0200_0000, 0x0200_0200, 2, 2);
    try std.testing.expectEqual(@as(u16, 0x0100), try bus.read(u16, 0x0200_0200));
    try std.testing.expectEqual(@as(u16, 0x0200), try bus.read(u16, 0x0200_0202));
}

test "Affine setup writes the identity transform" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    // x0, y0, cx, cy, sx, sy, alpha
    try bus.write(u32, 0x0200_0000, 0);
    try bus.write(u32, 0x0200_0004, 0);
    try bus.write(u16, 0x0200_0008, 0);
    try bus.write(u16, 0x0200_000a, 0);
    try bus.write(u16, 0x0200_000c, 0x0100);
    try bus.write(u16, 0x0200_000e, 0x0100);
    try bus.write(u16, 0x0200_0010, 0);
    try bgAffineSet(&bus, 0x0200_0000, 0x0200_0100, 1);
    try std.testing.expectEqual(@as(u16, 0x0100), try bus.read(u16, 0x0200_0100));
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0200_0102));
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0200_0104));
    try std.testing.expectEqual(@as(u16, 0x0100), try bus.read(u16, 0x0200_0106));
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0108));

    try bus.write(u16, 0x0200_0020, 0x0100);
    try bus.write(u16, 0x0200_0022, 0x0100);
    try bus.write(u16, 0x0200_0024, 0);
    try objAffineSet(&bus, 0x0200_0020, 0x0200_0200, 1, 8);
    try std.testing.expectEqual(@as(u16, 0x0100), try bus.read(u16, 0x0200_0200));
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0200_0208));
    try std.testing.expectEqual(@as(u16, 0x0100), try bus.read(u16, 0x0200_0218));
}

test "MidiKey2Freq returns the base frequency at key 180" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x0200_0004, 0x10_0000);
    try std.testing.expectEqual(@as(u32, 0x10_0000), try midiKey2Freq(&bus, 0x0200_0000, 180, 0));
}
test "Huffman walks the canonical tree and packs the symbols" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    // Header: 0x20 signature, four output bytes, eight bits per symbol.
    try bus.write(u32, 0x0200_0000, 0x20 | (4 << 8) | 8);
    try bus.write(u8, 0x0200_0004, 2); // tree size byte: five nodes
    try bus.write(u8, 0x0200_0005, 0xC0); // root: both branches terminal
    try bus.write(u8, 0x0200_0006, 0xAA); // left terminal value
    try bus.write(u8, 0x0200_0007, 0x55); // right terminal value
    try bus.write(u8, 0x0200_0008, 0); // unused
    try bus.write(u8, 0x0200_0009, 0); // unused
    try bus.write(u32, 0x0200_000a, 0xAA55_AA55); // bits: 1 0 1 0 1 0 1 0
    const cursor = try huffman(&bus, 0x0200_0000, 0x0200_0100);
    try std.testing.expectEqual(@as(u32, 0xAA55_AA55), try bus.read(u32, 0x0200_0100));
    try std.testing.expectEqual(@as(u32, 0x0200_000e), cursor.source);
}
