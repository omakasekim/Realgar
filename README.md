# Realgar

Bare-Metal x86_64 Long Mode Micro-Kernel Stub

A freestanding x86_64 long-mode micro-kernel harness written in pure Zig without external assembly files or NASM toolchains. A multiboot2 loader enters it in 32-bit protected mode; the image switches to long mode, installs exception handlers, reads the memory map, builds a frame allocator and its own page tables, loads them and halts.

## Architecture

- 32-to-64-bit Entry (`src/boot.zig`): `_start` checks for long mode, identity maps the first 4 GiB with 2 MiB pages, enables PAE, long mode and paging, and calls Zig code on a 32 KiB stack. The assembly is inline in the Zig source.
- 4-Level Paging (PML4): The kernel then builds and loads its own tables: the first 1 GiB identity mapped and aliased at `0xFFFF_FFFF_8000_0000`.
- 16550 UART Serial Console: Direct port I/O driver (`0x3F8` COM1) operating at 115200 baud (8N1) with FIFO buffering.
- GDT, IDT and Exceptions (`src/trap.zig`): Kernel CS `0x08` and DS `0x10`, and handlers for the 32 CPU exceptions. An exception prints its name, error code, RIP, RSP, RFLAGS and, for page faults, CR2, then halts. Hardware interrupts stay disabled: there is no interrupt controller or timer driver.
- Compact Binary Footprint: Generates a freestanding ELF64 image of about 21 KB (ReleaseSmall) carrying both a multiboot1 and a multiboot2 header.
- Multiboot2 Boot Information: Bounds-checked parser for the loader's boot information (memory map, modules, command line, loader name, basic memory info). Module memory is kept out of the free frame pool.
- Physical Frame Allocator: Bitmap allocator over 4 KiB frames, built from the multiboot2 memory map.
- Page Table Builder: 4-level mapper with 4 KiB, 2 MiB and 1 GiB leaves, translation, unmapping, and an identity plus higher-half kernel layout.

## Memory Map

Physical layout of the ReleaseSmall kernel image as reported by `realgar inspect`:

```
0x0000_0000 - 0x000F_FFFF : Real Mode & BIOS Area (never handed out by the frame allocator)
0x0010_0000 - 0x0010_003C : .multiboot (multiboot2 header at 0x100000, multiboot1 header at 0x100030)
0x0010_1000 - 0x0010_2E89 : .text (entry point 0x102b50)
0x0010_3000 - 0x0010_3908 : .rodata
0x0010_4000 - 0x0013_E000 : .bss (stack, boot page tables, GDT, IDT, 128 KiB frame bitmap, 8-table page table pool)
```

The linker script exports `__kernel_start` and `__kernel_end` around this range so the kernel can keep it out of the free frame pool.

## Booting

Any multiboot2 loader for x86 should be able to start the image, for example GRUB with this menu entry:

```
menuentry "Realgar" {
    multiboot2 /boot/realgar.elf
    boot
}
```

QEMU's `-kernel` option does not work: it only reads multiboot1 and rejects 64-bit ELF files. The multiboot1 header is only there for tools that look for it; the kernel refuses the multiboot1 magic.

What has been tested: `scripts/boot_test.py` starts the linked image in an emulated CPU ([Unicorn](https://www.unicorn-engine.org/)) in the state a multiboot2 loader leaves, with random memory maps and modules, and compares the serial output and the number of free frames with its own calculation. It has not been run on real hardware or under GRUB yet.

```bash
python3 -m pip install unicorn
python3 scripts/boot_test.py zig-out/bin/realgar.elf
```

Serial output (COM1) of the first boot in that test:

```
=== Realgar Bare-Metal x86_64 Micro-Kernel ===
[BOOT] GDT loaded (CS=0x08, DS=0x10)
[BOOT] IDT loaded (32 exception vectors), breakpoint handled
[BOOT] Loader: boot_test
[BOOT] Command line: root=/dev/ram0
[MEM] 0x0000000000000000-0x000000000009FC00 available
[MEM] 0x000000000009FC00-0x00000000000A0000 reserved
[MEM] 0x00000000000F0000-0x0000000000100000 reserved
[MEM] 0x0000000000100000-0x0000000004000000 available
[MEM] 0x0000000000500000-0x0000000000512345 module initrd
[MEM] Frames tracked: 16384, free: 16047 (64188 KiB)
[PAGING] PML4 at 0x0000000000105000: identity and higher-half views of 1024 MiB in 5 tables
[PAGING] CR3 loaded, higher-half view readable
[BOOT] Realgar micro-kernel initialization complete. Halting CPU.
```

## Building and Testing

```bash
# Run unit tests on host
zig build test

# Compile freestanding x86_64 micro-kernel ELF
zig build -Doptimize=ReleaseSmall

# Check the linked kernel ELF for a multiboot2 header a loader would find and load
zig build inspect

# Benchmark the physical frame allocator on a 4 GiB bitmap (ReleaseFast)
zig build bench
```

## Unreleased: Boots From 32-bit Protected Mode

- The image has the missing 32-to-64-bit entry code, a stack of its own, exception handlers, and switches to the page tables it builds. Before, `_start` was 64-bit code, which a loader would have entered in 32-bit mode.
- Boot modules are parsed (`multiboot2.Module`), printed and reserved. Before, the frame allocator would have handed out their memory.
- `realgar inspect` accepts ELF32 kernels, which multiboot2 loaders accept too, and no longer calls images bootable that are for another CPU or that give the loader no load address. It prints the reason.
- `buildKernelLayout` leaves nothing mapped when it fails.

## 0.3.0: Faster Frame Allocator, Stricter Header Check

### Word-at-a-time frame bitmap

`addFreeRegion`, `reserveRegion`, `allocContiguous` and `freeContiguous` now work on whole 64-bit bitmap words (masks and popcount) instead of one bit per frame. `allocContiguous` also keeps a low-water mark below which every frame is in use, so it no longer rescans a fully allocated prefix. Results are unchanged: a randomized test checks every contiguous allocation against a reference first-fit search.

`zig build bench` on an Apple M-series host, ReleaseFast, 4 GiB bitmap, median of 31 runs:

| Operation | 0.2.0 | 0.3.0 |
|---|---|---|
| `fromMemoryMap`, 7-region PC map | 1818 us | 28 us |
| `allocContiguous(512, 512)` x64 after 1 GiB of single-frame allocations | 99 us | 12 us |
| `allocContiguous(512, 512)` x64, one free frame per 2 MiB in the first 2 GiB | 128 us | 74 us |
| `allocContiguous(16, 1)` x64 | 31.5 us | 0.4 us |
| `alloc` x65536 | 205 us | 199 us |

### Header check covers the whole header

`realgar inspect` used to call a multiboot1 or multiboot2 header loadable when only its first byte lay inside a PT_LOAD segment's file bytes. It now requires the whole header (12 bytes for multiboot1, `header_length` for multiboot2) to be inside one segment, so `zig build inspect` fails for an image whose header is cut off by the segment end.

## 0.2.0: Boot Information, Frame Allocator, Page Tables

### Multiboot2 header and boot information (`src/multiboot2.zig`)

- The kernel embeds a multiboot2 header (architecture i386, 48 bytes) with an optional information request tag asking for the memory map, command line, loader name and basic memory info, followed by the end tag. It sits in `.multiboot` next to the existing multiboot1 header.
- `validateHeader` and `findHeader` check a header the way a loader does: 8-byte alignment, fully inside the first 32 KiB, checksum, length, and a well-formed tag chain ending in an 8-byte end tag.
- `BootInfo.parse` validates the whole boot information structure once: total size, reserved field, every tag's size and alignment, NUL-terminated strings, and memory map entry size (at least 24 and a multiple of 8, with no trailing partial entry). Truncated, looping or oversized structures return an error instead of reading out of bounds. `BootInfo.fromAddress` caps the accepted size at 1 MiB.

### Physical frame allocator (`src/pmm.zig`)

- One bit per 4 KiB frame in caller-provided storage; `alloc`, `allocContiguous(count, align)`, `free` and `freeContiguous`.
- `fromMemoryMap` starts with every frame in use, frees whole frames inside available regions, then reserves every non-available region and every caller-supplied range (rounded outward). Overlapping firmware entries therefore resolve to "in use".
- `free` rejects misaligned addresses, untracked frames and double frees; `freeContiguous` validates the whole run before changing anything.

### Page table builder (`src/paging.zig`)

- `AddressSpace(Backend)` maps 4 KiB, 2 MiB and 1 GiB pages, translates virtual addresses by walking the tables, and unmaps single leaves. It refuses to overwrite an existing mapping, to place a huge page over an existing table, or to map non-canonical or misaligned addresses.
- `mapRange` picks the largest page size the alignment of both addresses and the remaining length allow, and unmaps everything it mapped if a later page fails.
- `buildKernelLayout` identity maps `[0, len)` and aliases the same range at `0xFFFF_FFFF_8000_0000`.
- `TablePool(n)` is a fixed pool of tables; the kernel uses one in `.bss`, the tests use one with synthetic physical addresses, so both run the same walk code.

### Kernel boot path (`src/kernel.zig`)

When entered with the multiboot2 magic, the kernel parses the boot information, prints the loader name, command line and memory map over COM1, builds the frame allocator (reserving the low 1 MiB, the kernel image and the boot information structure), and builds identity plus higher-half page tables for the first 1 GiB using 2 MiB pages, checking both views by translation. A wrong magic or a malformed structure is reported over serial and skipped.

### `realgar inspect`

Reports the ELF32 or ELF64 load segments of an image and the multiboot1 and multiboot2 headers a loader would find, including the physical address each header is loaded to.

```bash
zig build -Doptimize=ReleaseSmall
./zig-out/bin/realgar inspect zig-out/bin/realgar.elf
./zig-out/bin/realgar inspect zig-out/bin/realgar.elf --json
./zig-out/bin/realgar version
```

Text output for the current kernel image:

```
image size: 21056 bytes
elf: ELF64 type=2 machine=62 (x86_64) entry=0x102b50
  load offset=0x1000 paddr=0x100000 vaddr=0x100000 filesz=0x3c memsz=0x3c R--
  load offset=0x2000 paddr=0x101000 vaddr=0x101000 filesz=0x1e89 memsz=0x1e89 R-X
  load offset=0x4000 paddr=0x103000 vaddr=0x103000 filesz=0x908 memsz=0x908 R--
  load offset=0x5000 paddr=0x104000 vaddr=0x104000 filesz=0x0 memsz=0x3a000 RW-
multiboot1: offset=0x1030 flags=0x00000003 checksum=0xe4524ffb paddr=0x100030
multiboot2: offset=0x1000 arch=0 length=48 checksum=0x17adaefa paddr=0x100000
  tag information_request type=1 flags=0x1 size=24 requests=6,1,2,4
  tag end type=0 flags=0x0 size=8
multiboot2 bootable: yes
```

Exit status is 0 when an x86 multiboot2 loader would accept the image, 1 when it would not (the reason is printed), and 2 for usage, read or write errors. ELF parsing rejects program header tables and segments that point outside the file.

### Tests

`zig build test` runs 54 host tests, including randomized checks of the frame allocator and the page table mapper against reference models, random mutation of boot information structures and ELF headers, and an end-to-end test of the kernel boot path against the mock UART.

## License

MIT License - Copyright (c) 2026 Jeong Hoon Kim
