// Copyright (c) 2026 LeafEvans
// SPDX-License-Identifier: MPL-2.0
// Build with the GBA linker script; override seed_dst with -Wa,-defsym,seed_dst=ADDRESS.
// SRAM: DMA result (u32), CPU OAM result (u16), completion marker (0x5a).
.ifndef seed_dst
.equ seed_dst, 0x02000000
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
    ldr r1, =0x040000bc
    ldr r2, =0x02000000
    ldr r3, =0x07000004
    ldr r4, =0x08230619
    str r4, [r3]
    adr r4, seed
    str r4, [r1]
    ldr r6, =seed_dst
    str r6, [r1, #4]
    ldr r5, =0x84000001
    str r5, [r1, #8]
    nop
    ldr r4, =0x04001000
    str r4, [r1]
    add r2, r2, #4
    str r2, [r1, #4]
    adr r0, sample + 1
    bx r0
.align 2
seed:
    .word 0x51aeff24
.ltorg
.thumb
sample:
    str r5, [r1, #8]
    ldrh r0, [r3]
    movs r6, r6
    movs r6, r6
    ldr r4, [r2]
    ldr r7, =0x0e000000
    movs r1, #4
1:  strb r4, [r7]
    adds r7, #1
    lsrs r4, #8
    subs r1, #1
    bne 1b
    strb r0, [r7]
    lsrs r0, #8
    strb r0, [r7, #1]
    movs r0, #0x5a
    strb r0, [r7, #2]
2:  b 2b
.align 2
.ltorg
.asciz "SRAM_V113"
