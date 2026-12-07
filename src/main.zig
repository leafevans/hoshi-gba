//! Command-line entry point for the SDL3 desktop host.
const std = @import("std");
const gba = @import("hoshi_gba");
const desktop = @import("desktop.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len == 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        std.debug.print("Usage: hoshi_gba <rom.gba> [--frames N]\n       hoshi_gba <rom.gba> --dump-frame <output.rgb555> <key-mask>...\n", .{});
        return;
    }
    if (args.len >= 4 and std.mem.eql(u8, args[2], "--dump-frame")) {
        return dumpFrame(init, args[1], args[3], args[4..]);
    }
    const frames = switch (args.len) {
        2 => null,
        4 => if (std.mem.eql(u8, args[2], "--frames"))
            try std.fmt.parseInt(usize, args[3], 10)
        else
            return error.InvalidArguments,
        else => return error.InvalidArguments,
    };
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(gba.max_rom_size + 1));
    const emu = try allocator.create(gba.Emulator);
    try emu.init(rom);
    const result = if (frames) |count| desktop.runFrames(emu, count) else desktop.run(emu);
    result catch |err| {
        if (emu.fault) |fault| {
            std.log.err("guest fault at 0x{x}: instruction {?x} ({s})", .{ fault.pc, fault.instruction, @errorName(err) });
        }
        return err;
    };
}

fn dumpFrame(init: std.process.Init, rom_path: []const u8, output: []const u8, inputs: []const []const u8) !void {
    if (inputs.len == 0) return error.InvalidArguments;
    const allocator = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const rom = try cwd.readFileAlloc(init.io, rom_path, allocator, .limited(gba.max_rom_size + 1));
    const emu = try allocator.create(gba.Emulator);
    try emu.init(rom);
    for (inputs) |input| {
        emu.setKeys(try std.fmt.parseInt(u10, input, 0));
        try emu.runToVBlank();
    }
    var bytes: [gba.screen_width * gba.screen_height * 2]u8 = undefined;
    for (emu.framebuffer(), 0..) |pixel, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], pixel, .little);
    try cwd.writeFile(init.io, .{ .sub_path = output, .data = &bytes });
}

test {
    _ = desktop;
}
