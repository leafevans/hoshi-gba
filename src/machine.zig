// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! System-neutral machine wrapper. The GBA core is the only variant today;
//! Game Boy and Game Boy Color slot in as new union members without changing
//! the host ABI or the Flutter shell.
const std = @import("std");
const gba = @import("emulator.zig");
const video = @import("core/video.zig");
const save_mod = @import("core/save.zig");

/// Cartridge systems the ABI can create. The numeric values are part of the
/// C ABI; new systems are appended.
pub const System = enum(u32) {
    gba = 0,
    gb = 1,
    gbc = 2,

    pub fn fromRaw(raw: u32) ?System {
        return switch (raw) {
            0 => .gba,
            1 => .gb,
            2 => .gbc,
            else => null,
        };
    }
};

/// The tag names every system the ABI knows. GB and GBC carry no payload
/// until their cores exist; every method treats them as unreachable because
/// init() rejects them.
pub const Machine = union(System) {
    gba: gba.Emulator,
    gb: void,
    gbc: void,

    pub fn init(self: *Machine, system: System, rom: []const u8) error{InvalidRomSize}!void {
        switch (system) {
            .gba => {
                self.* = .{ .gba = undefined };
                try self.gba.init(rom);
            },
            // The Game Boy cores are not implemented yet; the host receives a
            // clean failure instead of a partially initialised machine.
            else => return error.InvalidRomSize,
        }
    }

    pub fn setKeys(self: *Machine, pressed: u10) void {
        switch (self.*) {
            .gba => |*emu| emu.setKeys(pressed),
            .gb, .gbc => unreachable,
        }
    }

    pub fn runToVBlank(self: *Machine) !void {
        switch (self.*) {
            .gba => |*emu| try emu.runToVBlank(),
            .gb, .gbc => unreachable,
        }
    }

    pub fn width(self: *const Machine) u32 {
        return switch (self.*) {
            .gba => video.screen_width,
            .gb, .gbc => unreachable,
        };
    }

    pub fn height(self: *const Machine) u32 {
        return switch (self.*) {
            .gba => video.screen_height,
            .gb, .gbc => unreachable,
        };
    }

    /// Row-major RGB555 pixels, width * height entries.
    pub fn framebuffer(self: *const Machine) []const u16 {
        return switch (self.*) {
            .gba => &self.gba.video.frame,
            .gb, .gbc => unreachable,
        };
    }

    pub fn readAudio(self: *Machine, out: []i16) usize {
        return switch (self.*) {
            .gba => |*emu| emu.readAudio(out),
            .gb, .gbc => unreachable,
        };
    }

    pub fn saveType(self: *const Machine) save_mod.Type {
        return switch (self.*) {
            .gba => |*emu| emu.saveType(),
            .gb, .gbc => unreachable,
        };
    }

    pub fn saveBytes(self: *Machine) []u8 {
        return switch (self.*) {
            .gba => |*emu| emu.saveBytes(),
            .gb, .gbc => unreachable,
        };
    }

    pub fn loadSave(self: *Machine, bytes: []const u8) bool {
        return switch (self.*) {
            .gba => |*emu| emu.loadSave(bytes),
            .gb, .gbc => unreachable,
        };
    }
};

test "a GBA machine exposes its frame size and runs a frame" {
    var rom: [0xc0]u8 = @splat(0);
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea }; // b .
    const emu = try std.testing.allocator.create(Machine);
    defer std.testing.allocator.destroy(emu);
    try emu.init(.gba, &rom);
    try std.testing.expectEqual(@as(u32, 240), emu.width());
    try std.testing.expectEqual(@as(u32, 160), emu.height());
    try std.testing.expectEqual(@as(usize, 240 * 160), emu.framebuffer().len);
    try emu.runToVBlank();
    try std.testing.expectEqual(@as(u16, 0x7fff), emu.framebuffer()[0]);
}

test "a system that is not implemented fails to initialise" {
    var rom: [0xc0]u8 = @splat(0);
    const emu = try std.testing.allocator.create(Machine);
    defer std.testing.allocator.destroy(emu);
    try std.testing.expectError(error.InvalidRomSize, emu.init(.gb, &rom));
    try std.testing.expectEqual(@as(?System, .gb), System.fromRaw(1));
    try std.testing.expectEqual(@as(?System, null), System.fromRaw(9));
}
