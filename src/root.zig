// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Public API of the hoshi-gba core: the guest machine and the frame it draws.
const emulator_mod = @import("emulator.zig");
const machine_mod = @import("machine.zig");
const video_mod = @import("core/video.zig");

pub const Emulator = emulator_mod.Emulator;
pub const max_rom_size = emulator_mod.max_rom_size;

/// System-neutral machine used by hosts; GBA today, GB/GBC later.
pub const Machine = machine_mod.Machine;
pub const System = machine_mod.System;

pub const Frame = video_mod.Frame;
pub const screen_width = video_mod.screen_width;
pub const screen_height = video_mod.screen_height;

test {
    // The cycle-stepped core is not wired into the emulator yet; analysing it
    // here keeps its tests in the default run.
    _ = @import("core/cycle.zig");
}
