@ Harness: times a compiler-generated C loop with TM0.
    .syntax unified
    .arm
    .text
    .global _start
_start:
    ldr r0, =0x04000000
    ldr r1, =0x0403
    str r1, [r0]
    ldr r0, =0x04000204
    ldr r1, =0x4014
    str r1, [r0]
    ldr r0, =0x04000100
    ldr r1, =0x00800000
    str r1, [r0]
    bl c_loop
    ldr r0, =0x04000100
    ldrh r2, [r0]
    strh r1, [r0, #2]
    ldr r6, =0x06000000
    str r2, [r6]
    ldr r2, =0x1234
    str r2, [r6, #4]
1:  b 1b
    .ltorg
