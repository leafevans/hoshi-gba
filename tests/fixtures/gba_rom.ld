ENTRY(_start)
SECTIONS {
    . = 0x08000000;
    .text : {
        KEEP(*(.gba_header))
        *(.text*)
        *(.rodata*)
    }
    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
        *(.comment)
    }
}
