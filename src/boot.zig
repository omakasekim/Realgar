//! Entry code for the freestanding kernel image. A multiboot2 loader jumps to
//! `_start` in 32-bit protected mode with paging off, the loader magic in EAX and
//! the physical address of the boot information in EBX. The code below checks for
//! long mode, identity maps the first 4 GiB with 2 MiB pages (the loader may put
//! the boot information anywhere below 4 GiB), switches to 64-bit mode on its own
//! stack and calls `kernel_main64(magic, info)`.
//!
//! Only imported by the kernel image; hosted builds never see this assembly.

/// Kernel stack. The frames of the boot path stay far below this in the
/// ReleaseSmall image.
export var boot_stack: [32 * 1024]u8 align(16) linksection(".bss") = undefined;

/// PML4, PDPT and four page directories, filled in by `_start`. The loader has
/// zeroed them together with the rest of .bss.
export var boot_tables: [6 * 4096]u8 align(4096) linksection(".bss") = undefined;

comptime {
    asm (
        \\.section .text._start, "ax", @progbits
        \\.code32
        \\.global _start
        \\_start:
        \\    cli
        \\    cld
        \\    movl $(boot_stack + 32768), %esp
        \\    movl %eax, %edi                  # loader magic
        \\    movl %ebx, %esi                  # boot information
        \\
        \\    movl $0x80000000, %eax
        \\    cpuid
        \\    cmpl $0x80000001, %eax
        \\    jb .Lno_long_mode
        \\    movl $0x80000001, %eax
        \\    cpuid
        \\    testl $(1 << 29), %edx
        \\    jz .Lno_long_mode
        \\
        \\    movl $(boot_tables + 0x1000 + 3), boot_tables
        \\    movl $(boot_tables + 0x2000 + 3), boot_tables + 0x1000
        \\    movl $(boot_tables + 0x3000 + 3), boot_tables + 0x1008
        \\    movl $(boot_tables + 0x4000 + 3), boot_tables + 0x1010
        \\    movl $(boot_tables + 0x5000 + 3), boot_tables + 0x1018
        \\    xorl %ecx, %ecx
        \\    movl $0x83, %eax                 # present, writable, 2 MiB page
        \\1:  movl %eax, boot_tables + 0x2000(, %ecx, 8)
        \\    addl $0x200000, %eax
        \\    incl %ecx
        \\    cmpl $2048, %ecx
        \\    jne 1b
        \\
        \\    movl %cr4, %eax
        \\    orl $(1 << 5), %eax              # PAE
        \\    movl %eax, %cr4
        \\    movl $boot_tables, %eax
        \\    movl %eax, %cr3
        \\    movl $0xC0000080, %ecx           # EFER
        \\    rdmsr
        \\    orl $(1 << 8), %eax              # LME
        \\    wrmsr
        \\    movl %cr0, %eax
        \\    orl $0x80010001, %eax            # PG, WP, PE
        \\    movl %eax, %cr0
        \\    lgdt .Lboot_gdt_pointer
        \\    ljmp $0x08, $.Llong_mode
        \\
        \\.Lno_long_mode:
        \\    movl $.Lno_long_mode_text, %esi
        \\2:  movw $0x3FD, %dx
        \\3:  inb %dx, %al
        \\    testb $0x20, %al
        \\    jz 3b
        \\    lodsb
        \\    testb %al, %al
        \\    jz 4f
        \\    movw $0x3F8, %dx
        \\    outb %al, %dx
        \\    jmp 2b
        \\4:  hlt
        \\    jmp 4b
        \\
        \\.code64
        \\.Llong_mode:
        \\    movw $0x10, %ax
        \\    movw %ax, %ds
        \\    movw %ax, %es
        \\    movw %ax, %ss
        \\    xorl %eax, %eax
        \\    movw %ax, %fs
        \\    movw %ax, %gs
        \\    movl %edi, %edi                  # clear the undefined upper halves
        \\    movl %esi, %esi
        \\    movl $(boot_stack + 32768), %esp
        \\    xorl %ebp, %ebp
        \\    call kernel_main64
        \\5:  hlt
        \\    jmp 5b
        \\
        \\# Every exception stub pushes an error code (0 if the CPU pushed none) and its
        \\# vector, then jumps here with a complete `trap.Frame` once the registers are saved.
        \\.global trap_common
        \\trap_common:
        \\    pushq %rax
        \\    pushq %rbx
        \\    pushq %rcx
        \\    pushq %rdx
        \\    pushq %rsi
        \\    pushq %rdi
        \\    pushq %rbp
        \\    pushq %r8
        \\    pushq %r9
        \\    pushq %r10
        \\    pushq %r11
        \\    pushq %r12
        \\    pushq %r13
        \\    pushq %r14
        \\    pushq %r15
        \\    cld
        \\    movq %rsp, %rdi
        \\    movq %rsp, %rbp
        \\    andq $-16, %rsp
        \\    call trap_dispatch
        \\    movq %rbp, %rsp
        \\    popq %r15
        \\    popq %r14
        \\    popq %r13
        \\    popq %r12
        \\    popq %r11
        \\    popq %r10
        \\    popq %r9
        \\    popq %r8
        \\    popq %rbp
        \\    popq %rdi
        \\    popq %rsi
        \\    popq %rdx
        \\    popq %rcx
        \\    popq %rbx
        \\    popq %rax
        \\    addq $16, %rsp
        \\    iretq
        \\
        \\# One 16-byte slot per exception vector 0 to 31.
        \\.balign 16
        \\.global trap_stubs
        \\trap_stubs:
        \\.set vector, 0
        \\.rept 32
        \\    .balign 16
        \\    .if (vector != 8) && (vector != 10) && (vector != 11) && (vector != 12) && (vector != 13) && (vector != 14) && (vector != 17) && (vector != 21) && (vector != 29) && (vector != 30)
        \\    pushq $0
        \\    .endif
        \\    pushq $vector
        \\    jmp trap_common
        \\    .set vector, vector + 1
        \\.endr
        \\
        \\.section .rodata.boot, "a", @progbits
        \\.balign 8
        \\.Lboot_gdt:
        \\    .quad 0
        \\    .quad 0x00AF9A000000FFFF         # 64-bit code
        \\    .quad 0x00CF92000000FFFF         # data
        \\.Lboot_gdt_pointer:
        \\    .word . - .Lboot_gdt - 1
        \\    .long .Lboot_gdt
        \\.Lno_long_mode_text:
        \\    .asciz "Realgar: this CPU has no 64-bit long mode\r\n"
        \\.text
    );
}
