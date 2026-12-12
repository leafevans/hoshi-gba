# Timing model

[Emulator](../src/emulator.zig) records the absolute cycle at the start of
each step. [Bus](../src/core/bus.zig) tracks how many cycles within the step
have already reached timers, serial I/O and audio. The frame loop advances
only the uncharged remainder for those devices. Video advances at retirement;
CPU reads of DISPSTAT sample the HBlank bit at the data beat.

## Cartridge and transfers

WAITCNT tables specify additional waits, not total access durations. A data
beat consumes a base cycle plus its waits. Crossing a memory region restarts
a block transfer's non-sequential timing. Internal accesses can overlap ROM
prefetch. The CPU tracks progress in cycles, capped at eight halfwords; it
does not store a second copy of the instruction data.

DMA can stall the CPU while peripherals keep advancing. A resumed data access
can see the last DMA bus value. Immediate DMA timer reads include the setup
and source read beats in their snapshot without advancing the live counter.

## Interrupts

Peripheral requests propagate before CPU entry. IME enabling an already
pending request drains two instruction slots. CPSR.I gates exception entry.
The timer prescaler follows the scheduler phase. Halt can wake on an enabled
source even when IME is clear.

BIOS service costs, DMA overlap and prefetch handoff are approximations.
Passing a timing ROM does not establish cycle accuracy for other workloads.
Use the [headless runner](../tools/README.md) to reproduce measurements.
