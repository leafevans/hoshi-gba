// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Headless frame export for regression and reference comparisons.
const std = @import("std");
const gba = @import("hoshi_gba");

/// Completed mGBA debug-console lines, captured for test harnesses.
var debug_buffer: [1 << 20]u8 = undefined;
var debug_length: usize = 0;
var save_log: [1 << 20]u8 = undefined;
var save_log_length: usize = 0;

fn saveSink(_: ?*anyopaque, byte: u8) void {
    if (save_log_length == save_log.len) return;
    save_log[save_log_length] = byte;
    save_log_length += 1;
}

fn debugSink(_: ?*anyopaque, text: []const u8) void {
    const room = debug_buffer.len - debug_length;
    const count = @min(room, text.len);
    @memcpy(debug_buffer[debug_length..][0..count], text[0..count]);
    debug_length += count;
    if (count < text.len or debug_length == debug_buffer.len) return;
    debug_buffer[debug_length] = '\n';
    debug_length += 1;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        std.debug.print(
            \\Usage: hoshi_dump_frame <rom.gba> <output.rgb555> <key-mask>...
            \\       hoshi_dump_frame --probe <rom.gba> <frame-count>
            \\       hoshi_dump_frame --bios <gba_bios.bin> <rom.gba> <out.rgb555> <key-mask>...
            \\
        , .{});
        return;
    }
    if (std.mem.eql(u8, args[1], "--bios")) {
        // --bios <image> <rom> <output> <key-mask>...
        if (args.len < 5) return error.InvalidArguments;
        return dumpFrame(init, args[3], args[4], args[5..], args[2]);
    }
    if (std.mem.eql(u8, args[1], "--trace-timing")) {
        // --trace-timing <steps> <rom> <key-mask>...
        if (args.len < 4) return error.InvalidArguments;
        const emu = try loadRom(init, args[3], null);
        emu.cpu.trace_steps = try std.fmt.parseInt(u32, args[2], 0);
        for (args[4..], 1..) |input, number| {
            const keys = try std.fmt.parseInt(u10, input, 0);
            try runFrame(emu, number, keys);
        }
        return;
    }
    if (std.mem.eql(u8, args[1], "--sram-debug")) {
        // --sram-debug <rom> <sram-out> <debug-log> <key-mask>...
        if (args.len < 5) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        emu.bus.debug_sink = debugSink;
        emu.bus.save_sink = saveSink;
        for (args[5..], 1..) |input, number| {
            const keys = try std.fmt.parseInt(u10, input, 0);
            try runFrame(emu, number, keys);
        }
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = emu.saveBytes() });
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[4], .data = debug_buffer[0..debug_length] });
        var path_buffer: [1024]u8 = undefined;
        const log_path = try std.fmt.bufPrint(&path_buffer, "{s}.log", .{args[4]});
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = log_path, .data = save_log[0..save_log_length] });
        return;
    }
    if (std.mem.eql(u8, args[1], "--sram")) {
        if (args.len < 4) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        for (args[4..], 1..) |input, number| {
            const keys = try std.fmt.parseInt(u10, input, 0);
            try runFrame(emu, number, keys);
        }
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = emu.saveBytes() });
        return;
    }
    if (std.mem.eql(u8, args[1], "--trace-pc")) {
        if (args.len < 3) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        for (args[3..], 1..) |input, number| {
            emu.setKeys(try std.fmt.parseInt(u10, input, 0));
            emu.runToVBlank() catch |err| {
                std.debug.print("guest fault on frame {d}: {s}", .{ number, @errorName(err) });
                if (emu.fault) |fault| {
                    std.debug.print(" pc=0x{x:0>8}", .{fault.pc});
                    if (fault.instruction) |instruction| std.debug.print(" instruction=0x{x:0>8}", .{instruction});
                }
                std.debug.print("\n", .{});
                return err;
            };
            const bios_if = emu.bus.read(u16, 0x0300_7ff8) catch 0xffff;
            std.debug.print("frame {d}: pc={x:0>8} thumb={} mode={s} ie={x} if={x} ime={x} bios_if={x}\n", .{
                number,            emu.cpu.regs[15],
                emu.cpu.isThumb(), @tagName(emu.cpu.currentMode()),
                emu.bus.ie,        emu.bus.irq_flags,
                emu.bus.ime,       bios_if,
            });
        }
        return;
    }
    if (std.mem.eql(u8, args[1], "--trace-timer")) {
        if (args.len < 3) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        emu.hook = traceTimer;
        for (args[3..], 1..) |input, number| {
            emu.setKeys(try std.fmt.parseInt(u10, input, 0));
            emu.runToVBlank() catch |err| {
                std.debug.print("guest fault on frame {d}: {s}\n", .{ number, @errorName(err) });
                return err;
            };
        }
        return;
    }
    if (std.mem.eql(u8, args[1], "--probe")) {
        if (args.len != 4) return error.InvalidArguments;
        const frames = try std.fmt.parseInt(u32, args[3], 10);
        if (frames == 0) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        for (0..frames) |i| try runFrame(emu, i + 1, 0);
        std.debug.print("completed {d} frame(s); guest pc=0x{x:0>8}; test results not evaluated\n", .{ frames, emu.cpu.regs[15] });
        return;
    }
    if (args.len < 4) return error.InvalidArguments;
    return dumpFrame(init, args[1], args[2], args[3..], null);
}

fn loadRom(init: std.process.Init, rom_path: []const u8, bios_path: ?[]const u8) !*gba.Emulator {
    const allocator = init.arena.allocator();
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, rom_path, allocator, .limited(gba.max_rom_size + 1));
    const emu = try allocator.create(gba.Emulator);
    try emu.init(rom);
    if (bios_path) |path| {
        emu.bus.bios = try std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(0x4000 + 1));
    }
    return emu;
}

var last_control: u16 = 0;
var last_counter: u16 = 0;

fn traceTimer(emu: *const gba.Emulator) void {
    const ch = emu.bus.timers.channels[0];
    if (ch.control == last_control and ch.counter == last_counter) return;
    last_control = ch.control;
    last_counter = ch.counter;
    std.debug.print("cyc={d} pc={x:0>8} tm0={x}/{x} if={x} ie={x}\n", .{
        emu.total_cycles, emu.cpu.regs[15], ch.control, ch.counter, emu.bus.irq_flags, emu.bus.ie,
    });
}

fn runFrame(emu: *gba.Emulator, number: usize, keys: u10) !void {
    emu.setKeys(keys);
    emu.runToVBlank() catch |err| {
        std.debug.print("guest fault on frame {d}: {s}", .{ number, @errorName(err) });
        if (emu.fault) |fault| {
            std.debug.print(" pc=0x{x:0>8}", .{fault.pc});
            if (fault.instruction) |instruction| {
                std.debug.print(" instruction=0x{x:0>8}", .{instruction});
            }
        }
        std.debug.print("\n", .{});
        return err;
    };
}

fn dumpFrame(
    init: std.process.Init,
    rom_path: []const u8,
    output: []const u8,
    inputs: []const []const u8,
    bios_path: ?[]const u8,
) !void {
    const emu = try loadRom(init, rom_path, bios_path);
    for (inputs, 1..) |input, number| {
        try runFrame(emu, number, try std.fmt.parseInt(u10, input, 0));
    }
    var bytes: [gba.screen_width * gba.screen_height * 2]u8 = undefined;
    for (emu.framebuffer(), 0..) |pixel, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], pixel, .little);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output, .data = &bytes });
}
