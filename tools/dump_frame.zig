// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Headless ROM runner: frame export, save dumps, test-suite logs, and traces.
const std = @import("std");
const gba = @import("hoshi_gba");

const usage =
    "Usage:\n" ++
    "  hoshi_dump_frame <rom.gba> <out.rgb555> <key-mask>...\n" ++
    "  hoshi_dump_frame --bios <bios.bin> <rom.gba> <out.rgb555> <key-mask>...\n" ++
    "  hoshi_dump_frame --probe <rom.gba> <frames>\n" ++
    "  hoshi_dump_frame --sram <rom.gba> <out.sav> <key-mask>...\n" ++
    "  hoshi_dump_frame --sram-debug <rom.gba> <out.sav> <log> <key-mask>...\n" ++
    "  hoshi_dump_frame --trace-pc <rom.gba> <key-mask>...\n" ++
    "  hoshi_dump_frame --trace-timer <rom.gba> <key-mask>...\n" ++
    "  hoshi_dump_frame --trace-sio <rom.gba> <key-mask>...\n" ++
    "  hoshi_dump_frame --trace-timing <steps> <rom.gba> <key-mask>...\n" ++
    "\n" ++
    "Prefix any mode with --cycle-model to run the experimental per-cycle timing\n" ++
    "path (Bus.use_fetch_unit). Measurements are only comparable within one model.\n" ++
    "Prefix any mode with --cheats <file> to load a decrypted GameShark code list.\n";

/// Debug-console and save-bus capture used by the test harnesses.
const Capture = struct {
    console: [1 << 20]u8 = undefined,
    console_len: usize = 0,
    save_log: [1 << 20]u8 = undefined,
    save_len: usize = 0,

    fn attach(self: *Capture, emu: *gba.Emulator) void {
        emu.bus.debug_context = self;
        emu.bus.debug_sink = consoleSink;
        emu.bus.save_context = self;
        emu.bus.save_sink = saveSink;
    }

    fn consoleSink(context: ?*anyopaque, text: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        const count = @min(self.console.len - self.console_len, text.len);
        @memcpy(self.console[self.console_len..][0..count], text[0..count]);
        self.console_len += count;
        if (count < text.len or self.console_len == self.console.len) return;
        self.console[self.console_len] = '\n';
        self.console_len += 1;
    }

    fn saveSink(context: ?*anyopaque, byte: u8) void {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        if (self.save_len == self.save_log.len) return;
        self.save_log[self.save_len] = byte;
        self.save_len += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and is(args[1], "--cycle-model")) {
        cycle_model = true;
        args = args[1..];
    }
    // The suite runners only take a core path, so the same switch is reachable
    // through the environment.
    if (init.environ_map.get("HOSHI_CYCLE_MODEL") != null) cycle_model = true;
    if (init.environ_map.get("HOSHI_CYCLE_CORE") != null) cycle_core = true;
    if (args.len > 2 and is(args[1], "--cheats")) {
        cheat_path = args[2];
        args = args[2..];
    }
    if (args.len == 1 or is(args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    if (is(args[1], "--bios")) {
        if (args.len < 5) return error.InvalidArguments;
        return dumpFrame(init, args[3], args[4], args[5..], args[2]);
    }
    if (is(args[1], "--probe")) {
        if (args.len != 4) return error.InvalidArguments;
        const frames = try std.fmt.parseInt(u32, args[3], 10);
        if (frames == 0) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        for (0..frames) |i| try runFrame(emu, i + 1);
        std.debug.print("completed {d} frame(s); guest pc=0x{x:0>8}; test results not evaluated\n", .{ frames, activePc(emu) });
        return;
    }
    if (is(args[1], "--sram")) {
        if (args.len < 4) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        try runKeyed(emu, args[4..]);
        try writeOut(init, args[3], emu.saveBytes());
        return;
    }
    if (is(args[1], "--sram-debug")) {
        if (args.len < 5) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        var capture: Capture = .{};
        capture.attach(emu);
        try runKeyed(emu, args[5..]);
        try writeOut(init, args[3], emu.saveBytes());
        try writeOut(init, args[4], capture.console[0..capture.console_len]);
        var path_buffer: [1024]u8 = undefined;
        const log_path = try std.fmt.bufPrint(&path_buffer, "{s}.log", .{args[4]});
        try writeOut(init, log_path, capture.save_log[0..capture.save_len]);
        return;
    }
    if (is(args[1], "--trace-pc")) {
        if (args.len < 3) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        for (args[3..], 1..) |input, number| {
            emu.setKeys(try std.fmt.parseInt(u10, input, 0));
            try runFrame(emu, number);
            const bios_if = emu.bus.read(u16, 0x0300_7ff8) catch 0xffff;
            std.debug.print("frame {d}: pc={x:0>8} cpsr={x:0>8} lr={x:0>8} sp={x:0>8} ie={x} if={x} ime={x} bios_if={x}\n", .{
                number,            activePc(emu),
                activeCpsr(emu),   activeLr(emu),
                activeSp(emu),     emu.bus.ie,
                emu.bus.irq_flags, emu.bus.ime,
                bios_if,
            });
        }
        return;
    }
    if (is(args[1], "--trace-sio")) {
        if (args.len < 3) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        emu.hook = traceSio;
        try runKeyed(emu, args[3..]);
        return;
    }
    if (is(args[1], "--trace-store-r0")) {
        if (args.len < 5) return error.InvalidArguments;
        store_r0_pc = try std.fmt.parseInt(u32, args[2], 0);
        const emu = try loadRom(init, args[3], null);
        emu.hook = traceStoreR0;
        try runKeyed(emu, args[4..]);
        return;
    }
    if (is(args[1], "--trace-timer")) {
        if (args.len < 3) return error.InvalidArguments;
        const emu = try loadRom(init, args[2], null);
        emu.hook = traceTimer;
        try runKeyed(emu, args[3..]);
        return;
    }
    if (is(args[1], "--trace-range")) {
        if (args.len < 6) return error.InvalidArguments;
        const emu = try loadRom(init, args[4], null);
        emu.cpu.trace_steps = 1_000_000_000;
        emu.cpu.trace_lo = try std.fmt.parseInt(u32, args[2], 0);
        emu.cpu.trace_hi = try std.fmt.parseInt(u32, args[3], 0);
        try runKeyed(emu, args[5..]);
        return;
    }
    if (is(args[1], "--trace-timing")) {
        if (args.len < 4) return error.InvalidArguments;
        const emu = try loadRom(init, args[3], null);
        emu.cpu.trace_steps = try std.fmt.parseInt(u32, args[2], 0);
        try runKeyed(emu, args[4..]);
        return;
    }
    if (args.len < 4) return error.InvalidArguments;
    return dumpFrame(init, args[1], args[2], args[3..], null);
}

fn is(argument: []const u8, flag: []const u8) bool {
    return std.mem.eql(u8, argument, flag);
}

fn writeOut(init: std.process.Init, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = data });
}

fn loadRom(init: std.process.Init, rom_path: []const u8, bios_path: ?[]const u8) !*gba.Emulator {
    const allocator = init.arena.allocator();
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, rom_path, allocator, .limited(gba.max_rom_size + 1));
    const emu = try allocator.create(gba.Emulator);
    try emu.init(rom);
    emu.bus.use_fetch_unit = cycle_model;
    if (cycle_core) emu.enableCycleCore();
    if (cheat_path) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(1 << 20));
        try emu.loadCheats(text);
    }
    if (bios_path) |path| {
        emu.bus.bios = try std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(0x4000 + 1));
    }
    return emu;
}

fn activePc(emu: *const gba.Emulator) u32 {
    return if (emu.use_cycle_core) emu.cycle_core.regs[15] else emu.cpu.regs[15];
}

fn activeCpsr(emu: *const gba.Emulator) u32 {
    return if (emu.use_cycle_core) emu.cycle_core.cpsr else emu.cpu.cpsr;
}

fn activeLr(emu: *const gba.Emulator) u32 {
    return if (emu.use_cycle_core) emu.cycle_core.regs[14] else emu.cpu.regs[14];
}

fn activeSp(emu: *const gba.Emulator) u32 {
    return if (emu.use_cycle_core) emu.cycle_core.regs[13] else emu.cpu.regs[13];
}

/// Step one frame at a time; each key-mask applies to one frame.
fn runKeyed(emu: *gba.Emulator, inputs: []const []const u8) !void {
    for (inputs, 1..) |input, number| {
        emu.setKeys(try std.fmt.parseInt(u10, input, 0));
        try runFrame(emu, number);
    }
}

fn runFrame(emu: *gba.Emulator, number: usize) !void {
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
    try runKeyed(emu, inputs);
    var bytes: [gba.screen_width * gba.screen_height * 2]u8 = undefined;
    for (emu.framebuffer(), 0..) |pixel, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], pixel, .little);
    try writeOut(init, output, &bytes);
}

var serial_trace: struct {
    cycle: u64 = 0,
    remaining: u32 = 0,
    measuring: bool = false,
} = .{};

fn traceSio(emu: *const gba.Emulator) void {
    const cycle = emu.total_cycles;
    const pc = emu.cpu.regs[15];
    const sio = &emu.bus.sio;
    const timer = emu.bus.timers.channels[0];
    const irq = emu.bus.irq_flags & 0x80 != 0;
    var measuring = serial_trace.measuring;
    if (sio.remaining > serial_trace.remaining) {
        measuring = timer.enabled();
        std.debug.print("serial start={d} pc={x:0>8} control={x:0>4} remaining={d}\n", .{ serial_trace.cycle, pc, sio.siocnt, sio.remaining });
    }
    if (serial_trace.remaining != 0 and sio.remaining == 0) {
        std.debug.print("serial completion={d} observed={d} pc={x:0>8} if={}\n", .{ serial_trace.cycle + serial_trace.remaining, cycle, pc, irq });
    }
    if (irq and pc == 0x18) std.debug.print("serial IRQ vector={d}\n", .{cycle});
    if (irq and !emu.cpu.isThumb() and emu.cpu.instruction == 0xef02_0000 and sio.remaining == 0 and cycle - serial_trace.cycle > 3) {
        std.debug.print("halt returns={d} pc={x:0>8} cost={d}\n", .{ cycle, pc, cycle - serial_trace.cycle });
    }
    if (measuring and !timer.enabled()) {
        std.debug.print("timer stopped by={d} pc={x:0>8} count={x}\n", .{ cycle, pc, timer.counter });
        measuring = false;
    }
    serial_trace = .{ .cycle = cycle, .remaining = sio.remaining, .measuring = measuring };
}

/// Set by --cycle-model: run the experimental per-cycle timing path.
var cycle_model = false;

/// Code list from --cheats, loaded into every emulator the tool creates.
var cheat_path: ?[]const u8 = null;

/// Run the cycle-stepped core instead of the aggregate CPU (HOSHI_CYCLE_CORE).
var cycle_core = false;

var store_r0_pc: u32 = 0;

/// Print R0 when the guest reaches a chosen instruction; suite measurements
/// store their loop counters this way, so the trace gives exact sums.
fn traceStoreR0(emu: *const gba.Emulator) void {
    if (emu.cpu.regs[15] != store_r0_pc) return;
    std.debug.print("store r0={d} pc={x:0>8} cyc={d}\n", .{ emu.cpu.regs[0], store_r0_pc, emu.total_cycles });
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
