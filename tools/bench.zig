// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const gba = @import("hoshi_gba");
const Case = enum { rom, timers, dma, mixer };

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len != 4) return error.InvalidArguments;
    const workload = std.meta.stringToEnum(Case, args[1]) orelse return error.InvalidArguments;
    const frames = try std.fmt.parseInt(u32, args[2], 10);
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], alloc, .limited(gba.max_rom_size));
    const emu = try alloc.create(gba.Emulator);
    try emu.init(rom);
    const bus = &emu.bus;
    switch (workload) {
        .rom => {},
        .timers => {
            bus.timers.writeReload(0, 0xfff0);
            bus.timers.writeControl(0, 0x80);
            for (1..4) |i| {
                bus.timers.writeReload(@intCast(i), 0xfff8);
                bus.timers.writeControl(@intCast(i), 0x84);
            }
        },
        .dma => {
            // DMA3: 32 words every HBlank, fixed source, reload destination.
            try bus.write(u32, 0x0200_0000, 0xdead_beef);
            try bus.write(u32, 0x0400_00d4, 0x0200_0000);
            try bus.write(u32, 0x0400_00d8, 0x0300_0000);
            try bus.write(u32, 0x0400_00dc, 0xa760_0020);
        },
        .mixer => {
            bus.sound.writeHalf(0x0400_0084, 0x0080);
            bus.sound.writeHalf(0x0400_0080, 0x1177);
            bus.sound.writeHalf(0x0400_0062, 0xf080);
            bus.sound.writeHalf(0x0400_0064, 0x8400);
        },
    }
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var samples: [2048]i16 = undefined;
    var audible = false;
    for (0..frames) |_| {
        try emu.runToVBlank();
        hash.update(std.mem.asBytes(emu.framebuffer()));
        const audio = samples[0..emu.readAudio(&samples)];
        for (audio) |v| audible = audible or v != 0;
        hash.update(std.mem.sliceAsBytes(audio));
        hash.update(std.mem.asBytes(&emu.cpu.regs));
        hash.update(std.mem.asBytes(&emu.cpu.cpsr));
        hash.update(std.mem.asBytes(&emu.total_cycles));
        for (&bus.timers.channels) |*ch| hash.update(std.mem.asBytes(&ch.counter));
        if (workload == .dma) hash.update(bus.iwram[0..128]);
    }
    if (workload == .mixer and !audible) return error.SilentMixer;
    if (workload == .dma and try bus.read(u32, 0x0300_007c) != 0xdead_beef) return error.MissingDma;
    std.debug.print("{x}\n", .{hash.finalResult()});
}
