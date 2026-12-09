//! C ABI for mobile frontends. Each handle is single-threaded.
const std = @import("std");
const gba = @import("root.zig");
const allocator = std.heap.page_allocator;

const Session = struct {
    emu: gba.Emulator,
    rom: []u8,
};

/// Copy the cartridge bytes so callers can release their input after creation.
export fn hoshi_create(bytes: ?[*]const u8, size: usize) ?*Session {
    const source = bytes orelse return null;
    if (size < 0xc0 or size > gba.max_rom_size) return null;
    const session = allocator.create(Session) catch return null;
    const rom = allocator.dupe(u8, source[0..size]) catch {
        allocator.destroy(session);
        return null;
    };
    session.rom = rom;
    session.emu.init(rom) catch {
        allocator.free(rom);
        allocator.destroy(session);
        return null;
    };
    return session;
}

export fn hoshi_destroy(session: ?*Session) void {
    const instance = session orelse return;
    allocator.free(instance.rom);
    allocator.destroy(instance);
}

/// Write one completed frame of 240x160 RGB555 pixels. Leave output untouched on failure.
export fn hoshi_run_frame(session: ?*Session, keys: u16, output: ?[*]u16, capacity: usize) i32 {
    const instance = session orelse return 1;
    const pixels = output orelse return 1;
    const count = gba.screen_width * gba.screen_height;
    if (capacity < count or keys > 0x03ff) return 1;
    instance.emu.setKeys(@intCast(keys));
    instance.emu.runToVBlank() catch return 2;
    @memcpy(pixels[0..count], instance.emu.framebuffer());
    return 0;
}

/// Copy interleaved stereo 16-bit samples at 32768 Hz. Returns the number of
/// samples written, which never exceeds `capacity`.
export fn hoshi_read_audio(session: ?*Session, output: ?[*]i16, capacity: usize) usize {
    const instance = session orelse return 0;
    const samples = output orelse return 0;
    return instance.emu.readAudio(samples[0..capacity]);
}

/// Save device kind: 0 SRAM, 1 EEPROM, 2 FLASH64K, 3 FLASH128K.
export fn hoshi_save_type(session: ?*Session) u32 {
    const instance = session orelse return 0;
    return @backingInt(instance.emu.saveType());
}

/// Size in bytes of the active save region.
export fn hoshi_save_size(session: ?*Session) usize {
    const instance = session orelse return 0;
    return instance.emu.saveBytes().len;
}

/// Copy the save data out and return the number of bytes written.
export fn hoshi_save_data(session: ?*Session, output: ?[*]u8, capacity: usize) usize {
    const instance = session orelse return 0;
    const bytes = output orelse return 0;
    const region = instance.emu.saveBytes();
    const count = @min(capacity, region.len);
    @memcpy(bytes[0..count], region[0..count]);
    return count;
}

/// Load a save file. Returns 0 on success or 1 when the file does not fit.
export fn hoshi_load_save(session: ?*Session, data: ?[*]const u8, size: usize) i32 {
    const instance = session orelse return 1;
    const bytes = data orelse return 1;
    return if (instance.emu.loadSave(bytes[0..size])) 0 else 1;
}

test "mobile ABI exposes mixed audio samples" {
    var rom: [0xc0]u8 = @splat(0);
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea }; // b .
    const session = hoshi_create(&rom, rom.len) orelse return error.CreateFailed;
    defer hoshi_destroy(session);
    var frame: gba.Frame = @splat(0);
    try std.testing.expectEqual(@as(i32, 0), hoshi_run_frame(session, 0, &frame, frame.len));
    var samples: [1024]i16 = undefined;
    const count = hoshi_read_audio(session, &samples, samples.len);
    try std.testing.expect(count > 0);
    try std.testing.expectEqual(@as(usize, 0), hoshi_read_audio(session, null, 8));
}

test "mobile ABI owns ROM bytes and copies a complete frame" {
    var rom: [0xc0]u8 = @splat(0);
    rom[0..4].* = .{ 0xfe, 0xff, 0xff, 0xea }; // b .
    try std.testing.expect(hoshi_create(&rom, 4) == null);
    const session = hoshi_create(&rom, rom.len) orelse return error.CreateFailed;
    defer hoshi_destroy(session);
    rom[0] = 0;
    var frame: gba.Frame = @splat(0);
    try std.testing.expectEqual(@as(i32, 1), hoshi_run_frame(session, 0, &frame, frame.len - 1));
    try std.testing.expectEqual(@as(u16, 0), frame[0]);
    try std.testing.expectEqual(@as(i32, 0), hoshi_run_frame(session, 1, &frame, frame.len));
    try std.testing.expectEqual(@as(u16, 0x7fff), frame[frame.len - 1]);
}
