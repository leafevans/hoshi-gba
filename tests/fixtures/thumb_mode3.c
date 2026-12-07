#include <stdint.h>

#define REG_DISPCNT  (*(volatile uint16_t *)0x04000000)
#define REG_VCOUNT   (*(volatile uint16_t *)0x04000006)
#define REG_KEYINPUT (*(volatile uint16_t *)0x04000130)
#define VRAM         ((volatile uint16_t *)0x06000000)

__attribute__((noinline))
static void fill_rect(int x, int y, int w, int h, uint16_t color) {
    for (int row = 0; row < h; ++row) {
        volatile uint16_t *dst = &VRAM[(y + row) * 240 + x];
        for (int col = 0; col < w; ++col) {
            dst[col] = color;
        }
    }
}

int main(void) {
    REG_DISPCNT = 0x0080;
    fill_rect(0, 0, 240, 160, 0x0000);

    int x = 40;
    int y = 60;
    uint16_t color = 0x03e0; // Green
    fill_rect(x, y, 16, 16, color);
    REG_DISPCNT = 0x0403;

    while (1) {
        while (REG_VCOUNT >= 160) {}
        while (REG_VCOUNT < 160) {}

        uint16_t keys = ~REG_KEYINPUT;
        int next_x = x;
        uint16_t next_color = (keys & (1 << 0)) ? 0x7c00 : 0x03e0;
        if ((keys & (1 << 4)) && x < 224) {
            next_x += 2;
        }

        if (next_x != x || next_color != color) {
            fill_rect(x, y, 16, 16, 0x0000);
            x = next_x;
            color = next_color;
            fill_rect(x, y, 16, 16, color);
        }
    }
}
