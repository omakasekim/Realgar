# Changelog

All notable changes to this project will be documented in this file.

## [0.4.1] - 2027-01-02

### Fixed
- `realgar inspect` and `zig build inspect` called an ELF image bootable whose entry point is in no loaded segment (for example 0, when the linker found no entry symbol), or whose segments have physical addresses above 4 GiB (a higher-half kernel linked without `AT()`). No loader can start such an image in 32-bit mode; the reason is now printed and the exit status is 1.
- A segment with a physical address near the 64-bit limit ended `inspect` in an integer overflow panic (Debug and ReleaseSafe builds).

## [0.4.0] - 2026-12-24

### Added
- 32-to-64-bit entry code (`src/boot.zig`): the image can be entered by a multiboot2 loader in 32-bit protected mode. It checks for long mode, sets up its own stack and page tables and calls the kernel in 64-bit mode.
- Handlers for the 32 CPU exceptions (`src/trap.zig`): name, error code, RIP, RSP, RFLAGS and CR2 over serial, then halt. The boot path raises a breakpoint to check that they work.
- The kernel loads the page tables it builds into CR3 and checks the higher-half view.
- `multiboot2.Module`: boot modules are validated, printed and kept out of the free frame pool.
- `scripts/boot_test.py`: boots the linked image in an emulated CPU with random memory maps; CI runs it.
- `realgar inspect` reads ELF32 images and prints why an image is not bootable; the JSON has a `bits` field.

### Fixed
- `_start` was 64-bit code without a stack, although the multiboot2 header promises a 32-bit entry: a real loader would have crashed it.
- The segment registers were not reloaded after `lgdt`, and all IDT gates were empty, so any exception reset the machine.
- The frame allocator could hand out the memory of boot modules.
- `realgar inspect` called images bootable that are built for another CPU, have a multiboot2 header for MIPS, have damaged ELF headers, or are not ELF and give no load address. It rejected ELF32 kernels, which loaders accept.
- `buildKernelLayout` left the identity view mapped when the higher-half view failed.
- `realgar` ignored errors when writing its output and exited with 0; appending the output to a file could overwrite its beginning.
- The self-test text claimed a UEFI target that does not exist.

### Changed
- The kernel image is built without vector registers and without a red zone, which the exception handlers need.

## [0.3.0] - 2026-12-22

### Changed
- Frame bitmap range operations (`addFreeRegion`, `reserveRegion`, `allocContiguous`, `freeContiguous`) work a 64-bit word at a time with masks and popcount instead of one frame per iteration. `fromMemoryMap` on a 4 GiB map went from 1818 us to 28 us (ReleaseFast, Apple M-series).
- `allocContiguous` keeps a low-water mark below which every frame is in use and rejects most candidates from the first bitmap word: 64 x `allocContiguous(512, 512)` after 1 GiB of single-frame allocations went from 99 us to 12 us, on a 2 MiB-fragmented prefix from 128 us to 74 us, and 64 x `allocContiguous(16, 1)` from 31.5 us to 0.4 us. Allocation results are identical (first fit, lowest address).

### Fixed
- `realgar inspect` and `zig build inspect` treated a multiboot1 or multiboot2 header as loaded when only its first byte was inside a PT_LOAD segment's file bytes; the whole header must now lie inside one segment.

### Added
- `zig build bench`: frame allocator benchmark on a 4 GiB bitmap.
- Tests: whole-header segment check, word-wise range operations against a per-frame model, exact first-fit comparison in the randomized allocator test, end-of-bitmap edge cases (49 tests in total).

## [0.2.0] - 2026-11-20

### Added
- Multiboot2 header embedded in the kernel image, with an optional information request tag for the memory map, command line, loader name and basic memory info.
- Bounds-checked multiboot2 header validator and boot information parser (`src/multiboot2.zig`), hardened against truncated, looping and malformed structures.
- Bitmap physical frame allocator (`src/pmm.zig`) built from the multiboot2 memory map, with contiguous aligned allocation and double-free detection.
- 4-level page table mapper (`AddressSpace` in `src/paging.zig`) for 4 KiB, 2 MiB and 1 GiB pages with translate, unmap, rollback on partial failure, and an identity plus higher-half kernel layout builder.
- Kernel boot path that parses the boot information, prints the memory map over COM1, builds the frame allocator and early page tables, and verifies them by translation.
- `realgar inspect <image> [--json]` reporting ELF load segments and multiboot1/2 headers with their load addresses; `realgar version` and `realgar help`.
- `zig build inspect` step that validates the linked kernel ELF; CI runs it.
- Decimal formatter for the serial console.
- Randomized model-based tests for the allocator and the mapper, and random-mutation tests for the boot information and ELF parsers (46 tests in total).

### Changed
- `_start` takes the multiboot2 magic and boot information address (System V: RDI, RSI) and is exported only in the freestanding build, which fixes a duplicate `_start` link error when the tests are built for Linux.
- The linker script defines `__kernel_start` and `__kernel_end`.
- CI uses `mlugg/setup-zig` pinned to v2.2.1.

## 0.1.0 - 2026-11-08

### Added
- Initial release of Realgar bare-metal x86_64 long mode micro-kernel stub.
- Multiboot 1 and Multiboot 2 header specification compliance.
- 4-level paging structure (PML4, PDPT, PD) with identity physical memory mapping.
- 16550 UART serial driver for COM1 (0x3F8) at 115200 8N1 baud rate.
- 64-bit Global Descriptor Table (GDT) and Interrupt Descriptor Table (IDT) for 256 gates.
- Direct freestanding compilation targeting `x86_64-freestanding-none` generating 16 KB ELF image.
