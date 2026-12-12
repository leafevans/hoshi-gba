// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! GBA sound: the PSG register file, the four synthesis channels,
//! direct-sound FIFOs, and the mixer. The mixer produces interleaved stereo
//! 16-bit samples at 32768 Hz, one every 512 guest cycles.
const std = @import("std");

pub const sample_rate: u32 = 32_768;
/// 16.78 MHz / 32768.
pub const cycles_per_sample: u32 = 512;
/// The PSG frame sequencer runs at 512 Hz.
const sequencer_cycles: u32 = 32_768;
const sample_capacity = 4096;
const fifo_capacity = 64;
/// A FIFO is topped up once it has half a DMA burst left.
const fifo_low_water = 16;

pub const Sound = struct {
    /// Raw register values. Reads mask the write-only bits, writes keep the
    /// frequency and trigger bits the software stored.
    channels: [16]u16 = @splat(0),
    control: [3]u16 = @splat(0),
    wave_ram: [8]u16 = @splat(0),

    square: [2]Square = .{ .{}, .{} },
    wave: Wave = .{},
    noise: Noise = .{},
    fifo: [2]Fifo = .{ .{}, .{} },

    sample_accumulator: u32 = 0,
    sequencer_cycles_elapsed: u32 = 0,
    sequencer_step: u3 = 0,
    samples: [sample_capacity]i16 = @splat(0),
    sample_write: usize = 0,
    sample_read: usize = 0,
    sample_count: usize = 0,

    pub const base: u32 = 0x0400_0060;
    pub const last: u32 = 0x0400_00a9;

    /// Writable bits of 0x60..0x7e; the gaps between sound channels read as 0.
    const channel_masks = [16]u16{
        0x007f, 0xffc0, 0x4000, 0, 0xffc0, 0, 0x4000, 0,
        0x00e0, 0xe000, 0x4000, 0, 0xff00, 0, 0x40ff, 0,
    };
    /// SOUNDCNT_L, SOUNDCNT_H, SOUNDCNT_X.
    const control_masks = [3]u16{ 0xff77, 0x770f, 0x0080 };
    const wave_first: u32 = 0x0400_0090;
    const wave_last: u32 = 0x0400_009f;
    const control_first: u32 = 0x0400_0080;
    const control_last: u32 = 0x0400_0084;
    /// The two holes beside SOUNDCNT_X read as zero rather than open bus.
    const zero_holes = [_]u32{ 0x0400_0086, 0x0400_008a };

    const Square = struct {
        phase: u32 = 0,
        volume: u4 = 0,
        envelope_cycles: u32 = 0,
        length: u16 = 0,
        sweep_cycles: u32 = 0,
        enabled: bool = false,
    };

    const Wave = struct {
        phase: u32 = 0,
        sample_index: u5 = 0,
        length: u16 = 0,
        enabled: bool = false,
    };

    const Noise = struct {
        phase: u32 = 0,
        lfsr: u15 = 0x7fff,
        volume: u4 = 0,
        envelope_cycles: u32 = 0,
        length: u16 = 0,
        enabled: bool = false,
    };

    const Fifo = struct {
        bytes: [fifo_capacity]u8 = @splat(0),
        read: usize = 0,
        write: usize = 0,
        count: usize = 0,
        current: i8 = 0,
        enabled: bool = false,

        fn push(self: *Fifo, byte: u8) void {
            if (self.count == fifo_capacity) return;
            self.bytes[self.write] = byte;
            self.write = (self.write + 1) % fifo_capacity;
            self.count += 1;
        }

        fn pushHalf(self: *Fifo, value: u16) void {
            self.push(@truncate(value));
            self.push(@truncate(value >> 8));
        }

        fn reset(self: *Fifo) void {
            self.read = 0;
            self.write = 0;
            self.count = 0;
            self.current = 0;
        }

        fn consume(self: *Fifo, clocks: u32) void {
            const consumed = @min(self.count, clocks);
            if (consumed == 0) return;
            self.read = (self.read + consumed) % self.bytes.len;
            self.count -= consumed;
            // The DAC holds the last byte when the queue runs dry.
            self.current = @bitCast(self.bytes[(self.read + self.bytes.len - 1) % self.bytes.len]);
        }
    };

    fn inWaveRam(address: u32) bool {
        return address >= wave_first and address <= wave_last;
    }

    fn controlIndex(address: u32) ?usize {
        if (address < control_first or address > control_last) return null;
        return (address - control_first) >> 1;
    }

    pub fn readHalf(self: *const Sound, address: u32, open_bus: u16) u16 {
        if (inWaveRam(address)) return self.wave_ram[(address - wave_first) >> 1];
        if (controlIndex(address)) |index| return self.control[index] & control_masks[index];
        if (address < control_first) {
            const index = (address - base) >> 1;
            return self.channels[index] & channel_masks[index];
        }
        for (zero_holes) |hole| {
            if (address == hole) return 0;
        }
        // FIFO ports are write-only.
        return open_bus;
    }

    pub fn writeHalf(self: *Sound, address: u32, value: u16) void {
        if (inWaveRam(address)) {
            self.wave_ram[(address - wave_first) >> 1] = value;
            return;
        }
        if (controlIndex(address)) |index| {
            self.writeControl(index, value);
            return;
        }
        if (address >= 0x0400_00a0 and address <= 0x0400_00a3) {
            self.fifo[0].pushHalf(value);
            return;
        }
        if (address >= 0x0400_00a4 and address <= 0x0400_00a7) {
            self.fifo[1].pushHalf(value);
            return;
        }
        if (address < control_first) {
            self.writeChannel((address - base) >> 1, value);
        }
    }

    fn writeControl(self: *Sound, index: usize, value: u16) void {
        self.control[index] = value;
        if (index != 1) return;
        // Disabling a direct-sound channel empties its FIFO.
        for ([_]u1{ 0, 1 }) |channel| {
            const shift: u4 = @intCast(10 + @as(usize, channel));
            const enable_bit: u16 = @as(u16, 1) << shift;
            if (value & enable_bit == 0) {
                self.fifo[channel].enabled = false;
                self.fifo[channel].reset();
            } else {
                self.fifo[channel].enabled = true;
            }
        }
    }

    fn writeChannel(self: *Sound, index: usize, value: u16) void {
        const previous = self.channels[index];
        self.channels[index] = value;
        switch (index) {
            2 => { // SOUND1CNT_X
                if (value & 0x8000 != 0) self.triggerSquare(0);
                if (previous & 0x4000 == 0 and value & 0x4000 != 0) {
                    self.square[0].length = 64 - (self.channels[1] & 0x3f);
                }
            },
            6 => { // SOUND2CNT_X
                if (value & 0x8000 != 0) self.triggerSquare(1);
                if (previous & 0x4000 == 0 and value & 0x4000 != 0) {
                    self.square[1].length = 64 - (self.channels[4] & 0x3f);
                }
            },
            10 => { // SOUND3CNT_X
                if (value & 0x8000 != 0) self.triggerWave();
                if (previous & 0x4000 == 0 and value & 0x4000 != 0) {
                    self.wave.length = 256 - (self.channels[9] & 0xff);
                }
            },
            14 => { // SOUND4CNT_X
                if (value & 0x8000 != 0) self.triggerNoise();
                if (previous & 0x4000 == 0 and value & 0x4000 != 0) {
                    self.noise.length = 64 - (self.channels[12] & 0x3f);
                }
            },
            else => {},
        }
    }

    fn triggerSquare(self: *Sound, channel: usize) void {
        const control_h = self.channels[if (channel == 0) 1 else 4];
        const state = &self.square[channel];
        state.phase = 0;
        state.volume = @truncate(control_h >> 12);
        state.envelope_cycles = 0;
        state.sweep_cycles = 0;
        const length_bits = control_h & 0x3f;
        state.length = if (length_bits == 0) 0 else 64 - length_bits;
        const x = self.channels[if (channel == 0) 2 else 6];
        // A zero frequency produces silence, which the hardware also does.
        state.enabled = (x & 0x07ff) != 0 and (x & 0x8000) != 0;
    }

    fn triggerWave(self: *Sound) void {
        const x = self.channels[10];
        self.wave.phase = 0;
        self.wave.sample_index = 0;
        const length_bits = self.channels[9] & 0xff;
        self.wave.length = if (length_bits == 0) 0 else 256 - length_bits;
        self.wave.enabled = (x & 0x07ff) != 0 and (x & 0x8000) != 0;
    }

    fn triggerNoise(self: *Sound) void {
        const control_l = self.channels[12];
        self.noise.phase = 0;
        self.noise.lfsr = 0x7fff;
        self.noise.volume = @truncate(control_l >> 12);
        self.noise.envelope_cycles = 0;
        const length_bits = control_l & 0x3f;
        self.noise.length = if (length_bits == 0) 0 else 64 - length_bits;
        self.noise.enabled = (self.channels[14] & 0x8000) != 0;
    }

    pub fn cyclesToSample(self: *const Sound) u32 {
        return cycles_per_sample - self.sample_accumulator;
    }

    /// Advance guest time: step the frame sequencer and emit samples.
    pub fn advance(self: *Sound, cycles: u32) void {
        self.sequencer_cycles_elapsed += cycles;
        while (self.sequencer_cycles_elapsed >= sequencer_cycles) {
            self.sequencer_cycles_elapsed -= sequencer_cycles;
            self.sequencerStep();
        }
        self.sample_accumulator += cycles;
        while (self.sample_accumulator >= cycles_per_sample) {
            self.sample_accumulator -= cycles_per_sample;
            self.mixSample();
        }
    }

    fn sequencerStep(self: *Sound) void {
        const step = self.sequencer_step;
        if (step & 1 == 0) {
            inline for (0..2) |channel| {
                if (self.square[channel].enabled and self.square[channel].length != 0) {
                    self.square[channel].length -= 1;
                    if (self.square[channel].length == 0) self.square[channel].enabled = false;
                }
            }
            if (self.wave.enabled and self.wave.length != 0) {
                self.wave.length -= 1;
                if (self.wave.length == 0) self.wave.enabled = false;
            }
            if (self.noise.enabled and self.noise.length != 0) {
                self.noise.length -= 1;
                if (self.noise.length == 0) self.noise.enabled = false;
            }
        }
        if (step & 3 == 2) self.stepSweep();
        if (step == 7) self.stepEnvelopes();
        self.sequencer_step = step +% 1;
    }

    fn stepEnvelopes(self: *Sound) void {
        for (&self.square) |*square| {
            const control_h = if (&square.* == &self.square[0]) self.channels[1] else self.channels[4];
            const period = (control_h >> 8) & 7;
            if (period == 0 or !square.enabled) continue;
            square.envelope_cycles += 1;
            if (square.envelope_cycles < period) continue;
            square.envelope_cycles = 0;
            const up = control_h & 0x0800 != 0;
            if (up) {
                if (square.volume < 15) square.volume += 1;
            } else if (square.volume > 0) {
                square.volume -= 1;
            }
        }
        const noise_control = self.channels[12];
        const period = (noise_control >> 8) & 7;
        if (period != 0 and self.noise.enabled) {
            self.noise.envelope_cycles += 1;
            if (self.noise.envelope_cycles >= period) {
                self.noise.envelope_cycles = 0;
                if (noise_control & 0x0800 != 0) {
                    if (self.noise.volume < 15) self.noise.volume += 1;
                } else if (self.noise.volume > 0) {
                    self.noise.volume -= 1;
                }
            }
        }
    }

    fn stepSweep(self: *Sound) void {
        const sweep = self.channels[0] & 0x7f;
        const shift = (sweep >> 4) & 7;
        if (shift == 0) return;
        const period = (sweep >> 0) & 7;
        if (period == 0) return;
        self.square[0].sweep_cycles += 1;
        if (self.square[0].sweep_cycles < period) return;
        self.square[0].sweep_cycles = 0;
        const frequency: i32 = self.channels[2] & 0x07ff;
        const delta = frequency >> @intCast(shift);
        const next = if (sweep & 0x08 != 0) frequency - delta else frequency + delta;
        if (next <= 0 or next > 0x7ff) {
            self.square[0].enabled = false;
            return;
        }
        self.channels[2] = (self.channels[2] & ~@as(u16, 0x07ff)) | @as(u16, @intCast(next));
    }

    fn squareOutput(self: *const Sound, channel: usize) i32 {
        const state = self.square[channel];
        const x = self.channels[if (channel == 0) 2 else 6];
        const frequency = x & 0x07ff;
        if (!state.enabled or frequency == 0) return 0;
        const control_h = if (channel == 0) self.channels[1] else self.channels[4];
        const duty: u32 = (control_h >> 6) & 3;
        const period: u32 = 128 * (2048 - @as(u32, frequency));
        const position = (state.phase * 8) / period;
        const threshold: u32 = switch (duty) {
            0 => 1,
            1 => 2,
            2 => 4,
            else => 6,
        };
        return if (position < threshold) @as(i32, state.volume) else -@as(i32, state.volume);
    }

    fn waveOutput(self: *const Sound) i32 {
        if (!self.wave.enabled) return 0;
        const volume_code: u32 = (self.channels[8] >> 13) & 3;
        const scale: i32 = switch (volume_code) {
            0 => 0,
            1 => 1,
            2 => 2,
            else => 4,
        };
        if (scale == 0) return 0;
        const nibble = self.waveSample();
        return (@as(i32, nibble) - 8) * scale * 4;
    }

    fn waveSample(self: *const Sound) u8 {
        const index: usize = self.wave.sample_index;
        const half = self.wave_ram[index / 4] >> @intCast((index % 4) * 4);
        return @truncate(half & 0xf);
    }

    fn noiseOutput(self: *const Sound) i32 {
        if (!self.noise.enabled) return 0;
        const amplitude: i32 = self.noise.volume;
        return if (self.noise.lfsr & 1 != 0) -amplitude else amplitude;
    }

    fn stepGenerators(self: *Sound) void {
        for (0..2) |channel| {
            const x = self.channels[if (channel == 0) 2 else 6];
            const frequency: u32 = x & 0x07ff;
            if (frequency == 0) continue;
            const period: u32 = 128 * (2048 - frequency);
            self.square[channel].phase += cycles_per_sample;
            if (self.square[channel].phase >= period) self.square[channel].phase %= period;
        }
        if (self.wave.enabled) {
            const frequency: u32 = self.channels[10] & 0x07ff;
            if (frequency != 0) {
                const period: u32 = 8 * (2048 - frequency);
                self.wave.phase += cycles_per_sample;
                while (self.wave.phase >= period) {
                    self.wave.phase -= period;
                    self.wave.sample_index = if (self.wave.sample_index == 31) 0 else self.wave.sample_index + 1;
                }
            }
        }
        if (self.noise.enabled) {
            const control_h = self.channels[14];
            const shift: u32 = (control_h >> 4) & 0xf;
            const divisor: u32 = switch (control_h & 7) {
                0 => 1,
                1 => 2,
                2 => 4,
                3 => 8,
                4 => 16,
                5 => 32,
                6 => 48,
                else => 64,
            };
            const period: u32 = @max(1, (131072 / 2) * divisor >> @intCast(shift));
            self.noise.phase += cycles_per_sample;
            while (self.noise.phase >= period) {
                self.noise.phase -= period;
                const bit: u15 = (self.noise.lfsr ^ (self.noise.lfsr >> 1)) & 1;
                self.noise.lfsr = (self.noise.lfsr >> 1) | (bit << 14);
            }
        }
    }

    fn mixSample(self: *Sound) void {
        const control_l = self.control[0];
        const control_h = self.control[1];
        const ratio: i32 = switch (control_h & 3) {
            0 => 2,
            1 => 4,
            2 => 8,
            else => 0,
        };
        const psg_channels = [4]i32{
            self.squareOutput(0),
            self.squareOutput(1),
            self.waveOutput(),
            self.noiseOutput(),
        };

        var left: i32 = 0;
        var right: i32 = 0;
        // PSG channels are enabled per side by SOUNDCNT_L bits 8-11 (right)
        // and 12-15 (left).
        for (psg_channels, 0..) |value, channel| {
            if (control_l & (@as(u16, 0x0100) << @as(u4, @intCast(channel))) != 0) right += value;
            if (control_l & (@as(u16, 0x1000) << @as(u4, @intCast(channel))) != 0) left += value;
        }
        const psg_right_volume: i32 = control_l & 7;
        const psg_left_volume: i32 = (control_l >> 4) & 7;
        right = @divTrunc(right * ratio * (psg_right_volume + 1), 8 * 8);
        left = @divTrunc(left * ratio * (psg_left_volume + 1), 8 * 8);

        const fifo_a: i32 = self.fifo[0].current;
        const fifo_b: i32 = self.fifo[1].current;
        const a_volume: i32 = if (control_h & 0x0200 != 0) 2 else 1;
        const b_volume: i32 = if (control_h & 0x2000 != 0) 2 else 1;
        const direct_scale: i32 = 96;
        if (self.fifo[0].enabled) {
            if (control_h & 0x0004 != 0) right += fifo_a * a_volume * direct_scale;
            if (control_h & 0x0008 != 0) left += fifo_a * a_volume * direct_scale;
        }
        if (self.fifo[1].enabled) {
            if (control_h & 0x0010 != 0) right += fifo_b * b_volume * direct_scale;
            if (control_h & 0x0020 != 0) left += fifo_b * b_volume * direct_scale;
        }

        if (self.control[2] & 0x0080 == 0) {
            left = 0;
            right = 0;
        }
        self.push(clampSample(left * 64), clampSample(right * 64));
        // Advance after sampling so the first sample reflects the phase at the
        // start of the tick, like the hardware's free-running generators.
        self.stepGenerators();
    }

    fn clampSample(value: i32) i16 {
        return @intCast(std.math.clamp(value, -32768, 32767));
    }

    fn push(self: *Sound, left: i16, right: i16) void {
        if (self.sample_count + 2 > sample_capacity) return;
        self.samples[self.sample_write] = left;
        self.sample_write = (self.sample_write + 1) % sample_capacity;
        self.samples[self.sample_write] = right;
        self.sample_write = (self.sample_write + 1) % sample_capacity;
        self.sample_count += 2;
    }

    /// Copy interleaved stereo samples out of the ring and advance the reader.
    pub fn readSamples(self: *Sound, out: []i16) usize {
        const available = @min(out.len, self.sample_count);
        var i: usize = 0;
        while (i < available) : (i += 1) {
            out[i] = self.samples[self.sample_read];
            self.sample_read = (self.sample_read + 1) % sample_capacity;
        }
        self.sample_count -= available;
        return available;
    }

    pub fn clockFifos(self: *Sound, overflows: [2]u32) void {
        if (overflows[0] == 0 and overflows[1] == 0) return;
        inline for (&self.fifo, 0..) |*fifo, channel| {
            const timer: u1 = @truncate(self.control[1] >> (6 + channel));
            fifo.consume(overflows[timer]);
        }
    }

    // The output mixer does not gate DMA requests from a clocked FIFO.
    pub fn refillEdge(self: *const Sound, comptime channel: u1, overflows: [2]u32) bool {
        const timer: u1 = @truncate(self.control[1] >> (6 + @as(u4, channel)));
        const queue = &self.fifo[channel];
        return self.control[2] & 0x80 != 0 and overflows[timer] != 0 and
            (queue.enabled or queue.count != 0) and queue.count <= fifo_low_water;
    }

    /// True while the direct-sound FIFO needs its DMA refill.
    pub fn fifoNeedsRefill(self: *const Sound, channel: usize) bool {
        return self.fifo[channel].enabled and self.fifo[channel].count <= fifo_low_water;
    }
};
test "sound registers keep their writable bits" {
    var sound: Sound = .{};
    sound.writeHalf(0x0400_0060, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x007f), sound.readHalf(0x0400_0060, 0));
    sound.writeHalf(0x0400_0084, 0xffff);
    try std.testing.expectEqual(@as(u16, 0x0080), sound.readHalf(0x0400_0084, 0));
    sound.writeHalf(0x0400_0090, 0x1234);
    try std.testing.expectEqual(@as(u16, 0x1234), sound.readHalf(0x0400_0090, 0));
    // Frequency and trigger bits are write-only but must survive a write.
    sound.writeHalf(0x0400_0064, 0x8780);
    try std.testing.expectEqual(@as(u16, 0x0000), sound.readHalf(0x0400_0064, 0));
    try std.testing.expectEqual(@as(u16, 0x8780), sound.channels[2]);
}

fn enablePsg(sound: *Sound) void {
    sound.writeHalf(0x0400_0084, 0x0080); // master enable
    sound.writeHalf(0x0400_0080, 0xff77); // both sides at full volume, all channels
    sound.writeHalf(0x0400_0082, 0x0002); // PSG ratio 100%
}

test "square channel emits the selected duty cycle" {
    var sound: Sound = .{};
    enablePsg(&sound);
    sound.writeHalf(0x0400_0062, 0xf080); // volume 15, 50% duty, no envelope
    sound.writeHalf(0x0400_0064, 0x8580); // frequency 0x580, trigger
    // One full wave is 160 samples at this frequency.
    sound.advance(cycles_per_sample * 160);
    var samples: [320]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 320), sound.readSamples(&samples));
    for (samples[0..80]) |sample| try std.testing.expect(sample > 0);
    for (samples[80 * 2 .. 160 * 2]) |sample| try std.testing.expect(sample < 0);
}

test "master enable gates the mixer" {
    var sound: Sound = .{};
    enablePsg(&sound);
    sound.writeHalf(0x0400_0062, 0xf080);
    sound.writeHalf(0x0400_0064, 0x8580);
    sound.writeHalf(0x0400_0084, 0x0000); // master off
    sound.advance(cycles_per_sample * 8);
    var samples: [16]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 16), sound.readSamples(&samples));
    for (samples) |sample| try std.testing.expectEqual(@as(i16, 0), sample);
}

test "envelope steps the square volume down to silence" {
    var sound: Sound = .{};
    enablePsg(&sound);
    sound.writeHalf(0x0400_0062, 0xf080 | (1 << 8)); // envelope step 1, direction down
    sound.writeHalf(0x0400_0064, 0x8580);
    // 16 envelope ticks at 64 Hz silence the channel.
    sound.advance(32768 * 8 * 18);
    var samples: [sample_capacity]i16 = undefined;
    const count = sound.readSamples(&samples);
    try std.testing.expect(count > 0);
    for (samples[count - 2 ..]) |sample| try std.testing.expectEqual(@as(i16, 0), sample);
    try std.testing.expectEqual(@as(u4, 0), sound.square[0].volume);
}

test "bulk FIFO clocks preserve order across wrap and hold the last sample" {
    var fifo: Sound.Fifo = .{};
    for (0..fifo_capacity) |i| fifo.push(@intCast(i));
    fifo.consume(fifo_capacity - 1);
    fifo.push(0x81);
    fifo.push(0x82);
    fifo.consume(2);
    try std.testing.expectEqual(@as(i8, -127), fifo.current);
    try std.testing.expectEqual(@as(usize, 1), fifo.count);
    fifo.consume(512);
    fifo.consume(1);
    try std.testing.expectEqual(@as(i8, -126), fifo.current);
    try std.testing.expectEqual(@as(usize, 0), fifo.count);
    try std.testing.expectEqual(fifo.write, fifo.read);
}

test "direct sound A plays the queued FIFO bytes" {
    var sound: Sound = .{};
    sound.writeHalf(0x0400_0084, 0x0080);
    sound.writeHalf(0x0400_0082, 0x0004 | 0x0008 | 0x0200 | 0x0400); // A on, both sides, 100%
    sound.writeHalf(0x0400_00a0, 0x0101);
    sound.clockFifos(.{ 1, 0 });
    sound.advance(cycles_per_sample * 2);
    var samples: [4]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 4), sound.readSamples(&samples));
    for (samples) |sample| try std.testing.expect(sample > 0);
    try std.testing.expectEqual(@as(i8, 1), sound.fifo[0].current);
}

test "direct sound follows the selected timer" {
    var sound: Sound = .{};
    sound.writeHalf(0x0400_0082, 0x0400 | 0x0040); // A enabled, clocked by timer 1
    sound.writeHalf(0x0400_00a0, 0x0303);
    sound.clockFifos(.{ 1, 0 }); // timer 0 is not selected
    try std.testing.expectEqual(@as(usize, 2), sound.fifo[0].count);
    sound.clockFifos(.{ 0, 1 });
    try std.testing.expectEqual(@as(usize, 1), sound.fifo[0].count);
    try std.testing.expectEqual(@as(i8, 3), sound.fifo[0].current);
}

test "FIFO refill requests appear when the queue runs low" {
    var sound: Sound = .{};
    sound.writeHalf(0x0400_0082, 0x0400); // A enabled, FIFO empty
    try std.testing.expect(sound.fifoNeedsRefill(0));
    // Sixteen halfwords fill the queue past the low-water mark.
    var i: usize = 0;
    while (i < 16) : (i += 1) sound.writeHalf(0x0400_00a0, 0x4040);
    try std.testing.expect(!sound.fifoNeedsRefill(0));
    sound.writeHalf(0x0400_0082, 0x0000); // disabling empties the queue
    try std.testing.expectEqual(@as(usize, 0), sound.fifo[0].count);
}

test "readSamples drains only what was queued" {
    var sound: Sound = .{};
    enablePsg(&sound);
    sound.writeHalf(0x0400_0062, 0xf080);
    sound.writeHalf(0x0400_0064, 0x8580);
    sound.advance(cycles_per_sample * 4);
    var samples: [32]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 8), sound.readSamples(&samples));
    try std.testing.expectEqual(@as(usize, 0), sound.readSamples(&samples));
}
