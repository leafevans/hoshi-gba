#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <windows.h>
struct game {
  const char* path;
  const void* data;
  size_t size;
  const char* meta;
};
struct info {
  const char *name, *version, *extensions;
  bool fullpath, block_extract;
};
static uint16_t pixels[240 * 160];
static unsigned format, keys, frames;
static bool env(unsigned cmd, void* p) {
  if (cmd == 10) {
    format = *(unsigned*)p;
    return format == 1 || format == 2;
  }
  if (cmd == 9 || cmd == 31) {
    *(const char**)p = ".zig-cache/mgba";
    return true;
  }
  return false;
}
static void video(const void* p, unsigned w, unsigned h, size_t pitch) {
  if (!p || w != 240 || h != 160) return;
  for (unsigned y = 0; y < h; y++)
    for (unsigned x = 0; x < w; x++) {
      const void* r = (const char*)p + y * pitch;
      unsigned c =
          format == 1 ? ((const uint32_t*)r)[x] : ((const uint16_t*)r)[x];
      pixels[y * w + x] =
          format == 1
              ? ((c >> 19) & 31) | ((c >> 6) & 992) | ((c << 7) & 31744)
              : ((c >> 11) & 31) | ((c >> 1) & 992) | ((c << 10) & 31744);
    }
  frames++;
}
static void poll(void) {}
static int16_t input(unsigned p, unsigned d, unsigned i, unsigned id) {
  static const unsigned map[16] = {2, 0, 4, 8, 64, 128, 32, 16, 1, 0, 512, 256};
  return !p && d == 1 && id < 16 && (keys & map[id]);
}
static void audio(int16_t l, int16_t r) {}
static size_t batch(const int16_t* d, size_t n) { return n; }
#define LOAD(ret, name, args)                          \
  ret(*name) args = (void*)GetProcAddress(dll, #name); \
  if (!name) return 3
int main(int argc, char** argv) {
  if (argc < 5) return 2;
  HMODULE dll = LoadLibraryA(argv[1]);
  if (!dll) return 3;
  LOAD(void, retro_set_environment, (bool (*)(unsigned, void*)));
  LOAD(void, retro_init, (void));
  LOAD(void, retro_set_video_refresh,
       (void (*)(const void*, unsigned, unsigned, size_t)));
  LOAD(void, retro_set_input_poll, (void (*)(void)));
  LOAD(void, retro_set_input_state,
       (int16_t (*)(unsigned, unsigned, unsigned, unsigned)));
  LOAD(void, retro_set_audio_sample, (void (*)(int16_t, int16_t)));
  LOAD(void, retro_set_audio_sample_batch,
       (size_t (*)(const int16_t*, size_t)));
  LOAD(void, retro_get_system_info, (struct info*));
  LOAD(bool, retro_load_game, (const struct game*));
  LOAD(void, retro_run, (void));
  LOAD(void, retro_unload_game, (void));
  LOAD(void, retro_deinit, (void));
  struct info info;
  retro_get_system_info(&info);
  printf("%s %s\n", info.name, info.version);
  FILE* rom = fopen(argv[2], "rb");
  if (!rom) return 4;
  fseek(rom, 0, SEEK_END);
  long size = ftell(rom);
  rewind(rom);
  if (size <= 0) return 4;
  void* data = malloc(size);
  if (!data || fread(data, 1, size, rom) != (size_t)size) return 4;
  fclose(rom);
  retro_set_environment(env);
  retro_set_video_refresh(video);
  retro_set_input_poll(poll);
  retro_set_input_state(input);
  retro_set_audio_sample(audio);
  retro_set_audio_sample_batch(batch);
  retro_init();
  struct game game = {argv[2], data, size, NULL};
  if (!retro_load_game(&game)) return 5;
  for (int i = 4; i < argc; i++) {
    keys = strtoul(argv[i], NULL, 0);
    retro_run();
  }
  retro_unload_game();
  retro_deinit();
  free(data);
  if (!frames) return 6;
  FILE* out = fopen(argv[3], "wb");
  if (!out) return 7;
  size_t written = fwrite(pixels, sizeof(*pixels), 240 * 160, out);
  return fclose(out) || written != 240 * 160 ? 7 : 0;
}
