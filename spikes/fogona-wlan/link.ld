ENTRY(_start)
SECTIONS
{
    /* Raw diagnostic kernels have no dynamic linker to relocate Rust's
       static slices, formatting vtables or GOT. Match the ABL load address. */
    . = DEFINED(probe_base) ? probe_base : 0;
    .text : { KEEP(*(.text.head)) *(.text .text.*) }
    .rodata : { *(.rodata .rodata.*) }
    .payload : ALIGN(4096) { KEEP(*(.payload)) }
    .data : { *(.data .data.*) }
    . = ALIGN(4096);
    _bss_start = .;
    .bss (NOLOAD) : { *(.bss .bss.*) *(COMMON) }
    . = ALIGN(4096);
    _bss_end = .;
    _image_end = .;
    /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
}
