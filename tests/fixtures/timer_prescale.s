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
    adr r1, end
    mov r2, #0x03000000
1:  ldr r3, [r0], #4
    str r3, [r2], #4
    cmp r0, r1
    blo 1b
    mov r0, #0x03000000
    bx r0

probe:
    mov r8, #0x04000000
    add r8, r8, #0x100
    add r9, r8, #0x100
    mov r10, #0x0e000000
    mov r0, #0
    strh r0, [r9, #8] // IME
    mov r0, #0x800000
    str r0, [r8, #4] // TM1: free-running /1 clock
    mov r11, #0
    ldr r3, =0xffc1
    ldr r7, =0x00c0ffc0 // /1 control: enough time to observe the first increment
case_loop:
    mov r0, #0
    strh r0, [r8, #2]
    mov r0, #8
    strh r0, [r9, #2]
    and r2, r11, #7
    mov r2, r2, lsl #3
// Odd polling stride sweeps all low-six-bit clock phases.
1:  ldrh r4, [r8, #4]
    and r0, r4, #63
    cmp r0, r2
    nop
    bne 1b
    str r7, [r8]
2:  ldrh r0, [r8]
    cmp r0, r3
    blo 2b
    ldrh r5, [r8, #4]
3:  ldrh r0, [r9, #2]
    tst r0, #8
    beq 3b
    ldrh r6, [r8, #4]
    sub r5, r5, r4
    sub r6, r6, r4
    strb r4, [r10], #1
    strb r5, [r10], #1
    strb r6, [r10], #1
    add r11, r11, #1
    cmp r11, #8
    ldreq r3, =0xffff
    ldreq r7, =0x00c1fffe // /64, two ticks until wrap
    cmp r11, #16
    blo case_loop
    mov r0, #0
    strh r0, [r8, #2]
    mov r0, #0x5a
    strb r0, [r10]
4:  b 4b
    .ltorg
    .asciz "SRAM_V113"
    .balign 4
end:
