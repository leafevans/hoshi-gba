//! Public API of the hoshi-gba core: the guest machine and the frame it draws.
const emulator_mod = @import("emulator.zig");
const video_mod = @import("core/video.zig");

pub const Emulator = emulator_mod.Emulator;
pub const max_rom_size = emulator_mod.max_rom_size;

pub const Frame = video_mod.Frame;
pub const screen_width = video_mod.screen_width;
pub const screen_height = video_mod.screen_height;
