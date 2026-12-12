// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");
const bus_mod = @import("../bus.zig");
const irq_mod = @import("../irq.zig");
const video_mod = @import("../video.zig");
const bios_mod = @import("../bios.zig");
const Bus = bus_mod.Bus;
const Core = @import("../cpu.zig").Core;
const arm_mod = @import("arm.zig");
const alu = @import("alu.zig");
const registers = @import("registers.zig");
const exception = @import("exception.zig");

test "a branch to the next halfword still refills the instruction pipeline" {
    // Both paths reach PC+2. Only the taken BNE discards the DMA bus sample.
    const rom = [_]u8{ 0xff, 0xd1, 0x08, 0x68, 0, 0, 0x34, 0x12 };
    for ([_]bool{ false, true }) |taken| {
        var bus: Bus = .{ .rom = &rom, .dma_bus_pending = true, .dma_bus = 0xdead_beef };
        var core = Core.init(&bus);
        registers.setThumb(&core, true);
        if (!taken) core.cpsr |= 1 << 30;
        core.regs[1] = 0x1000_0000;
        _ = try core.step();
        try std.testing.expectEqual(bus_mod.rom_base + 2, core.regs[15]);
        _ = try core.step();
        try std.testing.expectEqual(@as(u32, if (taken) 0x1234_1234 else 0xdead_beef), core.regs[0]);
    }
}

test "a taken ROM branch replaces the pending DMA sample on refill" {
    const rom = [_]u8{ 0, 0xe0, 0, 0, 0x08, 0x68, 0, 0, 0x34, 0x12 };
    var bus: Bus = .{ .rom = &rom, .dma_bus_pending = true, .dma_bus = 0xdead_beef };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    core.regs[1] = 0x1000_0000;
    _ = try core.step();
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_1234), core.regs[0]);
}

test "ROM ALU fetch leaves the DMA value for the next data access" {
    const rom = [_]u8{
        0x00, 0x00, 0xa0, 0xe1, // nop
        0x00, 0x00, 0x91, 0xe5, // ldr r0, [r1]
    };
    var bus: Bus = .{ .rom = &rom, .dma_bus_pending = true, .dma_bus = 0x1234_abcd };
    var core = Core.init(&bus);
    core.regs[1] = 0x1000_0000;
    _ = try core.step();
    try std.testing.expect(bus.dma_bus_pending);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_abcd), core.regs[0]);
    try std.testing.expect(!bus.dma_bus_pending);
}

test "taken Thumb BNE refills once and drops fallthrough prefetch" {
    const rom = [_]u8{ 0, 0xd1, 0, 0, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(bus.waitstates.seq(0x0800_0004, false) + 1, try core.step());
}

test "CP14 reads the ARM prefetch slot and MRC to PC transfers only NZCV" {
    const rom = [_]u8{
        0x10, 0x0e, 0x10, 0xee, // mrc p14, 0, r0, c0, c0, 0
        0x10, 0xfe, 0x11, 0xee, // mrc p14, 0, pc, c1, c0, 0
        0x10, 0x0e, 0x00, 0xee, // mcr p14, 0, r0, c0, c0, 0
        0x00, 0x00, 0xa0, 0x81, // prefetched NZCV = N
        0x00, 0x0e, 0x00, 0xee, // cdp p14
        0x10, 0x0f, 0x10, 0xee, // mrc p15
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xee00_0e10), core.regs[0]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x8000_001f), core.cpsr);
    try std.testing.expectEqual(bus_mod.rom_base + 8, core.regs[15]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xee00_0e10), core.regs[0]);
    _ = try core.step();
    for ([_]u32{ 16, 20 }) |offset| {
        core.regs[15] = bus_mod.rom_base + offset;
        _ = try core.step();
        try std.testing.expectEqual(Core.undefined_vector, core.regs[15]);
        try std.testing.expectEqual(bus_mod.rom_base + offset + 4, core.regs[14]);
    }
}

test "ARM SWP rotates the read and SWPB exchanges only the addressed byte" {
    const rom = [_]u8{ 0x90, 0x00, 0x01, 0xe1, 0x90, 0x20, 0x41, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 0x1122_3344;
    core.regs[1] = 0x0300_0001;
    try bus.write(u32, 0x0300_0000, 0xaabb_ccdd);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xddaa_bbcc), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0300_0000));
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x33), core.regs[2]);
    try std.testing.expectEqual(@as(u32, 0x1122_cc44), try bus.read(u32, 0x0300_0000));
}

test "DMA open bus expires after the first resumed load" {
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xe5, // ldr r0, [r1]
        0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
        0x00, 0x00, 0xa0, 0xe1,
        0x78, 0x56, 0x34, 0x12,
    };
    var bus: Bus = .{ .rom = &rom, .dma_bus_pending = true, .dma_bus = 0xdead_beef };
    var core = Core.init(&bus);
    core.regs[1] = 0x0000_4000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0xdead_beef), core.regs[0]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), core.regs[2]);
}

test "ARM branch refill pays the non-sequential ROM access just once" {
    const rom = [_]u8{ 0, 0, 0, 0xea, 0, 0, 0, 0, 0, 0, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    const target: u32 = 0x0800_0008;
    const n = bus.waitstates.nonseq(target, true);
    const seq = bus.waitstates.seq(target, true);
    try std.testing.expectEqual(3 + n + n + seq, try core.step());
    try std.testing.expectEqual(target, core.regs[15]);
    try std.testing.expectEqual(1 + seq, try core.step());
}

test "a taken branch discards prefetched fallthrough cycles" {
    const rom = [_]u8{ 0, 0xe0, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    bus.waitstates.adjust(0x4010);
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    core.sequential_fetch = true;
    core.fetch_overlap = 6;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0), core.fetch_overlap);
    try std.testing.expectEqual(1 + bus.waitstates.seq(0x0800_0004, false), try core.step());
}

test "ROM data waits for the last prefetch beat after a Thumb load" {
    const rom = [_]u8{ 0x08, 0x68, 0x13, 0x68, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    for ([_]u16{ 0x4000, 0x4010 }) |cnt| {
        bus.waitstates.adjust(cnt);
        var core = Core.init(&bus);
        registers.setThumb(&core, true);
        core.regs[1] = 0x0300_0000;
        core.regs[2] = 0x0800_0000;
        _ = try core.step();
        const penalty: u32 = if (cnt == 0x4010) 1 else 0;
        try std.testing.expectEqual(3 + bus.waitstates.nonseq(core.regs[2], true) + penalty, try core.step());
        try std.testing.expectEqual(@as(u32, 0x6813_6808), core.regs[3]);
        try std.testing.expectEqual(@as(u32, 0), core.fetch_overlap);
    }
}

test "Thumb prefetch keeps the remaining halfword after an internal load" {
    const rom = [_]u8{ 0x08, 0x68, 0xc0, 0x46, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    bus.waitstates.adjust(0x4010);
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    core.regs[1] = 0x0300_0000;
    _ = try core.step(); // ldr r0, [r1]
    try std.testing.expectEqual(@as(u32, 1), try core.step());
    try std.testing.expectEqual(@as(u32, 1), try core.step());
    try std.testing.expectEqual(@as(u32, 2), try core.step());
}

test "internal data access breaks ROM sequencing only without prefetch" {
    const rom = [_]u8{
        0x00, 0x00, 0x91, 0xe5, // ldr r0, [r1]
        0x00, 0x00, 0xa0, 0xe1, // nop
        0x00, 0x00, 0xa0, 0xe1, // nop
    };
    var bus: Bus = .{ .rom = &rom };
    for ([_]u16{ 0, 0x4000 }) |cnt| {
        bus.waitstates.adjust(cnt);
        var core = Core.init(&bus);
        core.regs[1] = 0x0300_0000;
        _ = try core.step();
        const next = if (cnt == 0) bus.waitstates.nonseq(0x0800_0004, true) else bus.waitstates.seq(0x0800_0004, true) - 2;
        try std.testing.expectEqual(next + 1, try core.step());
        try std.testing.expectEqual(bus.waitstates.seq(0x0800_0008, true) + 1, try core.step());
    }
}

test "ARM and Thumb register ROR distinguish zero and multiples of 32" {
    const cases = [_]struct { amount: u32, result: u32, carry: bool }{
        .{ .amount = 0, .result = 0x8000_0001, .carry = false },
        .{ .amount = 32, .result = 0x8000_0001, .carry = true },
        .{ .amount = 33, .result = 0xc000_0000, .carry = true },
        .{ .amount = 256, .result = 0x8000_0001, .carry = false },
    };
    const arm = [_]u8{ 0x71, 0x12, 0xb0, 0xe1 }; // movs r1, r1, ror r2
    const thumb = [_]u8{ 0xd1, 0x41 }; // rors r1, r2
    var bus: Bus = .{ .rom = &arm };
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        for (cases) |case| {
            var cpu = Core.init(&bus);
            registers.setThumb(&cpu, is_thumb);
            alu.setCarry(&cpu, false);
            cpu.cpsr |= 1 << 28;
            cpu.regs[1] = 0x8000_0001;
            cpu.regs[2] = case.amount;
            _ = try cpu.step();
            try std.testing.expectEqual(case.result, cpu.regs[1]);
            try std.testing.expectEqual(case.carry, (cpu.cpsr & (1 << 29) != 0));
            try std.testing.expect((cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0) and (cpu.cpsr & (1 << 28) != 0));
        }
    }
}

test "ARM and Thumb ADC and SBC distinguish carry from signed overflow" {
    const arm = [_]u8{ 0x01, 0x00, 0xb0, 0xe0, 0x01, 0x00, 0xd0, 0xe0 }; // adcs; sbcs r0, r0, r1
    const thumb = [_]u8{ 0x48, 0x41, 0x88, 0x41 }; // adcs; sbcs r0, r1
    var bus: Bus = .{ .rom = &arm };
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        var cpu = Core.init(&bus);
        registers.setThumb(&cpu, is_thumb);
        alu.setCarry(&cpu, true);
        cpu.regs[0] = 0x7fff_ffff;
        _ = try cpu.step();
        try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs[0]);
        try std.testing.expect((cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0) and !(cpu.cpsr & (1 << 29) != 0) and (cpu.cpsr & (1 << 28) != 0));
        _ = try cpu.step();
        try std.testing.expectEqual(@as(u32, 0x7fff_ffff), cpu.regs[0]);
        try std.testing.expect(!(cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0) and (cpu.cpsr & (1 << 29) != 0) and (cpu.cpsr & (1 << 28) != 0));
    }
}

test "ARM and Thumb odd-address halfword loads rotate or sign-extend" {
    // ldrh r0, [r1, r2]; ldrsh r3, [r1, r2]
    const arm = [_]u8{ 0xb2, 0x00, 0x91, 0xe1, 0xf2, 0x30, 0x91, 0xe1 };
    const thumb = [_]u8{ 0x88, 0x5a, 0x8b, 0x5e };
    const base = 0x0300_0000;
    var bus: Bus = .{ .rom = &arm };
    try bus.write(u16, base, 0x80a5);
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        var cpu = Core.init(&bus);
        registers.setThumb(&cpu, is_thumb);
        cpu.regs[1] = base;
        cpu.regs[2] = 1;
        _ = try cpu.step();
        _ = try cpu.step();
        try std.testing.expectEqual(@as(u32, 0xa500_0080), cpu.regs[0]);
        try std.testing.expectEqual(@as(u32, 0xffff_ff80), cpu.regs[3]);
    }
}

test "ARM mode switching preserves banked SP, LR, and SPSR" {
    var bus: Bus = .{ .rom = &.{} };
    var cpu = Core.init(&bus);
    cpu.regs[14] = 0x1234_5678;
    registers.switchMode(&cpu, 0x12);
    try std.testing.expectEqual(@as(u32, 0x0300_7fa0), cpu.regs[13]);
    cpu.regs[14] = 0xaaaa_bbbb;
    cpu.spsr = 0x6000_001f;
    registers.switchMode(&cpu, 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), cpu.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs[14]);
    registers.switchMode(&cpu, 0x12);
    try std.testing.expectEqual(@as(u32, 0xaaaa_bbbb), cpu.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x6000_001f), cpu.spsr);
}

test "ARM compare with Rd equal to PC restores SPSR without branching" {
    const rom = [_]u8{ 0x00, 0xf0, 0x5f, 0xe1 }; // CMP PC, R0 with Rd bits set.
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[8] = 32;
    registers.switchMode(&cpu, Core.fiq_mode);
    cpu.regs[8] = 64;
    cpu.spsr = 0x1f;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x1f), cpu.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 32), cpu.regs[8]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try std.testing.expect(!(cpu.cpsr & (1 << 30) != 0));
}

test "CpuSet copies and fills, CpuFastSet rounds to eight words" {
    var bus: Bus = .{ .rom = &.{} };
    var cycles: u32 = 0;
    var cpu = Core.init(&bus);
    registers.setThumb(&cpu, true);

    try bus.write(u16, 0x0200_0000, 0xbeef);
    try bus.write(u16, 0x0200_0002, 0xcafe);
    cpu.regs[0] = 0x0200_0000;
    cpu.regs[1] = 0x0200_0010;
    cpu.regs[2] = 2; // two halfwords, copy
    try exception.biosCopy(&cpu, false, &cycles);
    try std.testing.expectEqual(@as(u16, 0xbeef), try bus.read(u16, 0x0200_0010));
    try std.testing.expectEqual(@as(u16, 0xcafe), try bus.read(u16, 0x0200_0012));

    try bus.write(u16, 0x0200_0004, 0x5678);
    cpu.regs[0] = 0x0200_0004;
    cpu.regs[1] = 0x0200_0020;
    cpu.regs[2] = (1 << 24) | 1; // one halfword, fill
    try exception.biosCopy(&cpu, false, &cycles);
    try std.testing.expectEqual(@as(u16, 0x5678), try bus.read(u16, 0x0200_0020));

    // Bit 26 selects 32-bit units.
    try bus.write(u32, 0x0200_0030, 0x1122_3344);
    cpu.regs[0] = 0x0200_0030;
    cpu.regs[1] = 0x0200_0034;
    cpu.regs[2] = (1 << 26) | 1;
    try exception.biosCopy(&cpu, false, &cycles);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0200_0034));

    // A 16-bit set from an odd source reports the high byte of each halfword.
    try bus.write(u32, 0x0200_0050, 0xcafe_babe);
    cpu.regs[0] = 0x0200_0051;
    cpu.regs[1] = 0x0200_0060;
    cpu.regs[2] = 2;
    try exception.biosCopy(&cpu, false, &cycles);
    try std.testing.expectEqual(@as(u16, 0x00ba), try bus.read(u16, 0x0200_0060));
    try std.testing.expectEqual(@as(u16, 0x00ca), try bus.read(u16, 0x0200_0062));

    try bus.write(u32, 0x0200_0040, 0x1111_2222);
    cpu.regs[0] = 0x0200_0040;
    cpu.regs[1] = 0x0200_0080;
    cpu.regs[2] = 1; // rounds up to eight words
    try exception.biosCopy(&cpu, true, &cycles);
    try std.testing.expectEqual(@as(u32, 0x1111_2222), try bus.read(u32, 0x0200_0080));
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0084));

    cpu.regs[0] = 0x0200_0040;
    cpu.regs[1] = 0x0200_00a0;
    cpu.regs[2] = (1 << 24) | 1;
    try exception.biosCopy(&cpu, true, &cycles);
    for (0..8) |i| {
        try std.testing.expectEqual(@as(u32, 0x1111_2222), try bus.read(u32, 0x0200_00a0 + @as(u32, @intCast(i)) * 4));
    }
}

test "Thumb BX ignores the reserved high bit and preserves LR" {
    const rom = [_]u8{ 0x80, 0x47 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    registers.setThumb(&cpu, true);
    cpu.regs[0] = bus_mod.rom_base + 4;
    cpu.regs[14] = 0x1234;
    _ = try cpu.step();
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs[14]);
    try std.testing.expectEqual(@as(u32, @backingInt(Core.Mode.system)), cpu.cpsr);
}

test "a coprocessor instruction raises the undefined exception" {
    const rom = [_]u8{ 0x10, 0x0f, 0x10, 0xee }; // mrc p15, 0, r0, c0, c0, 0
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x1b), cpu.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[14]);
}

test "an ARMv5 doubleword store raises the undefined exception" {
    const rom = [_]u8{ 0xf0, 0x20, 0xcb, 0xe1 }; // strd r2, [r11], an ARMv5TE encoding
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x1b), cpu.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[14]);
}

test "ARM ADD wraps and sets flags followed by a conditional MOV" {
    // adds r0, r0, #1; movne r1, #1; moveq r1, #2
    const rom = [_]u8{ 1, 0, 0x90, 0xe2, 1, 0x10, 0xa0, 0x13, 2, 0x10, 0xa0, 0x03 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[0] = 0xffff_ffff;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expect((cpu.cpsr & (1 << 30) != 0) and (cpu.cpsr & (1 << 29) != 0) and !(cpu.cpsr & (1 << 28) != 0) and !(cpu.cpsr & (1 << 31) != 0));
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 2), cpu.regs[1]);
}

test "ARM BX enters Thumb and executes PUSH/POP/ADD" {
    // ARM: bx r0 (0xe12fff10)
    // Thumb at +4: push {r0, lr} (0xb501), adds r0, #5 (0x3005), pop {r1, pc} (0xbd02)
    const rom = [_]u8{
        0x10, 0xff, 0x2f, 0xe1,
        0x01, 0xb5, 0x05, 0x30,
        0x02, 0xbd,
    };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[0] = bus_mod.rom_base + 5;
    cpu.regs[14] = bus_mod.rom_base + 0x10;
    _ = try cpu.step();
    try std.testing.expect((cpu.cpsr & 0x20 != 0));
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    _ = try cpu.step(); // push {r0, lr}
    _ = try cpu.step(); // adds r0, #5
    try std.testing.expectEqual(bus_mod.rom_base + 10, cpu.regs[0]);
    _ = try cpu.step(); // pop {r1, pc}
    try std.testing.expectEqual(bus_mod.rom_base + 5, cpu.regs[1]);
    try std.testing.expectEqual(bus_mod.rom_base + 0x10, cpu.regs[15]);
}

test "Thumb BX returns to ARM and aligns the target" {
    // bx r0; padding; mov r2, #42 (ARM)
    const rom = [_]u8{ 0x00, 0x47, 0, 0, 0x2a, 0x20, 0xa0, 0xe3 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    registers.setThumb(&cpu, true);
    cpu.regs[0] = bus_mod.rom_base + 6;
    _ = try cpu.step();
    try std.testing.expect(!(cpu.cpsr & 0x20 != 0));
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 42), cpu.regs[2]);
}

test "ARM unaligned LDR rotates bytes and register shift reads PC+12" {
    // ldr r0, [r1] (0xe5910000); mov r2, r15, lsl r3 (0xe1a0231f)
    const rom = [_]u8{ 0x00, 0x00, 0x91, 0xe5, 0x1f, 0x23, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x0300_0000, 0x1122_3344);
    var cpu = Core.init(&bus);
    cpu.regs[1] = 0x0300_0001;
    cpu.regs[3] = 0;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x4411_2233), cpu.regs[0]);
    _ = try cpu.step();
    try std.testing.expectEqual(bus_mod.rom_base + 4 + 12, cpu.regs[2]);
}

test "ARM SMULL produces signed 64-bit product with flags" {
    // smulls r0, r1, r2, r3 (0xe0d1_0392)
    const rom = [_]u8{ 0x92, 0x03, 0xd1, 0xe0 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[2] = @bitCast(@as(i32, -0x1_0000));
    cpu.regs[3] = 0x2_0000;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expectEqual(@as(u32, 0xffff_fffe), cpu.regs[1]);
    try std.testing.expect((cpu.cpsr & (1 << 31) != 0) and !(cpu.cpsr & (1 << 30) != 0));
}

test "the next instruction sees the DMA latch instead of open bus" {
    const rom = [_]u8{ 0x08, 0x68, 0x08, 0x68, 0x00, 0x20, 0x00, 0x40 }; // ldr twice
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    registers.setThumb(&cpu, true);
    cpu.regs[1] = 0x1000_0000;
    bus.dma_bus = 0xdead_0000;
    bus.dma_bus_pending = true;

    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0xdead_0000), cpu.regs[0]);
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x4000_4000), cpu.regs[0]);
}

test "the instruction after LDM^ reads the OR of user and banked registers" {
    // ldm r1!, {r8, r9} ^ ; mla r2, r8, r9, r10 ; data
    const rom = [_]u8{
        0x00, 0x03, 0xf1, 0xe8, // ldmia r1!, {r8, r9}^
        0x98, 0xa9, 0x22, 0xe0, // mla r2, r8, r9, r10
        0x81, 0x24, 0, 0, // user r8 = 0x2481
        0x18, 0x42, 0, 0, // user r9 = 0x4218
    };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    registers.switchMode(&cpu, Core.fiq_mode);
    cpu.regs[1] = bus_mod.rom_base + 8;
    cpu.regs[8] = 0x1248;
    cpu.regs[9] = 0x8421;
    cpu.regs[10] = 0x0f;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0x2481), cpu.inactive_high[0]);
    _ = try cpu.step();
    try std.testing.expectEqual(
        @as(u32, 0x36c9 * 0xc639 + 0x0f),
        cpu.regs[2],
    );
    // The glitch is transient: the banked values come back untouched.
    try std.testing.expectEqual(@as(u32, 0x1248), cpu.regs[8]);
    try std.testing.expectEqual(@as(u32, 0x8421), cpu.regs[9]);
}

test "swap after LDM^ swaps through the glitched address and value" {
    // ldm r1, {r8, r9, r10} ^ ; swp r10, r9, [r8]
    const rom = [_]u8{
        0x00, 0x07, 0xf1, 0xe8, // ldmia r1, {r8, r9, r10}^
        0x99, 0xa0, 0x08, 0xe1, // swp r10, r9, [r8]
        0x04, 0, 0, 0, // user r8 = 4
        0x08, 0, 0, 0, // user r9 = 8
        0x0c, 0, 0, 0, // user r10 = 0x0c
    };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    try bus.write(u32, 0x0300_0000, 1);
    try bus.write(u32, 0x0300_0004, 2);
    registers.switchMode(&cpu, Core.fiq_mode);
    cpu.regs[1] = bus_mod.rom_base + 8;
    cpu.regs[8] = 0x0300_0000;
    cpu.regs[9] = 3;
    cpu.regs[10] = 0x0300_0000;
    _ = try cpu.step();
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 1), try bus.read(u32, 0x0300_0000));
    try std.testing.expectEqual(@as(u32, 3), try bus.read(u32, 0x0300_0004));
    try std.testing.expectEqual(@as(u32, 2), cpu.regs[10]);
}

test "swap with Rm equal to PC stores the pipeline value" {
    const rom = [_]u8{ 0x9f, 0x20, 0x0b, 0xe1 }; // swp r2, r15, [r11]
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[11] = 0x0300_0000;
    cpu.regs[15] = bus_mod.rom_base;
    _ = try cpu.step();
    try std.testing.expectEqual(bus_mod.rom_base + 8, try bus.read(u32, 0x0300_0000));
}

test "a long multiply with equal destinations keeps the high word" {
    const rom = [_]u8{ 0x90, 0x10, 0x81, 0xe0 }; // umull r1, r1, r0, r0
    var bus: Bus = .{ .rom = &rom };
    var cpu = Core.init(&bus);
    cpu.regs[0] = 3;
    _ = try cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
}

test "data processing, flags, and the internal cycle" {
    const rom = [_]u8{
        0x01, 0x00, 0xa0, 0xe3, // mov r0, #1
        0x02, 0x00, 0x80, 0xe2, // add r0, r0, #2
        0x03, 0x00, 0x50, 0xe3, // cmp r0, #3
        0x00, 0x00, 0xa0, 0x03, // moveq r0, #0
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0800_0000;
    _ = try core.step();
    _ = try core.step();
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expect(core.cpsr & (1 << 30) != 0); // Z
    // Each instruction is one fetch access plus one internal cycle.
    try std.testing.expectEqual(@as(u32, bus.waitstates.seq(0x0800_0008, true) + 1), cycles);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0), core.regs[0]);
}

test "the Mode 3 draw address" {
    const program = [_]u8{
        0x70, 0x00, 0xa0, 0xe3, // mov r0, #112
        0x48, 0x10, 0xa0, 0xe3, // mov r1, #72
        0x06, 0xb4, 0xa0, 0xe3, // mov r11, #0x06000000
        0x83, 0x44, 0xa0, 0xe1, // mov r4, r3, lsl #9
        0x83, 0x42, 0x44, 0xe0, // sub r4, r4, r3, lsl #5
        0x82, 0x40, 0x84, 0xe0, // add r4, r4, r2, lsl #1
        0x0b, 0x40, 0x84, 0xe0, // add r4, r4, r11
    };
    var bus: Bus = .{ .rom = &program };
    var core = Core.init(&bus);
    _ = try core.step();
    _ = try core.step();
    _ = try core.step();
    core.regs[2] = core.regs[0];
    core.regs[3] = core.regs[1];
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x9000), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x8700), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x87e0), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0600_87e0), core.regs[4]);
}

test "shifted register operands" {
    const program = [_]u8{
        0x03, 0x42, 0xa0, 0xe1, // mov r4, r3, lsl #4
        0x03, 0x52, 0x44, 0xe0, // sub r5, r4, r3, lsl #4
    };
    var bus: Bus = .{ .rom = &program };
    var core = Core.init(&bus);
    core.regs[3] = 0x48;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x480), core.regs[4]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0), core.regs[5]);
}

test "mov between registers" {
    const rom = [_]u8{ 0x0b, 0x40, 0xa0, 0xe1 }; // mov r4, r11
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[11] = 0x0600_0000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0600_0000), core.regs[4]);
}

test "cartridge handoff only delays a continuing prefetched burst" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    var cycles: u32 = 0;
    const rom = bus_mod.rom_base;
    core.cartHandoff(&cycles, rom - 8, rom + 8);
    bus.waitstates.adjust(0x4000);
    core.cartHandoff(&cycles, rom - 8, rom + 4);
    core.cartHandoff(&cycles, rom - 4, rom + 8);
    try std.testing.expectEqual(@as(u32, 0), cycles);
    core.cartHandoff(&cycles, rom - 8, rom + 8);
    try std.testing.expectEqual(@as(u32, 1), cycles);
    bus.waitstates.adjust(0x4010);
    core.cartHandoff(&cycles, rom - 4, rom + 8);
    try std.testing.expectEqual(@as(u32, 2), cycles);
}

test "LDM pc pays one ROM refill and resumes sequentially" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    try bus.write(u32, core.regs[15], 0xe8bd_8000); // ldmia sp!, {pc}
    try bus.write(u32, core.regs[13], bus_mod.rom_base);
    const refill = bus.waitstates.branch(bus_mod.rom_base, true);
    try std.testing.expectEqual(5 + refill, try core.step());
    try std.testing.expectEqual(bus_mod.rom_base, core.regs[15]);
    try std.testing.expectEqual(1 + bus.waitstates.seq(bus_mod.rom_base, true), try core.step());
}

test "ARM and Thumb LDM restart the burst on entering Game Pak ROM" {
    const rom = [_]u8{ 0x78, 0x56, 0x34, 0x12, 0xef, 0xcd, 0xab, 0x90 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x07ff_fffc, 0x1122_3344);
    for ([_]bool{ false, true }) |thumb| {
        var core = Core.init(&bus);
        registers.setThumb(&core, thumb);
        core.regs[15] = 0x0300_0000;
        core.regs[2] = 0x07ff_fffc;
        // ldmia r2!, {r3-r5}: OAM, first ROM word, sequential ROM word.
        try bus.write(u32, core.regs[15], if (thumb) 0xca38 else 0xe8b2_0038);
        const expected = 5 + bus.waitstates.nonseq(0x0800_0000, true) + bus.waitstates.seq(0x0800_0004, true);
        try std.testing.expectEqual(expected, try core.step());
        try std.testing.expectEqual(@as(u32, 0x0800_0008), core.regs[2]);
        try std.testing.expectEqual(@as(u32, 0x1122_3344), core.regs[3]);
        try std.testing.expectEqual(@as(u32, 0x1234_5678), core.regs[4]);
        try std.testing.expectEqual(@as(u32, 0x90ab_cdef), core.regs[5]);
    }
}

test "block transfers write and read back in order" {
    const program = [_]u8{
        0x03, 0x00, 0x2d, 0xe9, // stmfd sp!, {r0, r1}
        0x0f, 0x00, 0x00, 0xeb, // (placeholder, replaced below)
    };
    _ = program;
    var rom = [_]u8{
        0x03, 0x00, 0x2d, 0xe9, // stmfd sp!, {r0, r1}
        0x03, 0x00, 0xbd, 0xe8, // ldmfd sp!, {r0, r1}
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 0x1111_1111;
    core.regs[1] = 0x2222_2222;
    core.regs[13] = 0x0300_1000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0300_0ff8), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), try bus.read(u32, 0x0300_0ff8));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), try bus.read(u32, 0x0300_0ffc));
    core.regs[0] = 0;
    core.regs[1] = 0;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1111_1111), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x2222_2222), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x0300_1000), core.regs[13]);
}

test "multiply timing uses the original multiplier before writeback" {
    const rom = [_]u8{ 0x90, 0x01, 0x01, 0xe0 }; // mul r1, r0, r1
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 0;
    core.regs[1] = 0x1234_5678;
    try std.testing.expectEqual(bus.waitstates.nonseq(0x0800_0000, true) + 5, try core.step());
    try std.testing.expectEqual(@as(u32, 0), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 1), alu.multiplierCycles(0xffff_ff00, true));
    try std.testing.expectEqual(@as(u32, 4), alu.multiplierCycles(0xffff_ff00, false));
}

test "ARM LDR samples the timer before the data beat and load interlock" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    try bus.write(u32, core.regs[15], 0xe591_0000);
    bus.timers.writeControl(0, 0x80);
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 0x0080_0001), core.regs[0]);
    try std.testing.expectEqual(@as(u16, 3), bus.timers.channels[0].counter);
}

test "overlapping DMA waits for the resumed Thumb OAM load" {
    const rom = [_]u8{ 0x08, 0x88 }; // ldrh r0, [r1]
    var bus: Bus = .{ .rom = &rom, .code_thumb = true };
    bus.waitstates.adjust(0x4014);
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    core.regs[1] = 0x0700_0004;
    try bus.write(u32, core.regs[1], 0x0807_0605);
    try bus.write(u32, 0x0400_00bc, 0x0400_1000);
    try bus.write(u32, 0x0400_00c0, 0x0200_0000);
    try bus.write(u32, 0x0400_00c4, 0x8500_0001);
    _ = try bus.dma.runPendingWithCpu(&bus);
    _ = try core.step();
    try std.testing.expect(bus.dma.isPending(1));
    _ = try bus.dma.runPendingWithCpu(&bus);
    try std.testing.expectEqual(@as(u32, 0x0807_0605), try bus.read(u32, 0x0200_0000));
}

test "empty Thumb PUSH stores PC plus six at the decremented stack pointer" {
    const rom = [_]u8{ 0, 0xb4, 1, 0xbc }; // push {}; pop {r0}
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    const sp = core.regs[13];
    _ = try core.step();
    try std.testing.expectEqual(sp - 64, core.regs[13]);
    _ = try core.step();
    try std.testing.expectEqual(bus_mod.rom_base + 6, core.regs[0]);
}

test "Thumb LDRH samples TM0 before the data beat completes" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    try bus.write(u16, core.regs[15], 0x8808); // ldrh r0, [r1]
    bus.timers.writeControl(0, 0x80);
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 1), core.regs[0]);
    try std.testing.expectEqual(@as(u16, 3), bus.timers.channels[0].counter);
}

test "taken Thumb branch pays the ROM non-sequential wait once" {
    const rom = [_]u8{ 0, 0xe0, 0, 0, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    const n = bus.waitstates.nonseq(0x0800_0000, false);
    const seq = bus.waitstates.seq(0x0800_0004, false);
    try std.testing.expectEqual(3 + n + n + seq, try core.step());
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(1 + seq, try core.step());
}

test "IntrWait samples timer IRQs on consecutive IWRAM cycles" {
    var bus: Bus = .{ .rom = &.{}, .ie = 8, .ime = 1 };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 8;
    try bus.write(u32, core.regs[15], 0xef04_0000);
    bus.timers.writeReload(0, 0xfffe);
    bus.timers.writeControl(0, 0xc0);
    for (0..6) |_| {
        try std.testing.expectEqual(@as(u32, 1), try core.step());
        try std.testing.expectEqual(@as(u32, 0x0300_0000), core.regs[15]);
    }
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x0300_0004), core.regs[14]);
}

test "Thumb MUL interrupts ROM sequencing without prefetch" {
    const rom = [_]u8{ 0x48, 0x43, 0xc0, 0x46, 0xc0, 0x46 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    _ = try core.step();
    try std.testing.expectEqual(bus.waitstates.nonseq(0x0800_0002, false) + 1, try core.step());
    try std.testing.expectEqual(bus.waitstates.seq(0x0800_0004, false) + 1, try core.step());
}

test "Thumb multiply uses the old destination as multiplier" {
    const rom = [_]u8{ 0x48, 0x43 }; // mul r0, r1
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    core.regs[0] = 0x1234;
    core.regs[1] = 1;
    try std.testing.expectEqual(bus.waitstates.nonseq(0x0800_0000, false) + 3, try core.step());
}

test "ARM multiply breaks ROM sequencing unless prefetch keeps running" {
    const rom = [_]u8{
        0x90, 0x01, 0x04, 0xe0, // mul r4, r0, r1
        0x00, 0x00, 0xa0, 0xe1, // nop
        0x00, 0x00, 0xa0, 0xe1, // nop
    };
    var bus: Bus = .{ .rom = &rom };
    for ([_]u16{ 0, 0x4000 }) |cnt| {
        bus.waitstates.adjust(cnt);
        var core = Core.init(&bus);
        core.regs[1] = 0x1234;
        _ = try core.step();
        const seq = bus.waitstates.seq(0x0800_0004, true);
        const wait = if (cnt == 0) bus.waitstates.nonseq(0x0800_0004, true) else seq - 2;
        try std.testing.expectEqual(wait + 1, try core.step());
        try std.testing.expectEqual(seq + 1, try core.step());
    }
}

test "multiply and the multiplier cycles" {
    const rom = [_]u8{ 0x90, 0x01, 0x04, 0xe0 }; // mul r4, r0, r1
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 7;
    core.regs[1] = 6;
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 42), core.regs[4]);
    // The first fetch after the reset is non-sequential, then the internal cycle
    // and one multiplier cycle per significant byte of r1.
    try std.testing.expectEqual(@as(u32, bus.waitstates.nonseq(0x0800_0000, true) + 1 + 1), cycles);
}

test "thumb arithmetic and a conditional branch" {
    const rom = [_]u8{
        0x01, 0x20, // mov r0, #1
        0x02, 0x21, // mov r1, #2
        0x40, 0x18, // add r0, r0, r1
        0x03, 0x28, // cmp r0, #3
        0x00, 0xd0, // beq +0 (Thumb PC is instruction + 4)
        0x09, 0x22, // mov r2, #9 (skipped)
        0x08, 0x23, // mov r3, #8
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    core.regs[15] = 0x0800_0000;
    for (0..5) |_| _ = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0), core.regs[2]);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 8), core.regs[3]);
}

test "an interrupt vectors to 0x18 and banks the status" {
    var rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0800_0100;
    core.cpsr = 0x1f;
    bus.ime = 1;
    bus.ie = 0x1;
    bus.irq_flags = 0x1;
    // The first boundary arms the entry; the next one takes it.
    _ = try core.step();
    _ = try core.step();
    // Entry: vector, mode, I, T, SPSR, LR, and the banked stack.
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x12), core.cpsr & 0x1f);
    try std.testing.expect(core.cpsr & 0x80 != 0);
    try std.testing.expect(core.cpsr & 0x20 == 0);
    try std.testing.expectEqual(@as(u32, 0x1f), core.spsr);
    try std.testing.expectEqual(@as(u32, 0x0800_0108), core.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), core.banks[Core.Mode.user.bank()].sp);
    try std.testing.expectEqual(@as(u32, 0x0300_7fa0), core.regs[13]);
    // The dispatcher prologue records the acknowledged sources.
    try std.testing.expectEqual(@as(u16, 1), try bus.read(u16, 0x0300_7ff8));
}

test "an unimplemented supervisor call is reported" {
    const rom = [_]u8{ 0x00, 0x00, 0xff, 0xef }; // swi 0xff
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f;
    try std.testing.expectError(error.UnsupportedInstruction, core.step());
}

test "movs pc, lr returns from an interrupt" {
    // movs pc, lr at the interrupt vector slot.
    var rom = [_]u8{ 0x0e, 0xf0, 0xb0, 0xe1 }; // movs pc, lr
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[15] = 0x0800_0100;
    core.regs[13] = 0x0300_7000;
    core.cpsr = 0x1f;
    bus.ime = 1;
    bus.ie = 0x1;
    bus.irq_flags = 0x1;
    var entered = false;
    for (0..4) |_| {
        _ = try core.step();
        if (core.cpsr & 0x1f == 0x12) {
            entered = true;
            break;
        }
    }
    try std.testing.expect(entered);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.banks[Core.Mode.user.bank()].sp);
    // Return through the vector slot (the fetch ignores the address).
    core.regs[15] = 0x0800_0000;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1f), core.cpsr & 0x1f);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x0800_0108), core.regs[15]);
}

test "the division service returns to the instruction after the SWI" {
    const rom = [_]u8{ 0x00, 0x00, 0x06, 0xef }; // swi 6
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.regs[0] = 7;
    core.regs[1] = 2;
    const cycles = try core.step();
    try std.testing.expectEqual(@as(u32, 3), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 1), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    // The real SWI banks LR in SVC mode, so the caller's LR is untouched.
    try std.testing.expectEqual(@as(u32, 0), core.regs[14]);
    try std.testing.expect(cycles >= 4);
}

test "a timer sees the instruction's cycles in order" {
    const rom = [_]u8{ 0x00, 0x00, 0xa0, 0xe1 }; // mov r0, r0
    var bus: Bus = .{ .rom = &rom };
    // TM0 free-runs at the slowest prescaler through the data bus.
    try bus.write(u16, 0x0400_0100, 0);
    try bus.write(u16, 0x0400_0102, 0x0080);
    var core = Core.init(&bus);
    const cycles = try core.step();
    const counter = try bus.read(u16, 0x0400_0100);
    try std.testing.expect(counter == cycles or counter + 1 == cycles);
}

test "BIOS copies reject protected sources and zero-extend odd halfword reads" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    var cycles: u32 = 0;
    core.regs[1] = 0x0300_0040;
    core.regs[2] = 1;
    try bus.write(u32, core.regs[1], 0x1122_3344);
    try exception.biosCall(&core, 0x0b, &cycles);
    try exception.biosCall(&core, 0x0c, &cycles);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, core.regs[1]));
    try bus.write(u32, 0x0200_0000, 0xfe12_ab34);
    core.regs[0] = 0x0200_0001;
    core.regs[2] = 2;
    try exception.biosCall(&core, 0x0b, &cycles);
    try std.testing.expectEqual(@as(u32, 0x00fe_00ab), try bus.read(u32, core.regs[1]));
}

test "BIOS math charges the caller's instruction width on both refills" {
    const rom = [_]u8{ 0, 0, 8, 0xef, 8, 0xdf };
    var bus: Bus = .{ .rom = &rom };
    for ([_]bool{ false, true }) |thumb| {
        var core = Core.init(&bus);
        registers.setThumb(&core, thumb);
        if (thumb) core.regs[15] +%= 4;
        core.regs[0] = 81;
        const pc = core.regs[15];
        const n = bus.waitstates.nonseq(pc, !thumb);
        const expected = n + 46 + 2 * n + bus.waitstates.seq(pc, false) + bios_mod.sqrt(81).cycles;
        try std.testing.expectEqual(expected, try core.step());
        try std.testing.expectEqual(@as(u32, 9), core.regs[0]);
    }
}

test "CpuSet can write HALTCNT and restores BIOS access on exit" {
    var bus: Bus = .{ .rom = &.{}, .ie = 1 };
    var core = Core.init(&bus);
    core.regs[0] = 0x0300_0010;
    core.regs[1] = 0x0400_0300;
    core.regs[2] = 1;
    var cycles: u32 = 0;
    try exception.biosCall(&core, 0x0b, &cycles);
    try std.testing.expect(bus.halt_request);
    try std.testing.expect(!bus.in_bios_service);
    bus.halt_request = false;
    try bus.write(u16, core.regs[1], 0);
    try std.testing.expect(!bus.halt_request);
    bus.irq_flags = 1;
    try exception.biosCall(&core, 0x0b, &cycles);
    try std.testing.expect(!bus.halt_request);
    try std.testing.expectError(error.UnsupportedInstruction, exception.biosCall(&core, 0xff, &cycles));
    try std.testing.expect(!bus.in_bios_service);
}

test "CpuSet fills a halfword region" {
    var rom = [_]u8{ 0, 0, 0, 0 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    try bus.write(u16, 0x0200_0000, 0xbeef);
    core.regs[0] = 0x0200_0000; // source of the fill value
    core.regs[1] = 0x0200_0100; // destination
    core.regs[2] = 0x0100_0004; // fill, 16-bit, four units
    core.regs[14] = 0x0800_0100;
    var cycles: u32 = 0;
    try exception.biosCall(&core, 0x0b, &cycles);
    try std.testing.expectEqual(@as(u16, 0xbeef), try bus.read(u16, 0x0200_0104));
}

test "a PC-relative literal load sees PC plus eight" {
    var rom: [16]u8 = @splat(0);
    const program = [_]u32{
        0xe59f_0004, // ldr r0, [pc, #4]  -> 0x0800_000c
        0xe1a0_0000, // nop
        0xe1a0_0000, // nop
        0x1234_5678,
    };
    for (program, 0..) |word, i| std.mem.writeInt(u32, rom[i * 4 ..][0..4], word, .little);
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), core.regs[0]);
}

test "reading the ARM PC register sees PC plus eight" {
    const rom = [_]u8{
        0x0f, 0x00, 0xa0, 0xe1, // mov r0, pc
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0008), core.regs[0]);
}

test "the HLE dispatcher saves, calls the guest handler, and returns" {
    var rom: [0x200]u8 = @splat(0);
    // Thumb handler at 0x0800_0040: bx lr (0x4770).
    std.mem.writeInt(u16, rom[0x40..][0..2], 0x4770, .little);
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f | 0x20; // system + Thumb
    core.regs[15] = 0x0800_0100;
    core.regs[13] = 0x0300_7000;
    core.regs[14] = 0x0300_1234;
    core.regs[0] = 0x1111_1111;
    core.regs[1] = 0x2222_2222;
    core.regs[2] = 0x3333_3333;
    core.regs[3] = 0x4444_4444;
    core.regs[12] = 0x5555_5555;
    try bus.write(u32, 0x0300_7ffc, 0x0800_0041); // guest handler, Thumb
    bus.ime = 1;
    bus.ie = 1;
    bus.irq_flags = 1;
    core.tick(4); // One cycle remains before the interrupted Thumb fetch.
    _ = try core.step();
    _ = try core.step();
    const irq_spsr = core.spsr;
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    // Prologue: push the six registers, jump to the handler, LR = 0x138.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0300_7f88), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), try bus.read(u32, 0x0300_7f88));
    try std.testing.expectEqual(@as(u32, 0x5555_5555), try bus.read(u32, 0x0300_7f98));
    try std.testing.expectEqual(@as(u32, 0x0800_0106), try bus.read(u32, 0x0300_7f9c));
    try std.testing.expectEqual(@as(u32, 0x0800_0040), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x138), core.regs[14]);
    try std.testing.expect(core.cpsr & 0x20 != 0); // handler runs in Thumb
    // The handler returns with bx lr, which lands on the ARM epilogue.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x138), core.regs[15]);
    try std.testing.expect(core.cpsr & 0x20 == 0);
    // Epilogue: pop, restore the caller's status and banks, drop the request.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0102), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1f | 0x20), core.cpsr);
    try std.testing.expectEqual(@as(u32, 0x0300_7000), core.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x0300_1234), core.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x5555_5555), core.regs[12]);
    try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
    try std.testing.expectEqual(irq_spsr, @as(u32, 0x1f | 0x20));
}

test "VBlankIntrWait stays resident until the flag word reports the source" {
    const rom = [_]u8{ 0x05, 0xdf, 0x00, 0x47 }; // swi 5; nop
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f | 0x20;
    core.regs[15] = 0x0800_0000;
    core.regs[13] = 0x0300_7000;
    // The first call discards the pending VBlank bit and halts on the SWI.
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0000), core.regs[15]);
    try std.testing.expectEqual(@as(u16, 1), bus.ime);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0000), core.regs[15]);
    // The dispatcher records VBlank in the flag word; the SWI now returns.
    try bus.write(u16, 0x0300_7ff8, 1);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0002), core.regs[15]);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, 0x0300_7ff8));
}

test "Thumb bx pc skips veneer padding and enters ARM code" {
    const rom = [_]u8{ 0x78, 0x47, 0xfd, 0xe7, 0x2a, 0, 0xa0, 0xe3 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1f), core.cpsr);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 42), core.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), core.regs[13]);
}

test "IWRAM stores cost a data beat and a timer write does not tick twice" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    core.regs[3] = 0x0080_0000;
    try bus.write(u32, 0x0300_0000, 0xe581_3000); // str r3,[r1]
    try bus.write(u32, 0x0300_0004, 0xe1c1_20b0); // strh r2,[r1]
    try bus.write(u32, 0x0300_0008, 0xe1d1_00b0); // ldrh r0,[r1]
    try std.testing.expectEqual(@as(u32, 2), try core.step());
    try std.testing.expectEqual(@as(u32, 2), try core.step());
    try std.testing.expectEqual(@as(u16, 1), bus.timers.channels[0].counter);
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 2), core.regs[0]);
    try std.testing.expectEqual(@as(u16, 4), bus.timers.channels[0].counter);
}

test "timer IRQ counts its overflow edge even inside a multi-cycle wait" {
    var bus: Bus = .{ .rom = &.{}, .ime = 1, .ie = 8 };
    var core = Core.init(&bus);
    bus.timers.writeReload(0, 0xfffd);
    bus.timers.writeControl(0, 0xc0);
    core.tick(6); // Overflow on cycle three, four active cycles so far.
    try std.testing.expectEqual(@as(?u32, 1), core.irq_delay);
    core.tick(1);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
}

test "IME unmask waits for two instructions across code regions" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe1, 0, 0, 0xa0, 0xe1 };
    for ([_]u32{ 0x0300_0000, 0x0200_0000, bus_mod.rom_base }) |pc| {
        var bus: Bus = .{ .rom = &rom, .ie = 1, .irq_flags = 1 };
        var core = Core.init(&bus);
        core.regs[15] = pc;
        try bus.write(u16, 0x0400_0208, 1);
        _ = try core.step();
        _ = try core.step();
        try std.testing.expectEqual(pc + 8, core.regs[15]);
        _ = try core.step();
        try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
        try std.testing.expectEqual(pc + 12, core.regs[14]);
    }
}

test "IRQ propagation counts bus cycles and cancels when IF clears" {
    var bus: Bus = .{ .rom = &.{}, .ime = 1, .ie = 1, .irq_flags = 1 };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.tick(4);
    try std.testing.expectEqual(@as(?u32, 1), core.irq_delay);
    bus.irq_flags = 0;
    _ = try core.step();
    try std.testing.expectEqual(@as(?u32, null), core.irq_delay);
    bus.irq_flags = 1;
    core.tick(5);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x0300_0008), core.regs[14]);
}

test "DISPSTAT samples HBlank at the load beat without committing video edges" {
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, 0x0300_0000, 0xe1d1_00b0); // ldrh r0, [r1]
    for ([_]u32{ video_mod.hblank_status_cycle - 1, video_mod.hblank_status_cycle, video_mod.cycles_per_line - 1, video_mod.cycles_per_line }) |start| {
        var core = Core.init(&bus);
        core.regs[15] = 0x0300_0000;
        core.regs[1] = 0x0400_0004;
        bus.beginInstruction();
        bus.scheduler.now = start;
        const latched: u16 = if (start >= video_mod.hblank_status_cycle) 0x12 else 0x10;
        bus.dispstat = latched;
        _ = try core.step();
        const expected: u32 = if (start % video_mod.cycles_per_line >= video_mod.hblank_status_cycle) 0x12 else 0x10;
        try std.testing.expectEqual(expected, core.regs[0]);
        try std.testing.expectEqual(latched, bus.dispstat);
        try std.testing.expectEqual(@as(u16, 0), bus.irq_flags);
        try std.testing.expectEqual(latched, try bus.read(u16, 0x0400_0004));
    }
}

test "normal serial START stays asserted through divider startup and the bit clocks" {
    var bus: Bus = .{ .rom = &.{}, .data_cycle_paid = true };
    try bus.write(u16, 0x0400_0128, 0x4081);
    bus.tick(516);
    try std.testing.expect(try bus.read(u16, 0x0400_0128) & 0x80 != 0);
    try std.testing.expect(!bus.sio.takeIrq());
    bus.tick(1);
    try std.testing.expect(try bus.read(u16, 0x0400_0128) & 0x80 == 0);
    try std.testing.expect(bus.sio.takeIrq());
}

test "ROM Halt does not poll past HBlank when the fetch crosses the edge" {
    const rom = [_]u8{ 0x02, 0xdf };
    var bus: Bus = .{ .rom = &rom, .ie = irq_mod.hblank, .dispstat = 0x10 };
    var core = Core.init(&bus);
    registers.setThumb(&core, true);
    const fetch = 1 + bus.waitstates.nonseq(bus_mod.rom_base, false);
    bus.scheduler.now = video_mod.hblank_start - 1;
    try std.testing.expectEqual(fetch, try core.step());
    try std.testing.expectEqual(bus_mod.rom_base, core.regs[15]);
    bus.beginInstruction();
    bus.scheduler.now = video_mod.hblank_start + 1;
    try std.testing.expectEqual(1 + bus.waitstates.seq(bus_mod.rom_base, false) + 3, try core.step());
}

test "Halt polls stop at the serial and HBlank edges" {
    var bus: Bus = .{ .rom = &.{}, .ie = irq_mod.serial };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    try bus.write(u32, core.regs[15], 0xef02_0000);
    bus.sio.siocnt = 0x4083;
    bus.sio.remaining = 2;
    try std.testing.expectEqual(@as(u32, 2), try core.step());
    try std.testing.expect(bus.sio.takeIrq());
    bus.ie = irq_mod.hblank;
    bus.dispstat |= 0x10;
    bus.beginInstruction();
    bus.scheduler.now = video_mod.hblank_start - 3;
    try std.testing.expectEqual(@as(u32, 3), try core.step());
    try std.testing.expectEqual(@as(u32, 0x0300_0000), core.regs[15]);
}

test "prescaled timers share the clock phase across enable times" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[15] = 0x0300_0000;
    core.regs[1] = 0x0400_0100;
    core.regs[3] = 0x0081_0000;
    try bus.write(u32, core.regs[15], 0xe581_3000);
    try bus.write(u32, core.regs[15] + 4, 0xe581_3004);
    bus.scheduler.now = 56;
    _ = try core.step();
    _ = try core.step();
    core.tick(3);
    try std.testing.expectEqual(@as(u16, 0), bus.timers.channels[0].counter);
    core.tick(1);
    try std.testing.expectEqual(@as(u16, 1), bus.timers.channels[0].counter);
    try std.testing.expectEqual(@as(u16, 1), bus.timers.channels[1].counter);
}

test "ARM Halt waits for enabled IF independently of IME" {
    const rom = [_]u8{ 0, 0, 2, 0xef };
    var bus: Bus = .{ .rom = &rom, .ie = 1, .irq_flags = 2 };
    var core = Core.init(&bus);
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0000), core.regs[15]);
    bus.irq_flags |= 1;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
}

test "FIQ user-bank LDM exposes both banks for one instruction only" {
    const rom = [_]u8{
        0, 1, 0xd0, 0xe8, // ldmia r0, {r8}^
        8, 0x10, 0xa0, 0xe1, // mov r1, r8
        8, 0x20, 0xa0, 0xe1, // mov r2, r8
    };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    registers.switchMode(&core, Core.fiq_mode);
    core.regs[0] = 0x0300_0010;
    core.regs[8] = 0x40;
    try bus.write(u32, core.regs[0], 0x20);
    for (0..3) |_| _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x60), core.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x40), core.regs[2]);
    registers.switchMode(&core, 0x1f);
    try std.testing.expectEqual(@as(u32, 0x20), core.regs[8]);
}

test "FIQ exception return restores system high registers and preserves the FIQ bank" {
    var bus: Bus = .{ .rom = &.{} };
    var core = Core.init(&bus);
    core.regs[8] = 32;
    core.regs[12] = 7;
    registers.msr(&core, 0xe321_f011);
    core.regs[8] = 64;
    core.regs[12] = 9;
    core.regs[14] = 0x0800_0008;
    registers.msr(&core, 0xe361_f01f);
    try arm_mod.dataProcessing(&core, 0xe25e_f004); // subs pc, lr, #4
    try std.testing.expectEqual(@as(u32, 32), core.regs[8]);
    try std.testing.expectEqual(@as(u32, 7), core.regs[12]);
    try std.testing.expectEqual(@as(u32, 0x0800_0004), core.regs[15]);
    registers.msr(&core, 0xe321_f011);
    try std.testing.expectEqual(@as(u32, 64), core.regs[8]);
    try std.testing.expectEqual(@as(u32, 9), core.regs[12]);
}

test "msr cpsr_c switches mode" {
    const rom = [_]u8{ 0x00, 0xf0, 0x21, 0xe1 }; // msr cpsr_c, r0
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr = 0x1f;
    core.regs[0] = 0x0000_00d3;
    core.regs[13] = 0x0300_7f00;
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0000_00d3), core.cpsr);
    try std.testing.expectEqual(@as(u32, 0x0300_7fe0), core.regs[13]);
}

test "a libgba-style IRQ round trip restores the interrupted state" {
    var rom: [0x200]u8 = @splat(0);
    // Interrupted code at 0x0800_0040: mov r5, r5 (nop).
    std.mem.writeInt(u32, rom[0x40..][0..4], 0xE1A0_5005, .little);
    // Handler at 0x0800_0100: save the caller-saved set, switch IRQ -> System
    // and back, return through LR like libgba's dispatcher.
    const handler = [_]u32{
        0xE92D_400B, // stmfd sp!, {r0, r1, r3, lr}
        0xE14F_0000, // mrs r0, spsr
        0xE3A0_3000, // mov r3, #0
        0xE10F_0000, // mrs r0, cpsr
        0xE3C0_00DF, // bic r0, r0, #0xdf
        0xE380_001F, // orr r0, r0, #0x1f
        0xE121_F000, // msr cpsr_c, r0
        0xE52D_E004, // str lr, [sp, #-4]!
        0xE49D_E004, // ldr lr, [sp], #4
        0xE10F_0000, // mrs r0, cpsr
        0xE3C0_00DF, // bic r0, r0, #0xdf
        0xE380_0092, // orr r0, r0, #0x92
        0xE121_F000, // msr cpsr_c, r0
        0xE8BD_400B, // ldmfd sp!, {r0, r1, r3, lr}
        0xE12F_FF1E, // bx lr
    };
    for (handler, 0..) |word, i| std.mem.writeInt(u32, rom[0x100 + i * 4 ..][0..4], word, .little);

    var prng = std.Random.DefaultPrng.init(0x51ee_77aa);
    const random = prng.random();
    for (0..200) |_| {
        var bus: Bus = .{ .rom = &rom };
        var core = Core.init(&bus);
        try bus.write(u32, 0x0300_7ffc, 0x0800_0100); // ARM handler
        var regs: [16]u32 = undefined;
        for (0..16) |i| regs[i] = random.int(u32);
        regs[15] = 0x0800_0040;
        regs[13] = 0x0300_7e00;
        regs[14] = 0x0300_1234;
        const cpsr = 0x1f;
        core.regs = regs;
        core.cpsr = cpsr;
        core.sequential_fetch = false;
        bus.ime = 1;
        bus.ie = 1;
        bus.irq_flags = 1;
        _ = try core.step(); // arm the entry and run the nop
        _ = try core.step(); // enter the exception
        try std.testing.expectEqual(@as(u32, 0x18), core.regs[15]);
        bus.irq_flags = 0; // the handler acknowledges VBlank
        var returned = false;
        for (0..200) |_| {
            _ = try core.step();
            if (core.cpsr & 0x1f == 0x1f and core.regs[15] == 0x0800_0044) {
                returned = true;
                break;
            }
        }
        try std.testing.expect(returned);
        try std.testing.expectEqual(cpsr, core.cpsr);
        try std.testing.expectEqual(regs[13], core.regs[13]);
        try std.testing.expectEqual(regs[14], core.regs[14]);
        for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }) |i| {
            try std.testing.expectEqual(regs[i], core.regs[i]);
        }
    }
}

test "thumb BL uses the first half's PC plus four" {
    // The pair at 0x08022a5a encodes `bl 0x0802ac58`; moved to the start of a
    // ROM the same encoding must land 0x81fe bytes later.
    const rom = [_]u8{ 0x08, 0xf0, 0xfd, 0xf8 };
    var bus: Bus = .{ .rom = &rom };
    var core = Core.init(&bus);
    core.cpsr |= 0x20;
    _ = try core.step();
    _ = try core.step();
    try std.testing.expectEqual(@as(u32, 0x0800_81fe), core.regs[15]);
}
