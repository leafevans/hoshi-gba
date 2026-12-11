@ Probe: replicate the mGBA timing harness START/END measurement around a
@ WAITCNT change, once with the cartridge prefetcher off and once with it on.
@ Results go to the first four pixels of a Mode 3 frame so the headless runner
@ can read them back.

    .syntax unified
    .arm
    .text
    .global _start
_start:
    ldr r0, =0x04000000       @ DISPCNT
    ldr r1, =0x0403           @ mode 3, BG2 on
    str r1, [r0]

    @ .Lmeasure with the prefetcher off
    ldr r1, =0x04000204
    mov r2, #0
    str r2, [r1]
    @ The zig assembler leaves these BLs unresolved in the object; the encoded
    @ targets are measure (0x0800004c) from 0x08000018 and 0x0800002c.
    .word 0xeb00000b
    mov r4, r0

    @ .Lmeasure with the prefetcher on
    ldr r1, =0x04000204
    ldr r2, =0x4014
    str r2, [r1]
    .word 0xeb000006
    mov r5, r0

    @ publish: pixel0 = off, pixel1 = on, pixel2 = marker
    ldr r3, =0x06000000
    orr r6, r4, r5, lsl #16
    str r6, [r3]
    ldr r6, =0x12341234
    str r6, [r3, #4]
1:  b 1b

.Lmeasure:
    ldr r0, =0x04000100       @ TM0CNT
    ldr r1, =0x00800000       @ reload 0, enable
    str r1, [r0]              @ START
    ldrh r2, [r0]             @ END read
    strh r1, [r0, #2]         @ disable
    mov r0, r2
    bx lr

    .ltorg
