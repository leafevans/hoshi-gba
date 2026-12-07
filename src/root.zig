//! Platform-independent GBA core entry point.
const std = @import("std");
const bus_mod = @import("core/bus.zig");
const cpu_mod = @import("core/cpu.zig");
const timers_mod = @import("core/timers.zig");
const video_mod = @import("core/video.zig");

pub const screen_width = video_mod.screen_width;
pub const screen_height = video_mod.screen_height;
pub const Frame = video_mod.Frame;
pub const max_rom_size = 32 * 1024 * 1024;

pub const Emulator = struct {
    bus: bus_mod.Bus,
    cpu: cpu_mod.Cpu,
    video: video_mod.Video,
    fault: ?Fault,
    dma_stall: u32,
    dma_irq: u16,

    pub const Fault = struct { pc: u32, instruction: ?u32 };

    /// Start at the cartridge entry point without a BIOS. ROM bytes are borrowed
    /// and must remain readable and unchanged for the life of the emulator.
    pub fn init(self: *Emulator, rom: []const u8) error{InvalidRomSize}!void {
        if (rom.len < 0xc0 or rom.len > max_rom_size) return error.InvalidRomSize;
        self.bus.rom = rom;
        @memset(&self.bus.ewram, 0);
        @memset(&self.bus.iwram, 0);
        @memset(&self.bus.vram, 0);
        @memset(&self.bus.palette, 0);
        @memset(&self.bus.oam, 0);
        self.bus.dispcnt = 0x0080;
        self.bus.dispstat = 0x0004;
        self.bus.bgcnt = @splat(0);
        self.bus.bghofs = @splat(0);
        self.bus.bgvofs = @splat(0);
        self.bus.bg2_matrix = .{ 0x100, 0, 0, 0x100 };
        self.bus.bg2_reference = @splat(0);
        self.bus.bg2_cursor = @splat(0);
        self.bus.window_bounds = @splat(0);
        self.bus.window_in = 0;
        self.bus.window_out = 0;
        self.bus.blend_control = 0;
        self.bus.blend_alpha = 0;
        self.bus.blend_y = 0;
        self.bus.vcount = 0;
        self.bus.keys = 0;
        self.bus.ie = 0;
        self.bus.irq_flags = 0;
        self.bus.ime = 0;
        self.bus.dma = .{};
        self.bus.timers = .{};
        self.cpu = .init();
        self.video.cycle = 0;
        self.dma_stall = 0;
        self.dma_irq = 0;
        @memset(&self.video.frame, 0x7fff);
        self.fault = null;
    }

    /// Set a pressed-button bit mask in KEYINPUT order (bit 0 = A).
    pub fn setKeys(self: *Emulator, pressed: u10) void {
        self.bus.keys = pressed;
    }

    /// Execute guest instructions until the next frame boundary. On error,
    /// fault contains the guest PC and, if fetched, the instruction encoding.
    pub fn runFrame(self: *Emulator) cpu_mod.Error!void {
        return self.runToBoundary(false);
    }

    /// Run until the next VBlank entry, when the visible frame is complete.
    pub fn runToVBlank(self: *Emulator) cpu_mod.Error!void {
        return self.runToBoundary(true);
    }

    fn runToBoundary(self: *Emulator, comptime vblank: bool) cpu_mod.Error!void {
        self.fault = null;
        while (true) {
            const old_line = self.bus.vcount;
            const pc = self.cpu.regs[15];
            const stalled = self.dma_stall != 0;
            const cycles = if (stalled)
                @min(self.dma_stall, video_mod.cycles_per_line - self.video.cycle % video_mod.cycles_per_line)
            else
                self.cpu.step(&self.bus) catch |err| {
                    self.fault = .{ .pc = pc, .instruction = self.cpu.instruction };
                    return err;
                };
            self.bus.irq_flags |= self.bus.timers.advance(cycles);
            const wrapped = self.video.advance(&self.bus, cycles);
            if (stalled) {
                self.dma_stall -= cycles;
                if (self.dma_stall == 0) {
                    self.bus.irq_flags |= self.dma_irq;
                    self.dma_irq = 0;
                }
            }
            if (self.dma_stall == 0) {
                const completion = self.bus.dma.runPendingTimed(&self.bus) catch |err| {
                    self.fault = .{ .pc = pc, .instruction = self.cpu.instruction };
                    return err;
                };
                self.dma_stall = completion.cycles;
                if (completion.cycles == 0) {
                    self.bus.irq_flags |= completion.irq_mask;
                } else {
                    self.dma_irq = completion.irq_mask;
                }
            }
            if (if (vblank) old_line < screen_height and self.bus.vcount == screen_height else wrapped) break;
        }
    }

    /// Borrow the current 240x160 frame in row-major GBA RGB555 (red in bits 0-4).
    /// Visible rows are overwritten as the next runFrame call advances.
    pub fn framebuffer(self: *const Emulator) *const Frame {
        return &self.video.frame;
    }
};

test "HBlank DMA completes before the next guest instruction" {
    var rom: [0xc0]u8 = @splat(0);
    // nop; ldr r0, [r1]; b .
    rom[0..12].* = .{ 0, 0, 0xa0, 0xe1, 0, 0, 0x91, 0xe5, 0xfe, 0xff, 0xff, 0xea };
    const emu = try std.testing.allocator.create(Emulator);
    defer std.testing.allocator.destroy(emu);
    try emu.init(&rom);
    emu.video.cycle = 959;
    emu.cpu.regs[1] = 0x0300_0000;
    try emu.bus.write(u32, 0x0200_0000, 0x1234_5678);
    try emu.bus.write(u32, 0x0400_00d4, 0x0200_0000);
    try emu.bus.write(u32, 0x0400_00d8, 0x0300_0000);
    try emu.bus.write(u32, 0x0400_00dc, 0xa400_0001);
    try emu.runFrame();
    try std.testing.expectEqual(@as(u32, 0x1234_5678), emu.cpu.regs[0]);
}

test {
    std.testing.refAllDecls(@This());
    _ = bus_mod;
    _ = cpu_mod;
    _ = timers_mod;
    _ = video_mod;
}
