#!/usr/bin/env python3
"""Run original NWX loader and column decoder with in-memory resource services."""
import argparse
import hashlib
import json
import struct
from pathlib import Path
from unicorn import UC_HOOK_CODE
from unicorn.x86_const import UC_X86_REG_ESP, UC_X86_REG_EAX
from reference_renderer import Reference, EXECUTABLE_SHA256


def archive(path):
    data = Path(path).read_bytes()
    count = struct.unpack_from('<I', data, 8)[0]
    strings = 16 + count * 16
    result = {}
    for i in range(count):
        name, offset, size, _ = struct.unpack_from('<4I', data, 16 + i * 16)
        name = data[strings + name:data.index(0, strings + name)].decode().upper()
        result.setdefault(name, data[offset:offset + size])
    return result


class WaxReference(Reference):
    def __init__(self, executable):
        super().__init__(executable)
        self.stream = b''
        self.offset = 0
        self.services = self.allocate(0x100)
        self.handlers = self.allocate(0x100)
        for slot in (0x10, 0x18, 0x20, 0x24, 0x2c, 0x38, 0x44, 0x4c, 0x58, 0x5c, 0x64, 0x68):
            self.cpu.mem_write(self.handlers + slot, b'\xc3')
            self.write(self.services + slot, 'I', self.handlers + slot)
        self.write(0x0051d694, 'I', self.services)
        self.write(0x005bcf9c, 'I', self.services)
        self.cpu.hook_add(UC_HOOK_CODE, self.service, begin=self.handlers, end=self.handlers + 0x100)

    def service(self, cpu, address, size, user):
        slot = address - self.handlers
        stack = cpu.reg_read(UC_X86_REG_ESP)
        args = self.read(stack + 4, 'III')
        result = 0
        if slot in (0x10, 0x18):
            raise ValueError(f'Original NWX error service {slot:#x}: {args}')
        if slot == 0x20:
            result = self.allocate(args[0])
        elif slot == 0x58:
            result = self.allocate(4)
            self.write(result, 'I', self.allocate(args[0]))
        elif slot == 0x64:
            result = self.read(args[0], 'I')[0]
        elif slot == 0x38:
            _, output, count = args
            if self.offset + count > len(self.stream):
                raise ValueError('Original loader requested bytes beyond asset')
            cpu.mem_write(output, self.stream[self.offset:self.offset + count])
            self.offset += count
            result = count
        elif slot == 0x4c:
            if args[2] != 0:
                raise ValueError('Unexpected seek mode')
            self.offset = args[1]
        elif slot == 0x44:
            result = int(self.offset > len(self.stream))
        cpu.reg_write(UC_X86_REG_EAX, result)

    def load(self, data):
        self.stream = data
        self.offset = 0
        handle = self.call(0x00449d30, 1, control=0x027f)
        if not handle:
            raise ValueError('Original NWX loader failed')
        return handle

    def digest(self, handle):
        body = self.read(handle, 'I')[0]
        scale, secondary, nchore, chandle, ncell, cellhandle, nframe, framehandle = self.read(body, '8I')
        digest = hashlib.sha256()
        digest.update(struct.pack('<5I', scale, secondary, ncell, nframe, nchore))
        celltable = self.read(cellhandle, 'I')[0]
        handles = self.read(celltable, 'I' * ncell)
        scratch = self.allocate(32768)
        for h in handles:
            cell = self.read(h, 'I')[0]
            width, height, size, flags, datahandle = self.read(cell, '5I')
            data = self.read(datahandle, 'I')[0]
            digest.update(struct.pack('<3I', width, height, flags))
            if flags & 1:
                for x in range(width):
                    start = self.read(data + 4 * x, 'I')[0]
                    self.call(0x004bf060, scratch, data + start, height)
                    digest.update(self.cpu.mem_read(scratch, height))
            else:
                digest.update(self.cpu.mem_read(data, width * height))
        table = self.read(framehandle, 'I')[0]
        for i in range(nframe):
            x, y, count = self.read(table + i * 76, '3I')
            digest.update(struct.pack('<3I', x, y, count))
            for j in range(count):
                fields = list(self.read(table + i * 76 + 12 + j * 32, '8I'))
                fields[0] = handles.index(fields[0])
                digest.update(struct.pack('<8I', *fields))
        table = self.read(chandle, 'I')[0]
        for i in range(nchore):
            fields = self.read(table + i * 28, '7I')
            digest.update(struct.pack('<6I', *fields[:6]))
            digest.update(self.cpu.mem_read(fields[6], fields[4] * fields[5] * 2))
        return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--exe', default='inputs/OUTLAWS_CD1/OUTLAWS/OLWIN.EXE')
    parser.add_argument('--output', default='testdata/nwx-reference.json')
    parser.add_argument('names', nargs='*', default=['SHRUB01.NWX', 'HOR1.NWX', 'BGY3.NWX', 'COW1.NWX'])
    args = parser.parse_args()
    assets = archive('inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB')
    assets.update(archive('inputs/OUTLAWS_CD1/OUTLAWS/OLOBJ.LAB'))
    result = {'executable_sha256': EXECUTABLE_SHA256, 'costumes': {}}
    for name in args.names:
        reference = WaxReference(args.exe)
        handle = reference.load(assets[name])
        if name == 'BGY3.NWX':
            body = reference.read(handle, 'I')[0]
            count, frame_handle = reference.read(body + 24, 'II')
            frame_table = reference.read(frame_handle, 'I')[0]
            records = [bytes(reference.cpu.mem_read(frame_table + i * 76, 76)) for i in range(count)]
            instance = reference.allocate(0x5c)
            reference.write(instance, 'II', instance, handle)
            output = reference.allocate(76)
            result['directions'] = []
            for angle in [0, 511, 512, 1023, 1024, 2047, 2048, 4095, 4096, 8191, 8192, 12287, 12288, 16383]:
                reference.call(0x004499e0, instance, angle, output)
                index = records.index(bytes(reference.cpu.mem_read(output, 76)))
                result['directions'].append({'angle': angle, 'frame': index})
        result['costumes'][name] = reference.digest(handle)
        print(name, result['costumes'][name], flush=True)
    Path(args.output).write_text(json.dumps(result, indent=2) + '\n')


if __name__ == '__main__':
    main()
