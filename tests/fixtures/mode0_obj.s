.syntax unified
.cpu arm7tdmi
.arm
.text
    b boot
    .space 156
    .ascii "HOSHI MODE0 FXM001"
    .byte 0x96
    .space 10
    .byte 0xc5
    .space 2
boot:
    mov r8, #0x04000000
    mov r9, #0x05000000
    mov r10, #0x06000000
    mov r11, #0x07000000
    mov r0, #0x80
    strh r0, [r8]
    mov r0, #0x7c00
    strh r0, [r9, #2]
    mov r0, #0x03e0
    strh r0, [r9, #4]
    add r9, r9, #0x200
    mov r0, #31
    strh r0, [r9, #2]
    ldr r0, =0x11111111
    ldr r1, =0x22222222
    ldr r2, =0x01111110          @ transparent left and right edges
    add r3, r10, #0x10000
    add r5, r10, #32
    mov r4, #0
fill_tiles:
    str r0, [r10, r4]
    str r1, [r5, r4]
    str r2, [r3, r4]
    add r4, r4, #4
    cmp r4, #32
    blo fill_tiles
    mov r0, #0
    add r4, r10, #64
    mov r1, #8
clear_transparent_tile:
    str r0, [r4], #4
    subs r1, r1, #1
    bne clear_transparent_tile
    ldr r4, =0x06001000
    mov r1, #512
clear_bg1_map:
    str r0, [r4], #4
    subs r1, r1, #1
    bne clear_bg1_map
    add r4, r10, #0x800
    ldr r0, =0x00020002
    mov r1, #512
fill_bg0_map:
    str r0, [r4], #4
    subs r1, r1, #1
    bne fill_bg0_map
    add r4, r10, #0x800
    mov r0, #1
    strh r0, [r4, #66]          @ green foreground tile at (8,8)
    mov r0, #0x200
    mov r4, r11
    mov r1, #128
hide_objects:
    strh r0, [r4], #8
    subs r1, r1, #1
    bne hide_objects
    mov r0, #0x100
    strh r0, [r8, #8]
    ldr r0, =0x0202
    strh r0, [r8, #10]
    mov r6, #12
    mov r7, #8
    mov r0, #0x400
    strh r0, [r11, #4]
    strh r6, [r11, #2]
    strh r7, [r11]
    mov r0, #0x1300
    strh r0, [r8]
    ldr r9, =0x04000130
wait_visible:
    ldrh r0, [r8, #6]
    cmp r0, #160
    bhs wait_visible
wait_blank:
    ldrh r0, [r8, #6]
    cmp r0, #160
    blo wait_blank
    ldrh r0, [r9]
    tst r0, #0x10
    addeq r6, r6, #1
    tst r0, #0x20
    subeq r6, r6, #1
    tst r0, #0x40
    subeq r7, r7, #1
    tst r0, #0x80
    addeq r7, r7, #1
    and r7, r7, #255
    lsl r6, r6, #23
    lsr r6, r6, #23
    strh r6, [r11, #2]
    strh r7, [r11]
    b wait_visible
    .ltorg
