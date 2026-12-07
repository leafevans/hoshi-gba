//! Memory regions and I/O needed by the initial Mode 3 milestone.
const std = @import("std");

pub const rom_base: u32 = 0x0800_0000;
pub const Error = error{ UnmappedAddress, UnalignedAccess, ReadOnly };

pub const Bus = struct {
    rom: []const u8,
    ewram: [0x40000]u8 = @splat(0),
    iwram: [0x8000]u8 = @splat(0),
    vram: [0x18000]u8 = @splat(0),
    dispcnt: u16 = 0x0080,
    vcount: u16 = 0,
    keys: u10 = 0,

    pub fn read(self: *const Bus, comptime T: type, address: u32) Error!T {
        if (address % @sizeOf(T) != 0) return error.UnalignedAccess;
        if (address >= rom_base and address < 0x0e00_0000) {
            const offset = (address - rom_base) & 0x01ff_ffff;
            if (offset + @sizeOf(T) > self.rom.len) return error.UnmappedAddress;
            return std.mem.readInt(T, self.rom[offset..][0..@sizeOf(T)], .little);
        }
        if (address >> 24 == 4) {
            var value: T = 0;
            inline for (0..@sizeOf(T)) |i| {
                const addr = address + @as(u32, @intCast(i));
                const half = try self.ioRead(addr & ~@as(u32, 1));
                const byte: u8 = @truncate(half >> @as(u4, @intCast((addr & 1) * 8)));
                value |= @as(T, byte) << (i * 8);
            }
            return value;
        }
        const offset = try ramOffset(address);
        const bytes: []const u8 = switch (address >> 24) {
            2 => &self.ewram,
            3 => &self.iwram,
            6 => &self.vram,
            else => unreachable,
        };
        return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
    }

    pub fn write(self: *Bus, comptime T: type, address: u32, value: T) Error!void {
        if (address % @sizeOf(T) != 0) return error.UnalignedAccess;
        if (address >= rom_base and address < 0x0e00_0000) return error.ReadOnly;
        if (address == 0x0400_0000) {
            if (T == u8) self.dispcnt = (self.dispcnt & 0xff00) | value else self.dispcnt = @truncate(value);
            return;
        }
        // The Mode 3 renderer currently supports only the identity BG2 transform.
        if (address >> 24 == 4) {
            const identity: T = switch (address) {
                0x0400_0020, 0x0400_0026 => if (T == u16) 0x0100 else return error.UnmappedAddress,
                0x0400_0022, 0x0400_0024 => if (T == u16) 0 else return error.UnmappedAddress,
                0x0400_0028, 0x0400_002c => if (T == u32) 0 else return error.UnmappedAddress,
                else => return error.UnmappedAddress,
            };
            if (value != identity) return error.UnmappedAddress;
            return;
        }
        const offset = try ramOffset(address);
        const bytes: []u8 = switch (address >> 24) {
            2 => &self.ewram,
            3 => &self.iwram,
            6 => &self.vram,
            else => unreachable,
        };
        // In bitmap modes VRAM byte writes duplicate the value into the aligned halfword.
        if (T == u8 and address >> 24 == 6) {
            if (self.dispcnt & 7 == 3 and offset < 0x14000) {
                bytes[offset & ~@as(usize, 1)] = value;
                bytes[offset | 1] = value;
                return;
            }
            return error.UnmappedAddress;
        }
        std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
    }

    fn ioRead(self: *const Bus, address: u32) Error!u16 {
        return switch (address) {
            0x0400_0000 => self.dispcnt,
            0x0400_0002 => 0,
            0x0400_0004 => if (self.vcount >= 160) 1 else 0,
            0x0400_0006 => self.vcount,
            0x0400_0130 => @as(u16, ~self.keys),
            0x0400_0132 => 0,
            else => error.UnmappedAddress,
        };
    }

    fn ramOffset(address: u32) Error!usize {
        return switch (address >> 24) {
            2 => address & 0x3ffff,
            3 => address & 0x7fff,
            6 => blk: {
                const offset = address & 0x1ffff;
                break :blk if (offset >= 0x18000) offset - 0x8000 else offset;
            },
            else => error.UnmappedAddress,
        };
    }
};

test "KEYINPUT reports pressed buttons as zero bits" {
    var bus: Bus = .{ .rom = &.{}, .keys = 1 << 4 };
    try std.testing.expectEqual(@as(u16, 0x03ef), try bus.read(u16, 0x0400_0130));
    try std.testing.expectEqual(@as(u8, 0x03), try bus.read(u8, 0x0400_0131));
}

test "VRAM is little endian and mirrors its upper 32 KiB" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u16, 0x0601_0000, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), try bus.read(u16, 0x0601_8000));
    try std.testing.expectEqual(@as(u8, 0x34), try bus.read(u8, 0x0601_0000));
}
