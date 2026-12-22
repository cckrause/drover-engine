#!/usr/bin/env python3
"""Run isolated original OLWIN x86 renderer routines as independent references.

Requires Unicorn in a local verification environment. No executable bytes or
assets are copied into the repository. Generated JSON belongs under testdata/.
The emulated address space has no filesystem, network, or Windows API access.
"""

import argparse
import hashlib
import json
import struct
from pathlib import Path

from unicorn import Uc, UC_ARCH_X86, UC_MODE_32
from unicorn.x86_const import UC_X86_REG_EAX, UC_X86_REG_EBP, UC_X86_REG_EIP, UC_X86_REG_ESP, UC_X86_REG_FPCW


EXECUTABLE_SHA256 = "d2946541c007d5cf72f13c5b049e5a822768c064b6a1ebdb791881b187d44a4f"


def bits(value):
    return struct.unpack("<I", struct.pack("<f", value))[0]


class Reference:
    def __init__(self, executable):
        data = Path(executable).read_bytes()
        if hashlib.sha256(data).hexdigest() != EXECUTABLE_SHA256:
            raise ValueError("Reference requires the documented CD1 OLWIN.EXE")
        pe = struct.unpack_from("<I", data, 60)[0]
        sections = struct.unpack_from("<H", data, pe + 6)[0]
        optional_size = struct.unpack_from("<H", data, pe + 20)[0]
        base = struct.unpack_from("<I", data, pe + 52)[0]
        image_size = struct.unpack_from("<I", data, pe + 80)[0]
        self.cpu = Uc(UC_ARCH_X86, UC_MODE_32)
        self.cpu.mem_map(base, (image_size + 4095) & ~4095)
        for i in range(sections):
            offset = pe + 24 + optional_size + 40 * i
            virtual_size, rva, size, raw = struct.unpack_from("<IIII", data, offset + 8)
            self.cpu.mem_write(base + rva, data[raw:raw + size])
        self.cpu.mem_map(0x10000000, 0x2000000)
        self.cpu.mem_map(0x20000000, 0x100000)
        self.cursor = 0x10000000
        self.stop = 0x200ffff0
        self.call(0x004a4290, control=0x027f)

    def allocate(self, size):
        address = self.cursor
        self.cursor += (size + 15) & ~15
        if self.cursor >= 0x12000000:
            raise ValueError("Reference arena exhausted")
        return address

    def write(self, address, fmt, *values):
        self.cpu.mem_write(address, struct.pack("<" + fmt, *values))

    def read(self, address, fmt):
        return struct.unpack("<" + fmt, self.cpu.mem_read(address, struct.calcsize("<" + fmt)))

    def call(self, address, *args, control=0x0c3f):
        stack = 0x200f0000
        self.write(stack, "I" * (len(args) + 1), self.stop, *(a & 0xffffffff for a in args))
        self.cpu.reg_write(UC_X86_REG_ESP, stack)
        self.cpu.reg_write(UC_X86_REG_EBP, 0)
        self.cpu.reg_write(UC_X86_REG_FPCW, control)
        self.cpu.emu_start(address, self.stop, count=10000000)
        if self.cpu.reg_read(UC_X86_REG_EIP) != self.stop:
            raise RuntimeError(f"Reference instruction budget exhausted in {address:08x}")
        return self.cpu.reg_read(UC_X86_REG_EAX)

    def view(self, width=640, height=480, position=(322.36, 2.5, 271.88), yaw=8035, pitch=0):
        address = self.allocate(0x174)
        self.write(address, "I", address)
        self.write(address + 8, "ii", width, height)
        self.write(address + 0x4c, "h", 0x1000)
        for offset, count in ((0x134, height * 32), (0x138, width), (0x13c, width),
                              (0x140, width), (0x144, width), (0x148, width),
                              (0x14c, width), (0x150, width), (0x154, width), (0x158, width)):
            self.write(address + offset, "I", self.allocate(count * 4))
        self.write(0x005bc300, "ii", width, height)
        self.write(0x005bc5cc, "i", height)
        self.call(0x004af5a0, bits(1024), bits(1024), control=0x027f)
        self.call(0x004a61d0, address, 0, 0, width, height, control=0x027f)
        x, y, z = position
        self.call(0x0049e540, address, bits(x), bits(z), bits(y), yaw, pitch, 0, control=0x027f)
        self.call(0x004af530, address, control=0x027f)
        return address

    def project(self, view, first, second, length, slopes=True):
        wall = self.allocate(0xa8)
        vertices = self.allocate(16)
        result = self.allocate(68)
        self.write(vertices, "ffff", *first, *second)
        self.write(wall + 0x58, "f", length)
        self.write(wall + 0x9c, "II", vertices, vertices + 8)
        accepted = self.call(0x004b2340, view, wall, result, int(slopes))
        return None if accepted == 0 else list(self.read(result + 4, "16I"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", default="inputs/OUTLAWS_CD1/OUTLAWS/OLWIN.EXE")
    parser.add_argument("--output", default="testdata/renderer-reference.json")
    args = parser.parse_args()
    reference = Reference(args.exe)
    view = reference.view()
    samples = [((-20, 10), (20, 10), 40), ((-4.25, 4.75), (20.125, 30.5), 35.5),
               ((-20, -1), (10, 15), 34), ((20, 10), (-20, 10), 40)]
    output = {
        "executable_sha256": EXECUTABLE_SHA256,
        "cosine_sha256": hashlib.sha256(reference.cpu.mem_read(0x0059da08, 4097 * 4)).hexdigest(),
        "tangent_sha256": hashlib.sha256(reference.cpu.mem_read(0x005a1a10, 8193 * 4)).hexdigest(),
        "camera_2c_74": list(reference.read(view + 0x2c, "19I")),
        "projection": [{"first": a, "second": b, "length": length,
                        "result_bits": reference.project(view, a, b, length)} for a, b, length in samples],
    }
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output).write_text(json.dumps(output, indent=2) + "\n")
    print(json.dumps(output, indent=2))


if __name__ == "__main__":
    main()
