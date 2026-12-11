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
    mov r0, #0x04000000
    add r1, r0, #0x100
    mov r2, #0x00800000
    str r2, [r1]
    ldr r7, =0x03000200
    add r8, r7, #0x100
    ldr r9, =0xa7000001 // HBlank repeat, fixed source, increment destination, one word
    str r1, [r0, #0xbc]
    str r7, [r0, #0xc0]
    str r1, [r0, #0xd4]
    str r8, [r0, #0xd8]
1:  ldrh r2, [r0, #6]
    cmp r2, #20
    bne 1b
    str r9, [r0, #0xc4]
    str r9, [r0, #0xdc]
2:  ldrh r2, [r0, #6]
    cmp r2, #28
    bne 2b
    mov r2, #0
    str r2, [r0, #0xc4]
    str r2, [r0, #0xdc]
    mov r10, #0x0e000000
    mov r6, #8
3:  ldr r2, [r7], #4
    ldr r3, [r8], #4
    mov r4, #4
4:  strb r2, [r10], #1
    mov r2, r2, lsr #8
    subs r4, #1
    bne 4b
    mov r4, #4
5:  strb r3, [r10], #1
    mov r3, r3, lsr #8
    subs r4, #1
    bne 5b
    subs r6, #1
    bne 3b
    mov r2, #0x5a
    strb r2, [r10]
6:  b 6b
    .ltorg
    .ascii "SRAM_V113"
