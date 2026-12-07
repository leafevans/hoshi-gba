/* Minimal GBA crt0 for C/Thumb test fixtures. */
.syntax unified
.cpu arm7tdmi
.arm

.section .gba_header, "ax"
.global _start
_start:
    b       .Lboot
    .space  0x9c
    .ascii  "HOSHI THUMB "
    .ascii  "FXTM"
    .ascii  "01"
    .byte   0x96
    .space  10
    .byte   0x9a
    .space  2

.Lboot:
    mov     sp, #0x03000000
    add     sp, sp, #0x7f00
    ldr     r0, =main
    bx      r0
