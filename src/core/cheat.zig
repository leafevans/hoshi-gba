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
//! The top nibble of the first word selects the operation:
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

    pub const Kind = enum { gameshark, codebreaker, parv3 };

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
            if (second.len == 8 and address >> 24 == 0xc4) self.kind = .parv3;
            if (self.kind == .gameshark and address >> 28 == 0xF) {
                self.hook = 0x0800_0000 | (address & 0x01ff_ffff);
            }
            if (self.kind == .codebreaker and address >> 28 == 0x1) {
                self.hook = 0x0800_0000 | (address & 0x00ff_ffff);
            }
            if (self.kind == .parv3 and address >> 24 == 0xc4) {
                self.hook = 0x0800_0000 | (address & 0x00ff_fffe);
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
        if (self.kind == .parv3) return self.applyParv3(bus, keys);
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

    /// Pro Action Replay v3. The action is the top nibble, the width the next two
    /// bits, and the address comes from
    /// `(x & 0xFFFFF) | ((x << 4) & 0x0F000000)`.
    fn applyParv3(self: *const Cheat, bus: anytype, keys: u16) void {
        var index: usize = 0;
        while (index < self.count) {
            const op1 = self.codes[index].address;
            const op2 = self.codes[index].value;
            if (op1 == 0) {
                // Special opcode: patch, button, fill, else, or endif.
                const top = op2 & 0xff00_0000;
                switch (top) {
                    0x1800_0000, 0x1a00_0000, 0x1c00_0000, 0x1e00_0000 => {
                        const value = if (index + 1 < self.count) self.codes[index + 1].address & 0xffff else 0;
                        bus.patchRomHalf(0x0800_0000 | ((op2 & 0xff_ffff) << 1), @truncate(value));
                        index += 1;
                    },
                    0x1000_0000, 0x1200_0000, 0x1400_0000 => {
                        const width: u2 = switch (top) {
                            0x1000_0000 => 0,
                            0x1200_0000 => 1,
                            else => 2,
                        };
                        if (keys & 0x0004 != 0) {
                            const value = if (index + 1 < self.count) self.codes[index + 1].address else 0;
                            parv3Write(bus, parv3Addr(op2), width, value);
                        }
                        index += 1;
                    },
                    0x8000_0000, 0x8200_0000, 0x8400_0000 => {
                        const width: u2 = switch (top) {
                            0x8000_0000 => 0,
                            0x8200_0000 => 1,
                            else => 2,
                        };
                        const value = if (index + 1 < self.count) self.codes[index + 1].address else 0;
                        parv3Write(bus, parv3Addr(op2), width, value);
                        index += 1;
                    },
                    0x6000_0000 => {
                        // Else: in the true branch, jump past the matching endif.
                        index = self.parv3EndIf(index);
                    },
                    else => {},
                }
            } else if (op1 >> 24 == 0xc4) {
                // The hook itself.
            } else if (op1 & 0x3800_0000 != 0) {
                // Condition. A failed NEXT skips its guarded codes.
                const action = op1 & 0xc000_0000;
                const width: u2 = parv3Width(op1);
                const operand = parv3Mask(width) & op2;
                const current = parv3Read(bus, parv3Addr(op1), width);
                // A width code of 3 marks a condition that never holds.
                const never = (op1 & 0x0600_0000) == 0x0600_0000;
                const holds = !never and parv3Condition(op1 & 0x3800_0000, current, operand, width);
                if (!holds) {
                    switch (action) {
                        0x0000_0000 => index += 1, // NEXT
                        0x4000_0000 => index += 2, // NEXT_TWO
                        else => index = self.parv3ElseOrEnd(index), // BLOCK
                    }
                }
            } else {
                const width: u2 = parv3Width(op1);
                const address = parv3Addr(op1);
                const operand = parv3Mask(width) & op2;
                switch (op1 & 0xc000_0000) {
                    0x0000_0000 => {
                        // Assign, repeated `(op2 >> width * 8) + 1` times.
                        const stride: u32 = @as(u32, 1) << @intCast(width);
                        var repeat: u32 = 1;
                        if (width < 2) {
                            const shift: u5 = @intCast((@as(u32, width) + 1) * 8);
                            repeat = (op2 >> shift) + 1;
                        }
                        var i: u32 = 0;
                        while (i < repeat) : (i += 1) parv3Write(bus, address +% i * stride, width, operand);
                    },
                    0x4000_0000 => {
                        // Indirect: the word at the address points at the target.
                        const target = bus.read(u32, address) catch 0;
                        const stride: u32 = @as(u32, 1) << @intCast(width);
                        const step: u32 = if (width < 2) op2 >> @intCast((@as(u32, width) + 1) * 8) else 0;
                        parv3Write(bus, target +% step * stride, width, operand);
                    },
                    0x8000_0000 => {
                        const current = parv3Read(bus, address, width);
                        parv3Write(bus, address, width, current +% operand);
                    },
                    else => {
                        // IO write: C6 writes a halfword, C7 a word.
                        const io_width: u2 = if (((op1 >> 24) & 1) == 0) 1 else 2;
                        parv3Write(bus, 0x0400_0000 | (op1 & 0xf_ffff), io_width, op2);
                    },
                }
            }
            index += 1;
        }
    }

    /// Address of the else/endif that closes the block opened at `start`.
    fn parv3ElseOrEnd(self: *const Cheat, start: usize) usize {
        var i = start + 1;
        while (i < self.count) : (i += 1) {
            if (self.codes[i].address != 0) continue;
            const top = self.codes[i].value & 0xff00_0000;
            if (top == 0x6000_0000 or top == 0x4000_0000) return i;
        }
        return self.count;
    }

    /// Index just past the endif that closes the current block.
    fn parv3EndIf(self: *const Cheat, start: usize) usize {
        var i = start + 1;
        while (i < self.count) : (i += 1) {
            if (self.codes[i].address == 0 and (self.codes[i].value & 0xff00_0000) == 0x4000_0000) return i;
        }
        return self.count;
    }

    fn parv3Addr(op: u32) u32 {
        return (op & 0xf_ffff) | ((op << 4) & 0x0f00_0000);
    }

    fn parv3Width(op: u32) u2 {
        return switch ((op & 0x0600_0000) >> 25) {
            0 => 0,
            1 => 1,
            else => 2,
        };
    }

    fn parv3Mask(width: u2) u32 {
        return switch (width) {
            0 => 0xff,
            1 => 0xffff,
            else => 0xffff_ffff,
        };
    }

    fn parv3Condition(cond: u32, current: u32, operand: u32, width: u2) bool {
        const signed_current = parv3SignExtend(current, width);
        const signed_operand = parv3SignExtend(operand, width);
        return switch (cond) {
            0x0800_0000 => current == operand,
            0x1000_0000 => current != operand,
            0x1800_0000 => signed_current < signed_operand,
            0x2000_0000 => signed_current > signed_operand,
            0x2800_0000 => current < operand,
            0x3000_0000 => current > operand,
            0x3800_0000 => (current & operand) != 0,
            else => false,
        };
    }

    /// Widen a width-masked value to its signed 32-bit form.
    fn parv3SignExtend(value: u32, width: u2) i32 {
        return switch (width) {
            0 => @as(i32, @as(i8, @bitCast(@as(u8, @truncate(value))))),
            1 => @as(i32, @as(i16, @bitCast(@as(u16, @truncate(value))))),
            else => @bitCast(value),
        };
    }

    fn parv3Write(bus: anytype, address: u32, width: u2, value: u32) void {
        switch (width) {
            0 => bus.write(u8, address, @truncate(value)) catch {},
            1 => bus.write(u16, address, @truncate(value)) catch {},
            else => bus.write(u32, address, value) catch {},
        }
    }

    fn parv3Read(bus: anytype, address: u32, width: u2) u32 {
        return switch (width) {
            0 => bus.read(u8, address) catch 0,
            1 => bus.read(u16, address) catch 0,
            else => bus.read(u32, address) catch 0,
        };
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
