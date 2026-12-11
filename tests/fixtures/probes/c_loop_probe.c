int c_loop(void) {
    volatile int x = 0;
    for (int i = 0; i < 16; ++i) x += i;
    return x;
}
