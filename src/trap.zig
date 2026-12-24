//! CPU exceptions (vectors 0 to 31): the saved register frame, the names of the
//! exceptions, and the report printed over the serial port. The entry stubs are in
//! boot.zig.

const std = @import("std");
const uart = @import("uart.zig");

pub const EXCEPTIONS: usize = 32;
/// Bytes between two entry stubs in `trap_stubs`.
pub const STUB_SIZE: u64 = 16;

/// Stack layout at `trap_dispatch`, lowest address first.
pub const Frame = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    vector: u64,
    error_code: u64,
    // Pushed by the CPU.
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

pub const BREAKPOINT: u64 = 3;
pub const PAGE_FAULT: u64 = 14;

pub fn name(vector: u64) []const u8 {
    return switch (vector) {
        0 => "#DE divide error",
        1 => "#DB debug",
        2 => "NMI",
        3 => "#BP breakpoint",
        4 => "#OF overflow",
        5 => "#BR bound range exceeded",
        6 => "#UD invalid opcode",
        7 => "#NM device not available",
        8 => "#DF double fault",
        10 => "#TS invalid TSS",
        11 => "#NP segment not present",
        12 => "#SS stack fault",
        13 => "#GP general protection",
        14 => "#PF page fault",
        16 => "#MF x87 floating point",
        17 => "#AC alignment check",
        18 => "#MC machine check",
        19 => "#XM SIMD floating point",
        20 => "#VE virtualization",
        21 => "#CP control protection",
        28 => "#HV hypervisor injection",
        29 => "#VC VMM communication",
        30 => "#SX security",
        else => "reserved exception",
    };
}

/// Prints the exception with the registers needed to find its cause.
pub fn report(serial: *const uart.SerialPort, f: *const Frame, cr2: u64) void {
    serial.writeString("[TRAP] ");
    serial.writeString(name(f.vector));
    serial.writeString(" vector=");
    serial.writeDecU64(f.vector);
    const fields = [_]struct { []const u8, u64 }{
        .{ " error=", f.error_code }, .{ "\n[TRAP] rip=", f.rip }, .{ " rsp=", f.rsp }, .{ " rflags=", f.rflags },
    };
    for (fields) |x| {
        serial.writeString(x[0]);
        serial.writeHexU64(x[1]);
    }
    if (f.vector == PAGE_FAULT) {
        serial.writeString(" cr2=");
        serial.writeHexU64(cr2);
    }
    serial.writeString("\n");
}

test "exception report" {
    uart.resetMockTx();
    const serial = uart.SerialPort.init(uart.COM1_BASE);
    var f = std.mem.zeroes(Frame);
    f.vector = PAGE_FAULT;
    f.error_code = 2;
    f.rip = 0x101234;
    report(&serial, &f, 0xDEAD000);
    try std.testing.expectEqualStrings("[TRAP] #PF page fault vector=14 error=0x0000000000000002\r\n" ++
        "[TRAP] rip=0x0000000000101234 rsp=0x0000000000000000 rflags=0x0000000000000000 cr2=0x000000000DEAD000\r\n", uart.getMockTxOutput());
    // 15 saved registers, vector and error code, then the 5 words the CPU pushes.
    try std.testing.expectEqual(@as(usize, 22 * 8), @sizeOf(Frame));
    try std.testing.expectEqual(@as(usize, 15 * 8), @offsetOf(Frame, "vector"));
}
