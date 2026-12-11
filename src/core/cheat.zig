// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GameShark code list. The host supplies decrypted codes as `XXXXXXXX YYYYYYYY`
//! lines; the list is evaluated once each time the guest reaches the hook
//! address the list names.
//!
//! Code types follow mGBA's `GBA/cheats/gameshark.c`; the top nibble of the
//! first word selects the operation:
//!   0x0/0x1/0x2 - 8/16/32-bit write to `word1 & 0x0FFFFFFF`
//!   0x6         - ROM patch at `0x08000000 | ((word1 & 0xFFFFFF) << 1)`
//!   0xD         - if equal: address in word1, value in word2, skips one code
//!   0xE         - if equal block: value in word1, address in word2, skips
//!                 `(word1 >> 16) & 0xFF` codes
//!   0xF         - hook: `0x08000000 | (word1 & 0x01FFFFFF)`
const std = @import("std");

pub const max_codes = 256;

pub const Cheat = struct {
    codes: [max_codes]Code = @splat(.{}),
    count: usize = 0,
    /// Instruction address whose execution evaluates the list.
    hook: ?u32 = null,
    /// Which code format the list is written in.
    kind: Kind = .gameshark,

    pub const Kind = enum { gameshark, codebreaker };

    pub const Code = struct { address: u32 = 0, value: u32 = 0 };

    pub const ParseError = error{TooManyCodes};

    /// Parse decrypted GameShark lines. Unrecognised lines are skipped so a
    /// hand-edited list still loads.
    pub fn parse(self: *Cheat, text: []const u8) ParseError!void {
        self.count = 0;
        self.hook = null;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const first = words.next() orelse continue;
            const second = words.next() orelse continue;
            if (first.len != 8 or (second.len != 8 and second.len != 4)) continue;
            const address = std.fmt.parseUnsigned(u32, first, 16) catch continue;
            const value = std.fmt.parseUnsigned(u32, second, 16) catch continue;
            if (self.count == max_codes) return error.TooManyCodes;
            if (second.len == 4) self.kind = .codebreaker;
            if (self.kind == .gameshark and address >> 28 == 0xF) {
                self.hook = 0x0800_0000 | (address & 0x01ff_ffff);
            }
            if (self.kind == .codebreaker and address >> 28 == 0x1) {
                self.hook = 0x0800_0000 | (address & 0x00ff_ffff);
            }
            self.codes[self.count] = .{ .address = address, .value = value };
            self.count += 1;
        }
    }

    /// Evaluate the list at the hook. A conditional code that fails skips the
    /// codes it guards; a passing one lets them run in order. `keys` is the
    /// guest key mask; the GameShark button is SELECT, as Hades maps it.
    pub fn apply(self: *const Cheat, bus: anytype, keys: u16) void {
        if (self.kind == .codebreaker) return self.applyCodeBreaker(bus, keys);
        var index: usize = 0;
        while (index < self.count) : (index += 1) {
            const code = self.codes[index];
            switch (@as(u4, @truncate(code.address >> 28))) {
                0x0 => bus.write(u8, code.address & 0x0fff_ffff, @truncate(code.value)) catch {},
                0x1 => bus.write(u16, code.address & 0x0fff_ffff, @truncate(code.value)) catch {},
                0x2 => bus.write(u32, code.address & 0x0fff_ffff, code.value) catch {},
                0x6 => bus.patchRomHalf(0x0800_0000 | ((code.address & 0xff_ffff) << 1), @truncate(code.value)),
                0x3 => {
                    // The value is written to the addresses the following words
                    // list, two per line.
                    var left = (code.address & 0xffff) -| 1;
                    while (left != 0 and index + 1 < self.count) {
                        index += 1;
                        const line = self.codes[index];
                        bus.write(u32, line.address & 0x0fff_ffff, code.value) catch {};
                        left -= 1;
                        if (left == 0) break;
                        bus.write(u32, line.value & 0x0fff_ffff, code.value) catch {};
                        left -= 1;
                    }
                },
                0x8 => {
                    // The GameShark button writes the value it carries.
                    if (keys & 0x0004 != 0) {
                        const address = code.address & 0x0f0f_ffff;
                        switch (code.address & 0x00f0_0000) {
                            0x0010_0000 => bus.write(u8, address, @truncate(code.value)) catch {},
                            0x0020_0000 => bus.write(u16, address, @truncate(code.value)) catch {},
                            else => {},
                        }
                    }
                },
                0xD => {
                    const address = code.address & 0x0fff_ffff;
                    const current = bus.read(u16, address) catch 0;
                    if (current != @as(u16, @truncate(code.value))) index += 1;
                },
                0xE => {
                    const address = code.value & 0x0fff_ffff;
                    const operand: u16 = @truncate(code.address);
                    const repeat = (code.address >> 16) & 0xff;
                    const current = bus.read(u16, address) catch 0;
                    if (current != operand) index += repeat;
                },
                else => {},
            }
        }
    }

    /// CodeBreaker codes act on a 16-bit word: OR, AND, and add assign, 8- and
    /// 16-bit writes, the hook, and a condition that guards the next code.
    fn applyCodeBreaker(self: *const Cheat, bus: anytype, keys: u16) void {
        var index: usize = 0;
        while (index < self.count) : (index += 1) {
            const code = self.codes[index];
            const address = code.address & 0x0fff_ffff;
            const value: u16 = @truncate(code.value);
            const current = bus.read(u16, address) catch 0;
            switch (@as(u4, @truncate(code.address >> 28))) {
                0x2 => bus.write(u16, address, current | value) catch {},
                0x3 => bus.write(u8, address, @truncate(value)) catch {},
                0x6 => bus.write(u16, address, current & value) catch {},
                0x8 => bus.write(u16, address, value) catch {},
                0xE => bus.write(u16, address, current +% value) catch {},
                // Conditions guard exactly the next code.
                0x7 => {
                    if (current != value) index += 1;
                },
                0xA => {
                    if (current == value) index += 1;
                },
                0xB => {
                    if (current <= value) index += 1;
                },
                0xC => {
                    if (current >= value) index += 1;
                },
                0xF => {
                    // "IF AND" passes when any of the masked bits is set.
                    if ((current & value) == 0) index += 1;
                },
                0xD => {
                    if ((keys & value) == 0) index += 1;
                },
                else => {},
            }
        }
    }
};

test "a code list parses writes, conditionals, and the hook" {
    const text =
        \\# comment
        \\F80002B8 00000101
        \\02000000 0000007E
        \\D2000010 00001234
        \\02000008 0000007A
        \\
    ;
    var cheat: Cheat = .{};
    try cheat.parse(text);
    try std.testing.expectEqual(@as(?u32, 0x0800_02b8), cheat.hook);
    try std.testing.expectEqual(@as(usize, 4), cheat.count);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), cheat.codes[1].address);
}

test "a passing conditional applies the code it guards" {
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0200_0010, 0x1234);
    var cheat: Cheat = .{};
    try cheat.parse(
        \\D2000010 00001234
        \\02000008 0000007A
    );
    cheat.apply(&bus, 0);
    try std.testing.expectEqual(@as(u8, 0x7a), try bus.read(u8, 0x0200_0008));
}

test "a failed compare and a failed block skip their codes" {
    const Bus = @import("bus.zig").Bus;
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0200_0010, 0x1234);
    var cheat: Cheat = .{};
    try cheat.parse(
        \\E0025678 02000012
        \\02000000 00000011
        \\02000001 00000022
        \\D2000010 00009999
        \\02000002 00000033
        \\02000003 00000044
    );
    cheat.apply(&bus, 0);
    // The block's compare fails (0x02000012 is zero), so both codes are skipped.
    try std.testing.expectEqual(@as(u8, 0x00), try bus.read(u8, 0x0200_0000));
    // The single compare fails too, so only the last code never runs.
    try std.testing.expectEqual(@as(u8, 0x00), try bus.read(u8, 0x0200_0002));
}
