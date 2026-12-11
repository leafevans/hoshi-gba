// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
// poll_ldm selects a single-register LDMIA instead of LDR in the polling loop.
.ifndef poll_ldm
.equ poll_ldm, 0
.endif
.syntax unified
.cpu arm7tdmi
.arm
.text
.global _start
_start:
    b boot
    .space 188
boot:
    ldr r0, =probe
    bx r0
    .ltorg
.thumb
.thumb_func
probe:
    ldr r7, =0x0e000000
    ldr r2, =0x040000d4
    ldr r4, =0xdeadbeef
    movs r6, #0
    ldr r0, =0x03000100
    str r4, [r0]
    str r0, [r2, #0]
    adds r0, #4
    str r0, [r2, #4]
trial:
    movs r5, #1
    lsls r5, r5, #28
    ldr r3, =0x04000006
exit_line:
    ldrh r1, [r3]
    cmp r1, #20
    beq exit_line
enter_line:
    ldrh r1, [r3]
    cmp r1, #20
    bne enter_line
    ldr r1, =0xa7400001
    str r1, [r2, #8]
    movs r1, r6
    beq phase_done
phase_delay:
    subs r1, #1
    bne phase_delay
phase_done:
    ldr r1, =4096
    movs r0, #0
poll:
    .if poll_ldm
    ldmia r5!, {r3}
    .else
    ldr r3, [r5]
    .endif
    adds r0, #1
    cmp r3, r4
    beq measured
    cmp r0, r1
    bne poll
measured:
    movs r1, #0
    str r1, [r2, #8]
    strb r0, [r7, #0]
    lsrs r0, r0, #8
    strb r0, [r7, #1]
    ldr r1, =0x04000006
    ldrh r0, [r1]
    strb r0, [r7, #2]
    cmp r3, r4
    bne no_hit
    movs r0, #1
    b report_hit
no_hit:
    movs r0, #0
report_hit:
    strb r0, [r7, #3]
    adds r7, #4
    adds r6, #1
    cmp r6, #8
    bne trial
    movs r0, #0x5a
    strb r0, [r7]
hang:
    b hang
    .ltorg
    .ascii "SRAM_V113"
