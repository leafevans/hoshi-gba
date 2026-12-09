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
