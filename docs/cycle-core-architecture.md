# Cycle-accurate core architecture

Goal: replace the instruction-aggregate timing with a cycle-driven core, so the
mGBA/NanoBoyAdvance timing tests can pass exactly. This document records the
target architecture, the reference designs it is taken from, the module
interfaces, and the migration order.

## Reference designs (what is actually copied in spirit)

| reference | what to take |
| --- | --- |
| ares (ARM7TDMI + GBA CPU) | instruction is a sequence of N/S/I cycles; each access calls the bus, the bus steps the clock; prefetch unit sits in the fetch path of the bus |
| mGBA (ARM7TDMI + memory map) | memory map with per-region wait states; instruction cycle table per addressing mode; bus access functions return the number of cycles they consumed |
| NanoBoyAdvance (Scheduler + Bus::Step) | a single scheduler advances every component by cycles; DMA registers its duration, timers run per cycle, prefetch is a buffer with countdown/duty |
| MesenCE / GBAHawk (Mesen scheduler) | deterministic event ordering: components run in a fixed order within a cycle, all events scheduled by absolute clock |

None of these can be layered onto an aggregate model; the ordering information
is lost. That is why the component ports on this branch stalled.

## Target module layout

```
Scheduler (u64 clock, ordered events)
  ├── Cpu      (cycle-driven ARM7TDMI/Thumb pipeline)
  ├── Bus      (wait states, prefetch, open bus, DMA arbitration)
  ├── Timer    (absolute prescaler phase, cascade)
  ├── Dma      (channels with start delay, latch, bus stealing)
  ├── Ppu      (line based, already close)
  └── Apu/Sio  (timer-driven, consume scheduler cycles)
```

### Scheduler

```zig
pub const Scheduler = struct {
    now: u64 = 0,
    /// Advance every component by `cycles` in the canonical order.
    pub fn advance(self: *Scheduler, cycles: u32) void;
    /// Absolute time of a scheduled event.
    pub fn at(self: *const Scheduler, delta: u32) u64;
};
```

Rules: one clock shared by every component; no component stores "now"; every
observation (timer read, IRQ sample) happens at the exact cycle it is requested.

### Cpu (cycle driven)

```zig
pub const BusCycle = enum { nonsequential, sequential, internal };

pub const Cpu = struct {
    /// Execute exactly one instruction, emitting bus cycles as it runs.
    /// Returns the number of cycles consumed (for cross-checks only; the clock
    /// is advanced through the bus).
    pub fn step(self: *Cpu, bus: *Bus) Error!void;

    // instruction helpers used by the handlers
    fn fetch(self: *Cpu, bus: *Bus, size: u32) Error!(u32 + cycles);
    fn read(self: *Cpu, bus: *Bus, address: u32, size: u32) Error!(u32 + cycles);
    fn write(self: *Cpu, bus: *Bus, address: u32, size: u32, value: u32) Error!void;
    fn idle(self: *Cpu, cycles: u32) void;          // I cycles, no bus
};
```

Every handler is a state machine over these primitives:
- ARM ALU: 1S (fetch word) + 1I.
- Thumb ALU: 1S (fetch halfword) + 1I.
- LDR/STR: 1S + 1N (data) + 1I.
- LDM/STM: 1S + N + (count-1)S/I + 1I.
- MUL: 1S + mI; long multiply: 1S + mI + 1I.
- B/BL: 1S + 1N refill + 2S pipeline, etc.

### Bus

```zig
pub const Bus = struct {
    /// Instruction fetch: goes through the prefetch unit and the wait states.
    pub fn fetchCode(self: *Bus, address: u32, size: u32, seq: bool) u32;
    /// Data access: N/S wait per region, DMA arbitration, open bus on unmapped.
    pub fn readData(self: *Bus, address: u32, size: u32) struct { value: u32, cycles: u32 };
    pub fn writeData(self: *Bus, address: u32, size: u32, value: u32) u32;
    /// Internal cycle: advances everything except the cartridge bus.
    pub fn idle(self: *Bus, cycles: u32) void;
};
```

Bus responsibilities: wait-state tables per region, prefetch buffer (burst
draining during internal cycles), open bus, DMA stealing accesses, and ticking
the components through the scheduler.

### Prefetch

Ported from ares, but now driven by bus cycles rather than by aggregate
instructions: on a code fetch the buffer either serves the opcode (S cycle) or
starts/continues a burst (N/S cycles); data accesses and branches reset it.
The probe target is `c_loop_probe` = 263 cycles (today 291).

### Timers

Absolute prescaler phase: each channel keeps `counter` and `phase`; the
scheduler advances them per cycle; a read samples exactly at its cycle; enabling
a timer starts counting at the write cycle's tail (the probe reads 7/4 when
this is right).

### DMA

Channels are scheduler events: start delay, per-unit duration, latch of the
last value, open bus while unmapped, and bus stealing that interleaves with CPU
cycles. IRQ/DMA interactions are ordered on the scheduler, not at instruction
boundaries.

## Migration order

1. **M1** Add the Scheduler, make `Bus.tick` advance timers, DMA stub, prefetch
   and PPU through it; keep the aggregate model behind the switch and prove the
   default suites unchanged.
2. **M2** Convert fetch: ALU + branch handlers emit S/I cycles through
   `fetchCode`/`idle`; the probe must read 263 in the cycle model.
3. **M3** Convert data access: LDR/STR/LDM/STM emit N/S/I; ldmia/ldr/str
   clusters go to zero.
4. **M4** Convert multiply, then HLE BIOS cycles, then SWI/halt; BIOS cluster
   zero.
5. **M5** Timer absolute phase and DMA arbitration; r94 Timing 2020/2020 with
   the cycle model, SIO 4/4, Timer count-up fixed.
6. **M6** Switch the default, delete the aggregate model, run all suites, merge.

Each step: `zig build test`, default suite comparison, probe readings, and
`timing-deltas.py --score` recorded in the commit message.

## Non-goals

- No new accuracy features beyond the suites.
- No behavioural change for the default model during migration.
- No component keeps its own clock; every observation is at the scheduler's
  current cycle.
