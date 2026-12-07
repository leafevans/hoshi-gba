.syntax unified
.cpu arm7tdmi
.arm
.text
    b boot
    .space 188
boot:
    mov r8, #0x04000000
    mov r9, #0x03000000
    ldr r0, =0x03007ffc
    adr r1, handler
    str r1, [r0]
    add r10, r8, #0x200
    mov r0, #8
    strh r0, [r10]
    mov r0, #1
    strh r0, [r10, #8]
    mrs r0, cpsr
    bic r0, r0, #0x80
    msr cpsr_c, r0
    ldr r0, =0x00c0fff0
    str r0, [r8, #0x100]
wait:
    ldr r0, [r9]
    cmp r0, #0
    beq wait
    mov r0, #2
    str r0, [r9, #4]
done:
    b done
handler:
    ldrh r0, [r10, #2]
    str r0, [r9]
    mov r1, #0
    add r2, r8, #0x100
    strh r1, [r2, #2]
    strh r0, [r10, #2]
    bx lr
    .ltorg
