const std = @import("std");
const builtin = @import("builtin");
pub const uart = @import("uart.zig");
pub const gdt = @import("gdt.zig");
pub const idt = @import("idt.zig");
pub const paging = @import("paging.zig");
pub const multiboot2 = @import("multiboot2.zig");
pub const pmm = @import("pmm.zig");
pub const trap = @import("trap.zig");

const is_bare_metal = builtin.cpu.arch == .x86_64 and builtin.os.tag == .freestanding;

// Multiboot 1 Header Specification
pub const MultibootHeader = extern struct {
    magic: u32,
    flags: u32,
    checksum: u32,
};

pub const MULTIBOOT_MAGIC: u32 = 0x1BADB002;
pub const MULTIBOOT_FLAGS: u32 = 0x00000003;
pub const MULTIBOOT_CHECKSUM: u32 = 0 -% (MULTIBOOT_MAGIC +% MULTIBOOT_FLAGS);

const section_multiboot = switch (builtin.target.ofmt) {
    .macho => "__DATA,__multiboot",
    else => ".multiboot",
};

const section_bss = switch (builtin.target.ofmt) {
    .macho => "__DATA,__bss",
    else => ".bss",
};

// Put header into .multiboot section
export const multiboot_header: MultibootHeader linksection(section_multiboot) = .{
    .magic = MULTIBOOT_MAGIC,
    .flags = MULTIBOOT_FLAGS,
    .checksum = MULTIBOOT_CHECKSUM,
};

// Multiboot2 header in the same section; the loader scans the first 32 KiB of
// the image for it at 8-byte alignment.
export const multiboot2_header: multiboot2.KernelHeader align(8) linksection(section_multiboot) = multiboot2.KernelHeader.make();

// Global static kernel tables
var kernel_gdt: gdt.GdtTable = undefined;
var kernel_idt: idt.IdtTable = undefined;

/// Highest physical address the frame bitmap describes (4 GiB).
pub const MAX_TRACKED_BYTES: u64 = 4 * 1024 * 1024 * 1024;
/// Bytes identity mapped (and aliased at KERNEL_VMA_BASE) by the early page tables.
pub const EARLY_MAP_BYTES: u64 = paging.PAGE_SIZE_1G;

var frame_bitmap: [pmm.wordsForFrames(MAX_TRACKED_BYTES / pmm.FRAME_SIZE)]u64 = undefined;
var frame_allocator: pmm.BitmapAllocator = undefined;
const EarlyPool = paging.TablePool(8);
var early_tables: EarlyPool = .{};

pub const BootReport = struct {
    mmap_entries: usize,
    total_frames: u64,
    free_frames: u64,
    tables_used: usize,
    identity_2m_pages: usize,
    higher_half_2m_pages: usize,
    pml4_phys: u64,
};

fn writeRange(serial: *const uart.SerialPort, base: u64, end: u64) void {
    serial.writeHexU64(base);
    serial.writeString("-");
    serial.writeHexU64(end);
}

/// Consumes the multiboot2 boot information: prints the memory map, builds the
/// physical frame allocator from it, and builds identity plus higher-half page
/// tables in a static pool, checking both views by walking them. Boot modules stay
/// reserved. The tables are not loaded into CR3 here. `kernel` is the physical range of the kernel image
/// (including .bss), which is never handed out as free memory.
pub fn bootstrap(serial: *const uart.SerialPort, magic: u64, info_addr: usize, kernel: pmm.Range) ?BootReport {
    if (magic != multiboot2.BOOTLOADER_MAGIC) {
        serial.writeString("[BOOT] No multiboot2 boot information (magic=");
        serial.writeHexU64(magic);
        serial.writeString(")\n");
        return null;
    }
    const info = multiboot2.BootInfo.fromAddress(info_addr) catch |err| {
        serial.writeString("[BOOT] Rejected multiboot2 boot information: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return null;
    };
    if (info.bootloaderName()) |name| {
        serial.writeString("[BOOT] Loader: ");
        serial.writeString(name);
        serial.writeString("\n");
    }
    if (info.commandLine()) |cmdline| {
        serial.writeString("[BOOT] Command line: ");
        serial.writeString(cmdline);
        serial.writeString("\n");
    }
    const map = info.memoryMap() orelse {
        serial.writeString("[MEM] Loader supplied no memory map\n");
        return null;
    };
    var it = map.iterator();
    while (it.next()) |r| {
        serial.writeString("[MEM] ");
        writeRange(serial, r.base, r.end());
        serial.writeString(" ");
        serial.writeString(r.kind.name());
        serial.writeString("\n");
    }

    const reserved = [_]pmm.Range{
        .{ .base = 0, .length = 0x100000 }, // real-mode IVT, BIOS data, EBDA, VGA, option ROMs
        kernel,
        .{ .base = info_addr, .length = info.totalSize() },
    };
    frame_allocator = pmm.BitmapAllocator.fromMemoryMap(&frame_bitmap, map, &reserved);
    var tags = info.tags();
    while (tags.next()) |tag| {
        const m = multiboot2.Module.fromTag(tag) orelse continue;
        frame_allocator.reserveRegion(m.start, m.end - m.start);
        serial.writeString("[MEM] ");
        writeRange(serial, m.start, m.end);
        serial.writeString(" module ");
        serial.writeString(m.cmdline);
        serial.writeString("\n");
    }
    const st = frame_allocator.stats();
    serial.writeString("[MEM] Frames tracked: ");
    serial.writeDecU64(st.total_frames);
    serial.writeString(", free: ");
    serial.writeDecU64(st.free_frames);
    serial.writeString(" (");
    serial.writeDecU64(st.free_frames * pmm.FRAME_SIZE / 1024);
    serial.writeString(" KiB)\n");

    early_tables = .{ .phys_base = @intFromPtr(&early_tables.tables[0]) };
    var space = paging.AddressSpace(EarlyPool).init(&early_tables) catch unreachable;
    const layout = paging.buildKernelLayout(EarlyPool, &space, EARLY_MAP_BYTES, false) catch |err| {
        serial.writeString("[PAGING] Layout failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return null;
    };
    const low = space.translate(kernel.base);
    const high = space.translate(paging.KERNEL_VMA_BASE + kernel.base);
    if (low == null or high == null or low.?.phys != kernel.base or high.?.phys != kernel.base) {
        serial.writeString("[PAGING] Translation check failed\n");
        return null;
    }
    serial.writeString("[PAGING] PML4 at ");
    serial.writeHexU64(space.root);
    serial.writeString(": identity and higher-half views of ");
    serial.writeDecU64(EARLY_MAP_BYTES / (1024 * 1024));
    serial.writeString(" MiB in ");
    serial.writeDecU64(early_tables.used);
    serial.writeString(" tables\n");

    return .{
        .mmap_entries = map.count(),
        .total_frames = st.total_frames,
        .free_frames = st.free_frames,
        .tables_used = early_tables.used,
        .identity_2m_pages = layout.identity.pages_2m,
        .higher_half_2m_pages = layout.higher_half.pages_2m,
        .pml4_phys = space.root,
    };
}

fn kernelImageRange() pmm.Range {
    if (!is_bare_metal) return .{ .base = 0, .length = 0 };
    const start = @intFromPtr(@extern(*const u8, .{ .name = "__kernel_start" }));
    const end = @intFromPtr(@extern(*const u8, .{ .name = "__kernel_end" }));
    return .{ .base = start, .length = end - start };
}

// Entry code and exception stubs (assembly) and the two functions they call.
// Hosted builds (unit tests, the CLI) have none of these symbols.
comptime {
    if (is_bare_metal) {
        _ = @import("boot.zig");
        @export(&kernelMain, .{ .name = "kernel_main64" });
        @export(&trapDispatch, .{ .name = "trap_dispatch" });
    }
}

/// Loads the kernel's own GDT and reloads every segment register from it.
fn loadGdt() void {
    kernel_gdt = gdt.GdtTable.init();
    const gdtr = kernel_gdt.getDescriptor();
    if (!is_bare_metal) return;
    asm volatile (
        \\lgdt (%[ptr])
        \\pushq %[cs]
        \\leaq 1f(%%rip), %%rax
        \\pushq %%rax
        \\lretq
        \\1:
        \\movw %[ds], %%ax
        \\movw %%ax, %%ds
        \\movw %%ax, %%es
        \\movw %%ax, %%ss
        :
        : [ptr] "r" (&gdtr),
          [cs] "i" (@as(u64, gdt.KERNEL_CS)),
          [ds] "i" (gdt.KERNEL_DS),
        : .{ .rax = true, .memory = true });
}

/// Points the 32 exception vectors at their stubs. The other 224 gates stay "not
/// present": interrupts are never enabled, so nothing can raise them.
fn loadIdt() void {
    kernel_idt = idt.IdtTable.init();
    if (!is_bare_metal) return;
    const stubs = @intFromPtr(@extern(*const u8, .{ .name = "trap_stubs" }));
    for (0..trap.EXCEPTIONS) |v| {
        kernel_idt.setGate(@intCast(v), stubs + v * trap.STUB_SIZE, gdt.KERNEL_CS, false, 0);
    }
    const idtr = kernel_idt.getDescriptor();
    asm volatile ("lidt (%[ptr])"
        :
        : [ptr] "r" (&idtr),
        : .{ .memory = true });
}

fn halt() noreturn {
    while (true) {
        if (is_bare_metal) asm volatile ("cli; hlt");
    }
}

var breakpoint_seen: bool = false;

/// Called by the exception stubs. A breakpoint returns to the code that raised it;
/// everything else is reported and stops the CPU.
fn trapDispatch(frame: *const trap.Frame) callconv(.c) void {
    if (frame.vector == trap.BREAKPOINT) {
        breakpoint_seen = true;
        return;
    }
    const cr2 = if (is_bare_metal) asm volatile ("movq %%cr2, %[out]"
        : [out] "=r" (-> u64),
    ) else 0;
    const serial = uart.SerialPort{ .base_port = uart.COM1_BASE };
    trap.report(&serial, frame, cr2);
    serial.writeString("[TRAP] Halting CPU.\n");
    halt();
}

/// First Zig code of the kernel, called in 64-bit mode by `_start` with the loader
/// magic and the boot information address.
fn kernelMain(mb_magic: u64, mb_info: u64) callconv(.c) noreturn {
    // Initialize the serial console first, for crash reporting.
    const serial = uart.SerialPort.init(uart.COM1_BASE);
    serial.writeString("\n=== Realgar Bare-Metal x86_64 Micro-Kernel ===\n");

    loadGdt();
    serial.writeString("[BOOT] GDT loaded (CS=0x08, DS=0x10)\n");

    loadIdt();
    if (is_bare_metal) asm volatile ("int3" ::: .{ .memory = true });
    serial.writeString(if (@as(*volatile bool, &breakpoint_seen).*)
        "[BOOT] IDT loaded (32 exception vectors), breakpoint handled\n"
    else
        "[BOOT] IDT check failed: breakpoint not delivered\n");

    if (bootstrap(&serial, mb_magic, @intCast(mb_info), kernelImageRange())) |report| {
        if (is_bare_metal) switchTables(&serial, report.pml4_phys);
    }

    serial.writeString("[BOOT] Realgar micro-kernel initialization complete. Halting CPU.\n");
    halt();
}

/// Loads the page tables built by `bootstrap` and reads the multiboot2 header
/// through the higher-half view to prove that they are in effect.
fn switchTables(serial: *const uart.SerialPort, pml4_phys: u64) void {
    asm volatile ("movq %[root], %%cr3"
        :
        : [root] "r" (pml4_phys),
        : .{ .memory = true });
    // Read back through volatile: as a constant sum, the address would become a
    // relocation that does not fit in 32 bits.
    var header_phys: usize = @intFromPtr(&multiboot2_header);
    const phys = @as(*volatile usize, &header_phys).*;
    const alias: *const volatile u32 = @ptrFromInt(paging.KERNEL_VMA_BASE + phys);
    serial.writeString(if (alias.* == multiboot2.HEADER_MAGIC)
        "[PAGING] CR3 loaded, higher-half view readable\n"
    else
        "[PAGING] CR3 loaded, higher-half view is wrong\n");
}

test "Multiboot header validity" {
    try std.testing.expectEqual(MULTIBOOT_MAGIC, multiboot_header.magic);
    try std.testing.expectEqual(MULTIBOOT_FLAGS, multiboot_header.flags);
    const sum = multiboot_header.magic +% multiboot_header.flags +% multiboot_header.checksum;
    try std.testing.expectEqual(@as(u32, 0), sum);
}

test "Multiboot2 header is embedded and valid" {
    const s = try multiboot2.validateHeader(std.mem.asBytes(&multiboot2_header), 0);
    try std.testing.expectEqual(@as(u32, 48), s.header_length);
}

test "bootstrap builds allocator and page tables from boot information" {
    var buf: [512]u8 align(8) = undefined;
    var b = try multiboot2.InfoBuilder.init(&buf);
    try b.addString(.boot_loader_name, "GRUB 2.12");
    try b.addString(.cmdline, "realgar.debug=1");
    try b.addMemoryMap(&.{
        .{ .base = 0, .length = 0x9FC00, .kind = .available },
        .{ .base = 0x9FC00, .length = 0x400, .kind = .reserved },
        .{ .base = 0xF0000, .length = 0x10000, .kind = .reserved },
        .{ .base = 0x100000, .length = 0x7F00000, .kind = .available }, // up to 128 MiB
        .{ .base = 0xFFFC0000, .length = 0x40000, .kind = .reserved },
    });
    const bytes = try b.finish();

    uart.resetMockTx();
    const serial = uart.SerialPort.init(uart.COM1_BASE);
    const kernel_range = pmm.Range{ .base = 0x100000, .length = 0x40000 };
    const report = bootstrap(&serial, multiboot2.BOOTLOADER_MAGIC, @intFromPtr(bytes.ptr), kernel_range).?;

    try std.testing.expectEqual(@as(usize, 5), report.mmap_entries);
    try std.testing.expectEqual(@as(u64, 0x8000), report.total_frames);
    // 1 MiB..128 MiB is 0x7F00 frames; the kernel takes 0x40 of them. The boot
    // information buffer lives in host memory far above 128 MiB, so it removes nothing.
    try std.testing.expectEqual(@as(u64, 0x7F00 - 0x40), report.free_frames);
    try std.testing.expectEqual(@as(usize, 512), report.identity_2m_pages);
    try std.testing.expectEqual(@as(usize, 512), report.higher_half_2m_pages);
    try std.testing.expectEqual(@as(usize, 5), report.tables_used);
    try std.testing.expectEqual(@as(?u64, 0x140000), frame_allocator.alloc());

    const out = uart.getMockTxOutput();
    try std.testing.expect(std.mem.indexOf(u8, out, "[BOOT] Loader: GRUB 2.12\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[BOOT] Command line: realgar.debug=1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[MEM] 0x0000000000100000-0x0000000008000000 available\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[MEM] Frames tracked: 32768, free: 32448 (129792 KiB)\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "identity and higher-half views of 1024 MiB in 5 tables\r\n") != null);
}

test "bootstrap keeps the frames of boot modules out of the free pool" {
    var buf: [512]u8 align(8) = undefined;
    var b = try multiboot2.InfoBuilder.init(&buf);
    try b.addMemoryMap(&.{.{ .base = 0x100000, .length = 0x700000, .kind = .available }});
    try b.addTag(@backingInt(multiboot2.InfoTagType.module), "\x00\x00\x10\x00\x01\x20\x10\x00initrd\x00"); // [0x100000, 0x102001)
    const bytes = try b.finish();
    uart.resetMockTx();
    const serial = uart.SerialPort.init(uart.COM1_BASE);
    const report = bootstrap(&serial, multiboot2.BOOTLOADER_MAGIC, @intFromPtr(bytes.ptr), .{ .base = 0x200000, .length = 0x1000 }).?;
    try std.testing.expectEqual(@as(u64, 0x700 - 3 - 1), report.free_frames);
    try std.testing.expectEqual(@as(?u64, 0x103000), frame_allocator.alloc());
    try std.testing.expect(std.mem.indexOf(u8, uart.getMockTxOutput(), "-0x0000000000102001 module initrd\r\n") != null);
}

test "bootstrap refuses a wrong magic or a corrupted structure" {
    uart.resetMockTx();
    const serial = uart.SerialPort.init(uart.COM1_BASE);
    try std.testing.expect(bootstrap(&serial, 0x2BADB002, 0, .{ .base = 0, .length = 0 }) == null);
    try std.testing.expect(std.mem.indexOf(u8, uart.getMockTxOutput(), "No multiboot2 boot information") != null);

    var buf: [64]u8 align(8) = undefined;
    var b = try multiboot2.InfoBuilder.init(&buf);
    try b.addString(.cmdline, "x");
    const bytes = try b.finish();
    std.mem.writeInt(u32, bytes[12..16], 3, .little); // tag size below 8
    uart.resetMockTx();
    try std.testing.expect(bootstrap(&serial, multiboot2.BOOTLOADER_MAGIC, @intFromPtr(bytes.ptr), .{ .base = 0, .length = 0 }) == null);
    try std.testing.expect(std.mem.indexOf(u8, uart.getMockTxOutput(), "Rejected multiboot2 boot information: TagTooSmall") != null);

    // A structure without a memory map is accepted but stops before the allocator.
    b = try multiboot2.InfoBuilder.init(&buf);
    try b.addString(.cmdline, "x");
    const no_map = try b.finish();
    uart.resetMockTx();
    try std.testing.expect(bootstrap(&serial, multiboot2.BOOTLOADER_MAGIC, @intFromPtr(no_map.ptr), .{ .base = 0, .length = 0 }) == null);
    try std.testing.expect(std.mem.indexOf(u8, uart.getMockTxOutput(), "no memory map") != null);
}
