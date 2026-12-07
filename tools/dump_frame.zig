//! Headless frame export for regression and reference comparisons.
const std = @import("std");
const gba = @import("hoshi_gba");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        std.debug.print("Usage: hoshi_dump_frame <rom.gba> <output.rgb555> <key-mask>...\n", .{});
        return;
    }
    if (args.len < 4) return error.InvalidArguments;
    return dumpFrame(init, args[1], args[2], args[3..]);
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
