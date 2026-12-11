// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! ARM7TDMI interpreter supporting ARM and Thumb instruction sets, banked modes,
//! and GBA hardware alignment/shifter edge cases.
const std = @import("std");
const arm_mul = @import("arm_mul.zig");
const bus_mod = @import("bus.zig");
const bios_mod = @import("bios.zig");
const irq_mod = @import("irq.zig");
const video_mod = @import("video.zig");
const Bus = bus_mod.Bus;

pub const Error = bus_mod.Error || error{UnsupportedInstruction};

/// BIOS flag word in IWRAM where acknowledged interrupt sources are recorded.
pub const bios_flag_word: u32 = 0x0300_7ff8;
/// Branch targets lose their low bit in Thumb state and their low two in ARM.
const pc_align_thumb: u32 = 0xffff_fffe;
const pc_align_arm: u32 = 0xffff_fffc;

pub const Mode = enum(u5) {
    user = 0x10,
    fiq = 0x11,
    irq = 0x12,
    supervisor = 0x13,
    abort = 0x17,
    undefined = 0x1b,
    system = 0x1f,

    fn bankIndex(self: Mode) ?usize {
        return switch (self) {
            .user, .system => 0,
            .fiq => 1,
            .irq => 2,
            .supervisor => 3,
            .abort => 4,
            .undefined => 5,
        };
    }

    fn fromBits(bits: u5) ?Mode {
        return switch (bits) {
            0x10 => .user,
            0x11 => .fiq,
            0x12 => .irq,
            0x13 => .supervisor,
            0x17 => .abort,
            0x1b => .undefined,
            0x1f => .system,
            else => null,
        };
    }
};

pub const Cpu = struct {
    regs: [16]u32 = @splat(0),
    cpsr: u32 = @backingInt(Mode.system),
    spsr: u32 = 0,
    banked_sp: [6]u32 = @splat(0),
    banked_lr: [6]u32 = @splat(0),
    banked_spsr: [6]u32 = @splat(0),
    banked_r8_r12_usr: [5]u32 = @splat(0),
    banked_r8_r12_fiq: [5]u32 = @splat(0),
    /// ARM7TDMI erratum: the instruction after an LDM^ (a user-bank load whose
    /// list has no PC) reads the OR of the user and current bank for the banked
    /// registers. The glitch lasts exactly one instruction.
    ldm_glitch_pending: bool = false,
    /// Active transient values while the glitched instruction executes.
    ldm_glitch: ?LdmGlitch = null,
    instruction: ?u32 = null,
    /// IRQ sources latched for the current BIOS handler invocation; the stub
    /// acknowledges them on return so a handler that never writes REG_IF
    /// cannot re-enter forever.
    bios_irq_ack: u16 = 0,
    /// Cycles the CPU keeps executing after an IRQ is raised before it enters
    /// the exception. The request is sampled at instruction boundaries, so a
    /// handler never preempts the instruction stream the instant a peripheral
    /// sets REG_IF.
    irq_latency: u32 = 0,
    irq_steps: u32 = 0,
    /// The current entry came from an IME unmask, which uses its own BIOS cost.
    irq_unmasked_entry: bool = false,
    irq_armed: bool = false,
    /// The BIOS halt loop keeps the SWI instruction resident; the entry-time
    /// flag discard happens once, not on every poll.
    intr_waiting: bool = false,
    /// True when the previous step retired no guest instruction (an interrupt
    /// entry or the BIOS stub), so a still-pending request is entered at once.
    step_was_busy: bool = false,
    /// Address of the instruction being executed; data accesses add the code
    /// region's timing penalty relative to that address.
    fetch_addr: u32 = 0,
    /// Multi-cycle instructions do not fetch ahead, so the next instruction
    /// fetch is non-sequential instead of sequential.
    next_fetch_nonseq: bool = false,
    /// Cycles the prefetcher covered during this instruction; subtracted from
    /// the instruction's total so a stall can also make an access cheaper.
    prefetch_credit: u32 = 0,
    /// The current instruction performs a load (set by its data access).
    current_load: bool = false,
    /// That load targeted the cartridge.
    current_load_rom: bool = false,
    /// The previous instruction performed a load from non-cartridge memory.
    previous_internal_load: bool = false,
    /// One cycle the next non-sequential fetch does not pay.
    next_fetch_discount: u32 = 0,
    /// A store follows a branch that refilled the pipeline.
    store_after_branch: bool = false,

    /// PC value the pipeline exposes while the instruction executes (current
    /// instruction plus the pipeline offset); the prefetcher tracks it.
    pipeline_pc: u32 = 0,
    /// Number of instructions to print timing details for (0 = off).
    trace_steps: u32 = 0,
    /// When set, only instructions in [trace_lo, trace_hi) are traced.
    trace_lo: u32 = 0,
    trace_hi: u32 = 0,

    const flag_n: u32 = 1 << 31;
    const flag_z: u32 = 1 << 30;
    const flag_c: u32 = 1 << 29;
    const flag_v: u32 = 1 << 28;
    const flag_i: u32 = 1 << 7;
    const flag_f: u32 = 1 << 6;
    const flag_t: u32 = 1 << 5;

    pub fn init() Cpu {
        var cpu: Cpu = .{};
        cpu.regs[13] = 0x0300_7f00;
        cpu.regs[15] = bus_mod.rom_base;
        cpu.banked_sp[0] = 0x0300_7f00;
        cpu.banked_sp[2] = 0x0300_7fa0; // IRQ SP
        cpu.banked_sp[3] = 0x0300_7fe0; // SVC SP
        return cpu;
    }

    pub inline fn isThumb(self: *const Cpu) bool {
        return self.cpsr & flag_t != 0;
    }

    pub inline fn flagN(self: *const Cpu) bool {
        return self.cpsr & flag_n != 0;
    }

    pub inline fn flagZ(self: *const Cpu) bool {
        return self.cpsr & flag_z != 0;
    }

    pub inline fn flagC(self: *const Cpu) bool {
        return self.cpsr & flag_c != 0;
    }

    pub inline fn flagV(self: *const Cpu) bool {
        return self.cpsr & flag_v != 0;
    }

    fn setFlag(self: *Cpu, mask: u32, on: bool) void {
        if (on) self.cpsr |= mask else self.cpsr &= ~mask;
    }

    pub fn currentMode(self: *const Cpu) Mode {
        return Mode.fromBits(@truncate(self.cpsr)) orelse .system;
    }

    pub fn setMode(self: *Cpu, new_mode: Mode) void {
        const old_mode = self.currentMode();
        if (old_mode == new_mode) return;
        const old_bank = old_mode.bankIndex() orelse 0;
        const new_bank = new_mode.bankIndex() orelse 0;

        if (old_mode == .fiq or new_mode == .fiq) {
            if (old_mode == .fiq) {
                self.banked_r8_r12_fiq = self.regs[8..13].*;
                self.regs[8..13].* = self.banked_r8_r12_usr;
            } else {
                self.banked_r8_r12_usr = self.regs[8..13].*;
                self.regs[8..13].* = self.banked_r8_r12_fiq;
            }
        }

        if (old_bank != new_bank) {
            self.banked_sp[old_bank] = self.regs[13];
            self.banked_lr[old_bank] = self.regs[14];
            self.banked_spsr[old_bank] = self.spsr;

            self.regs[13] = self.banked_sp[new_bank];
            self.regs[14] = self.banked_lr[new_bank];
            self.spsr = self.banked_spsr[new_bank];
        }

        self.cpsr = (self.cpsr & ~@as(u32, 0x1f)) | @backingInt(new_mode);
    }

    fn writeCpsr(self: *Cpu, value: u32) void {
        const mode_bits: u5 = @truncate(value);
        if (Mode.fromBits(mode_bits)) |m| {
            self.setMode(m);
        }
        self.cpsr = (value & ~@as(u32, 0x1f)) | (self.cpsr & 0x1f);
    }

    /// Banked registers the erratum reaches: FIQ keeps r8-r12 in its own bank,
    /// every other privileged mode banks only r13/r14.
    const first_fiq_banked = 8;
    const fiq_banked_count = 5;
    const register_sp = 13;
    const register_lr = 14;
    /// Index of the user/system bank in banked_sp and banked_lr.
    const user_bank_index = 0;

    /// Transient register values the LDM^ erratum exposes for one instruction.
    const LdmGlitch = struct {
        mode: Mode,
        count: usize = 0,
        indices: [fiq_banked_count]u4 = undefined,
        before: [fiq_banked_count]u32 = undefined,
        after: [fiq_banked_count]u32 = undefined,

        fn expose(self: *LdmGlitch, cpu: *Cpu, index: u4, user_value: u32) void {
            self.indices[self.count] = index;
            self.before[self.count] = cpu.regs[index];
            self.after[self.count] = cpu.regs[index] | user_value;
            cpu.regs[index] = self.after[self.count];
            self.count += 1;
        }
    };

    fn applyLdmGlitch(self: *Cpu) LdmGlitch {
        var glitch: LdmGlitch = .{ .mode = self.currentMode() };
        switch (glitch.mode) {
            .fiq => for (0..fiq_banked_count) |i| {
                glitch.expose(
                    self,
                    @intCast(first_fiq_banked + i),
                    self.banked_r8_r12_usr[i],
                );
            },
            .user, .system => {},
            else => {
                glitch.expose(self, register_sp, self.banked_sp[user_bank_index]);
                glitch.expose(self, register_lr, self.banked_lr[user_bank_index]);
            },
        }
        return glitch;
    }

    /// A register value from before the transient OR was applied.
    fn glitchFree(self: *const Cpu, index: u4) u32 {
        if (self.ldm_glitch) |glitch| {
            for (0..glitch.count) |i| {
                if (glitch.indices[i] == index) return glitch.before[i];
            }
        }
        return self.regs[index];
    }

    fn restoreLdmGlitch(self: *Cpu, glitch: LdmGlitch) void {
        // A mode change swapped the banks, so the transient values are gone.
        if (self.currentMode() != glitch.mode) return;
        for (0..glitch.count) |i| {
            const index = glitch.indices[i];
            // A value the instruction wrote stays; an untouched OR is transient.
            if (self.regs[index] == glitch.after[i]) self.regs[index] = glitch.before[i];
        }
    }

    /// Enter the undefined-instruction exception. ARM7TDMI vectors to 0x04 in
    /// ARM state with IRQ disabled, and LR holds the instruction after the
    /// faulting one: BLX and coprocessor accesses are undefined on ARMv4T.
    fn raiseUndefined(self: *Cpu) Error!u32 {
        const old_cpsr = self.cpsr;
        const return_addr = self.regs[15] +% (if (self.isThumb()) @as(u32, 2) else 4);
        self.setMode(.undefined);
        self.spsr = old_cpsr;
        self.regs[14] = return_addr;
        self.setFlag(flag_i, true);
        self.setFlag(flag_t, false);
        self.regs[15] = 0x0000_0004;
        return 2;
    }

    pub fn raiseIrq(self: *Cpu) void {
        const old_cpsr = self.cpsr;
        const return_addr = self.regs[15] +% 4;
        self.setMode(.irq);
        self.spsr = old_cpsr;
        self.regs[14] = return_addr;
        self.setFlag(flag_i, true);
        self.setFlag(flag_t, false);
        self.regs[15] = 0x0000_0018;
    }

    // Fallback delay for sources without a timestamp.
    const irq_entry_cycles: u32 = 5;
    /// A request that an IME write unmasked is sampled at instruction
    /// boundaries; hw-test's irq-delay case pins the resulting 92/112/120 cycles.
    const irq_unmask_steps: u32 = 2;
    /// Halt exit: BIOS halt loop unwinds through the BIOS return path.
    const halt_exit_cycles: u32 = 32;
    /// Halt entered from a BIOS service and woken by an already pending source.
    const halt_immediate_cycles: u32 = 45;
    /// Cycles the service still needs after a timer overflow wakes the CPU.
    const halt_timer_resume_cycles: u32 = 40;
    const bios_entry_cycles: u32 = 17;
    const bios_entry_cycles_unmasked: u32 = 16;
    // Six stack reads plus LDM setup/internal cycles, then a PC refill.
    const bios_exit_cycles: u32 = 8 + 3;
    /// Instructions the pipeline holds ahead of the one executing; read-only
    /// I/O reports that slot as open bus.
    const prefetch_thumb_bytes: u32 = 4;
    const prefetch_arm_bytes: u32 = 8;
    /// The service path rejoins the caller through a short stub; its last
    /// fetched word stays in the BIOS fetch stream.
    const bios_service_prefetch: u32 = 0xE3A0_2004;

    pub fn step(self: *Cpu, bus: *Bus) Error!u32 {
        bus.beginInstruction();
        bus.cpu_dma_sample = null;
        defer bus.dma_bus_pending = false;
        bus.timer_phase = 0;
        self.prefetch_credit = 0;
        const pending = if ((self.cpsr & flag_i) == 0 and (bus.ime & 1) != 0) bus.ie & bus.irq_flags else 0;
        var deferred = false;
        var timers: u4 = @truncate(pending >> 3);
        while (timers != 0) {
            const index = @ctz(timers);
            const at = bus.timer_irq_at[index];
            if (at != 0) {
                if (bus.now >= at) {
                    bus.timer_irq_at[index] = 0;
                    return self.enterIrq(bus);
                }
                deferred = true;
            }
            timers &= timers - 1;
        }
        if (pending == 0) {
            self.irq_latency = 0;
            self.irq_steps = 0;
            self.irq_armed = false;
            bus.ime_unmasked = false;
        } else if (!deferred) {
            if (self.irq_armed and self.irq_latency == 0 and self.irq_steps == 0) {
                self.irq_armed = false;
                return self.enterIrq(bus);
            }
            if (!self.irq_armed) {
                self.irq_armed = true;
                if (bus.ime_unmasked) {
                    self.irq_steps = irq_unmask_steps;
                    self.irq_latency = 0;
                } else {
                    self.irq_steps = 0;
                    // A request still pending when the previous step retired no
                    // guest instruction (the BIOS handler tail) is entered at once;
                    // a request raised by a retiring instruction drains the pipeline.
                    self.irq_latency = if (self.step_was_busy) 0 else irq_entry_cycles;
                }
            }
        }
        const cycles = try self.stepInstruction(bus);
        if (self.irq_latency > 0) self.irq_latency -|= cycles;
        if (self.irq_steps > 0) self.irq_steps -= 1;
        return cycles;
    }

    /// Enter the emulated BIOS interrupt dispatcher.
    fn enterIrq(self: *Cpu, bus: *Bus) Error!u32 {
        self.instruction = null;
        // An interrupt between the load and the next instruction drops the glitch.
        self.ldm_glitch_pending = false;
        // The BIOS IRQ handler records the acknowledged sources in 0x03007FF8,
        // which is what IntrWait polls after the guest handler clears REG_IF.
        self.bios_irq_ack = bus.ie & bus.irq_flags;
        bus.irq_guest_ack = 0;
        const bios_if = try bus.read(u16, bios_flag_word);
        try bus.write(u16, bios_flag_word, bios_if | self.bios_irq_ack);
        self.raiseIrq();
        self.step_was_busy = true;
        self.irq_unmasked_entry = bus.ime_unmasked;
        bus.ime_unmasked = false;
        return 3;
    }

    fn stepInstruction(self: *Cpu, bus: *Bus) Error!u32 {
        const pc = self.regs[15];
        if (!self.isThumb() and (pc == 0x0000_0018 or pc == 0x0000_0020)) {
            self.instruction = null;
            self.step_was_busy = true;
            return try self.stepBiosIrqStub(bus, pc);
        }
        self.instruction = null;
        self.step_was_busy = false;
        self.fetch_addr = pc;
        self.previous_internal_load = self.current_load and !self.current_load_rom;
        self.current_load = false;
        self.current_load_rom = false;
        bus.code_addr = pc;
        bus.code_thumb = self.isThumb();
        if (self.isThumb()) {
            self.pipeline_pc = pc +% 4;
            const half = try bus.read(u16, pc);
            self.instruction = half;
            // The pipeline holds the instruction two slots ahead, which is what
            // read-only I/O reports as open bus.
            bus.prefetch_word = bus.read(u16, pc +% prefetch_thumb_bytes) catch @truncate(bus.prefetch_word);
            bus.open_bus = @truncate(bus.prefetch_word);
            var fetch = self.fetchWait(bus, pc, false);
            // After an internal load, the prefetch buffer serves the next ALU
            // instruction in the slow slots, so its fetch costs one cycle less.
            if (self.previous_internal_load and slowSequentialSlot(bus) and !thumbUsesMemory(half)) fetch -|= 1;
            if (bus.use_fetch_unit) {
                // Take the fetch cycles through the instruction clock instead of
                // the timer-phase shortcut.
                bus.tick(fetch);
            } else {
                bus.timer_phase = fetch;
            }
            bus.in_execution = true;
            const cycles = try thumb_table[half >> 6](self, bus, half);
            bus.in_execution = false;
            return self.finish(bus, pc, half, fetch, cycles);
        }
        self.pipeline_pc = pc +% 8;
        const word = try bus.read(u32, pc);
        bus.prefetch_word = bus.read(u32, pc +% prefetch_arm_bytes) catch bus.prefetch_word;
        bus.open_bus = @truncate(bus.prefetch_word);
        self.instruction = word;
        const fetch = self.fetchWait(bus, pc, true);
        if (bus.use_fetch_unit) {
            bus.tick(fetch);
        } else {
            bus.timer_phase = fetch;
        }
        if (!self.condition(@truncate(word >> 28))) {
            self.regs[15] = pc +% 4;
            return 1 + fetch;
        }
        bus.in_execution = true;
        defer bus.in_execution = false;
        const idx = (((word >> 20) & 0xff) << 4) | ((word >> 4) & 0xf);
        const glitched = self.ldm_glitch_pending;
        self.ldm_glitch_pending = false;
        if (glitched) {
            self.ldm_glitch = self.applyLdmGlitch();
            const cycles = try arm_table[idx](self, bus, word);
            self.restoreLdmGlitch(self.ldm_glitch.?);
            self.ldm_glitch = null;
            return self.finish(bus, pc, word, fetch, cycles);
        }
        const cycles = try arm_table[idx](self, bus, word);
        return self.finish(bus, pc, word, fetch, cycles);
    }

    /// Apply the prefetch credit and trace the final accounting.
    fn finish(self: *Cpu, bus: *Bus, pc: u32, opcode: u32, fetch: u32, cycles: u32) u32 {
        const credit = if (bus.use_fetch_unit) 0 else self.prefetch_credit;
        self.prefetch_credit = 0;
        const total = (cycles + fetch) -| credit;
        if (self.trace_steps > 0 and (self.trace_lo == 0 or (pc >= self.trace_lo and pc < self.trace_hi))) {
            self.trace_steps -= 1;
            std.debug.print("T pc={x:0>8} op={x:0>8} fetch={d} body={d} credit={d} total={d}\n", .{ pc, opcode, fetch, cycles, credit, total });
        }
        return total;
    }

    fn fetchWait(self: *Cpu, bus: *Bus, pc: u32, wide: bool) u32 {
        if (bus.use_fetch_unit and bus.waitstates.prefetch and !isCartridgeRom(pc)) {
            bus.cart_burst = false;
            bus.fetch_unit.step(if (wide) 2 else 1, bus);
        }
        if (bus.use_fetch_unit and bus.waitstates.prefetch and isCartridgeRom(pc)) {
            const unit = &bus.fetch_unit;
            const window: u8 = @truncate(pc >> 25);
            const sequential = bus.cart_burst and bus.cart_burst_window == window and !self.next_fetch_nonseq;
            self.next_fetch_nonseq = false;
            bus.cart_burst = true;
            bus.cart_burst_window = window;
            if (unit.hit(pc, true)) {
                unit.step(1, bus);
                const blocked = unit.read(bus);
                // Ares advances one cycle before popping a buffered word; a Thumb
                // halfword read costs no extra step.
                return if (wide) blocked + 1 + unit.read(bus) else blocked;
            }
            if (unit.wait == 1) unit.step(1, bus);
            const size: u32 = if (wide) 4 else 2;
            const next = (pc +% size) & ~@as(u32, 1);
            unit.sync(pc, size, bus.waitstates.seq(next, false));
            // The cartridge keeps streaming until another bus access or a
            // branch ends the burst; only the first access pays non-sequential.
            return if (sequential)
                bus.waitstates.seq(pc, wide)
            else if (wide)
                // Ares streams a word start as a non-sequential access followed
                // by a sequential one, without the extra base cycle.
                bus.waitstates.nonseq(pc, false) + bus.waitstates.seq(pc, false)
            else
                bus.waitstates.nonseq(pc, false) -| 2;
        }
        if (self.next_fetch_nonseq) {
            self.next_fetch_nonseq = false;
            const discount = self.next_fetch_discount;
            self.next_fetch_discount = 0;
            return bus.waitstates.nonseq(pc, wide) -| discount;
        }
        return bus.waitstates.seq(pc, wide);
    }

    /// Let the cartridge prefetch cover part of a wait: while the CPU is busy the
    /// cartridge fetches ahead, so the effective wait can be shorter than the
    /// region's timing. The saving is credited against the instruction total.
    fn creditPrefetch(self: *Cpu, bus: *Bus, raw: i32) u32 {
        if (bus.use_fetch_unit and bus.waitstates.prefetch and isCartridgeRom(self.fetch_addr)) return 0;
        if (!bus.waitstates.prefetch or !isCartridgeRom(self.fetch_addr)) return 0;
        const adjusted = bus.prefetch.stallData(
            self.pipeline_pc,
            raw,
            bus.waitstates.seq(self.fetch_addr, false),
            bus.waitstates.nonseq(self.fetch_addr, false),
        );
        if (adjusted >= raw) return 0;
        const saving: u32 = @intCast(raw - adjusted);
        self.prefetch_credit +|= saving;
        return saving;
    }

    /// Extra cycles a data access costs on top of the instruction's base timing:
    /// the target region's non-sequential wait plus the code region's
    /// non-sequential/sequential difference.
    fn dataWait(self: *Cpu, bus: *Bus, address: u32, wide: bool) u32 {
        return self.accessWait(bus, address, wide, false);
    }

    /// Stores use one internal cycle; loads use two.
    fn storeWait(self: *Cpu, bus: *Bus, address: u32, wide: bool) u32 {
        return self.accessWait(bus, address, wide, true);
    }

    fn accessWait(self: *Cpu, bus: *Bus, address: u32, wide: bool, write: bool) u32 {
        const wait = bus.waitstates.data(self.fetch_addr, address, wide);
        // ares: a cartridge data access drops the buffer, while any other
        // region hands its access cycles to the prefetcher.
        if (bus.use_fetch_unit and bus.waitstates.prefetch) {
            bus.cart_burst = false;
            if (address >= bus_mod.rom_base) {
                bus.fetch_unit.reset();
            } else {
                bus.fetch_unit.step(if (wide) 2 else 1, bus);
            }
        }
        // A cartridge access keeps the bus busy, so it does not benefit from
        // the cartridge's own prefetching; other targets do. The stalled wait
        // counts the internal cycles plus the target region's first access.
        if (!write) {
            self.current_load = true;
            self.current_load_rom = address >= bus_mod.rom_base;
        } else if (self.store_after_branch and self.isThumb() and slowSequentialSlot(bus)) {
            self.prefetch_credit +|= 1;
        }
        self.store_after_branch = false;
        if (address >= bus_mod.rom_base) {
            // A ROM load straight after an internal load pays one more cycle in
            // the 16-bit slow-prefetch slots.
            if (!write and self.isThumb() and self.previous_internal_load and slowSequentialSlot(bus)) return wait + 1;
            return wait;
        }
        const raw = bus.waitstates.nonseq(address, wide) + @as(u32, if (write) 1 else 2);
        const saving = self.creditPrefetch(bus, @intCast(raw));
        // The 16-bit fetch leaves one less cycle for the cartridge to cover a
        // load in the slots that shorten the sequential time.
        if (!write and saving > 0 and self.isThumb() and slowSequentialSlot(bus)) self.prefetch_credit -|= 1;
        return wait;
    }

    /// True in the WAITCNT slots that shorten the cartridge's sequential time
    /// (WS0 seq = 1), where the prefetch buffer covers fewer multiply cycles.
    fn slowSequentialSlot(bus: *const Bus) bool {
        return bus.waitstates.prefetch and (bus.waitstates.raw & 0x10) != 0;
    }

    /// Thumb instructions that perform a data access (load literal, load/store
    /// register or immediate, SP-relative, multiple).
    fn thumbUsesMemory(op: u16) bool {
        if (op >> 12 == 4) return op & 0x0800 != 0; // load literal
        return switch (op >> 12) {
            0x5, 0x6, 0x7, 0x8, 0x9, 0xc => true,
            else => false,
        };
    }

    fn isCartridgeRom(address: u32) bool {
        return address >> 24 >= 0x08 and address >> 24 <= 0x0d;
    }

    /// Refill cost of a branch to `target`.
    fn branchWait(self: *Cpu, bus: *Bus, target: u32, wide: bool) u32 {
        self.store_after_branch = true;
        return bus.waitstates.branch(target, wide);
    }

    /// Extra cycles for an LDM/STM burst: each unit pays its region's timing,
    /// a load also pays one cycle for the non-sequential start.
    fn burstWait(self: *Cpu, bus: *Bus, address: u32, count: u32, store: bool) u32 {
        if (count == 0) return 0;
        const waits = bus.waitstates;
        // Each unit pays its own region's timing; crossing into another region
        // restarts the non-sequential access.
        var total = waits.nonseq(address, true);
        var previous = address >> 24;
        var i: u32 = 1;
        while (i < count) : (i += 1) {
            const next = address +% i * 4;
            const region = next >> 24;
            if (region == previous) {
                total += waits.seq(next, true);
            } else {
                total += waits.nonseq(next, true);
                previous = region;
            }
        }
        // A load pays one cycle for the non-sequential start; a store streams
        // immediately.
        if (!store) total += 1;
        // A burst that reaches the cartridge keeps the bus busy, so the
        // prefetcher cannot cover any of it. The boundary adds one cycle in the
        // slot that matches the number of units left in the previous region.
        const end = address +% count * 4;
        if (address < bus_mod.rom_base and end == bus_mod.rom_base and self.isThumb()) {
            if (bus.waitstates.prefetch) {
                self.prefetch_credit +|= if (bus.waitstates.raw & 0x04 != 0) 3 else 4;
            }
            return total;
        }
        if (address < bus_mod.rom_base and end > bus_mod.rom_base) {
            if (bus.waitstates.prefetch and end > bus_mod.rom_base + 4) {
                const odd = ((bus_mod.rom_base - address) >> 2 & 1) == 1;
                const slow = (bus.waitstates.raw & 0x10) != 0;
                if (odd == slow) total += 1;
            }
            return total;
        }
        if (address >= bus_mod.rom_base) return total;
        // The stalled wait also covers each unit's internal cycle. In the slow
        // sequential slots the buffer saturates quickly: it covers the first
        // few sequential units and no more.
        const raw: i32 = @intCast(total + (count - 1));
        const bit2 = bus.waitstates.raw & 0x04 != 0;
        if (slowSequentialSlot(bus)) {
            // The non-sequential slot leaves one less covered cycle.
            const credit: u32 = @intCast(@min(raw + 4, 6));
            self.prefetch_credit +|= if (bit2) credit -| 1 else credit;
        } else {
            _ = self.creditPrefetch(bus, raw);
            // Short bursts cover one more cycle; a six-register load covers one
            // less than the stall formula assumes.
            if (bus.waitstates.prefetch) {
                if (count <= 2) {
                    self.prefetch_credit +|= 1;
                } else if (!store and count >= 6) {
                    self.prefetch_credit -|= 1;
                }
            }
        }
        return total;
    }

    /// BIOS IntrWait/VBlankIntrWait. The handler acknowledges sources by setting
    /// bits in the BIOS flag word at 0x0300_7FF8; the call only returns once the
    /// requested bits appear there. While waiting, the CPU is in the BIOS halt
    /// loop, which re-enables IME before testing the flags (hle-bios.s).
    fn biosIntrWait(self: *Cpu, bus: *Bus, discard: bool, mask: u16, insn_size: u32) Error!u32 {
        var flag = try bus.read(u16, bios_flag_word);
        if (!self.intr_waiting) {
            if (discard) {
                flag &= ~mask;
                try bus.write(u16, bios_flag_word, flag);
            }
            self.intr_waiting = true;
        }
        bus.ime = 1;
        // No acknowledged source yet: stay halted. The instruction re-executes
        // after the interrupt entry that acknowledges the request.
        if (flag & mask == 0) return 3;
        self.intr_waiting = false;
        try bus.write(u16, bios_flag_word, flag & ~mask);
        self.regs[15] +%= insn_size;
        return 3;
    }

    /// BIOS CpuSet: copy or fill control[0..20] units, 16- or 32-bit.
    fn biosCpuSet(self: *Cpu, bus: *Bus) Error!u32 {
        // The service refuses a source below EWRAM (BIOS and unmapped space)
        // and returns without touching the destination.
        if (self.regs[0] < 0x0200_0000) return 0;
        const control = self.regs[2];
        const count: u32 = control & 0x1f_ffff;
        // Control bit 26 selects 32-bit units; bit 24 selects fill.
        const word = control & (1 << 26) != 0;
        const fill = control & (1 << 24) != 0;
        var src = self.regs[0];
        var dst = self.regs[1];
        if (count == 0) return 0;
        const fill_value: u32 = if (!fill) 0 else if (word)
            try bus.readDma(u32, src)
        else
            try cpuSetReadHalf(bus, src);
        var cycles: u32 = 0;
        for (0..count) |i| {
            const wide = word;
            const first = (i & 7) == 0;
            if (first) {
                cycles += bus.waitstates.nonseq(src, wide) + bus.waitstates.nonseq(dst, true);
            } else {
                cycles += bus.waitstates.seq(src, wide) + bus.waitstates.seq(dst, true);
            }
            cycles += 3;
            if (word) {
                // The copy engine reads across the bus, so an address no unit
                // drives returns its latch instead of the CPU prefetch.
                const value: u32 = if (fill) fill_value else try bus.readDma(u32, src);
                try bus.write(u32, dst, value);
                if (!fill) src +%= 4;
                dst +%= 4;
            } else {
                const value: u16 = if (fill) @truncate(fill_value) else try cpuSetReadHalf(bus, src);
                try bus.write(u16, dst, value);
                if (!fill) src +%= 2;
                dst +%= 2;
            }
        }
        return cycles;
    }

    fn cpuSetReadHalf(bus: *Bus, src: u32) Error!u16 {
        // An odd source reads its byte zero-extended.
        return if (src & 1 != 0) try bus.readDma(u8, src) else bus.readDma(u16, src);
    }

    /// BIOS CpuFastSet: 32-bit copy of control[0..20] words, rounded up to
    /// a multiple of eight; bit 24 fills instead of copying.
    fn biosCpuFastSet(self: *Cpu, bus: *Bus) Error!u32 {
        // See biosCpuSet: a source below EWRAM is rejected.
        if (self.regs[0] < 0x0200_0000) return 0;
        const control = self.regs[2];
        const requested = control & 0x1f_ffff;
        const count = (requested + 7) & ~@as(u32, 7);
        const fill = control & (1 << 24) != 0;
        var src = self.regs[0];
        var dst = self.regs[1];
        if (count == 0) return 0;
        const fill_value = if (fill) try bus.readDma(u32, src) else 0;
        var cycles: u32 = 0;
        for (0..count) |i| {
            // The BIOS copies eight words per loop iteration: one
            // non-sequential access, then seven streaming ones, on both sides.
            const first = (i & 7) == 0;
            if (first) {
                cycles += bus.waitstates.nonseq(src, true) + bus.waitstates.nonseq(dst, true);
            } else {
                cycles += bus.waitstates.seq(src, true) + bus.waitstates.seq(dst, true);
            }
            cycles += 3;
            const value: u32 = if (fill) fill_value else try bus.readDma(u32, src);
            try bus.write(u32, dst, value);
            if (!fill) src +%= 4;
            dst +%= 4;
        }
        return cycles;
    }

    fn stepBiosIrqStub(self: *Cpu, bus: *Bus, pc: u32) Error!u32 {
        const entry_cycles = if (self.irq_unmasked_entry) bios_entry_cycles_unmasked else bios_entry_cycles;
        if (pc == 0x0000_0018) {
            const saved = [_]u32{ self.regs[0], self.regs[1], self.regs[2], self.regs[3], self.regs[12], self.regs[14] };
            var sp = self.regs[13] -% @as(u32, saved.len * 4);
            self.regs[13] = sp;
            for (saved) |val| {
                try bus.write(u32, sp, val);
                sp +%= 4;
            }
            const handler = try bus.read(u32, 0x0300_7ffc);
            self.regs[14] = 0x0000_0020;
            if (handler == 0) {
                self.regs[15] = 0x0000_0020;
            } else {
                const thumb = handler & 1 != 0;
                self.setFlag(flag_t, thumb);
                self.regs[15] = handler & (if (thumb) @as(u32, pc_align_thumb) else pc_align_arm);
            }
            bus.bios_prefetch = 0xe25e_f004;
            return entry_cycles;
        }
        // Keep the HLE fallback for unacknowledged sources, but preserve
        // requests raised again after the guest cleared the old flag.
        bus.irq_flags &= ~(self.bios_irq_ack & ~bus.irq_guest_ack);
        self.bios_irq_ack = 0;
        var sp = self.regs[13];
        const restore_regs = [_]u4{ 0, 1, 2, 3, 12, 14 };
        for (restore_regs) |reg| {
            self.regs[reg] = try bus.read(u32, sp);
            sp +%= 4;
        }
        self.regs[13] = sp;
        const ret_pc = self.regs[14] -% 4;
        self.writeCpsr(self.spsr);
        self.regs[15] = ret_pc;
        bus.bios_prefetch = 0xe55e_c002;
        return bios_exit_cycles;
    }

    fn condition(self: *const Cpu, cond: u4) bool {
        if (cond == 15) return false;
        const yes = switch (@as(u3, @truncate(cond >> 1))) {
            0 => self.flagZ(),
            1 => self.flagC(),
            2 => self.flagN(),
            3 => self.flagV(),
            4 => self.flagC() and !self.flagZ(),
            5 => self.flagN() == self.flagV(),
            6 => !self.flagZ() and self.flagN() == self.flagV(),
            7 => true,
        };
        return yes != (cond & 1 != 0);
    }

    fn armReg(self: *const Cpu, index: u4, pc_offset: u32) u32 {
        return self.regs[index] +% (if (index == 15) pc_offset else 0);
    }

    fn setNz(self: *Cpu, result: u32) void {
        self.setFlag(flag_n, result >> 31 != 0);
        self.setFlag(flag_z, result == 0);
    }

    fn setAddFlags(self: *Cpu, a: u32, b: u32, result: u32) void {
        self.setNz(result);
        self.setFlag(flag_c, result < a);
        self.setFlag(flag_v, (~(a ^ b) & (a ^ result)) >> 31 != 0);
    }

    fn setAdcFlags(self: *Cpu, a: u32, b: u32, carry_in: bool, result: u32) void {
        const wide: u64 = @as(u64, a) + @as(u64, b) + @intFromBool(carry_in);
        self.setNz(result);
        self.setFlag(flag_c, wide > 0xffff_ffff);
        self.setFlag(flag_v, (~(a ^ b) & (a ^ result)) >> 31 != 0);
    }

    fn setSubFlags(self: *Cpu, a: u32, b: u32, result: u32) void {
        self.setNz(result);
        self.setFlag(flag_c, a >= b);
        self.setFlag(flag_v, ((a ^ b) & (a ^ result)) >> 31 != 0);
    }

    fn setSbcFlags(self: *Cpu, a: u32, b: u32, carry_in: bool, result: u32) void {
        const borrow: u64 = @intFromBool(!carry_in);
        self.setNz(result);
        self.setFlag(flag_c, @as(u64, a) >= @as(u64, b) + borrow);
        self.setFlag(flag_v, ((a ^ b) & (a ^ result)) >> 31 != 0);
    }

    // --- ARM Decoder Table (4096 entries) ---

    const ArmFn = *const fn (*Cpu, *Bus, u32) Error!u32;

    const arm_table: [4096]ArmFn = blk: {
        @setEvalBranchQuota(20000);
        var table: [4096]ArmFn = undefined;
        for (0..4096) |i| {
            const hi = (i >> 4) & 0xff; // bits 27..20
            const lo = i & 0xf; // bits 7..4
            table[i] = decodeArmEntry(hi, lo);
        }
        break :blk table;
    };

    fn decodeArmEntry(hi: usize, lo: usize) ArmFn {
        // BX: 0001_0010 ... 0001
        if (hi == 0x12 and lo == 0x1) return armBx;
        // SWP / SWPB: 0001_0B00 ... 1001
        if ((hi & 0xfb) == 0x10 and lo == 0x9) return armSwp;
        // MUL / MLA: 0000_00AS ... 1001
        if ((hi & 0xfc) == 0x00 and lo == 0x9) return armMul;
        // UMULL / UMLAL / SMULL / SMLAL: 0000_1UAS ... 1001
        if ((hi & 0xf8) == 0x08 and lo == 0x9) return armMulLong;
        // Halfword / Signed transfer: 000P_UWL ... 1SH1 (lo has bit3=1, bit0=1, SH != 00)
        if ((hi & 0xe0) == 0x00 and (lo & 0x9) == 0x9 and (lo & 0x6) != 0) return armHalfTransfer;
        // MRS: 0001_0R00 ... 0000
        if ((hi & 0xfb) == 0x10 and lo == 0x0) return armMrs;
        // MSR: 0001_0R10 ... 0000 or 0011_0R10
        if (((hi & 0xfb) == 0x12 and lo == 0x0) or (hi & 0xfb) == 0x32) return armMsr;
        // SWI: 1111_xxxx
        if ((hi >> 4) == 0x0f) return armSwi;
        // Data Processing: 00I_opcode_S
        if ((hi & 0xc0) == 0x00) {
            if ((hi & 0x20) == 0 and (lo & 0x9) == 0x9) return armUnimplemented;
            return armDataProcessing;
        }
        // Single Data Transfer: 01I_P_U_B_W_L
        if ((hi & 0xc0) == 0x40) {
            if ((hi & 0x20) != 0 and (lo & 0x1) != 0) return armUnimplemented;
            return armSingleTransfer;
        }
        // Block Data Transfer: 100P_U_S_W_L
        if ((hi & 0xe0) == 0x80) return armBlockTransfer;
        // Branch / Branch with Link: 101L
        if ((hi & 0xe0) == 0xa0) return armBranch;
        return armUnimplemented;
    }

    fn armUnimplemented(self: *Cpu, _: *Bus, _: u32) Error!u32 {
        return self.raiseUndefined();
    }

    fn armBx(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        if (word & 0x0fff_fff0 != 0x012f_ff10) return self.raiseUndefined();
        const rm: u4 = @truncate(word);
        const dest = self.armReg(rm, 8);
        const thumb = dest & 1 != 0;
        self.setFlag(flag_t, thumb);
        self.regs[15] = dest & (if (thumb) @as(u32, pc_align_thumb) else pc_align_arm);
        return 3 + self.branchWait(bus, self.regs[15], !thumb);
    }

    fn armBranch(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const pc = self.regs[15];
        const offset: i24 = @bitCast(@as(u24, @truncate(word)));
        if (word & (1 << 24) != 0) self.regs[14] = pc +% 4;
        self.regs[15] = pc +% 8 +% @as(u32, @bitCast(@as(i32, offset) * 4));
        return 3 + self.branchWait(bus, self.regs[15], true);
    }

    fn armMrs(self: *Cpu, _: *Bus, word: u32) Error!u32 {
        if (word & 0x0fbf_0fff != 0x010f_0000) return self.raiseUndefined();
        const rd: u4 = @truncate(word >> 12);
        if (rd == 15) return self.raiseUndefined();
        const use_spsr = word & (1 << 22) != 0;
        self.regs[rd] = if (use_spsr) self.spsr else self.cpsr;
        self.regs[15] +%= 4;
        return 1;
    }

    fn armMsr(self: *Cpu, _: *Bus, word: u32) Error!u32 {
        const imm = word & (1 << 25) != 0;
        const use_spsr = word & (1 << 22) != 0;
        const value: u32 = if (imm) blk: {
            const rot: u5 = @as(u5, @truncate(word >> 8)) *% 2;
            break :blk std.math.rotr(u32, word & 0xff, rot);
        } else blk: {
            if (word & 0x0000_0ff0 != 0) return self.raiseUndefined();
            break :blk self.armReg(@truncate(word), 8);
        };

        var mask: u32 = 0;
        if (word & (1 << 19) != 0) mask |= 0xf000_0000; // f (flags)
        if (word & (1 << 18) != 0) mask |= 0x0f00_0000; // s
        if (word & (1 << 17) != 0) mask |= 0x00ff_0000; // x
        if (word & (1 << 16) != 0 and self.currentMode() != .user) mask |= 0x0000_00ff; // c

        if (use_spsr) {
            if (self.currentMode() != .user and self.currentMode() != .system) {
                self.spsr = (self.spsr & ~mask) | (value & mask);
            }
        } else {
            // MSR cannot directly change the T bit on ARM7TDMI.
            mask &= ~flag_t;
            self.writeCpsr((self.cpsr & ~mask) | (value & mask));
        }
        self.regs[15] +%= 4;
        return 1;
    }

    const Shifted = struct { value: u32, carry: bool, extra_cycle: u32 };

    fn shifterOperand(self: *const Cpu, word: u32) Shifted {
        if (word & (1 << 25) != 0) {
            const rot: u5 = @as(u5, @truncate(word >> 8)) *% 2;
            const res = std.math.rotr(u32, word & 0xff, rot);
            return .{
                .value = res,
                .carry = if (rot == 0) self.flagC() else res >> 31 != 0,
                .extra_cycle = 0,
            };
        }

        const rm: u4 = @truncate(word);
        const shift_type: u2 = @truncate(word >> 5);
        const by_reg = word & (1 << 4) != 0;

        if (by_reg) {
            // Register-specified shift reads PC + 12 when Rm or Rn is R15.
            const val = self.armReg(rm, 12);
            const rs: u4 = @truncate(word >> 8);
            const shift: u8 = @truncate(self.armReg(rs, 12));
            if (shift == 0) return .{ .value = val, .carry = self.flagC(), .extra_cycle = 1 };

            const s5: u5 = @truncate(shift);
            const res: Shifted = switch (shift_type) {
                0 => if (shift < 32)
                    .{ .value = val << s5, .carry = (val >> @as(u5, @intCast(32 - @as(u6, s5)))) & 1 != 0, .extra_cycle = 1 }
                else if (shift == 32)
                    .{ .value = 0, .carry = val & 1 != 0, .extra_cycle = 1 }
                else
                    .{ .value = 0, .carry = false, .extra_cycle = 1 },
                1 => if (shift < 32)
                    .{ .value = val >> s5, .carry = (val >> @as(u5, @intCast(shift - 1))) & 1 != 0, .extra_cycle = 1 }
                else if (shift == 32)
                    .{ .value = 0, .carry = val >> 31 != 0, .extra_cycle = 1 }
                else
                    .{ .value = 0, .carry = false, .extra_cycle = 1 },
                2 => if (shift < 32)
                    .{ .value = @bitCast(@as(i32, @bitCast(val)) >> s5), .carry = (val >> @as(u5, @intCast(shift - 1))) & 1 != 0, .extra_cycle = 1 }
                else
                    .{ .value = if (val >> 31 != 0) 0xffff_ffff else 0, .carry = val >> 31 != 0, .extra_cycle = 1 },
                3 => if (s5 == 0)
                    .{ .value = val, .carry = val >> 31 != 0, .extra_cycle = 1 }
                else
                    .{ .value = std.math.rotr(u32, val, s5), .carry = (val >> @as(u5, @intCast(s5 - 1))) & 1 != 0, .extra_cycle = 1 },
            };
            return res;
        }

        const val = self.armReg(rm, 8);
        const amount: u5 = @truncate(word >> 7);
        const sign = val >> 31 != 0;
        return switch (shift_type) {
            0 => if (amount == 0)
                .{ .value = val, .carry = self.flagC(), .extra_cycle = 0 }
            else
                .{ .value = val << amount, .carry = (val >> (0 -% amount)) & 1 != 0, .extra_cycle = 0 },
            1 => if (amount == 0)
                .{ .value = 0, .carry = sign, .extra_cycle = 0 }
            else
                .{ .value = val >> amount, .carry = (val >> (amount - 1)) & 1 != 0, .extra_cycle = 0 },
            2 => if (amount == 0)
                .{ .value = if (sign) 0xffff_ffff else 0, .carry = sign, .extra_cycle = 0 }
            else
                .{ .value = @bitCast(@as(i32, @bitCast(val)) >> amount), .carry = (val >> (amount - 1)) & 1 != 0, .extra_cycle = 0 },
            3 => if (amount == 0)
                .{ .value = (val >> 1) | (@as(u32, @intFromBool(self.flagC())) << 31), .carry = val & 1 != 0, .extra_cycle = 0 }
            else
                .{ .value = std.math.rotr(u32, val, amount), .carry = (val >> (amount - 1)) & 1 != 0, .extra_cycle = 0 },
        };
    }

    fn armDataProcessing(self: *Cpu, _: *Bus, word: u32) Error!u32 {
        const op: u4 = @truncate(word >> 21);
        const set_flags = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const reg_shift = (word & (1 << 25) == 0) and (word & (1 << 4) != 0);

        const shifted = self.shifterOperand(word);
        const a = self.armReg(rn, if (reg_shift) 12 else 8);
        const b = shifted.value;
        const c_in: u32 = @intFromBool(self.flagC());

        const writes_result = switch (op) {
            8, 9, 10, 11 => false,
            else => true,
        };

        const result: u32 = switch (op) {
            0, 8 => a & b, // AND, TST
            1, 9 => a ^ b, // EOR, TEQ
            2, 10 => a -% b, // SUB, CMP
            3 => b -% a, // RSB
            4, 11 => a +% b, // ADD, CMN
            5 => a +% b +% c_in, // ADC
            6 => a -% b -% @intFromBool(!self.flagC()), // SBC
            7 => b -% a -% @intFromBool(!self.flagC()), // RSC
            12 => a | b, // ORR
            13 => b, // MOV
            14 => a & ~b, // BIC
            15 => ~b, // MVN
        };

        if (writes_result) self.regs[rd] = result;

        if (set_flags) {
            if (rd == 15) {
                // Test/compare encodings can restore SPSR without writing PC.
                if (self.currentMode() != .user and self.currentMode() != .system) {
                    self.writeCpsr(self.spsr);
                }
            } else {
                switch (op) {
                    0, 1, 8, 9, 12, 13, 14, 15 => {
                        self.setNz(result);
                        self.setFlag(flag_c, shifted.carry);
                    },
                    2, 10 => self.setSubFlags(a, b, result),
                    3 => self.setSubFlags(b, a, result),
                    4, 11 => self.setAddFlags(a, b, result),
                    5 => self.setAdcFlags(a, b, self.flagC(), result),
                    6 => self.setSbcFlags(a, b, self.flagC(), result),
                    7 => self.setSbcFlags(b, a, self.flagC(), result),
                }
            }
        }

        if (writes_result and rd == 15) {
            if (self.isThumb()) self.regs[15] &= pc_align_thumb else self.regs[15] &= pc_align_arm;
            return 3 + shifted.extra_cycle;
        }
        self.regs[15] +%= 4;
        return 1 + shifted.extra_cycle;
    }

    /// Internal cycles an ARM7TDMI multiply spends on its multiplier operand:
    /// one per significant byte, counting sign-extension bytes as insignificant
    /// for signed multiplies.
    fn multiplyCycles(multiplier: u32, signed: bool) u32 {
        const one: u32 = 1;
        const high8 = multiplier & 0xffff_ff00;
        const high16 = multiplier & 0xffff_0000;
        const high24 = multiplier & 0xff00_0000;
        if (signed) {
            if (high8 == 0xffff_ff00 or high8 == 0) return one;
            if (high16 == 0xffff_0000 or high16 == 0) return 2;
            if (high24 == 0xff00_0000 or high24 == 0) return 3;
        } else {
            if (high8 == 0) return one;
            if (high16 == 0) return 2;
            if (high24 == 0) return 3;
        }
        return 4;
    }

    fn armMul(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const accumulate = word & (1 << 21) != 0;
        const set_flags = word & (1 << 20) != 0;
        const rd: u4 = @truncate(word >> 16);
        const rn: u4 = @truncate(word >> 12);
        const rs: u4 = @truncate(word >> 8);
        const rm: u4 = @truncate(word);
        if (rd == 15) return self.raiseUndefined();

        const rm_val = self.armReg(rm, 8);
        const rs_val = self.armReg(rs, 8);
        const product = if (accumulate)
            arm_mul.mla(rm_val, rs_val, self.armReg(rn, 8))
        else
            arm_mul.mul(rm_val, rs_val);
        self.regs[rd] = @truncate(product.value);
        if (set_flags) {
            self.setNz(self.regs[rd]);
            // Hardware leaves the shifter's carry-out in C after a multiply.
            self.setFlag(flag_c, product.carry);
        }
        self.regs[15] +%= 4;
        self.next_fetch_nonseq = true;
        // 1S + (m + 1 for an accumulate) internal cycles; the fetch charge is
        // added by the caller.
        const internal = multiplyCycles(rs_val, true) + @intFromBool(accumulate);
        _ = self.creditPrefetch(bus, @intCast(internal));
        // The cartridge cannot prefetch past the buffer during a long multiply;
        // the internal cycles beyond the covered ones stay visible.
        const extra: u32 = if (!bus.use_fetch_unit and slowSequentialSlot(bus) and internal > 3) internal - 3 else 0;
        return 1 + internal + extra;
    }

    fn armMulLong(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const signed = word & (1 << 22) != 0;
        const accumulate = word & (1 << 21) != 0;
        const set_flags = word & (1 << 20) != 0;
        const rd_hi: u4 = @truncate(word >> 16);
        const rd_lo: u4 = @truncate(word >> 12);
        const rs: u4 = @truncate(word >> 8);
        const rm: u4 = @truncate(word);
        if (rd_hi == 15 or rd_lo == 15) return self.raiseUndefined();
        // Equal halves are unpredictable; hardware writes the low word first, so
        // the high word lands last.

        const m_val = self.armReg(rm, 8);
        const s_val = self.armReg(rs, 8);
        const acc_lo = self.regs[rd_lo];
        const acc_hi = self.regs[rd_hi];
        const product = if (accumulate)
            (if (signed)
                arm_mul.smlal(acc_lo, acc_hi, m_val, s_val)
            else
                arm_mul.umlal(acc_lo, acc_hi, m_val, s_val))
        else if (signed)
            arm_mul.smull(m_val, s_val)
        else
            arm_mul.umull(m_val, s_val);

        self.regs[rd_lo] = @truncate(product.value);
        self.regs[rd_hi] = @truncate(product.value >> 32);
        if (set_flags) {
            self.setFlag(flag_n, product.value >> 63 != 0);
            self.setFlag(flag_z, product.value == 0);
            // The long multiply leaves the multiplier's carry-out in C.
            self.setFlag(flag_c, product.carry);
        }
        self.regs[15] +%= 4;
        self.next_fetch_nonseq = true;
        // 1S + m internal cycles, plus one more when accumulating.
        const internal = multiplyCycles(s_val, signed) + if (accumulate) @as(u32, 2) else 1;
        _ = self.creditPrefetch(bus, @intCast(internal));
        var extra: u32 = 0;
        if (!bus.use_fetch_unit) {
            if (slowSequentialSlot(bus)) {
                if (internal > 3) extra = internal - 3;
            } else if (bus.waitstates.prefetch and accumulate and internal > 5) {
                extra = internal - 5;
            }
        }
        return 1 + internal + extra;
    }

    fn armSingleTransfer(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const reg_offset = word & (1 << 25) != 0;
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const byte_mode = word & (1 << 22) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);

        const offset: u32 = if (reg_offset) blk: {
            const rm: u4 = @truncate(word);
            const val = self.armReg(rm, 8);
            const amount: u5 = @truncate(word >> 7);
            const sign = val >> 31 != 0;
            break :blk switch (@as(u2, @truncate(word >> 5))) {
                0 => val << amount,
                1 => if (amount == 0) 0 else val >> amount,
                2 => if (amount == 0) (if (sign) 0xffff_ffff else 0) else @bitCast(@as(i32, @bitCast(val)) >> amount),
                3 => if (amount == 0) (val >> 1) | (@as(u32, @intFromBool(self.flagC())) << 31) else std.math.rotr(u32, val, amount),
            };
        } else word & 0xfff;

        const base = self.armReg(rn, 8);
        const adjusted = if (up) base +% offset else base -% offset;
        const addr = if (pre) adjusted else base;
        const wide = !byte_mode;
        const wait = if (load) self.dataWait(bus, addr, wide) else self.storeWait(bus, addr, wide);

        if (load) {
            const val: u32 = if (byte_mode)
                try bus.read(u8, addr)
            else blk: {
                const raw = try bus.read(u32, addr);
                const rot: u5 = @intCast((addr & 3) * 8);
                break :blk std.math.rotr(u32, raw, rot);
            };
            if (!pre or writeback) self.regs[rn] = adjusted;
            self.regs[rd] = val;
            if (rd == 15) {
                self.regs[15] &= pc_align_arm;
                return 5 + wait + self.branchWait(bus, self.regs[15], true);
            }
        } else {
            const stored = self.armReg(rd, 12);
            if (byte_mode) {
                try bus.write(u8, addr, @truncate(stored));
            } else {
                try bus.write(u32, addr, stored);
            }
            if (!pre or writeback) self.regs[rn] = adjusted;
        }

        self.regs[15] +%= 4;
        return (if (load) @as(u32, 3) else 2) + wait;
    }

    fn armHalfTransfer(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const imm_mode = word & (1 << 22) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const sh: u2 = @truncate(word >> 5);

        const offset: u32 = if (imm_mode)
            ((word >> 4) & 0xf0) | (word & 0xf)
        else
            self.armReg(@truncate(word), 8);

        const base = self.armReg(rn, 8);
        const adjusted = if (up) base +% offset else base -% offset;
        const addr = if (pre) adjusted else base;
        const wait = if (load) self.dataWait(bus, addr, false) else self.storeWait(bus, addr, false);

        if (load) {
            const val: u32 = switch (sh) {
                1 => blk: {
                    const raw: u32 = try bus.readCpuHalf(addr);
                    break :blk if (addr & 1 != 0) std.math.rotr(u32, raw, 8) else raw;
                },
                2 => @bitCast(@as(i32, @as(i8, @bitCast(try bus.read(u8, addr))))),
                3 => if (addr & 1 != 0)
                    @bitCast(@as(i32, @as(i8, @bitCast(try bus.read(u8, addr)))))
                else
                    @bitCast(@as(i32, @as(i16, @bitCast(try bus.readCpuHalf(addr))))),
                0 => unreachable,
            };
            if (!pre or writeback) self.regs[rn] = adjusted;
            self.regs[rd] = val;
            if (rd == 15) {
                self.regs[15] &= pc_align_arm;
                return 5 + wait + self.branchWait(bus, self.regs[15], true);
            }
        } else {
            // STRD/LDRD are ARMv5TE encodings; ARM7TDMI treats them as undefined.
            if (sh != 1) return self.raiseUndefined();
            try bus.write(u16, addr, @truncate(self.armReg(rd, 12)));
            if (!pre or writeback) self.regs[rn] = adjusted;
        }

        self.regs[15] +%= 4;
        return (if (load) @as(u32, 3) else 2) + wait;
    }

    fn armBlockTransfer(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const pre = word & (1 << 24) != 0;
        const up = word & (1 << 23) != 0;
        const psr_user = word & (1 << 22) != 0;
        const writeback = word & (1 << 21) != 0;
        const load = word & (1 << 20) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rlist: u16 = @truncate(word);

        const base = self.armReg(rn, 8);
        const empty = rlist == 0;
        const count: u32 = if (empty) 16 else @popCount(rlist);
        const total_bytes = count * 4;
        const final_base = if (up) base +% total_bytes else base -% total_bytes;

        var addr: u32 = if (up)
            (if (pre) base +% 4 else base)
        else
            (if (pre) final_base else final_base +% 4);

        const user_bank = psr_user and (!load or (rlist & (1 << 15) == 0));
        const saved_mode = self.currentMode();
        if (user_bank and saved_mode != .user and saved_mode != .system) {
            self.setMode(.user);
        }
        defer if (user_bank and saved_mode != self.currentMode()) {
            self.setMode(saved_mode);
        };

        var cycles: u32 = 1;
        const wait = self.burstWait(bus, addr, count, !load);
        if (empty) {
            if (load) {
                self.regs[15] = try bus.read(u32, addr) & pc_align_arm;
                if (writeback) self.regs[rn] = final_base;
                return 5 + wait + self.branchWait(bus, self.regs[15], true);
            } else {
                try bus.write(u32, addr, self.armReg(15, 12));
                if (writeback) self.regs[rn] = final_base;
                self.regs[15] +%= 4;
                self.next_fetch_nonseq = true;
                return 3 + wait;
            }
        }

        const first_reg: u4 = @intCast(@ctz(rlist));
        var i: u5 = 0;
        while (i < 16) : (i += 1) {
            const bit = @as(u16, 1) << @as(u4, @intCast(i));
            if (rlist & bit == 0) continue;
            const reg_idx: u4 = @intCast(i);
            if (load) {
                self.regs[reg_idx] = try bus.read(u32, addr);
            } else {
                const val = if (reg_idx == rn and writeback and reg_idx != first_reg)
                    final_base
                else
                    self.armReg(reg_idx, 12);
                try bus.write(u32, addr, val);
            }
            addr +%= 4;
            cycles += 1;
        }

        if (writeback and (!load or (rlist & (@as(u16, 1) << rn) == 0))) {
            self.regs[rn] = final_base;
        }

        if (load and psr_user and rlist & (1 << 15) == 0 and
            saved_mode != .user and saved_mode != .system)
        {
            self.ldm_glitch_pending = true;
        }

        if (load and (rlist & (1 << 15) != 0)) {
            if (psr_user and saved_mode != .user and saved_mode != .system) {
                self.writeCpsr(self.spsr);
            }
            if (self.isThumb()) self.regs[15] &= pc_align_thumb else self.regs[15] &= pc_align_arm;
            const thumb = self.isThumb();
            return cycles + 2 + wait + self.branchWait(bus, self.regs[15], !thumb);
        }

        self.regs[15] +%= 4;
        self.next_fetch_nonseq = true;
        return cycles + wait;
    }

    fn armSwp(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        if (word & 0x0fb0_0ff0 != 0x0100_0090) return error.UnsupportedInstruction;
        const byte_mode = word & (1 << 22) != 0;
        const rn: u4 = @truncate(word >> 16);
        const rd: u4 = @truncate(word >> 12);
        const rm: u4 = @truncate(word);
        if (rn == 15 or rd == 15) return self.raiseUndefined();
        // The address is read first and glitched; the stored value comes from the
        // bank the instruction was entered with, so it is not.
        const value: u32 = if (rm == 15) self.armReg(rm, 8) else self.glitchFree(rm);

        const addr = self.regs[rn];
        if (byte_mode) {
            const old = try bus.read(u8, addr);
            try bus.write(u8, addr, @truncate(value));
            self.regs[rd] = old;
        } else {
            const raw = try bus.read(u32, addr);
            const rot: u5 = @intCast((addr & 3) * 8);
            const old = std.math.rotr(u32, raw, rot);
            try bus.write(u32, addr, value);
            self.regs[rd] = old;
        }
        self.regs[15] +%= 4;
        return 4 + 2 * self.dataWait(bus, addr, !byte_mode);
    }

    // --- Thumb Decoder Table (1024 entries) ---

    const ThumbFn = *const fn (*Cpu, *Bus, u16) Error!u32;

    const thumb_table: [1024]ThumbFn = blk: {
        @setEvalBranchQuota(10000);
        var table: [1024]ThumbFn = undefined;
        for (0..1024) |i| {
            table[i] = decodeThumbEntry(@intCast(i));
        }
        break :blk table;
    };

    fn decodeThumbEntry(top10: u10) ThumbFn {
        if (top10 >> 7 == 0b000) {
            if ((top10 >> 5) == 0b000_11) return thumbAddSub;
            return thumbShiftImm;
        }
        if (top10 >> 7 == 0b001) return thumbImmAlu;
        if (top10 >> 4 == 0b010000) return thumbAlu;
        if (top10 >> 4 == 0b010001) {
            // Thumb BLX (register) was introduced after ARMv4T.
            if (top10 >> 1 == 0b0100_0111_1) return thumbUnimplemented;
            return thumbHiRegBx;
        }
        if (top10 >> 5 == 0b01001) return thumbLdrPc;
        if (top10 >> 6 == 0b0101) {
            return if (top10 & (1 << 3) != 0) thumbLoadStoreRegExt else thumbLoadStoreReg;
        }
        if (top10 >> 7 == 0b011) return thumbLoadStoreImm;
        if (top10 >> 6 == 0b1000) return thumbLoadStoreHalfImm;
        if (top10 >> 6 == 0b1001) return thumbLoadStoreSp;
        if (top10 >> 6 == 0b1010) return thumbLoadAddr;
        if (top10 >> 6 == 0b1011) {
            if (top10 >> 2 == 0b1011_0000) return thumbAddSp;
            if ((top10 & 0b1111_0110_00) == 0b1011_0100_00) return thumbPushPop;
            return thumbUnimplemented;
        }
        if (top10 >> 6 == 0b1100) return thumbMultiLoadStore;
        if (top10 >> 6 == 0b1101) {
            if (top10 >> 2 == 0b1101_1111) return thumbSwi; // SWI
            if (top10 >> 2 == 0b1101_1110) return thumbUnimplemented; // Undefined
            return thumbBranchCond;
        }
        if (top10 >> 5 == 0b11100) return thumbBranchUncond;
        if (top10 >> 5 == 0b11110) return thumbBlPrefix;
        if (top10 >> 5 == 0b11111) return thumbBlSuffix;
        return thumbUnimplemented;
    }

    fn armSwi(self: *Cpu, bus: *Bus, word: u32) Error!u32 {
        const comment: u8 = @truncate(word >> 16);
        const cycles = try self.callBiosSwi(bus, comment, 4);
        bus.bios_prefetch = bios_service_prefetch;
        return cycles;
    }

    fn thumbSwi(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const comment: u8 = @truncate(op);
        const cycles = try self.callBiosSwi(bus, comment, 2);
        bus.bios_prefetch = bios_service_prefetch;
        return cycles;
    }

    /// SWI 0x00. This core does not execute the BIOS boot code, so the reset
    /// clears the CPU and restarts at the cartridge entry point instead of the
    /// BIOS reset vector.
    fn softReset(self: *Cpu, bus: *Bus) void {
        bus.ie = 0;
        bus.irq_flags = 0;
        bus.ime = 0;
        bus.dma = .{};
        bus.timers = .{};
        bus.timer_irq_at = @splat(0);
        self.regs = @splat(0);
        self.banked_sp = @splat(0);
        self.banked_lr = @splat(0);
        self.banked_spsr = @splat(0);
        self.banked_r8_r12_usr = @splat(0);
        self.banked_r8_r12_fiq = @splat(0);
        self.spsr = 0;
        self.cpsr = @backingInt(Mode.system);
        self.regs[13] = 0x0300_7f00;
        self.regs[15] = bus_mod.rom_base;
        self.intr_waiting = false;
        self.irq_armed = false;
        self.irq_latency = 0;
        self.step_was_busy = false;
    }

    /// Fixed part of entering and leaving a BIOS service: mode switch, register
    /// save/restore and the return, before the caller's refill is added.
    const bios_call_base: u32 = 46;

    /// Cost of a BIOS service call around the service body. The entry and return
    /// refill the pipeline at the caller's code region: two non-sequential
    /// accesses plus the 16-bit sequential timing of that region.
    fn serviceOverhead(self: *Cpu, bus: *const Bus) u32 {
        const wide = !self.isThumb();
        return bios_call_base + 2 * bus.waitstates.nonseq(self.fetch_addr, wide) +
            bus.waitstates.seq(self.fetch_addr, false);
    }

    /// Complete a served SWI and charge the fixed BIOS epilogue cost.
    fn retire(self: *Cpu, insn_size: u32) u32 {
        return self.retireCycles(insn_size, 3);
    }

    fn retireCycles(self: *Cpu, insn_size: u32, cycles: u32) u32 {
        self.regs[15] +%= insn_size;
        return cycles;
    }

    /// Decompression services leave the advanced source and destination
    /// pointers in r0 and r1.
    fn retireCursor(self: *Cpu, cursor: bios_mod.Cursor, insn_size: u32) u32 {
        self.regs[0] = cursor.source;
        self.regs[1] = cursor.dest;
        return self.retire(insn_size);
    }

    fn callBiosSwi(self: *Cpu, bus: *Bus, comment: u8, insn_size: u32) Error!u32 {
        bus.in_bios_service = true;
        const cycles = try self.biosService(bus, comment, insn_size);
        bus.in_bios_service = false;
        if (!bus.halt_request) return cycles;
        bus.halt_request = false;
        // The halt loop leaves as soon as an enabled source is pending; the BIOS
        // frame costs more than an ordinary service epilogue (hw-test haltcnt).
        if (bus.ie & bus.irq_flags != 0) return cycles + halt_immediate_cycles;
        // No source is pending yet: wait for the earliest enabled timer.
        if (bus.nextTimerDeadline()) |at| {
            // The wait already spans the service cycles charged so far; the CPU
            // resumes when the request becomes deliverable plus the handler-free
            // wake path.
            const wait: u32 = @intCast(at -| bus.now);
            return wait + halt_timer_resume_cycles;
        }
        return cycles;
    }

    fn biosService(self: *Cpu, bus: *Bus, comment: u8, insn_size: u32) Error!u32 {
        switch (comment) {
            0x00 => { // SoftReset
                self.softReset(bus);
                return 3;
            },
            0x01 => { // RegisterRamReset
                try bios_mod.registerRamReset(bus, @truncate(self.regs[0]));
                return self.retire(insn_size);
            },
            0x02, 0x03 => { // Halt / Stop
                // Halt wakes on an enabled source even when IME is clear. The
                // BIOS halt loop notices the request and unwinds its BIOS
                // frame before returning; that exit is much slower than an
                // ordinary SWI epilogue.
                if (bus.ie & bus.irq_flags == 0) {
                    // A serial completion can wake Halt between two polls.
                    var poll: u32 = 3;
                    if (comment == 0x02) {
                        if (bus.ie & irq_mod.serial != 0) {
                            if (bus.sio.cyclesUntilIrq()) |remaining| poll = @min(poll, remaining -| bus.timer_phase);
                        }
                        if (bus.ie & irq_mod.hblank != 0 and bus.dispstat & 0x10 != 0) {
                            const line_cycle: u32 = @intCast(bus.now % video_mod.cycles_per_line);
                            const remaining = if (line_cycle < video_mod.hblank_start)
                                video_mod.hblank_start - line_cycle
                            else
                                video_mod.cycles_per_line - line_cycle + video_mod.hblank_start;
                            poll = @min(poll, remaining -| bus.timer_phase);
                        }
                    }
                    return poll;
                }
                return self.retireCycles(insn_size, halt_exit_cycles);
            },
            0x04 => { // IntrWait
                const discard = self.regs[0] & 1 != 0;
                return try self.biosIntrWait(bus, discard, @truncate(self.regs[1]), insn_size);
            },
            0x05 => return try self.biosIntrWait(bus, true, 1, insn_size), // VBlankIntrWait
            0x06, 0x07 => { // Div / DivArm
                const num: i32 = if (comment == 0x07) @bitCast(self.regs[1]) else @bitCast(self.regs[0]);
                const den: i32 = if (comment == 0x07) @bitCast(self.regs[0]) else @bitCast(self.regs[1]);
                const result = bios_mod.div(num, den);
                self.regs[0] = @bitCast(result.quot);
                self.regs[1] = @bitCast(result.rem);
                self.regs[3] = result.magnitude;
                const body = if (comment == 0x09) result.cycles -| 3 else result.cycles;
                return self.retireCycles(insn_size, body + self.serviceOverhead(bus));
            },
            0x08 => { // Sqrt
                const result = bios_mod.sqrt(self.regs[0]);
                self.regs[0] = result.value;
                const body = if (comment == 0x09) result.cycles -| 3 else result.cycles;
                return self.retireCycles(insn_size, body + self.serviceOverhead(bus));
            },
            0x09 => { // ArcTan
                const result = bios_mod.arcTan(@bitCast(self.regs[0]));
                self.regs[0] = @as(u32, @bitCast(@as(i32, result.value)));
                self.regs[1] = @bitCast(result.r1);
                self.regs[3] = @bitCast(result.r3);
                const body = if (comment == 0x09) result.cycles -| 3 else result.cycles;
                return self.retireCycles(insn_size, body + self.serviceOverhead(bus));
            },
            0x0a => { // ArcTan2
                const result = bios_mod.arcTan2(@bitCast(self.regs[0]), @bitCast(self.regs[1]));
                self.regs[0] = result.value;
                if (result.r1) |intermediate| self.regs[1] = @bitCast(intermediate);
                self.regs[3] = 0x170;
                const body = if (comment == 0x09) result.cycles -| 3 else result.cycles;
                return self.retireCycles(insn_size, body + self.serviceOverhead(bus));
            },
            0x0b => { // CpuSet
                const transfer = try self.biosCpuSet(bus);
                return self.retireCycles(insn_size, transfer + 16 + self.serviceOverhead(bus));
            },
            0x0c => { // CpuFastSet
                const transfer = try self.biosCpuFastSet(bus);
                return self.retireCycles(insn_size, transfer + 16 + self.serviceOverhead(bus));
            },
            0x0d => { // GetBiosChecksum
                self.regs[0] = 0xbaae_187f;
                self.regs[1] = 1;
                self.regs[3] = 0x4000;
                return self.retire(insn_size);
            },
            0x0e => { // BgAffineSet
                try bios_mod.bgAffineSet(bus, self.regs[0], self.regs[1], self.regs[2]);
                return self.retire(insn_size);
            },
            0x0f => { // ObjAffineSet
                try bios_mod.objAffineSet(bus, self.regs[0], self.regs[1], self.regs[2], self.regs[3]);
                return self.retire(insn_size);
            },
            0x10 => return self.retireCursor(try bios_mod.bitUnPack(bus, self.regs[0], self.regs[1], self.regs[2]), insn_size),
            0x11, 0x12 => return self.retireCursor(try bios_mod.lz77(bus, self.regs[0], self.regs[1], comment == 0x12), insn_size),
            0x13 => return self.retireCursor(try bios_mod.huffman(bus, self.regs[0], self.regs[1]), insn_size),
            0x14, 0x15 => return self.retireCursor(try bios_mod.rle(bus, self.regs[0], self.regs[1], comment == 0x15), insn_size),
            0x16, 0x17, 0x18 => { // Diff8bit / Diff8bitVram / Diff16bit
                const in_width: u8 = if (comment == 0x18) 2 else 1;
                const out_width: u8 = if (comment == 0x17) 2 else 1;
                return self.retireCursor(try bios_mod.diffFilter(bus, self.regs[0], self.regs[1], in_width, out_width), insn_size);
            },
            0x19, 0x1a...0x1e, 0x28 => return self.retire(insn_size), // Sound driver stubs
            0x1f => { // MidiKey2Freq
                self.regs[0] = try bios_mod.midiKey2Freq(bus, self.regs[0], self.regs[1], self.regs[2]);
                return self.retire(insn_size);
            },
            else => return error.UnsupportedInstruction,
        }
    }

    fn thumbUnimplemented(self: *Cpu, _: *Bus, _: u16) Error!u32 {
        return self.raiseUndefined();
    }

    fn thumbShiftImm(self: *Cpu, _: *Bus, op: u16) Error!u32 {
        const kind: u2 = @truncate(op >> 11);
        const imm: u5 = @truncate(op >> 6);
        const rm: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);
        const val = self.regs[rm];

        const res: u32 = switch (kind) {
            0 => if (imm == 0) val else blk: {
                self.setFlag(flag_c, (val >> (0 -% imm)) & 1 != 0);
                break :blk val << imm;
            },
            1 => if (imm == 0) blk: {
                self.setFlag(flag_c, val >> 31 != 0);
                break :blk 0;
            } else blk: {
                self.setFlag(flag_c, (val >> (imm - 1)) & 1 != 0);
                break :blk val >> imm;
            },
            2 => if (imm == 0) blk: {
                const sign = val >> 31 != 0;
                self.setFlag(flag_c, sign);
                break :blk if (sign) 0xffff_ffff else 0;
            } else blk: {
                self.setFlag(flag_c, (val >> (imm - 1)) & 1 != 0);
                break :blk @bitCast(@as(i32, @bitCast(val)) >> imm);
            },
            3 => unreachable,
        };
        self.regs[rd] = res;
        self.setNz(res);
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbAddSub(self: *Cpu, _: *Bus, op: u16) Error!u32 {
        const is_imm = op & (1 << 10) != 0;
        const is_sub = op & (1 << 9) != 0;
        const rn_or_imm: u3 = @truncate(op >> 6);
        const rs: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);

        const a = self.regs[rs];
        const b: u32 = if (is_imm) rn_or_imm else self.regs[rn_or_imm];
        const res = if (is_sub) a -% b else a +% b;
        self.regs[rd] = res;
        if (is_sub) self.setSubFlags(a, b, res) else self.setAddFlags(a, b, res);
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbImmAlu(self: *Cpu, _: *Bus, op: u16) Error!u32 {
        const kind: u2 = @truncate(op >> 11);
        const rd: u3 = @truncate(op >> 8);
        const imm: u32 = op & 0xff;
        const a = self.regs[rd];

        switch (kind) {
            0 => { // MOV
                self.regs[rd] = imm;
                self.setNz(imm);
            },
            1 => self.setSubFlags(a, imm, a -% imm), // CMP
            2 => { // ADD
                const res = a +% imm;
                self.regs[rd] = res;
                self.setAddFlags(a, imm, res);
            },
            3 => { // SUB
                const res = a -% imm;
                self.regs[rd] = res;
                self.setSubFlags(a, imm, res);
            },
        }
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbAlu(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const alu_op: u4 = @truncate(op >> 6);
        const rs: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);
        const a = self.regs[rd];
        const b = self.regs[rs];
        var cycles: u32 = 1;

        switch (alu_op) {
            0 => {
                self.regs[rd] = a & b;
                self.setNz(self.regs[rd]);
            },
            1 => {
                self.regs[rd] = a ^ b;
                self.setNz(self.regs[rd]);
            },
            2 => { // LSL
                const s: u8 = @truncate(b);
                const s5: u5 = @truncate(s);
                const res: u32 = if (s == 0) a else if (s < 32) blk: {
                    self.setFlag(flag_c, (a >> @as(u5, @intCast(32 - @as(u6, s5)))) & 1 != 0);
                    break :blk a << s5;
                } else if (s == 32) blk: {
                    self.setFlag(flag_c, a & 1 != 0);
                    break :blk 0;
                } else blk: {
                    self.setFlag(flag_c, false);
                    break :blk 0;
                };
                self.regs[rd] = res;
                self.setNz(res);
                cycles = 2;
            },
            3 => { // LSR
                const s: u8 = @truncate(b);
                const s5: u5 = @truncate(s);
                const res: u32 = if (s == 0) a else if (s < 32) blk: {
                    self.setFlag(flag_c, (a >> @as(u5, @intCast(s - 1))) & 1 != 0);
                    break :blk a >> s5;
                } else if (s == 32) blk: {
                    self.setFlag(flag_c, a >> 31 != 0);
                    break :blk 0;
                } else blk: {
                    self.setFlag(flag_c, false);
                    break :blk 0;
                };
                self.regs[rd] = res;
                self.setNz(res);
                cycles = 2;
            },
            4 => { // ASR
                const s: u8 = @truncate(b);
                const s5: u5 = @truncate(s);
                const res: u32 = if (s == 0) a else if (s < 32) blk: {
                    self.setFlag(flag_c, (a >> @as(u5, @intCast(s - 1))) & 1 != 0);
                    break :blk @bitCast(@as(i32, @bitCast(a)) >> s5);
                } else blk: {
                    const sign = a >> 31 != 0;
                    self.setFlag(flag_c, sign);
                    break :blk if (sign) 0xffff_ffff else 0;
                };
                self.regs[rd] = res;
                self.setNz(res);
                cycles = 2;
            },
            5 => { // ADC
                const res = a +% b +% @intFromBool(self.flagC());
                self.regs[rd] = res;
                self.setAdcFlags(a, b, self.flagC(), res);
            },
            6 => { // SBC
                const res = a -% b -% @intFromBool(!self.flagC());
                self.regs[rd] = res;
                self.setSbcFlags(a, b, self.flagC(), res);
            },
            7 => { // ROR
                const s: u8 = @truncate(b);
                const s5: u5 = @truncate(s);
                const res: u32 = if (s == 0) a else if (s5 == 0) blk: {
                    self.setFlag(flag_c, a >> 31 != 0);
                    break :blk a;
                } else blk: {
                    self.setFlag(flag_c, (a >> @as(u5, @intCast(s5 - 1))) & 1 != 0);
                    break :blk std.math.rotr(u32, a, s5);
                };
                self.regs[rd] = res;
                self.setNz(res);
                cycles = 2;
            },
            8 => self.setNz(a & b), // TST
            9 => { // NEG
                const res = 0 -% b;
                self.regs[rd] = res;
                self.setSubFlags(0, b, res);
            },
            10 => self.setSubFlags(a, b, a -% b), // CMP
            11 => self.setAddFlags(a, b, a +% b), // CMN
            12 => {
                self.regs[rd] = a | b;
                self.setNz(self.regs[rd]);
            },
            13 => { // MUL
                self.regs[rd] = a *% b;
                self.setNz(self.regs[rd]);
                // The destination register is the multiplier operand.
                const mul_internal = multiplyCycles(a, true);
                _ = self.creditPrefetch(bus, @intCast(mul_internal));
                // The 16-bit fetch leaves fewer cycles for the cartridge to
                // prefetch during the multiply; the normal slots cover two fewer
                // than the ARM path and the slow slots one.
                var extra: u32 = 0;
                if (bus.waitstates.prefetch) {
                    if (slowSequentialSlot(bus)) {
                        if (mul_internal > 1) extra = mul_internal - 1;
                    } else if (mul_internal > 2) {
                        extra = mul_internal - 2;
                    }
                }
                const shrink: u32 = if (slowSequentialSlot(bus) and mul_internal == 1) 2 else 0;
                if (slowSequentialSlot(bus) and mul_internal == 1 and bus.waitstates.raw & 0x04 == 0) self.next_fetch_discount = 1;
                cycles = (1 + mul_internal + extra) -| shrink;
                self.next_fetch_nonseq = true;
            },
            14 => {
                self.regs[rd] = a & ~b;
                self.setNz(self.regs[rd]);
            },
            15 => {
                self.regs[rd] = ~b;
                self.setNz(self.regs[rd]);
            },
        }
        self.regs[15] +%= 2;
        return cycles;
    }

    fn thumbHiRegBx(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const kind: u2 = @truncate(op >> 8);
        const h1 = (op >> 7) & 1;
        const h2 = (op >> 6) & 1;
        const rs: u4 = @intCast((h2 << 3) | ((op >> 3) & 7));
        const rd: u4 = @intCast((h1 << 3) | (op & 7));

        const rs_val = self.regs[rs] +% (if (rs == 15) @as(u32, 4) else 0);
        const rd_val = self.regs[rd] +% (if (rd == 15) @as(u32, 4) else 0);

        switch (kind) {
            0 => { // ADD
                self.regs[rd] = rd_val +% rs_val;
                if (rd == 15) {
                    self.regs[15] &= pc_align_thumb;
                    return 3 + self.branchWait(bus, self.regs[15], false);
                }
            },
            1 => self.setSubFlags(rd_val, rs_val, rd_val -% rs_val), // CMP
            2 => { // MOV
                self.regs[rd] = rs_val;
                if (rd == 15) {
                    self.regs[15] &= pc_align_thumb;
                    return 3 + self.branchWait(bus, self.regs[15], false);
                }
            },
            3 => { // BX
                const thumb = rs_val & 1 != 0;
                self.setFlag(flag_t, thumb);
                self.regs[15] = rs_val & (if (thumb) @as(u32, pc_align_thumb) else pc_align_arm);
                return 3 + self.branchWait(bus, self.regs[15], !thumb);
            },
        }
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbLdrPc(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const rd: u3 = @truncate(op >> 8);
        const offset: u32 = @as(u32, op & 0xff) * 4;
        const pc_aligned = (self.regs[15] +% 4) & pc_align_arm;
        const addr = pc_aligned +% offset;
        self.regs[rd] = try bus.read(u32, addr);
        self.regs[15] +%= 2;
        return 3 + self.dataWait(bus, addr, true);
    }

    fn thumbLoadStoreReg(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const load = op & (1 << 11) != 0;
        const byte_mode = op & (1 << 10) != 0;
        const ro: u3 = @truncate(op >> 6);
        const rb: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);
        const addr = self.regs[rb] +% self.regs[ro];
        const wait = if (load) self.dataWait(bus, addr, !byte_mode) else self.storeWait(bus, addr, !byte_mode);

        if (load) {
            self.regs[rd] = if (byte_mode)
                try bus.read(u8, addr)
            else blk: {
                const raw = try bus.read(u32, addr);
                break :blk std.math.rotr(u32, raw, @as(u5, @intCast((addr & 3) * 8)));
            };
        } else {
            if (byte_mode) try bus.write(u8, addr, @truncate(self.regs[rd])) else try bus.write(u32, addr, self.regs[rd]);
        }
        self.regs[15] +%= 2;
        return (if (load) @as(u32, 3) else 2) + wait;
    }

    fn thumbLoadStoreRegExt(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const kind: u2 = @truncate(op >> 10);
        const ro: u3 = @truncate(op >> 6);
        const rb: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);
        const addr = self.regs[rb] +% self.regs[ro];
        const wait = if (kind == 0) self.storeWait(bus, addr, false) else self.dataWait(bus, addr, false);

        switch (kind) {
            0 => try bus.write(u16, addr, @truncate(self.regs[rd])), // STRH
            1 => self.regs[rd] = @bitCast(@as(i32, @as(i8, @bitCast(try bus.read(u8, addr))))), // LDSB
            2 => { // LDRH
                const raw: u32 = try bus.readCpuHalf(addr);
                self.regs[rd] = if (addr & 1 != 0) std.math.rotr(u32, raw, 8) else raw;
            },
            3 => self.regs[rd] = if (addr & 1 != 0) // LDSH
                @bitCast(@as(i32, @as(i8, @bitCast(try bus.read(u8, addr)))))
            else
                @bitCast(@as(i32, @as(i16, @bitCast(try bus.readCpuHalf(addr))))),
        }
        self.regs[15] +%= 2;
        return (if (kind == 0) @as(u32, 2) else 3) + wait;
    }

    fn thumbLoadStoreImm(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const byte_mode = op & (1 << 12) != 0;
        const load = op & (1 << 11) != 0;
        const imm5: u32 = (op >> 6) & 0x1f;
        const rb: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);
        const addr = self.regs[rb] +% (if (byte_mode) imm5 else imm5 * 4);
        const wait = if (load) self.dataWait(bus, addr, !byte_mode) else self.storeWait(bus, addr, !byte_mode);

        if (load) {
            self.regs[rd] = if (byte_mode)
                try bus.read(u8, addr)
            else blk: {
                const raw = try bus.read(u32, addr);
                break :blk std.math.rotr(u32, raw, @as(u5, @intCast((addr & 3) * 8)));
            };
        } else {
            if (byte_mode) try bus.write(u8, addr, @truncate(self.regs[rd])) else try bus.write(u32, addr, self.regs[rd]);
        }
        self.regs[15] +%= 2;
        return (if (load) @as(u32, 3) else 2) + wait;
    }

    fn thumbLoadStoreHalfImm(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const load = op & (1 << 11) != 0;
        const imm5: u32 = (op >> 6) & 0x1f;
        const rb: u3 = @truncate(op >> 3);
        const rd: u3 = @truncate(op);
        const addr = self.regs[rb] +% (imm5 * 2);
        const wait = if (load) self.dataWait(bus, addr, false) else self.storeWait(bus, addr, false);

        if (load) {
            const raw: u32 = try bus.readCpuHalf(addr);
            self.regs[rd] = if (addr & 1 != 0) std.math.rotr(u32, raw, 8) else raw;
        } else {
            try bus.write(u16, addr, @truncate(self.regs[rd]));
        }
        self.regs[15] +%= 2;
        return (if (load) @as(u32, 3) else 2) + wait;
    }

    fn thumbLoadStoreSp(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const load = op & (1 << 11) != 0;
        const rd: u3 = @truncate(op >> 8);
        const addr = self.regs[13] +% (@as(u32, op & 0xff) * 4);
        const wait = if (load) self.dataWait(bus, addr, true) else self.storeWait(bus, addr, true);

        if (load) {
            const raw = try bus.read(u32, addr);
            self.regs[rd] = std.math.rotr(u32, raw, @as(u5, @intCast((addr & 3) * 8)));
        } else {
            try bus.write(u32, addr, self.regs[rd]);
        }
        self.regs[15] +%= 2;
        return (if (load) @as(u32, 3) else 2) + wait;
    }

    fn thumbLoadAddr(self: *Cpu, _: *Bus, op: u16) Error!u32 {
        const use_sp = op & (1 << 11) != 0;
        const rd: u3 = @truncate(op >> 8);
        const imm = @as(u32, op & 0xff) * 4;
        const base = if (use_sp) self.regs[13] else ((self.regs[15] +% 4) & pc_align_arm);
        self.regs[rd] = base +% imm;
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbAddSp(self: *Cpu, _: *Bus, op: u16) Error!u32 {
        const imm = @as(u32, op & 0x7f) * 4;
        if (op & (1 << 7) != 0) self.regs[13] -%= imm else self.regs[13] +%= imm;
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbPushPop(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const load = op & (1 << 11) != 0;
        const pc_lr = op & (1 << 8) != 0;
        const rlist: u8 = @truncate(op);
        var cycles: u32 = 1;
        const total: u32 = @popCount(rlist) + @intFromBool(pc_lr);
        const burst_start = if (load) self.regs[13] else self.regs[13] -% (total * 4);
        const wait = self.burstWait(bus, burst_start, total, !load);

        if (load) {
            var addr = self.regs[13];
            var i: u4 = 0;
            while (i < 8) : (i += 1) {
                if (rlist & (@as(u8, 1) << @as(u3, @intCast(i))) != 0) {
                    self.regs[i] = try bus.read(u32, addr);
                    addr +%= 4;
                    cycles += 1;
                }
            }
            if (pc_lr) {
                self.regs[15] = try bus.read(u32, addr) & pc_align_thumb;
                addr +%= 4;
                self.regs[13] = addr;
                return cycles + 3 + wait + self.branchWait(bus, self.regs[15], false);
            }
            self.regs[13] = addr;
        } else {
            const count: u32 = @popCount(rlist) + @intFromBool(pc_lr);
            var addr = self.regs[13] -% (count * 4);
            self.regs[13] = addr;
            var i: u4 = 0;
            while (i < 8) : (i += 1) {
                if (rlist & (@as(u8, 1) << @as(u3, @intCast(i))) != 0) {
                    try bus.write(u32, addr, self.regs[i]);
                    addr +%= 4;
                    cycles += 1;
                }
            }
            if (pc_lr) {
                try bus.write(u32, addr, self.regs[14]);
                cycles += 1;
            }
        }
        self.regs[15] +%= 2;
        return cycles + wait;
    }

    fn thumbMultiLoadStore(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const load = op & (1 << 11) != 0;
        const rb: u3 = @truncate(op >> 8);
        const rlist: u8 = @truncate(op);

        if (rlist == 0) {
            const addr = self.regs[rb];
            self.regs[rb] = addr +% 0x40;
            if (load) {
                self.regs[15] = try bus.read(u32, addr) & pc_align_thumb;
                return 5 + self.dataWait(bus, addr, true) + self.branchWait(bus, self.regs[15], false);
            } else {
                try bus.write(u32, addr, self.regs[15] +% 6);
                self.regs[15] +%= 2;
                self.next_fetch_nonseq = true;
                return 3 + self.storeWait(bus, addr, true);
            }
        }

        var addr = self.regs[rb];
        const final_base = addr +% (@as(u32, @popCount(rlist)) * 4);
        const wait = self.burstWait(bus, addr, @popCount(rlist), !load);
        const first_reg: u3 = @intCast(@ctz(rlist));
        var cycles: u32 = 1;
        var i: u4 = 0;
        while (i < 8) : (i += 1) {
            const reg_idx: u3 = @intCast(i);
            if (rlist & (@as(u8, 1) << reg_idx) == 0) continue;
            if (load) {
                self.regs[reg_idx] = try bus.read(u32, addr);
            } else {
                const val = if (reg_idx == rb and reg_idx != first_reg) final_base else self.regs[reg_idx];
                try bus.write(u32, addr, val);
            }
            addr +%= 4;
            cycles += 1;
        }
        if (!load or (rlist & (@as(u8, 1) << rb) == 0)) {
            self.regs[rb] = final_base;
        }
        self.regs[15] +%= 2;
        self.next_fetch_nonseq = true;
        return cycles + wait;
    }

    fn thumbBranchCond(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const cond: u4 = @truncate(op >> 8);
        if (!self.condition(cond)) {
            self.regs[15] +%= 2;
            return 1;
        }
        const imm: i8 = @bitCast(@as(u8, @truncate(op)));
        self.regs[15] = self.regs[15] +% 4 +% @as(u32, @bitCast(@as(i32, imm) * 2));
        return 3 + self.branchWait(bus, self.regs[15], false);
    }

    fn thumbBranchUncond(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const imm: i11 = @bitCast(@as(u11, @truncate(op)));
        self.regs[15] = self.regs[15] +% 4 +% @as(u32, @bitCast(@as(i32, imm) * 2));
        return 3 + self.branchWait(bus, self.regs[15], false);
    }

    fn thumbBlPrefix(self: *Cpu, _: *Bus, op: u16) Error!u32 {
        const imm: i11 = @bitCast(@as(u11, @truncate(op)));
        self.regs[14] = (self.regs[15] +% 4) +% @as(u32, @bitCast(@as(i32, imm) << 12));
        self.regs[15] +%= 2;
        return 1;
    }

    fn thumbBlSuffix(self: *Cpu, bus: *Bus, op: u16) Error!u32 {
        const next_pc = self.regs[15] +% 2;
        const offset: u32 = @as(u32, op & 0x7ff) << 1;
        self.regs[15] = self.regs[14] +% offset;
        self.regs[14] = next_pc | 1;
        return 3 + self.branchWait(bus, self.regs[15], false);
    }
};

test "prefetch does not shorten instruction fetches" {
    // movs r0, #1; movs r0, #2, executed from the mirrored ROM window.
    var rom: [0xc0]u8 = @splat(0);
    rom[0..4].* = .{ 0x01, 0x20, 0x02, 0x20 };
    var bus: Bus = .{ .rom = &rom };
    // Prefetch on, ROM2 left at 8 sequential wait cycles.
    bus.waitstates.adjust(0x4000);
    bus.prefetch.enabled = true;
    var cpu = Cpu.init();
    cpu.regs[15] = 0x0c00_0000;
    cpu.cpsr |= 1 << 5; // Thumb

    // Both fetches pay the sequential wait; prefetch only helps long operations.
    try std.testing.expectEqual(@as(u32, 9), try cpu.step(&bus));
    try std.testing.expectEqual(@as(u32, 9), try cpu.step(&bus));
}

test "ARM ADD wraps and sets flags followed by a conditional MOV" {
    // adds r0, r0, #1; movne r1, #1; moveq r1, #2
    const rom = [_]u8{ 1, 0, 0x90, 0xe2, 1, 0x10, 0xa0, 0x13, 2, 0x10, 0xa0, 0x03 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[0] = 0xffff_ffff;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expect(cpu.flagZ() and cpu.flagC() and !cpu.flagV() and !cpu.flagN());
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
    _ = try cpu.step(&bus);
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
    var cpu = Cpu.init();
    cpu.regs[0] = bus_mod.rom_base + 5;
    cpu.regs[14] = bus_mod.rom_base + 0x10;
    _ = try cpu.step(&bus);
    try std.testing.expect(cpu.isThumb());
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    _ = try cpu.step(&bus); // push {r0, lr}
    _ = try cpu.step(&bus); // adds r0, #5
    try std.testing.expectEqual(bus_mod.rom_base + 10, cpu.regs[0]);
    _ = try cpu.step(&bus); // pop {r1, pc}
    try std.testing.expectEqual(bus_mod.rom_base + 5, cpu.regs[1]);
    try std.testing.expectEqual(bus_mod.rom_base + 0x10, cpu.regs[15]);
}

test "Thumb BX returns to ARM and aligns the target" {
    // bx r0; padding; mov r2, #42 (ARM)
    const rom = [_]u8{ 0x00, 0x47, 0, 0, 0x2a, 0x20, 0xa0, 0xe3 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);
    cpu.regs[0] = bus_mod.rom_base + 6;
    _ = try cpu.step(&bus);
    try std.testing.expect(!cpu.isThumb());
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 42), cpu.regs[2]);
}

test "Thumb BLX register raises the undefined exception on ARMv4T" {
    const rom = [_]u8{ 0x80, 0x47 }; // blx r0, an ARMv5T encoding
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);
    cpu.regs[0] = bus_mod.rom_base + 4;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.undefined, cpu.currentMode());
    try std.testing.expect(!cpu.isThumb());
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 2, cpu.regs[14]);
    try std.testing.expect(cpu.cpsr & Cpu.flag_i != 0);
}

test "a coprocessor instruction raises the undefined exception" {
    const rom = [_]u8{ 0x10, 0x0e, 0x10, 0xee }; // mrc p14, 0, r0, c0, c0, 0
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.undefined, cpu.currentMode());
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[14]);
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
            var cpu = Cpu.init();
            cpu.setFlag(Cpu.flag_t, is_thumb);
            cpu.setFlag(Cpu.flag_c, false);
            cpu.setFlag(Cpu.flag_v, true);
            cpu.regs[1] = 0x8000_0001;
            cpu.regs[2] = case.amount;
            _ = try cpu.step(&bus);
            try std.testing.expectEqual(case.result, cpu.regs[1]);
            try std.testing.expectEqual(case.carry, cpu.flagC());
            try std.testing.expect(cpu.flagN() and !cpu.flagZ() and cpu.flagV());
        }
    }
}

test "ARM and Thumb ADC and SBC distinguish carry from signed overflow" {
    const arm = [_]u8{ 0x01, 0x00, 0xb0, 0xe0, 0x01, 0x00, 0xd0, 0xe0 }; // adcs; sbcs r0, r0, r1
    const thumb = [_]u8{ 0x48, 0x41, 0x88, 0x41 }; // adcs; sbcs r0, r1
    var bus: Bus = .{ .rom = &arm };
    for ([_]bool{ false, true }) |is_thumb| {
        bus.rom = if (is_thumb) &thumb else &arm;
        var cpu = Cpu.init();
        cpu.setFlag(Cpu.flag_t, is_thumb);
        cpu.setFlag(Cpu.flag_c, true);
        cpu.regs[0] = 0x7fff_ffff;
        _ = try cpu.step(&bus);
        try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs[0]);
        try std.testing.expect(cpu.flagN() and !cpu.flagZ() and !cpu.flagC() and cpu.flagV());
        _ = try cpu.step(&bus);
        try std.testing.expectEqual(@as(u32, 0x7fff_ffff), cpu.regs[0]);
        try std.testing.expect(!cpu.flagN() and !cpu.flagZ() and cpu.flagC() and cpu.flagV());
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
        var cpu = Cpu.init();
        cpu.setFlag(Cpu.flag_t, is_thumb);
        cpu.regs[1] = base;
        cpu.regs[2] = 1;
        _ = try cpu.step(&bus);
        _ = try cpu.step(&bus);
        try std.testing.expectEqual(@as(u32, 0xa500_0080), cpu.regs[0]);
        try std.testing.expectEqual(@as(u32, 0xffff_ff80), cpu.regs[3]);
    }
}

test "ARM unaligned LDR rotates bytes and register shift reads PC+12" {
    // ldr r0, [r1] (0xe5910000); mov r2, r15, lsl r3 (0xe1a0231f)
    const rom = [_]u8{ 0x00, 0x00, 0x91, 0xe5, 0x1f, 0x23, 0xa0, 0xe1 };
    var bus: Bus = .{ .rom = &rom };
    try bus.write(u32, 0x0300_0000, 0x1122_3344);
    var cpu = Cpu.init();
    cpu.regs[1] = 0x0300_0001;
    cpu.regs[3] = 0;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x4411_2233), cpu.regs[0]);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(bus_mod.rom_base + 4 + 12, cpu.regs[2]);
}

test "ARM mode switching preserves banked SP, LR, and SPSR" {
    var cpu = Cpu.init();
    cpu.regs[14] = 0x1234_5678;
    cpu.setMode(.irq);
    try std.testing.expectEqual(@as(u32, 0x0300_7fa0), cpu.regs[13]);
    cpu.regs[14] = 0xaaaa_bbbb;
    cpu.spsr = 0x6000_001f;
    cpu.setMode(.system);
    try std.testing.expectEqual(@as(u32, 0x0300_7f00), cpu.regs[13]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs[14]);
    cpu.setMode(.irq);
    try std.testing.expectEqual(@as(u32, 0xaaaa_bbbb), cpu.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x6000_001f), cpu.spsr);
}

test "ARM SMULL produces signed 64-bit product with flags" {
    // smulls r0, r1, r2, r3 (0xe0d1_0392)
    const rom = [_]u8{ 0x92, 0x03, 0xd1, 0xe0 };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[2] = @bitCast(@as(i32, -0x1_0000));
    cpu.regs[3] = 0x2_0000;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[0]);
    try std.testing.expectEqual(@as(u32, pc_align_thumb), cpu.regs[1]);
    try std.testing.expect(cpu.flagN() and !cpu.flagZ());
}

test "CPU enters IRQ mode when IME, IE, IF are active and I flag is clear" {
    var rom: [0x40]u8 = @splat(0);
    for (0..rom.len / 4) |i| {
        rom[i * 4 ..][0..4].* = .{ 0, 0, 0xa0, 0xe1 }; // ARM nop
    }
    var bus: Bus = .{ .rom = &rom, .ime = 1, .ie = 1 << 3, .irq_flags = 1 << 3 };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_i, false);
    const orig_cpsr = cpu.cpsr;

    // The request is latched at a boundary after a short entry delay, so step
    // until the exception is actually taken.
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.system, cpu.currentMode());
    var interrupted_pc: u32 = 0;
    var entry_cycles: u32 = 0;
    for (0..32) |_| {
        if (cpu.currentMode() == .irq) break;
        interrupted_pc = cpu.regs[15];
        entry_cycles = try cpu.step(&bus);
    }
    try std.testing.expect(entry_cycles >= 3);
    try std.testing.expectEqual(Mode.irq, cpu.currentMode());
    try std.testing.expect(!cpu.isThumb());
    try std.testing.expect(cpu.cpsr & Cpu.flag_i != 0);
    try std.testing.expectEqual(orig_cpsr, cpu.spsr);
    try std.testing.expectEqual(interrupted_pc +% 4, cpu.regs[14]);
    try std.testing.expectEqual(@as(u32, 0x0000_0018), cpu.regs[15]);
}

test "CPU ignores IRQ when IME is zero or I flag is set" {
    const rom = [_]u8{ 0, 0, 0xa0, 0xe1 }; // nop
    var bus: Bus = .{ .rom = &rom, .ime = 0, .ie = 1 << 3, .irq_flags = 1 << 3 };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_i, false);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.system, cpu.currentMode());

    bus.ime = 1;
    cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_i, true);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.system, cpu.currentMode());
}

test "a pending timer IRQ is entered at its delivery deadline" {
    var rom: [0x40]u8 = @splat(0);
    for (0..rom.len / 4) |i| {
        rom[i * 4 ..][0..4].* = .{ 0, 0, 0xa0, 0xe1 }; // ARM nop
    }
    var bus: Bus = .{ .rom = &rom, .ime = 1, .ie = 1 << 3, .irq_flags = 1 << 3 };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_i, false);
    cpu.regs[15] = bus_mod.rom_base;

    // Before the deadline the CPU keeps executing instructions; at the deadline
    // boundary the request is taken. The fitted entry latency does not apply.
    bus.timer_irq_at[0] = 100;
    bus.now = 99;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.system, cpu.currentMode());

    bus.now = 100;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.irq, cpu.currentMode());
    try std.testing.expectEqual(@as(u64, 0), bus.timer_irq_at[0]);
}

test "BIOS IRQ stub dispatches to 0x03007FFC handler and restores state" {
    // 0x08000000: nop (ARM)
    // 0x08000020: movs r4, #0x42 (0x2442); bx lr (0x4770)
    var rom: [0x40]u8 = @splat(0);
    rom[0..4].* = .{ 0, 0, 0xa0, 0xe1 };
    rom[0x20..0x24].* = .{ 0x42, 0x24, 0x70, 0x47 };

    var bus: Bus = .{ .rom = &rom, .ime = 1, .ie = 1, .irq_flags = 1 };
    try bus.write(u32, 0x0300_7ffc, bus_mod.rom_base + 0x21); // Thumb handler

    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_i, false);
    cpu.regs[0] = 0x1111_2222;
    const orig_cpsr = cpu.cpsr;

    var interrupted_pc: u32 = 0;
    for (0..32) |_| {
        if (cpu.currentMode() == .irq) break;
        interrupted_pc = cpu.regs[15];
        _ = try cpu.step(&bus);
    }
    try std.testing.expectEqual(@as(u32, 0x0000_0018), cpu.regs[15]);
    _ = try cpu.step(&bus); // BIOS stub -> Thumb handler
    try std.testing.expect(cpu.isThumb());
    try std.testing.expectEqual(bus_mod.rom_base + 0x20, cpu.regs[15]);
    _ = try cpu.step(&bus); // movs r4, #0x42
    _ = try cpu.step(&bus); // bx lr -> 0x20
    try std.testing.expectEqual(@as(u32, 0x0000_0020), cpu.regs[15]);
    _ = try cpu.step(&bus); // BIOS return -> interrupted instruction
    try std.testing.expectEqual(Mode.system, cpu.currentMode());
    try std.testing.expectEqual(orig_cpsr, cpu.cpsr);
    try std.testing.expectEqual(interrupted_pc, cpu.regs[15]);
    try std.testing.expectEqual(@as(u32, 0x1111_2222), cpu.regs[0]);
    try std.testing.expectEqual(@as(u32, 0x42), cpu.regs[4]);
}

test "IRQ return preserves a timer request raised after the guest ack" {
    var bus: Bus = .{ .rom = &.{}, .ie = irq_mod.timer0, .irq_flags = irq_mod.timer0 };
    var cpu = Cpu.init();
    _ = try cpu.enterIrq(&bus);
    _ = try cpu.stepBiosIrqStub(&bus, 0x18);

    try bus.write(u16, 0x0400_0202, irq_mod.timer0);
    bus.timers.writeReload(0, 0xffff);
    bus.timers.writeControl(0, 0x00c0);
    bus.advanceTimers(30, 1, 0);
    _ = try cpu.stepBiosIrqStub(&bus, 0x20);
    try std.testing.expectEqual(irq_mod.timer0, bus.irq_flags);
    try std.testing.expectEqual(@as(u64, 36), bus.timer_irq_at[0]);
}

test "ARM compare with Rd equal to PC restores SPSR without branching" {
    const rom = [_]u8{ 0x00, 0xf0, 0x5f, 0xe1 }; // CMP PC, R0 with Rd bits set.
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[8] = 32;
    cpu.setMode(.fiq);
    cpu.regs[8] = 64;
    cpu.spsr = @backingInt(Mode.system);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.system, cpu.currentMode());
    try std.testing.expectEqual(@as(u32, 32), cpu.regs[8]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try std.testing.expect(!cpu.flagZ());
}

test "IRQ epilogue instruction timing in internal memory" {
    const base = 0x0300_0100;
    const stack = 0x0300_0200;
    var bus: Bus = .{ .rom = &.{} };
    try bus.write(u32, base, 0xe8bd_500f); // ldmia sp!, {r0-r3, r12, lr}
    try bus.write(u32, base + 4, 0xe25e_f004); // subs pc, lr, #4
    try bus.write(u32, stack + 20, base + 12);
    var cpu = Cpu.init();
    cpu.setMode(.irq);
    cpu.spsr = @backingInt(Mode.system);
    cpu.regs[13] = stack;
    cpu.regs[15] = base;

    const restore = try cpu.step(&bus);
    const refill = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 8), restore);
    try std.testing.expectEqual(@as(u32, 3), refill);
    try std.testing.expectEqual(@as(u32, base + 8), cpu.regs[15]);
    try std.testing.expectEqual(Mode.system, cpu.currentMode());
}

test "CpuSet copies and fills, CpuFastSet rounds to eight words" {
    var bus: Bus = .{ .rom = &.{} };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);

    try bus.write(u16, 0x0200_0000, 0xbeef);
    try bus.write(u16, 0x0200_0002, 0xcafe);
    cpu.regs[0] = 0x0200_0000;
    cpu.regs[1] = 0x0200_0010;
    cpu.regs[2] = 2; // two halfwords, copy
    _ = try cpu.biosCpuSet(&bus);
    try std.testing.expectEqual(@as(u16, 0xbeef), try bus.read(u16, 0x0200_0010));
    try std.testing.expectEqual(@as(u16, 0xcafe), try bus.read(u16, 0x0200_0012));

    try bus.write(u16, 0x0200_0004, 0x5678);
    cpu.regs[0] = 0x0200_0004;
    cpu.regs[1] = 0x0200_0020;
    cpu.regs[2] = (1 << 24) | 1; // one halfword, fill
    _ = try cpu.biosCpuSet(&bus);
    try std.testing.expectEqual(@as(u16, 0x5678), try bus.read(u16, 0x0200_0020));

    // Bit 26 selects 32-bit units.
    try bus.write(u32, 0x0200_0030, 0x1122_3344);
    cpu.regs[0] = 0x0200_0030;
    cpu.regs[1] = 0x0200_0034;
    cpu.regs[2] = (1 << 26) | 1;
    _ = try cpu.biosCpuSet(&bus);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try bus.read(u32, 0x0200_0034));

    // A 16-bit set from an odd source reports the high byte of each halfword.
    try bus.write(u32, 0x0200_0050, 0xcafe_babe);
    cpu.regs[0] = 0x0200_0051;
    cpu.regs[1] = 0x0200_0060;
    cpu.regs[2] = 2;
    _ = try cpu.biosCpuSet(&bus);
    try std.testing.expectEqual(@as(u16, 0x00ba), try bus.read(u16, 0x0200_0060));
    try std.testing.expectEqual(@as(u16, 0x00ca), try bus.read(u16, 0x0200_0062));

    try bus.write(u32, 0x0200_0040, 0x1111_2222);
    cpu.regs[0] = 0x0200_0040;
    cpu.regs[1] = 0x0200_0080;
    cpu.regs[2] = 1; // rounds up to eight words
    _ = try cpu.biosCpuFastSet(&bus);
    try std.testing.expectEqual(@as(u32, 0x1111_2222), try bus.read(u32, 0x0200_0080));
    try std.testing.expectEqual(@as(u32, 0), try bus.read(u32, 0x0200_0084));

    cpu.regs[0] = 0x0200_0040;
    cpu.regs[1] = 0x0200_00a0;
    cpu.regs[2] = (1 << 24) | 1;
    _ = try cpu.biosCpuFastSet(&bus);
    for (0..8) |i| {
        try std.testing.expectEqual(@as(u32, 0x1111_2222), try bus.read(u32, 0x0200_00a0 + @as(u32, @intCast(i)) * 4));
    }
}

test "IntrWait (0x04) waits for an acknowledged IRQ source" {
    // Thumb: swi #4 (0xdf04)
    const rom = [_]u8{ 0x04, 0xdf };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);
    cpu.regs[0] = 1; // discard existing flags
    cpu.regs[1] = 1 << 3; // TIMER0
    _ = try cpu.step(&bus); // Not raised yet: stay on the SWI
    try std.testing.expectEqual(bus_mod.rom_base, cpu.regs[15]);

    try bus.write(u16, bios_flag_word, 1 << 3); // BIOS handler acknowledged
    _ = try cpu.step(&bus); // Now returns and clears the matched BIOS flag
    try std.testing.expectEqual(bus_mod.rom_base + 2, cpu.regs[15]);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, bios_flag_word));
}

test "Halt wakes after the BIOS halt exit latency" {
    // Thumb: swi #2 (0xdf02)
    const rom = [_]u8{ 0x02, 0xdf };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);

    // No enabled source: the SWI stays in place and the CPU keeps polling.
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(bus_mod.rom_base, cpu.regs[15]);

    // A request with IME clear only wakes the halt, but unwinding the BIOS
    // frame costs far more than an ordinary SWI.
    bus.ie = 1;
    bus.irq_flags = 1;
    const cycles = try cpu.step(&bus);
    try std.testing.expectEqual(bus_mod.rom_base + 2, cpu.regs[15]);
    // The ROM fetch adds its sequential wait on top of the BIOS exit cost.
    try std.testing.expect(cycles >= Cpu.halt_exit_cycles);
}

test "the next instruction sees the DMA latch instead of open bus" {
    const rom = [_]u8{ 0x08, 0x68, 0x08, 0x68, 0x00, 0x20, 0x00, 0x40 }; // ldr twice
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);
    cpu.regs[1] = 0x1000_0000;
    bus.dma_bus = 0xdead_0000;
    bus.dma_bus_pending = true;

    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0xdead_0000), cpu.regs[0]);
    _ = try cpu.step(&bus);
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
    var cpu = Cpu.init();
    cpu.setMode(.fiq);
    cpu.regs[1] = bus_mod.rom_base + 8;
    cpu.regs[8] = 0x1248;
    cpu.regs[9] = 0x8421;
    cpu.regs[10] = 0x0f;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0x2481), cpu.banked_r8_r12_usr[0]);
    _ = try cpu.step(&bus);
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
    var cpu = Cpu.init();
    try bus.write(u32, 0x0300_0000, 1);
    try bus.write(u32, 0x0300_0004, 2);
    cpu.setMode(.fiq);
    cpu.regs[1] = bus_mod.rom_base + 8;
    cpu.regs[8] = 0x0300_0000;
    cpu.regs[9] = 3;
    cpu.regs[10] = 0x0300_0000;
    _ = try cpu.step(&bus);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 1), try bus.read(u32, 0x0300_0000));
    try std.testing.expectEqual(@as(u32, 3), try bus.read(u32, 0x0300_0004));
    try std.testing.expectEqual(@as(u32, 2), cpu.regs[10]);
}

test "an ARMv5 doubleword store raises the undefined exception" {
    const rom = [_]u8{ 0xf0, 0x20, 0xcb, 0xe1 }; // strd r2, [r11], an ARMv5TE encoding
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(Mode.undefined, cpu.currentMode());
    try std.testing.expectEqual(@as(u32, 0x0000_0004), cpu.regs[15]);
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[14]);
}

test "swap with Rm equal to PC stores the pipeline value" {
    const rom = [_]u8{ 0x9f, 0x20, 0x0b, 0xe1 }; // swp r2, r15, [r11]
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[11] = 0x0300_0000;
    cpu.regs[15] = bus_mod.rom_base;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(bus_mod.rom_base + 8, try bus.read(u32, 0x0300_0000));
}

test "a long multiply with equal destinations keeps the high word" {
    const rom = [_]u8{ 0x90, 0x10, 0x81, 0xe0 }; // umull r1, r1, r0, r0
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.regs[0] = 3;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs[1]);
}

test "Halt polls no later than an enabled HBlank edge" {
    var bus: Bus = .{ .rom = &.{}, .ie = irq_mod.hblank, .dispstat = 0x10 };
    bus.now = video_mod.cycles_per_line * 3 + video_mod.hblank_start - 2;
    var cpu = Cpu.init();
    cpu.regs[15] = 0x0300_0000;
    try bus.write(u32, cpu.regs[15], 0xef02_0000);
    try std.testing.expectEqual(@as(u32, 2), try cpu.step(&bus));
    try std.testing.expectEqual(@as(u32, 0x0300_0000), cpu.regs[15]);
}

test "Halt stops polling when an enabled serial IRQ becomes due" {
    const pc = 0x0300_0000;
    var bus: Bus = .{ .rom = &.{}, .ie = irq_mod.serial };
    var cpu = Cpu.init();
    cpu.regs[15] = pc;
    try bus.write(u32, pc, 0xef02_0000); // swi Halt
    try bus.write(u16, 0x0400_0128, 0x4083);
    bus.sio.advance(63);

    try std.testing.expectEqual(@as(u32, 1), try cpu.step(&bus));
    try std.testing.expectEqual(@as(u32, pc), cpu.regs[15]);
    bus.sio.advance(1);
    try std.testing.expect(bus.sio.takeIrq());
    bus.irq_flags = irq_mod.serial;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(u32, pc + 4), cpu.regs[15]);
}

test "IntrWait discards the stale acknowledgement once and enables IME" {
    // Thumb: swi #4 (0xdf04)
    const rom = [_]u8{ 0x04, 0xdf };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);
    cpu.regs[0] = 1; // discard
    cpu.regs[1] = 1 << 3; // TIMER0
    try bus.write(u16, bios_flag_word, 1 << 3); // acknowledged before the call

    _ = try cpu.step(&bus); // clears the stale bit and stays halted on the SWI
    try std.testing.expectEqual(bus_mod.rom_base, cpu.regs[15]);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, bios_flag_word));
    try std.testing.expectEqual(@as(u16, 1), bus.ime); // the BIOS halt loop enables it

    // The discard happens on entry only, so the next acknowledgement returns.
    try bus.write(u16, bios_flag_word, 1 << 3);
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(bus_mod.rom_base + 2, cpu.regs[15]);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, bios_flag_word));
}

test "ARM and Thumb SWI handle Div (0x06) and VBlankIntrWait (0x05)" {
    // Thumb: swi #6 (0xdf06)
    // ARM (+4): swi #5 (0xef050000)
    const rom = [_]u8{ 0x06, 0xdf, 0, 0, 0, 0, 0x05, 0xef };
    var bus: Bus = .{ .rom = &rom };
    var cpu = Cpu.init();
    cpu.setFlag(Cpu.flag_t, true);
    cpu.regs[0] = @bitCast(@as(i32, -23));
    cpu.regs[1] = 5;
    _ = try cpu.step(&bus);
    try std.testing.expectEqual(@as(i32, -4), @as(i32, @bitCast(cpu.regs[0])));
    try std.testing.expectEqual(@as(i32, -3), @as(i32, @bitCast(cpu.regs[1])));
    try std.testing.expectEqual(@as(u32, 4), cpu.regs[3]);

    cpu.setFlag(Cpu.flag_t, false);
    cpu.regs[15] = bus_mod.rom_base + 4;
    _ = try cpu.step(&bus); // Wait while 0x03007FF8 bit 0 is 0
    try std.testing.expectEqual(bus_mod.rom_base + 4, cpu.regs[15]);
    try bus.write(u16, bios_flag_word, 1);
    _ = try cpu.step(&bus); // Advances once VBlank flag is set
    try std.testing.expectEqual(bus_mod.rom_base + 8, cpu.regs[15]);
    try std.testing.expectEqual(@as(u16, 0), try bus.read(u16, bios_flag_word));
}
