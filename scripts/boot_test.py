#!/usr/bin/env python3
"""Boots realgar.elf in an emulated x86 CPU, the way a multiboot2 loader would.

    python3 -m pip install unicorn
    python3 scripts/boot_test.py zig-out/bin/realgar.elf

The script loads the PT_LOAD segments, builds the boot information itself and
enters the image in 32-bit protected mode with paging off. The serial output is
compared with values computed here, not with the kernel's own code.

Unicorn emulates the CPU, not a PC: it does not deliver exceptions through the IDT,
so this script does that step by reading the gate the kernel installed. It is not a
replacement for a run with a real loader.
"""

import random
import struct
import sys

from unicorn import (UC_ARCH_X86, UC_HOOK_CODE, UC_HOOK_INSN, UC_HOOK_INTR,
                     UC_HOOK_MEM_INVALID, UC_MODE_32, UC_MODE_64, Uc, UcError)
from unicorn import x86_const as x

MAGIC = 0x36D76289
RAM = 64 << 20
FRAME = 4096
PUSH_ERROR = {8, 10, 11, 12, 13, 14, 17, 21, 29, 30}


def boot_info(memory, modules=()):
    def tag(kind, payload):
        raw = struct.pack("<II", kind, 8 + len(payload)) + payload
        return raw + bytes(-len(raw) % 8)

    body = tag(1, b"root=/dev/ram0\0") + tag(2, b"boot_test\0")
    for start, end, name in modules:
        body += tag(3, struct.pack("<II", start, end) + name + b"\0")
    body += tag(6, struct.pack("<II", 24, 0) + b"".join(struct.pack("<QQII", *e, 0) for e in memory))
    body += tag(0, b"")
    return struct.pack("<II", 8 + len(body), 0) + body


def segments(elf):
    phoff, = struct.unpack_from("<Q", elf, 32)
    count, = struct.unpack_from("<H", elf, 56)
    for i in range(count):
        kind, _, off, _, paddr, filesz, memsz, _ = struct.unpack_from("<IIQQQQQQ", elf, phoff + 56 * i)
        if kind == 1:
            yield off, paddr, filesz, memsz


def kernel_end(elf):
    return max(p + m for _, p, _, m in segments(elf))


class Machine:
    def __init__(self, elf, info, info_at, magic=MAGIC):
        self.out, self.exceptions, self.dlab, self.end, self.fault_at = bytearray(), [], False, None, None
        low = Uc(UC_ARCH_X86, UC_MODE_32)
        low.mem_map(0, RAM)
        if info_at >= RAM:
            low.mem_map(info_at & -FRAME, 2 * FRAME)
        low.mem_write(0x100000, b"\xCC" * 0x200000)  # memory is not clean before loading
        for off, paddr, filesz, memsz in segments(elf):
            low.mem_write(paddr, elf[off:off + filesz] + bytes(memsz - filesz))
        low.mem_write(info_at, info)
        for reg, value in ((x.UC_X86_REG_EAX, magic), (x.UC_X86_REG_EBX, info_at), (x.UC_X86_REG_ESP, 0xDEAD0)):
            low.reg_write(reg, value)
        entry, = struct.unpack_from("<Q", elf, 24)
        self.long_mode_at = None

        def stop_after_far_jump(uc, addr, size, _):
            if addr == self.long_mode_at:
                uc.emu_stop()
            elif size == 7 and uc.mem_read(addr, 1) == b"\xEA":
                self.long_mode_at, selector = struct.unpack("<IH", uc.mem_read(addr + 1, 6))
                assert selector == 8

        # Unicorn's 32-bit interface cannot show 64-bit registers, so the run goes on
        # in a 64-bit instance from the first instruction after the far jump.
        low.hook_add(UC_HOOK_CODE, stop_after_far_jump)
        self.hook_ports(low)
        low.emu_start(entry, 0)
        self.cpu = cpu = Uc(UC_ARCH_X86, UC_MODE_64)
        cr0, cr3, cr4 = (low.reg_read(r) for r in (x.UC_X86_REG_CR0, x.UC_X86_REG_CR3, x.UC_X86_REG_CR4))
        assert cr0 & 0x80000001 == 0x80000001 and cr4 & 0x20, "paging, protection and PAE must be on"
        cpu.mem_map(0, RAM)
        if info_at >= RAM:
            cpu.mem_map(info_at & -FRAME, 2 * FRAME)
            cpu.mem_write(info_at, info)
        cpu.mem_write(0, bytes(low.mem_read(0, RAM)))
        for reg in ("EAX", "EBX", "ECX", "EDX", "ESI", "EDI", "ESP", "EBP"):
            low_id, high_id = getattr(x, "UC_X86_REG_" + reg), getattr(x, "UC_X86_REG_R" + reg[1:])
            # The upper halves are undefined after the switch: fill them with junk.
            cpu.reg_write(high_id, low.reg_read(low_id) | 0xA5A5A5A5 << 32)
        cpu.reg_write(x.UC_X86_REG_GDTR, low.reg_read(x.UC_X86_REG_GDTR))
        cpu.reg_write(x.UC_X86_REG_CR4, cr4)
        cpu.reg_write(x.UC_X86_REG_CR3, cr3)
        cpu.reg_write(x.UC_X86_REG_CR0, cr0)
        self.hook_ports(cpu)
        cpu.hook_add(UC_HOOK_INTR, self.deliver)
        cpu.hook_add(UC_HOOK_MEM_INVALID, self.bad_access)
        cpu.hook_add(UC_HOOK_CODE, self.watch)

    def hook_ports(self, cpu):
        def port_out(_, port, size, value, __):
            if port == 0x3FB:
                self.dlab = bool(value & 0x80)
            elif port == 0x3F8 and not self.dlab:
                self.out.append(value & 0xFF)

        cpu.hook_add(UC_HOOK_INSN, port_out, None, 1, 0, x.UC_X86_INS_OUT)
        cpu.hook_add(UC_HOOK_INSN, lambda *_: 0x60, None, 1, 0, x.UC_X86_INS_IN)

    def deliver(self, cpu, vector, _, error=0, rip=None):
        self.exceptions.append(vector)
        _, base, limit, _ = cpu.reg_read(x.UC_X86_REG_IDTR)
        low, selector, ist, kind, mid, high, _ = struct.unpack("<HHBBHII", cpu.mem_read(base + 16 * vector, 16))
        if not kind & 0x80 or 16 * vector + 15 > limit:
            self.end = "triple fault"
            cpu.emu_stop()
            return
        assert (selector, ist, kind) == (8, 0, 0x8E)
        rsp = cpu.reg_read(x.UC_X86_REG_RSP)
        words = [cpu.reg_read(x.UC_X86_REG_SS), rsp, cpu.reg_read(x.UC_X86_REG_EFLAGS),
                 cpu.reg_read(x.UC_X86_REG_CS), cpu.reg_read(x.UC_X86_REG_RIP) if rip is None else rip]
        if vector in PUSH_ERROR:
            words.append(error)
        rsp &= -16
        for word in words:
            rsp -= 8
            cpu.mem_write(rsp, struct.pack("<Q", word))
        cpu.reg_write(x.UC_X86_REG_RSP, rsp)
        cpu.reg_write(x.UC_X86_REG_RIP, low | mid << 16 | high << 32)

    def bad_access(self, cpu, access, address, size, value, _):
        self.end = "access to unmapped memory at 0x%x" % address
        return False

    def watch(self, cpu, addr, size, _):
        if self.fault_at and self.fault_at in self.out:
            vector, self.fault_at = self.fault_vector, None
            self.fault_rip = addr
            cpu.emu_stop()
            self.pending = vector
        elif size == 1 and cpu.mem_read(addr, 1) == b"\xF4":
            self.end = "halt"
            cpu.emu_stop()

    def run(self, fault=None):
        """Runs to the halt. `fault` = (text, vector, error) raises an exception once
        the serial output contains the text."""
        self.pending = None
        if fault:
            self.fault_at, self.fault_vector, error = fault
        start = self.long_mode_at
        try:
            self.cpu.emu_start(start, 0, timeout=60_000_000)
            if self.pending is not None:
                self.deliver(self.cpu, self.pending, None, error, self.fault_rip)
                self.cpu.emu_start(self.cpu.reg_read(x.UC_X86_REG_RIP), 0, timeout=60_000_000)
        except UcError as e:
            self.end = self.end or str(e)
        return self.out.decode("latin1")


def expected_frames(elf, memory, modules, info, info_at):
    """Free frames computed with a plain set of frame numbers."""
    free = set()
    for base, length, kind in memory:
        if kind == 1:
            free.update(range(-(-base // FRAME), (base + length) // FRAME))
    for base, length, kind in memory:
        if kind != 1:
            free.difference_update(range(base // FRAME, -(-(base + length) // FRAME)))
    taken = [(0, 0x100000), (0x100000, kernel_end(elf)), (info_at, info_at + len(info))]
    taken += [(s, e) for s, e, _ in modules]
    for start, end in taken:
        free.difference_update(range(start // FRAME, -(-end // FRAME)))
    return len(free)


def main():
    elf = open(sys.argv[1], "rb").read()
    rng = random.Random(20261224)
    pc = [(0, 0x9FC00, 1), (0x9FC00, 0x400, 2), (0xF0000, 0x10000, 2), (0x100000, RAM - 0x100000, 1)]
    cases = [(pc, [(0x500000, 0x512345, b"initrd")], 0x10000), (pc, [], 0xF0000000)]
    for _ in range(int(sys.argv[2]) if len(sys.argv) > 2 else 6):
        memory = pc[:3]
        at = 0x100000
        while at < RAM:
            size = rng.randrange(1, 12 << 20)
            size = min(size, RAM - at)
            memory.append((at, size, 1 if at == 0x100000 or rng.random() < 0.6 else rng.choice([2, 3, 4, 5, 9])))
            at += size + rng.choice([0, 0, rng.randrange(1, 1 << 20)])
        modules = []
        for i in range(rng.randrange(4)):
            start = rng.randrange(0x200000, RAM - 0x200000) & -FRAME
            modules.append((start, start + rng.randrange(1, 0x100000), b"mod%d" % i))
        cases.append((memory, modules, rng.randrange(0x1000, 0x90000) & -8))

    for number, (memory, modules, info_at) in enumerate(cases):
        info = boot_info(memory, modules)
        m = Machine(elf, info, info_at)
        text = m.run()
        want = " %d " % expected_frames(elf, memory, modules, info, info_at)
        problems = [t for t in ("breakpoint handled", "higher-half view readable", "initialization complete")
                    if t not in text]
        free_lines = [line for line in text.splitlines() if "free" in line]
        if not any(want in " " + line.replace("=", " ").replace(",", " ") + " " for line in free_lines):
            problems.append("free frames, expected" + want)
        if m.end != "halt" or m.exceptions != [3] or problems:
            print(text)
            sys.exit("case %d failed: end=%s exceptions=%s missing=%s" % (number, m.end, m.exceptions, problems))
        if number == 0:
            print(text)

    info = boot_info(pc)
    m = Machine(elf, info, 0x10000, magic=0x2BADB002)
    text = m.run()
    if m.end != "halt" or "CR3 loaded" in text:
        sys.exit("a wrong magic must stop before paging: %s\n%s" % (m.end, text))
    for vector, error in ((14, 2), (13, 0x18), (6, 0), (0, 0)):
        m = Machine(elf, info, 0x10000)
        text = m.run(fault=(b"IDT loaded", vector, error))
        want = "vector=%d error=0x%016X\r\n[TRAP] rip=0x%016X" % (vector, error, m.fault_rip)
        if m.end != "halt" or want not in text or "complete" in text:
            print(text)
            sys.exit("exception %d was not reported: %s" % (vector, m.end))
    print("boot test ok: %d boots, 1 refused loader magic, 4 exceptions reported" % len(cases))


if __name__ == "__main__":
    main()
