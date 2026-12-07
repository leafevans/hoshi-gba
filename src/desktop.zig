//! SDL3 desktop host. The emulator core does not depend on SDL or on this module.
const std = @import("std");
const builtin = @import("builtin");
const hoshi_gba = @import("hoshi_gba");

const width = hoshi_gba.screen_width;
const height = hoshi_gba.screen_height;
// 280896 cycles per frame at 2^24 Hz, rounded to nanoseconds.
const frame_ns = 16_742_706;

/// Run on the application's main thread until the window is closed or Escape is pressed.
pub fn run(emu: *hoshi_gba.Emulator) !void {
    return runLoop(emu, null);
}

/// Run for at most frame_limit presented frames, for smoke testing. Zero does no work.
pub fn runFrames(emu: *hoshi_gba.Emulator, frame_limit: usize) !void {
    return runLoop(emu, frame_limit);
}

fn runLoop(emu: *hoshi_gba.Emulator, frame_limit: ?usize) !void {
    var remaining = frame_limit;
    if (remaining == 0) return;

    var lib = try Library.open();
    defer lib.close();
    const sdl = try Sdl.load(&lib);
    defer sdl.SDL_Quit();
    if (!sdl.SDL_Init(0x20)) return sdl.fail("SDL_Init"); // SDL_INIT_VIDEO

    const window = sdl.SDL_CreateWindow("HoshiGBA", width * 3, height * 3, 0x20) orelse
        return sdl.fail("SDL_CreateWindow"); // SDL_WINDOW_RESIZABLE
    defer sdl.SDL_DestroyWindow(window);
    const renderer = sdl.SDL_CreateRenderer(window, null) orelse return sdl.fail("SDL_CreateRenderer");
    defer sdl.SDL_DestroyRenderer(renderer);
    if (!sdl.SDL_SetRenderLogicalPresentation(renderer, width, height, 2))
        return sdl.fail("SDL_SetRenderLogicalPresentation"); // SDL_LOGICAL_PRESENTATION_LETTERBOX

    const texture = sdl.SDL_CreateTexture(renderer, 0x16362004, 1, width, height) orelse
        return sdl.fail("SDL_CreateTexture"); // ARGB8888, STREAMING
    defer sdl.SDL_DestroyTexture(texture);
    if (!sdl.SDL_SetTextureScaleMode(texture, 0)) return sdl.fail("SDL_SetTextureScaleMode"); // NEAREST
    if (!sdl.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 255)) return sdl.fail("SDL_SetRenderDrawColor");

    var pixels: [width * height]u32 = undefined;
    var deadline = sdl.SDL_GetTicksNS();
    defer emu.setKeys(0);
    while (true) {
        var event: Event = undefined;
        while (sdl.SDL_PollEvent(&event)) switch (event.kind) {
            0x100, 0x210 => return, // SDL_EVENT_QUIT, SDL_EVENT_WINDOW_CLOSE_REQUESTED
            else => {},
        };

        var pressed: u10 = 0;
        if (sdl.SDL_GetKeyboardFocus() == window) {
            var count: c_int = 0;
            const keys = sdl.SDL_GetKeyboardState(&count)[0..@intCast(@max(count, 0))];
            if (keyDown(keys, 41)) return; // Escape
            pressed = gbaKeys(keys);
        }
        emu.setKeys(pressed);
        try emu.runFrame();
        for (emu.framebuffer(), &pixels) |color, *pixel| pixel.* = argb8888(color);
        if (!sdl.SDL_UpdateTexture(texture, null, &pixels, width * @sizeOf(u32))) return sdl.fail("SDL_UpdateTexture");
        if (!sdl.SDL_RenderClear(renderer)) return sdl.fail("SDL_RenderClear");
        if (!sdl.SDL_RenderTexture(renderer, texture, null, null)) return sdl.fail("SDL_RenderTexture");
        if (!sdl.SDL_RenderPresent(renderer)) return sdl.fail("SDL_RenderPresent");

        if (remaining) |*frames| {
            frames.* -= 1;
            if (frames.* == 0) return;
        }

        // Keep an absolute deadline to absorb sleep jitter, but don't try to catch up after a stall.
        deadline += frame_ns;
        const now = sdl.SDL_GetTicksNS();
        if (deadline > now) {
            sdl.SDL_DelayPrecise(deadline - now);
        } else if (now - deadline >= frame_ns) {
            deadline = now;
        }
    }
}

fn keyDown(keys: []const bool, scancode: usize) bool {
    return scancode < keys.len and keys[scancode];
}

fn gbaKeys(keys: []const bool) u10 {
    // SDL scancodes in GBA KEYINPUT bit order: A, B, Select, Start, Right, Left, Up, Down, R, L.
    const scancodes = [_]usize{ 27, 29, 42, 40, 79, 80, 82, 81, 22, 4 }; // X, Z, Backspace, Enter, arrows, S, A
    var pressed: u10 = 0;
    for (scancodes, 0..) |scancode, bit| {
        if (keyDown(keys, scancode)) pressed |= @as(u10, 1) << @as(u4, @intCast(bit));
    }
    return pressed;
}

fn expand5(value: u5) u32 {
    return (@as(u32, value) << 3) | (@as(u32, value) >> 2);
}

fn argb8888(color: u16) u32 {
    const red = expand5(@truncate(color));
    const green = expand5(@truncate(color >> 5));
    const blue = expand5(@truncate(color >> 10));
    return 0xff000000 | (red << 16) | (green << 8) | blue;
}

const Window = opaque {};
const Renderer = opaque {};
const Texture = opaque {};
const Rect = extern struct { x: c_int, y: c_int, w: c_int, h: c_int };
const FRect = extern struct { x: f32, y: f32, w: f32, h: f32 };
// SDL_Event has 128 bytes of storage and the alignment of its largest scalar member.
const Event = extern union { kind: u32, padding: [128]u8, timestamp_alignment: u64, pointer_alignment: ?*anyopaque };

const Sdl = struct {
    SDL_Init: *const fn (u32) callconv(.c) bool,
    SDL_Quit: *const fn () callconv(.c) void,
    SDL_GetError: *const fn () callconv(.c) [*:0]const u8,
    SDL_CreateWindow: *const fn ([*:0]const u8, c_int, c_int, u64) callconv(.c) ?*Window,
    SDL_DestroyWindow: *const fn (*Window) callconv(.c) void,
    SDL_CreateRenderer: *const fn (*Window, ?[*:0]const u8) callconv(.c) ?*Renderer,
    SDL_DestroyRenderer: *const fn (*Renderer) callconv(.c) void,
    SDL_SetRenderLogicalPresentation: *const fn (*Renderer, c_int, c_int, c_int) callconv(.c) bool,
    SDL_CreateTexture: *const fn (*Renderer, u32, c_int, c_int, c_int) callconv(.c) ?*Texture,
    SDL_DestroyTexture: *const fn (*Texture) callconv(.c) void,
    SDL_SetTextureScaleMode: *const fn (*Texture, c_int) callconv(.c) bool,
    SDL_SetRenderDrawColor: *const fn (*Renderer, u8, u8, u8, u8) callconv(.c) bool,
    SDL_UpdateTexture: *const fn (*Texture, ?*const Rect, *const anyopaque, c_int) callconv(.c) bool,
    SDL_RenderClear: *const fn (*Renderer) callconv(.c) bool,
    SDL_RenderTexture: *const fn (*Renderer, *Texture, ?*const FRect, ?*const FRect) callconv(.c) bool,
    SDL_RenderPresent: *const fn (*Renderer) callconv(.c) bool,
    SDL_PollEvent: *const fn (*Event) callconv(.c) bool,
    SDL_GetKeyboardFocus: *const fn () callconv(.c) ?*Window,
    SDL_GetKeyboardState: *const fn (*c_int) callconv(.c) [*]const bool,
    SDL_GetTicksNS: *const fn () callconv(.c) u64,
    SDL_DelayPrecise: *const fn (u64) callconv(.c) void,

    fn load(lib: *Library) !Sdl {
        var sdl: Sdl = undefined;
        const info = @typeInfo(Sdl).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            @field(sdl, name) = lib.lookup(T, name) orelse {
                std.log.err("SDL3 runtime is missing {s}; install SDL 3.2 or newer", .{name});
                return error.SdlSymbolMissing;
            };
        }
        return sdl;
    }

    fn fail(sdl: Sdl, operation: []const u8) error{SdlOperationFailed} {
        std.log.err("{s}: {s}", .{ operation, sdl.SDL_GetError() });
        return error.SdlOperationFailed;
    }
};

const Library = struct {
    const use_dlopen = builtin.link_libc and switch (builtin.os.tag) {
        .linux, .macos => true,
        else => false,
    };
    const Handle = if (builtin.os.tag == .windows) *anyopaque else if (use_dlopen) std.DynLib else void;
    handle: Handle,

    fn open() !Library {
        if (builtin.os.tag == .windows) {
            // Search beside the executable and in System32, not in the working directory or PATH.
            const name = std.unicode.utf8ToUtf16LeStringLiteral("SDL3.dll");
            const handle = LoadLibraryExW(name, null, 0x200 | 0x800) orelse {
                std.log.err("Could not load SDL3.dll; place a matching SDL 3.2+ DLL next to the executable", .{});
                return error.SdlLibraryUnavailable;
            };
            return .{ .handle = handle };
        } else if (use_dlopen) {
            const names: []const []const u8 = switch (builtin.os.tag) {
                .linux => &.{ "libSDL3.so.0", "libSDL3.so" },
                .macos => &.{ "libSDL3.0.dylib", "libSDL3.dylib" },
                else => unreachable,
            };
            for (names) |name| {
                const handle = std.DynLib.open(name) catch continue;
                return .{ .handle = handle };
            }
            std.log.err("Could not load SDL3; install SDL 3.2+ in the dynamic loader's search path", .{});
            return error.SdlLibraryUnavailable;
        } else {
            return error.UnsupportedDesktopTarget;
        }
    }

    fn lookup(self: *Library, comptime T: type, name: [:0]const u8) ?T {
        if (builtin.os.tag == .windows) {
            const symbol = GetProcAddress(self.handle, name) orelse return null;
            return @ptrCast(symbol);
        } else if (use_dlopen) {
            return self.handle.lookup(T, name);
        } else {
            return null;
        }
    }

    fn close(self: *Library) void {
        if (builtin.os.tag == .windows) {
            _ = FreeLibrary(self.handle);
        } else if (use_dlopen) {
            self.handle.close();
        }
    }

    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const fn () callconv(.winapi) isize;
    extern "kernel32" fn FreeLibrary(*anyopaque) callconv(.winapi) c_int;
};

test "GBA RGB555 expands to opaque ARGB8888" {
    try std.testing.expectEqual(0xff000000, argb8888(0x8000));
    try std.testing.expectEqual(0xffff0000, argb8888(0x001f));
    try std.testing.expectEqual(0xff00ff00, argb8888(0x03e0));
    try std.testing.expectEqual(0xff0000ff, argb8888(0x7c00));
    try std.testing.expectEqual(0xffffffff, argb8888(0x7fff));
    try std.testing.expectEqual(0xff848484, argb8888(0x4210));
}

test "desktop scancodes map to active-high GBA keypad bits" {
    const scancodes = [_]usize{ 27, 29, 42, 40, 79, 80, 82, 81, 22, 4 };
    var keys: [83]bool = @splat(false);
    try std.testing.expectEqual(0, gbaKeys(&keys));
    for (scancodes, 0..) |scancode, bit| {
        keys[scancode] = true;
        try std.testing.expectEqual(@as(u10, 1) << @as(u4, @intCast(bit)), gbaKeys(&keys));
        keys[scancode] = false;
    }
    @memset(&keys, true);
    try std.testing.expectEqual(0x3ff, gbaKeys(&keys));
    try std.testing.expectEqual(0, gbaKeys(&.{}));
}
