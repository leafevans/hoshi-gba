// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Game Pak save hardware: SRAM, EEPROM, and FLASH. The cartridge markers pick
//! the type at load time, and each device keeps the protocol the games drive:
//! byte access for SRAM, the bit-serial EEPROM requests, and the FLASH command
//! state machine with its unlock sequence and ID mode.
const std = @import("std");

pub const Type = enum(u2) {
    sram = 0,
    eeprom = 1,
    flash_64k = 2,
    flash_128k = 3,
};

const flash_sector = 0x1000;
const flash_base_hi = 0x5555;
const flash_base_lo = 0x2aaa;
/// A dangling EEPROM read promotes the 512-byte part to the 8 KiB one.
const eeprom_small = 512;
const eeprom_max = 0x2000;

/// EEPROM request phases, stored in the same numeric order the protocol uses.
const eeprom_idle: u8 = 0;
const eeprom_pending: u8 = 1;
const eeprom_write: u8 = 2;
const eeprom_read_pending: u8 = 3;
const eeprom_read: u8 = 4;

/// Commands reach the FLASH only after the two write cycles below.
const flash_command_erase = 0x80;
const flash_command_id = 0x90;
const flash_command_program = 0xa0;
const flash_command_switch_bank = 0xb0;

/// FLASH unlock progress: raw command phase, then the two unlock writes.
const FlashCycle = enum { raw, unlock_high, unlock_low };

pub const Save = struct {
    kind: Type = .sram,
    /// True when a cartridge marker picked the device; without one the first
    /// access to 0x0D000000 promotes the part to EEPROM.
    marker_hit: bool = false,
    /// Backing store for every device; the active size comes from `kind`.
    data: [0x20000]u8 = @splat(0xff),
    /// 512-byte EEPROM parts grow to 8 KiB when software addresses past it.
    eeprom_size: usize = eeprom_small,

    // EEPROM bit-serial request state.
    eeprom_command: u8 = 0,
    eeprom_write_address: u32 = 0,
    eeprom_read_address: u32 = 0,
    eeprom_read_bits: u32 = 0,

    flash_state: FlashCycle = .raw,
    flash_command: u8 = 0,
    flash_bank: usize = 0,

    /// Pick the device from the marker strings the SDK links into the ROM.
    pub fn detect(rom: []const u8) ?Type {
        if (std.mem.indexOf(u8, rom, "FLASH1M_V") != null) return .flash_128k;
        if (std.mem.indexOf(u8, rom, "FLASH512_V") != null) return .flash_64k;
        if (std.mem.indexOf(u8, rom, "FLASH_V") != null) return .flash_64k;
        if (std.mem.indexOf(u8, rom, "EEPROM_V") != null) return .eeprom;
        if (std.mem.indexOf(u8, rom, "SRAM_V") != null) return .sram;
        return null;
    }

    pub fn regionSize(self: *const Save) usize {
        return switch (self.kind) {
            .sram => 0x8000,
            .eeprom => self.eeprom_size,
            .flash_64k => 0x10000,
            .flash_128k => 0x20000,
        };
    }

    pub fn reset(self: *Save) void {
        @memset(&self.data, 0xff);
        self.eeprom_size = eeprom_small;
        self.eeprom_command = eeprom_idle;
        self.eeprom_write_address = 0;
        self.eeprom_read_address = 0;
        self.eeprom_read_bits = 0;
        self.flash_state = .raw;
        self.flash_command = 0;
        self.flash_bank = 0;
    }

    /// Switch to EEPROM on the first bus access to 0x0D000000; ROMs without a
    /// marker default to SRAM, and only EEPROM parts live there.
    pub fn promoteEeprom(self: *Save) void {
        if (self.kind != .sram) return;
        self.kind = .eeprom;
        self.eeprom_size = eeprom_small;
        self.eeprom_command = 0;
    }

    pub fn readSram(self: *const Save, offset: u32) u8 {
        return self.data[offset & 0x7fff];
    }

    pub fn writeSram(self: *Save, offset: u32, value: u8) void {
        self.data[offset & 0x7fff] = value;
    }

    pub fn readFlash(self: *const Save, offset: u32) u8 {
        if (self.flash_command == flash_command_id and offset < 2) {
            const id: u16 = if (self.kind == .flash_128k) 0x1362 else 0x1b32;
            return @truncate(id >> @intCast(offset * 8));
        }
        return self.data[self.flashBankBase() + (offset & 0xffff)];
    }

    pub fn writeFlash(self: *Save, offset: u32, value: u8) void {
        switch (self.flash_state) {
            .raw => switch (self.flash_command) {
                flash_command_program => {
                    self.data[self.flashBankBase() + (offset & 0xffff)] = value;
                    self.flash_command = 0;
                },
                flash_command_switch_bank => {
                    if (offset == 0 and value < 2) self.flash_bank = value;
                    self.flash_command = 0;
                },
                // A pending ERASE/ID command keeps its state while the
                // software replays the unlock sequence.
                else => {
                    if (offset == flash_base_hi and value == 0xaa) self.flash_state = .unlock_high;
                },
            },
            .unlock_high => {
                if (offset == flash_base_lo and value == 0x55) {
                    self.flash_state = .unlock_low;
                } else {
                    self.flash_state = .raw;
                }
            },
            .unlock_low => {
                self.flash_state = .raw;
                if (offset == flash_base_hi) {
                    switch (self.flash_command) {
                        0 => switch (value) {
                            flash_command_erase,
                            flash_command_id,
                            flash_command_program,
                            flash_command_switch_bank,
                            => self.flash_command = value,
                            else => {},
                        },
                        flash_command_erase => {
                            if (value == 0x10) self.eraseFlash(0, self.regionSize());
                            self.flash_command = 0;
                        },
                        flash_command_id => {
                            if (value == 0xf0) self.flash_command = 0;
                        },
                        else => self.flash_command = 0,
                    }
                } else if (self.flash_command == flash_command_erase and value == 0x30) {
                    const base = self.flashBankBase();
                    self.eraseFlash(base + (offset & ~@as(u32, flash_sector - 1)), flash_sector);
                    self.flash_command = 0;
                }
            },
        }
    }

    fn flashBankBase(self: *const Save) usize {
        return if (self.kind == .flash_128k) self.flash_bank * 0x10000 else 0;
    }

    fn eraseFlash(self: *Save, offset: usize, length: usize) void {
        const end = @min(offset + length, self.data.len);
        @memset(self.data[offset..end], 0xff);
    }

    fn ensureEeprom(self: *Save, address: usize) void {
        if (address >= self.eeprom_size and address < eeprom_max) self.eeprom_size = eeprom_max;
    }

    /// Feed one bit of an EEPROM request. `remaining` is the number of bits
    /// still to transfer in this burst, counting the current one: the phase
    /// (address or data) is told apart by how many are left, which is the same
    /// trick the hardware expects the software to follow.
    pub fn writeEeprom(self: *Save, value: u16, remaining: usize) void {
        const bit: u1 = @truncate(value);
        self.promoteEeprom();
        switch (self.eeprom_command) {
            eeprom_idle => self.eeprom_command = bit, // start bit
            eeprom_pending => {
                self.eeprom_command = (self.eeprom_command << 1) | bit;
                if (self.eeprom_command == eeprom_write) {
                    self.eeprom_write_address = 0;
                } else {
                    self.eeprom_read_address = 0;
                }
            },
            eeprom_write => {
                if (remaining > 65) {
                    self.eeprom_write_address = (self.eeprom_write_address << 1) | (@as(u32, bit) << 6);
                } else if (remaining == 1) {
                    self.eeprom_command = eeprom_idle;
                } else {
                    const address = self.eeprom_write_address >> 3;
                    if (address < eeprom_max) {
                        self.ensureEeprom(address);
                        const mask: u8 = @as(u8, 1) << @intCast(7 - (self.eeprom_write_address & 7));
                        if (bit == 1) self.data[address] |= mask else self.data[address] &= ~mask;
                        self.eeprom_write_address += 1;
                    } else {
                        self.eeprom_command = eeprom_idle;
                    }
                }
            },
            eeprom_read_pending => {
                if (remaining > 1) {
                    self.eeprom_read_address = (self.eeprom_read_address << 1) | (@as(u32, bit) << 6);
                } else {
                    self.eeprom_read_bits = 68;
                    self.eeprom_command = eeprom_read;
                }
            },
            else => {},
        }
    }

    /// The next bit of an EEPROM read burst: four idle bits, the 64 data bits,
    /// then the command ends.
    pub fn readEeprom(self: *Save) u16 {
        self.promoteEeprom();
        if (self.eeprom_command != eeprom_read or self.eeprom_read_bits == 0) return 1;
        self.eeprom_read_bits -= 1;
        if (self.eeprom_read_bits >= 64) return 0;
        const step = 63 - self.eeprom_read_bits;
        const address = (self.eeprom_read_address + step) >> 3;
        self.ensureEeprom(address);
        const result = if (address < eeprom_max)
            (self.data[address] >> @intCast(7 - (step & 7))) & 1
        else
            1;
        if (self.eeprom_read_bits == 0) self.eeprom_command = eeprom_idle;
        return result;
    }
};

test "cartridge markers pick the save device" {
    try std.testing.expectEqual(Type.flash_128k, Save.detect("xxFLASH1M_Vyy").?);
    try std.testing.expectEqual(Type.flash_64k, Save.detect("FLASH512_V").?);
    try std.testing.expectEqual(Type.flash_64k, Save.detect("FLASH_V").?);
    try std.testing.expectEqual(Type.eeprom, Save.detect("EEPROM_V").?);
    try std.testing.expectEqual(Type.sram, Save.detect("SRAM_V12").?);
    try std.testing.expectEqual(@as(?Type, null), Save.detect("no marker here"));
}

test "SRAM keeps bytes and honours the 32 KiB window" {
    var save: Save = .{};
    save.writeSram(0, 0x12);
    save.writeSram(0x8000, 0x34); // mirrors onto 0
    try std.testing.expectEqual(@as(u8, 0x34), save.readSram(0));
    try std.testing.expectEqual(@as(u8, 0x34), save.readSram(0x8000));
    try std.testing.expectEqual(@as(usize, 0x8000), save.regionSize());
}

test "FLASH programs, reports IDs, erases sectors, and switches banks" {
    var save: Save = .{ .kind = .flash_128k };
    const unlock = [_]struct { offset: u32, value: u8 }{ .{ .offset = flash_base_hi, .value = 0xaa }, .{ .offset = flash_base_lo, .value = 0x55 } };

    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(flash_base_hi, flash_command_program);
    save.writeFlash(0x0010, 0x5a);
    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(flash_base_hi, flash_command_program);
    save.writeFlash(0x1010, 0x77);
    try std.testing.expectEqual(@as(u8, 0x5a), save.readFlash(0x0010));
    try std.testing.expectEqual(@as(u8, 0x77), save.readFlash(0x1010));

    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(flash_base_hi, flash_command_id);
    try std.testing.expectEqual(@as(u8, 0x62), save.readFlash(0));
    try std.testing.expectEqual(@as(u8, 0x13), save.readFlash(1));
    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(flash_base_hi, 0xf0); // leave ID mode through the unlock sequence
    try std.testing.expectEqual(@as(u8, 0x5a), save.readFlash(0x0010));

    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(flash_base_hi, flash_command_erase);
    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(0x0020, 0x30);
    try std.testing.expectEqual(@as(u8, 0xff), save.readFlash(0x0010));
    try std.testing.expectEqual(@as(u8, 0x77), save.readFlash(0x1010));

    for (unlock) |step| save.writeFlash(step.offset, step.value);
    save.writeFlash(flash_base_hi, flash_command_switch_bank);
    save.writeFlash(0, 1);
    try std.testing.expectEqual(@as(usize, 1), save.flash_bank);
}

test "EEPROM round-trips a block and grows to 8 KiB" {
    var save: Save = .{ .kind = .eeprom };
    const block = [_]u8{ 0xa5, 0x3c, 0x0f, 0xf0, 0x55, 0xaa, 0x01, 0x80 };

    // Write request: 1, 0, six address bits, 64 data bits, terminator.
    var write_bits: [73]u16 = undefined;
    write_bits[0] = 1;
    write_bits[1] = 0;
    for (0..6) |i| write_bits[2 + i] = 0;
    for (0..64) |i| write_bits[8 + i] = (block[i / 8] >> @intCast(7 - (i % 8))) & 1;
    write_bits[72] = 0;
    var remaining: usize = write_bits.len;
    for (write_bits) |bit| {
        save.writeEeprom(bit, remaining);
        remaining -= 1;
    }
    for (block, 0..) |byte, i| try std.testing.expectEqual(byte, save.data[i]);

    // Read request: 1, 1, six address bits, then a one-bit burst starts it.
    const read_header = [_]struct { bit: u16, remaining: usize }{
        .{ .bit = 1, .remaining = 9 },
        .{ .bit = 1, .remaining = 8 },
        .{ .bit = 0, .remaining = 7 },
        .{ .bit = 0, .remaining = 6 },
        .{ .bit = 0, .remaining = 5 },
        .{ .bit = 0, .remaining = 4 },
        .{ .bit = 0, .remaining = 3 },
        .{ .bit = 0, .remaining = 2 },
        .{ .bit = 0, .remaining = 1 },
    };
    for (read_header) |step| save.writeEeprom(step.bit, step.remaining);
    for (0..4) |_| try std.testing.expectEqual(@as(u16, 0), save.readEeprom());
    var read_back: [64]u16 = undefined;
    for (&read_back) |*bit| bit.* = save.readEeprom();
    for (0..64) |i| try std.testing.expectEqual(@as(u16, (block[i / 8] >> @intCast(7 - (i % 8))) & 1), read_back[i]);

    // A 14-bit address promotes a 512-byte part to the 8 KiB configuration.
    save.eeprom_command = 0;
    var bits_left: usize = 2 + 14 + 64 + 1;
    save.writeEeprom(1, bits_left); // start
    bits_left -= 1;
    save.writeEeprom(0, bits_left); // write
    bits_left -= 1;
    const block_index: u16 = 64; // byte address 512
    var index: usize = 0;
    while (index < 14) : (index += 1) {
        const shift: u4 = @intCast(13 - index);
        save.writeEeprom((block_index >> shift) & 1, bits_left);
        bits_left -= 1;
    }
    save.writeEeprom(1, bits_left); // first data bit grows the part
    try std.testing.expectEqual(@as(usize, 0x2000), save.eeprom_size);
}
