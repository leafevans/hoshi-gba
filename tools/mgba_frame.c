// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Headless libretro frontend: runs a ROM and writes the last video frame as
// little-endian RGB555, matching the layout HoshiGBA's frame dump uses.
// Built by tools/compare_frames.ps1; not part of the emulator or its tests.
#ifdef _WIN32
// This translation unit uses standard fopen on every host.
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

enum {
    SCREEN_WIDTH = 240,
    SCREEN_HEIGHT = 160,
    PIXEL_COUNT = SCREEN_WIDTH * SCREEN_HEIGHT,
    ARGUMENT_COUNT = 5,
};

// RGB555 packs each channel into five bits, red first.
enum {
    RGB555_RED_SHIFT = 0,
    RGB555_GREEN_SHIFT = 5,
    RGB555_BLUE_SHIFT = 10,
    RGB555_CHANNEL_MASK = 0x1FU,
};

// libretro's retro_environment returns false for commands it does not handle.
enum {
    ENV_GET_SYSTEM_DIRECTORY = 9,
    ENV_GET_PIXEL_FORMAT = 10,
    ENV_GET_SAVE_DIRECTORY = 31,
};

// Only the first RetroPad on the joypad device is connected.
enum {
    RETRO_PORT_JOYPAD = 0,
    RETRO_DEVICE_JOYPAD = 1,
};

enum pixel_format {
    PIXEL_FORMAT_0RGB1555 = 0,
    PIXEL_FORMAT_XRGB8888 = 1,
    PIXEL_FORMAT_RGB565 = 2,
};

enum exit_code {
    EXIT_OK = 0,
    EXIT_USAGE = 2,
    EXIT_DLL = 3,
    EXIT_ROM = 4,
    EXIT_LOAD_GAME = 5,
    EXIT_NO_FRAME = 6,
    EXIT_OUTPUT = 7,
};

struct game_info {
    const char *path;
    const void *data;
    size_t size;
    const char *meta;
};

struct system_info {
    const char *name;
    const char *version;
    const char *extensions;
    bool need_fullpath;
    bool block_extract;
};

static uint16_t frame[PIXEL_COUNT];
static enum pixel_format format;
static unsigned pressed_keys;
static unsigned frame_count;

static uint16_t xrgb8888_to_rgb555(uint32_t color) {
    const unsigned red = (color >> 19) & RGB555_CHANNEL_MASK;
    const unsigned green = (color >> 11) & RGB555_CHANNEL_MASK;
    const unsigned blue = (color >> 3) & RGB555_CHANNEL_MASK;
    return (uint16_t)((red << RGB555_RED_SHIFT) |
                      (green << RGB555_GREEN_SHIFT) |
                      (blue << RGB555_BLUE_SHIFT));
}

static uint16_t rgb565_to_rgb555(uint16_t color) {
    // The low green bit of RGB565 has no place in RGB555's five-bit field.
    const unsigned red = (color >> 11) & RGB555_CHANNEL_MASK;
    const unsigned green = (color >> 6) & RGB555_CHANNEL_MASK;
    const unsigned blue = color & RGB555_CHANNEL_MASK;
    return (uint16_t)((red << RGB555_RED_SHIFT) |
                      (green << RGB555_GREEN_SHIFT) |
                      (blue << RGB555_BLUE_SHIFT));
}

static bool environment(unsigned command, void *data) {
    switch (command) {
    case ENV_GET_PIXEL_FORMAT:
        format = *(enum pixel_format *)data;
        switch (format) {
        case PIXEL_FORMAT_XRGB8888:
        case PIXEL_FORMAT_RGB565:
            return true;
        default:
            return false;
        }
    case ENV_GET_SYSTEM_DIRECTORY:
    case ENV_GET_SAVE_DIRECTORY:
        *(const char **)data = ".zig-cache/mgba";
        return true;
    default:
        return false;
    }
}

static void video_refresh(const void *data, unsigned width, unsigned height,
                          size_t pitch) {
    if (data == NULL || width != SCREEN_WIDTH || height != SCREEN_HEIGHT) {
        return;
    }
    for (unsigned row = 0; row < height; ++row) {
        const void *row_data = (const uint8_t *)data + row * pitch;
        uint16_t *out = &frame[row * width];
        for (unsigned column = 0; column < width; ++column) {
            if (format == PIXEL_FORMAT_XRGB8888) {
                out[column] =
                    xrgb8888_to_rgb555(((const uint32_t *)row_data)[column]);
            } else {
                out[column] =
                    rgb565_to_rgb555(((const uint16_t *)row_data)[column]);
            }
        }
    }
    ++frame_count;
}

static void input_poll(void) {}

// RetroPad button IDs map onto HoshiGBA's KEYINPUT pressed-bit order.
static int16_t input_state(unsigned port, unsigned device, unsigned index,
                           unsigned button) {
    static const unsigned key_bits[] = {
        1U << 1, // B
        0U,      // Y has no keypad equivalent
        1U << 2, // Select
        1U << 3, // Start
        1U << 6, // Up
        1U << 7, // Down
        1U << 5, // Left
        1U << 4, // Right
        1U << 0, // A
        0U,      // X has no keypad equivalent
        1U << 9, // L
        1U << 8, // R
    };
    (void)index;
    if (port != RETRO_PORT_JOYPAD || device != RETRO_DEVICE_JOYPAD ||
        button >= sizeof(key_bits) / sizeof(key_bits[0])) {
        return 0;
    }
    return (int16_t)((pressed_keys & key_bits[button]) != 0);
}

static void audio_sample(int16_t left, int16_t right) {
    (void)left;
    (void)right;
}

static size_t audio_sample_batch(const int16_t *data, size_t frames) {
    (void)data;
    return frames;
}

#ifdef _WIN32
typedef HMODULE library_handle;
typedef FARPROC library_symbol;
#define open_library(path) LoadLibraryA(path)
#define find_symbol(handle, name) GetProcAddress(handle, name)
#define close_library(handle) FreeLibrary(handle)
#else
typedef void *library_handle;
typedef void *library_symbol;
#define open_library(path) dlopen(path, RTLD_NOW | RTLD_LOCAL)
#define find_symbol(handle, name) dlsym(handle, name)
#define close_library(handle) dlclose(handle)
#endif

// The supported loader ABIs represent symbols and function pointers at the
// same width. Copy the representation without pointer aliasing.
#define LOAD_ENTRY(return_type, name, parameters)                              \
    return_type(*name) parameters;                                             \
    library_symbol name##_symbol = find_symbol(library, #name);                \
    _Static_assert(sizeof(name) == sizeof(name##_symbol), "symbol width");     \
    if (name##_symbol == NULL) {                                               \
        close_library(library);                                                \
        return EXIT_DLL;                                                       \
    }                                                                          \
    memcpy(&name, &name##_symbol, sizeof(name));

static int run_libretro(const char *library_path, const char *rom_path,
                        const char *output_path, char **keys, int key_count) {
    const library_handle library = open_library(library_path);
    if (library == NULL) {
        return EXIT_DLL;
    }

    LOAD_ENTRY(void, retro_set_environment, (bool (*)(unsigned, void *)))
    LOAD_ENTRY(void, retro_init, (void))
    LOAD_ENTRY(void, retro_set_video_refresh,
               (void (*)(const void *, unsigned, unsigned, size_t)))
    LOAD_ENTRY(void, retro_set_input_poll, (void (*)(void)))
    LOAD_ENTRY(void, retro_set_input_state,
               (int16_t (*)(unsigned, unsigned, unsigned, unsigned)))
    LOAD_ENTRY(void, retro_set_audio_sample, (void (*)(int16_t, int16_t)))
    LOAD_ENTRY(void, retro_set_audio_sample_batch,
               (size_t (*)(const int16_t *, size_t)))
    LOAD_ENTRY(void, retro_get_system_info, (struct system_info *))
    LOAD_ENTRY(bool, retro_load_game, (const struct game_info *))
    LOAD_ENTRY(void, retro_run, (void))
    LOAD_ENTRY(void, retro_unload_game, (void))
    LOAD_ENTRY(void, retro_deinit, (void))

    struct system_info info;
    retro_get_system_info(&info);
    printf("%s %s\n", info.name, info.version);

    FILE *rom = fopen(rom_path, "rb");
    if (rom == NULL) {
        close_library(library);
        return EXIT_ROM;
    }
    fseek(rom, 0, SEEK_END);
    const long size = ftell(rom);
    rewind(rom);
    if (size <= 0) {
        fclose(rom);
        close_library(library);
        return EXIT_ROM;
    }
    void *data = malloc((size_t)size);
    if (data == NULL || fread(data, 1, (size_t)size, rom) != (size_t)size) {
        free(data);
        fclose(rom);
        close_library(library);
        return EXIT_ROM;
    }
    fclose(rom);

    retro_set_environment(environment);
    retro_set_video_refresh(video_refresh);
    retro_set_input_poll(input_poll);
    retro_set_input_state(input_state);
    retro_set_audio_sample(audio_sample);
    retro_set_audio_sample_batch(audio_sample_batch);
    retro_init();

    const struct game_info game = {rom_path, data, (size_t)size, NULL};
    int status = EXIT_OK;
    if (!retro_load_game(&game)) {
        status = EXIT_LOAD_GAME;
    } else {
        for (int i = 0; i < key_count; ++i) {
            pressed_keys = strtoul(keys[i], NULL, 0);
            retro_run();
        }
        retro_unload_game();
    }
    retro_deinit();
    close_library(library);
    free(data);
    if (status != EXIT_OK) {
        return status;
    }
    if (frame_count == 0) {
        return EXIT_NO_FRAME;
    }

    FILE *out = fopen(output_path, "wb");
    if (out == NULL) {
        return EXIT_OUTPUT;
    }
    const size_t written = fwrite(frame, sizeof(*frame), PIXEL_COUNT, out);
    if (fclose(out) != 0 || written != PIXEL_COUNT) {
        return EXIT_OUTPUT;
    }
    return EXIT_OK;
}

int main(int argc, char **argv) {
    if (argc < ARGUMENT_COUNT) {
        fprintf(stderr,
                "Usage: mgba_frame <libretro-library> <rom.gba> <out.rgb555> "
                "<key-mask>...\n");
        return EXIT_USAGE;
    }
    return run_libretro(argv[1], argv[2], argv[3], &argv[4], argc - 4);
}
