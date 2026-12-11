@ Memory loop probe: 16-iteration ROM loop with load/store, timed with TM0.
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
    ldr r9, =0x03000000
    ldr r8, =0x55
    str r8, [r9]
    ldr r0, =0x04000100
    ldr r1, =0x00800000
    str r1, [r0]
    mov r5, #0
.Lloop:
    add r5, r5, #1
    cmp r5, #16
    add r6, r6, r5
    ldr r10, [r9]
    str r6, [r9]
    mov r7, r6
    bne .-24
    ldrh r2, [r0]
    strh r1, [r0, #2]
    ldr r6, =0x06000000
    str r2, [r6]
    ldr r2, =0x1234
    str r2, [r6, #4]
1:  b 1b
    .ltorg
