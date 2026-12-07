/* Self-authored ARM7TDMI Mode 3 ROM; no external code or assets. */
.syntax unified
.cpu arm7tdmi
.arm
.text
.global _start
_start:
    b       .Lboot
    .space  0x9c                @ 0x04..0x9f: no Nintendo logo data
    .ascii  "HOSHI MODE3 "      @ 0xa0: 12-byte title
    .ascii  "FXM3"             @ 0xac: game code
    .ascii  "01"               @ 0xb0: maker code
    .byte   0x96               @ 0xb2: fixed byte
    .space  10                 @ unit/device, reserved and version
    .byte   0xbf               @ -(0x19 + sum(header[0xa0..0xbc])) & 0xff
    .space  2                  @ reserved

.Lboot:
    mov     r10, #0x04000000   @ I/O base
    mov     r11, #0x06000000   @ Mode 3 framebuffer
    mov     r8, #0x80
    strh    r8, [r10]          @ force blank until the first block is drawn
    mov     r8, #0
    mov     r4, r11
    add     r5, r11, #0x12c00  @ 240 * 160 * 2 bytes
.Lclear:
    str     r8, [r4, #0]
    str     r8, [r4, #4]
    str     r8, [r4, #8]
    str     r8, [r4, #12]
    str     r8, [r4, #16]
    str     r8, [r4, #20]
    str     r8, [r4, #24]
    str     r8, [r4, #28]
    add     r4, r4, #32
    cmp     r4, r5
    bne     .Lclear

    mov     r4, #0x100
    strh    r4, [r10, #0x20]   @ BG2PA and BG2PD: identity transform
    strh    r4, [r10, #0x26]
    strh    r8, [r10, #0x22]   @ BG2PB and BG2PC
    strh    r8, [r10, #0x24]
    str     r8, [r10, #0x28]   @ BG2 reference coordinates
    str     r8, [r10, #0x2c]
    add     r9, r10, #0x100
    mov     r0, #112
    mov     r1, #72
    b       .Lpaint_new

.Lframe:
    @ If already in VBlank, wait through it; then wait for the next VBlank.
    ldrh    r4, [r10, #6]      @ VCOUNT
    cmp     r4, #160
    bhs     .Lframe
.Lwait_vblank:
    ldrh    r4, [r10, #6]
    cmp     r4, #160
    blo     .Lwait_vblank

    ldrh    r4, [r9, #0x30]    @ KEYINPUT: active-low D-pad bits 4 through 7
    mov     r0, r2             @ r0/r1 candidate position; r2/r3 drawn position
    mov     r1, r3
    and     r5, r4, #0x30      @ neither or both horizontal keys: no movement
    cmp     r5, #0x20          @ right only
    bne     .Lleft
    cmp     r0, #224
    blo     .Lstep_right
    b       .Lvertical
.Lstep_right:
    add     r0, r0, #1
    b       .Lvertical
.Lleft:
    cmp     r5, #0x10          @ left only
    bne     .Lvertical
    cmp     r0, #0
    beq     .Lvertical
    sub     r0, r0, #1
.Lvertical:
    and     r5, r4, #0xc0
    cmp     r5, #0x40          @ down only
    bne     .Lup
    cmp     r1, #144
    blo     .Lstep_down
    b       .Lcheck_change
.Lstep_down:
    add     r1, r1, #1
    b       .Lcheck_change
.Lup:
    cmp     r5, #0x80          @ up only
    bne     .Lcheck_change
    cmp     r1, #0
    beq     .Lcheck_change
    sub     r1, r1, #1
.Lcheck_change:
    cmp     r0, r2
    bne     .Lerase
    cmp     r1, r3
    beq     .Lframe
.Lerase:
    mov     r8, #0
    b       .Ldraw
.Lpaint_new:
    mov     r2, r0
    mov     r3, r1
    mov     r8, #0x1f          @ red in BGR555
.Ldraw:
    @ Byte address = VRAM + 2*x + 480*y, where 480 = 512 - 32.
    mov     r4, r3, lsl #9
    sub     r4, r4, r3, lsl #5
    add     r4, r4, r2, lsl #1
    add     r4, r4, r11
    mov     r5, #16
.Lrow:
    mov     r6, r4
    mov     r7, #16
.Lpixel:
    strh    r8, [r6]
    add     r6, r6, #2
    sub     r7, r7, #1
    cmp     r7, #0
    bne     .Lpixel
    add     r4, r4, #480
    sub     r5, r5, #1
    cmp     r5, #0
    bne     .Lrow
    cmp     r8, #0
    beq     .Lpaint_new
    mov     r4, #0x400         @ DISPCNT: enable BG2 in Mode 3
    orr     r4, r4, #3
    strh    r4, [r10]
    b       .Lframe
