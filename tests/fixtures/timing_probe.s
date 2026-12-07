.syntax unified
.cpu arm7tdmi
.arm
.text
#ifndef DMA_WORDS
#define DMA_WORDS 64
#endif
#ifndef DMA_ENABLED
#define DMA_ENABLED 1
#endif
    b boot
    .space 156
    .ascii "HOSHI TIMINGFXTM01"
    .byte 0x96
    .space 10
    .byte 78
    .space 2
boot:
    mov r8, #0x04000000
    mov r9, #0x06000000
    add r10, r8, #0x100
    mov r0, #0x800000
    str r0, [r10]          @ Reload 0; start TM0 at one tick per cycle.
    ldrh r1, [r10]          @ First counter read after enabling TM0.
    strh r1, [r9]
    add r11, r8, #0xd4
    mov r0, #0x02000000
    str r0, [r11]
    mov r0, #0x03000000
    str r0, [r11, #4]
    ldr r2, =(0x04000000 | (DMA_ENABLED << 31) | DMA_WORDS)
    ldrh r3, [r10]
    str r2, [r11, #8]
    ldrh r4, [r10]
    sub r4, r4, r3
    strh r4, [r9, #2]
    mov r0, #0
    strh r0, [r10, #2]
    ldr r0, =0x0403
    strh r0, [r8]
1:  b 1b
    .ltorg
