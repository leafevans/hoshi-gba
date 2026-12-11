// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
.syntax unified
.cpu arm7tdmi
.arm
.text
.global _start
_start:
    b boot
    .space 188
boot:
    adr r0, probe
    adr r1, probe_end
    mov r2, #0x03000000
1:  ldr r3, [r0], #4
    str r3, [r2], #4
    cmp r0, r1
    blo 1b
    mov r0, #0x03000000
    bx r0

probe:
    mov r8, #0x04000000
    mov r0, #0x80
    strh r0, [r8]
    mov r0, #0
    strh r0, [r8, #4]
    add r1, r8, #0x200
    strh r0, [r1, #8]
    mov r0, #0x100
    strh r0, [r8, #8]
    mov r1, #0x05000000
    ldr r0, =0x001f7fff
    str r0, [r1]
    ldr r0, =0x03e0
    strh r0, [r1, #4]
    mov r1, #0x06000000
    ldr r0, =0x11111111
    mov r2, #8
2:  str r0, [r1], #4
    subs r2, r2, #1
    bne 2b
    ldr r0, =0x22222222
    mov r2, #8
3:  str r0, [r1], #4
    subs r2, r2, #1
    bne 3b
    mov r1, #0x06000000
    add r1, r1, #0x800
    mov r2, #32
    mov r3, #0
4:  and r0, r3, #1
    orr r0, r0, lsl #16
    mov r4, #16
5:  str r0, [r1], #4
    subs r4, r4, #1
    bne 5b
    add r3, r3, #1
    subs r2, r2, #1
    bne 4b
    mov r10, #0x100
    mov r11, #0
    add r12, r8, #0x100
    mov r0, #0x800000
    str r0, [r12]
frame:
    mov r9, #160
    bl wait_line
    strh r10, [r8]
    mov r5, #0
case_loop:
    // Reopen on the green row after zero or one fully disabled scanlines.
    mov r9, r5, lsl #4
    add r9, r9, #7
    tst r5, #1
    subne r9, r9, #1
    bl wait_line
6:  ldrh r0, [r8, #4]
    tst r0, #2
    beq 6b
    strh r11, [r8]
    mov r9, r5, lsl #4
    add r9, r9, #8
    bl wait_line
    ldrh r6, [r12]
    mov r2, r5, lsr #1
    adr r1, delay_end
    sub r1, r1, r2, lsl #2
    sub r1, r1, #128
    bx r1
    .rept 35
    nop
    .endr
delay_end:
    strh r10, [r8]
    ldrh r7, [r12]
    sub r7, r7, r6
    mov r0, #0x0e000000
    add r0, r0, r5, lsl #1
    strb r7, [r0]
    mov r7, r7, lsr #8
    strb r7, [r0, #1]
    add r5, r5, #1
    cmp r5, #8
    blo case_loop
    b frame
wait_line:
    ldrh r0, [r8, #6]
    cmp r0, r9
    bne wait_line
    bx lr
    .ltorg
    .asciz "SRAM_V113"
    .balign 4
probe_end:
