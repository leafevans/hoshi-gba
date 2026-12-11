@ Long-body loop probe: 24 instructions before the branch, slow slot.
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
    mov r5, #0
.Lloop:
    add r5, r5, #1
    cmp r5, #16
    add r6, r6, r5
    add r7, r7, #1
    add r8, r8, #2
    add r10, r10, r7
    mov r11, r8
    add r12, r10, r11
    mov r7, r12
    add r8, r8, r10
    add r10, r10, #3
    mov r11, r7
    add r12, r12, r8
    mov r2, r10
    add r3, r11, r12
    mov r4, r2
    add r8, r8, r3
    add r10, r10, r4
    mov r11, r8
    add r12, r10, r11
    mov r2, r12
    add r3, r2, r7
    mov r4, r3
    mov r7, r4
    bne .-96
    ldrh r2, [r0]
    strh r1, [r0, #2]
    ldr r6, =0x06000000
    str r2, [r6]
    ldr r2, =0x1234
    str r2, [r6, #4]
1:  b 1b
    .ltorg
