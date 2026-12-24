//! Frame allocator benchmark: `zig build bench`. Times the operations the boot
//! path and early kernel use on a 4 GiB (1,048,576 frame) bitmap.
const std = @import("std");
const realgar = @import("realgar");
const pmm = realgar.pmm;
const multiboot2 = realgar.multiboot2;

const FRAMES: u64 = (4 << 30) / pmm.FRAME_SIZE;
var words: [pmm.wordsForFrames(FRAMES)]u64 = undefined;

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).toNanoseconds();
}

fn report(out: *std.Io.Writer, name: []const u8, samples: []i96) !void {
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    const median = samples[samples.len / 2];
    try out.print("{s:<44} median {d:>10.3} us  min {d:>10.3} us\n", .{
        name,
        @as(f64, @floatFromInt(median)) / 1000.0,
        @as(f64, @floatFromInt(samples[0])) / 1000.0,
    });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_file.interface;

    // A typical PC memory map: low memory, the BIOS hole, 1 MiB .. 3 GiB usable,
    // a PCI hole, 3.25 GiB .. 4 GiB usable, plus firmware reservations inside.
    var info_buf: [1024]u8 align(8) = undefined;
    var b = try multiboot2.InfoBuilder.init(&info_buf);
    try b.addMemoryMap(&.{
        .{ .base = 0, .length = 0x9FC00, .kind = .available },
        .{ .base = 0x9FC00, .length = 0x60400, .kind = .reserved },
        .{ .base = 0x100000, .length = 0xBFF00000, .kind = .available },
        .{ .base = 0x7FF0_0000, .length = 0x10_0000, .kind = .acpi_reclaimable },
        .{ .base = 0xC000_0000, .length = 0x1000_0000, .kind = .reserved },
        .{ .base = 0xD000_0000, .length = 0x3000_0000, .kind = .available },
        .{ .base = 0xFEC0_0000, .length = 0x1000, .kind = .reserved },
    });
    const info = try multiboot2.BootInfo.parse(try b.finish());
    const map = info.memoryMap().?;
    const reserved = [_]pmm.Range{
        .{ .base = 0, .length = 0x100000 },
        .{ .base = 0x100000, .length = 0x2E058 },
    };

    var samples: [31]i96 = undefined;
    var sink: u64 = 0;

    for (&samples) |*s| {
        const t0 = nowNs(io);
        const a = pmm.BitmapAllocator.fromMemoryMap(&words, map, &reserved);
        s.* = nowNs(io) - t0;
        sink +%= a.free_frames;
    }
    try report(out, "fromMemoryMap (4 GiB, 7 regions)", &samples);

    for (&samples) |*s| {
        var a = pmm.BitmapAllocator.fromMemoryMap(&words, map, &reserved);
        const t0 = nowNs(io);
        for (0..65536) |_| sink +%= a.alloc().?;
        s.* = nowNs(io) - t0;
    }
    try report(out, "alloc x65536 (single frames)", &samples);

    for (&samples) |*s| {
        var a = pmm.BitmapAllocator.fromMemoryMap(&words, map, &reserved);
        // Fill the first 2 GiB with single frames so contiguous searches must
        // walk past a long used prefix with one free frame every 2 MiB.
        var f: u64 = 0;
        while (f < (2 << 30) / pmm.FRAME_SIZE) : (f += 512) a.reserveRegion(f * pmm.FRAME_SIZE + pmm.FRAME_SIZE, 511 * pmm.FRAME_SIZE);
        const t0 = nowNs(io);
        for (0..64) |_| sink +%= a.allocContiguous(512, 512).?;
        s.* = nowNs(io) - t0;
    }
    try report(out, "allocContiguous(512, 512) x64, fragmented", &samples);

    for (&samples) |*s| {
        var a = pmm.BitmapAllocator.fromMemoryMap(&words, map, &reserved);
        // 1 GiB of single-frame allocations ahead of the first free run.
        for (0..(1 << 30) / pmm.FRAME_SIZE) |_| sink +%= a.alloc().?;
        const t0 = nowNs(io);
        for (0..64) |_| sink +%= a.allocContiguous(512, 512).?;
        s.* = nowNs(io) - t0;
    }
    try report(out, "allocContiguous(512, 512) x64, 1 GiB used", &samples);

    for (&samples) |*s| {
        var a = pmm.BitmapAllocator.fromMemoryMap(&words, map, &reserved);
        const t0 = nowNs(io);
        for (0..64) |_| sink +%= a.allocContiguous(16, 1).?;
        s.* = nowNs(io) - t0;
    }
    try report(out, "allocContiguous(16, 1) x64", &samples);

    try out.print("(checksum {d})\n", .{sink});
    try out.flush();
}
