// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#include <stdint.h>

#define REG_DISPCNT (*(volatile uint16_t *)0x04000000)
#define REG_VCOUNT (*(volatile uint16_t *)0x04000006)
#define REG_KEYINPUT (*(volatile uint16_t *)0x04000130)
#define VRAM ((volatile uint16_t *)0x06000000)

enum {
    SCREEN_WIDTH = 240,
    SCREEN_HEIGHT = 160,
    BLOCK_SIZE = 16,
    BLOCK_START_X = 40,
    BLOCK_START_Y = 60,
    BLOCK_STEP = 2,
    COLOR_BLACK = 0,
    COLOR_GREEN = 0x03e0,
    COLOR_BLUE = 0x7c00,
    DISPLAY_MODE_3 = 3,
    DISPLAY_FORCE_BLANK = 1 << 7,
    DISPLAY_ENABLE_BG2 = 1 << 10,
    KEY_A = 1 << 0,
    KEY_RIGHT = 1 << 4,
};

__attribute__((noinline)) static void fill_rect(int left, int top, int width,
                                                int height, uint16_t color) {
    for (int row = 0; row < height; ++row) {
        volatile uint16_t *dst = &VRAM[(top + row) * SCREEN_WIDTH + left];
        for (int col = 0; col < width; ++col) {
            dst[col] = color;
        }
    }
}

int main(void) {
    REG_DISPCNT = DISPLAY_FORCE_BLANK;
    fill_rect(0, 0, SCREEN_WIDTH, SCREEN_HEIGHT, COLOR_BLACK);

    int block_x = BLOCK_START_X;
    uint16_t color = COLOR_GREEN;
    fill_rect(block_x, BLOCK_START_Y, BLOCK_SIZE, BLOCK_SIZE, color);
    REG_DISPCNT = DISPLAY_MODE_3 | DISPLAY_ENABLE_BG2;

    while (1) {
        while (REG_VCOUNT >= SCREEN_HEIGHT) {
        }
        while (REG_VCOUNT < SCREEN_HEIGHT) {
        }

        uint16_t keys = ~REG_KEYINPUT;
        int next_x = block_x;
        uint16_t next_color = (keys & KEY_A) != 0 ? COLOR_BLUE : COLOR_GREEN;
        if ((keys & KEY_RIGHT) != 0 && block_x < SCREEN_WIDTH - BLOCK_SIZE) {
            next_x += BLOCK_STEP;
        }

        if (next_x != block_x || next_color != color) {
            fill_rect(block_x, BLOCK_START_Y, BLOCK_SIZE, BLOCK_SIZE,
                      COLOR_BLACK);
            block_x = next_x;
            color = next_color;
            fill_rect(block_x, BLOCK_START_Y, BLOCK_SIZE, BLOCK_SIZE, color);
        }
    }
}
