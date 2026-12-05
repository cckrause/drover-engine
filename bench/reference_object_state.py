#!/usr/bin/env python3
"""Execute original actor factories and capture their sprite-facing fields.

Resource/memory services are in-memory adapters; actor, item lookup, costume
construction and factory code execute from the original OLWIN.EXE. No actor
ticks, elapsed animation ticks or gameplay messages are injected.
"""
import argparse
import hashlib
import json
import re
import struct
from collections import deque
from pathlib import Path

from unicorn import UC_HOOK_CODE, UC_HOOK_BLOCK
from unicorn.x86_const import UC_X86_REG_EAX, UC_X86_REG_EIP, UC_X86_REG_ESP
from reference_nwx import WaxReference, archive
from reference_renderer import EXECUTABLE_SHA256, bits


FACTORIES = {
    'BGY_NEW': 0x00472240, 'SLIM_NEW': 0x004724e0, 'CHICKEN_NEW': 0x004722b0,
    'CIVILIAN_NEW': 0x00472bb0,
    'SANCHEZ_NEW': 0x00472c50,
    'INV_OBJECT': 0x00418310, 'INV_GROUNDOBJECT': 0x00416250,
    'INV_GSHERIFFSTAR': 0x00415af0, 'INV_INSTANTGROUNDOBJECT': 0x00415690,
}
VISIBLE_IDS = {int(s, 16) for s in '''1d00f 1cffa 15272 214cb 1cf55 22982
    33eee 367bc 1d27e 2489f 33fca 31d6a 342a8 341e9 367d8 3fba3 36a11
    3fc6a 3fbcb 36764'''.split()}


class ObjectReference(WaxReference):
    def __init__(self, executable):
        super().__init__(executable)
        self.resources = {}
        self.resource_names = {}
        self.net_id = 0
        self.crt_thread = self.allocate(0x100)
        self.last_hook = None
        self.trace = deque(maxlen=24)
        self.cpu.hook_add(UC_HOOK_BLOCK, lambda cpu, address, size, user: self.trace.append(address))
        for address in (0x0051bbd4, 0x0051bbd8, 0x0051bbe8, 0x0051e7f4,
                        0x0051e8d0, 0x0050c878, 0x00508f84, 0x0054247c):
            self.write(address, 'I', self.services)
        for address in (0x004827e0, 0x00482910, 0x00482990, 0x00482b80,
                        0x004c3ea0, 0x00489540, 0x004d31e0, 0x004db320, 0x004e0980):
            self.cpu.hook_add(UC_HOOK_CODE, self.external, begin=address, end=address)
        # Player/network ownership is not required by constructor render state.
        self.write(0x004fcc14, 'I', 0)
        self.write(0x005bc534, 'I', 0x100000)
        self.write(0x0050c86c, 'I', self.call(0x004866f0, 0xe8, 128, 128, control=0x027f))

    def string(self, address):
        return bytes(self.cpu.mem_read(address, 512)).split(b'\0', 1)[0].decode('ascii')

    def service(self, cpu, address, size, user):
        if address - self.handlers == 0x10:
            stack = cpu.reg_read(UC_X86_REG_ESP)
            message = self.string(self.read(stack + 4, 'I')[0])
            if message.startswith("Misc_CreateActorFromItem: Can't find"):
                cpu.reg_write(UC_X86_REG_EAX, 0)
                return
        return super().service(cpu, address, size, user)

    def cstring(self, value):
        result = self.allocate(len(value) + 1)
        self.cpu.mem_write(result, value.encode('ascii') + b'\0')
        return result

    def external(self, cpu, address, size, user):
        stack = cpu.reg_read(UC_X86_REG_ESP)
        ret, a, b, c = self.read(stack, '4I')
        self.last_hook = (hex(address), a, b, c)
        if address == 0x004db320:
            raise ValueError(f'Original assertion {self.string(a)} at {self.string(b)}:{c}')
        if address == 0x004827e0:
            result = self.resources.get(self.string(b).upper(), 0)
        elif address == 0x004e0980:
            result = self.crt_thread
        elif address == 0x00482910:
            result = b
        elif address == 0x004c3ea0:
            self.net_id += 1
            result = self.net_id
        elif address == 0x004d31e0:
            name = self.string(a).upper()
            if name not in FACTORIES:
                raise ValueError(f'Unexpected logic dispatch {name}')
            # Original004d31e0 dispatches its varargs as(count, pointer).
            self.write(stack + 4, 'II', b, stack + 12)
            cpu.reg_write(UC_X86_REG_EIP, FACTORIES[name])
            return
        else:
            # Resource release and optional sound caching do not alter the
            # actor's sprite state. No gameplay callback is substituted.
            result = 0
        cpu.reg_write(UC_X86_REG_EAX, result)
        cpu.reg_write(UC_X86_REG_ESP, stack + 4)
        cpu.reg_write(UC_X86_REG_EIP, ret)

    def item(self, name, data):
        handle = self.allocate(4)
        body = self.allocate(0x70)
        self.write(handle, 'I', body)
        self.write(body, 'I', handle)
        function = ''
        animation = ''
        remaining = 0
        for line in data.decode('ascii').splitlines():
            words = line.split()
            if not words or words[0].startswith('#'):
                continue
            if words[0] == 'DATA':
                remaining = int(words[1])
                continue
            if words[0] in ('NAME', 'FUNC', 'ANIM') and len(words) > 1:
                value = '' if words[1].upper() == 'NULL' else words[1]
                offset = {'NAME': 8, 'FUNC': 0x29, 'ANIM': 0x4a}[words[0]]
                if words[0] != 'FUNC':
                    value = value.upper()
                self.cpu.mem_write(body + offset, value.encode() + b'\0')
                if words[0] == 'FUNC':
                    function = value.upper()
                if words[0] == 'ANIM':
                    animation = value
            if remaining and words[0] in ('STR', 'INT', 'FLOAT'):
                remaining -= 1
                key, raw = words[1:3]
                keyptr = self.cstring(key.upper())
                if words[0] == 'STR':
                    self.call(0x00419d50, body, keyptr, self.cstring(raw.upper()), control=0x027f)
                elif words[0] == 'INT':
                    self.call(0x00419e80, body, keyptr, int(raw), control=0x027f)
                else:
                    self.call(0x00419f60, body, keyptr, bits(float(raw)), control=0x027f)
        self.resources[name] = handle
        return function, animation

    def construct(self, name, sector, position, flags, angles, object_id):
        point = self.allocate(12)
        self.write(point, '3f', *position)
        actor = self.call(0x0046ca70, self.cstring(name), sector, point, int(bool(flags & 8)), 0, object_id, control=0x027f)
        if actor == 0:
            return None
        # OBT loader0041c1c0 stores these after common factory completion.
        self.write(actor + 0x30, '3h', *angles)
        if flags & 0x10:
            self.write(actor + 0x10, 'I', self.read(actor + 0x10, 'I')[0] | 0x80000400)
        instance = self.read(actor + 0x60, 'I')[0]
        handle = self.read(actor + 0x5c, 'I')[0]
        state = {'name': name, 'id': object_id, 'position': list(self.read(actor + 0x24, '3f')),
                 'yaw': self.read(actor + 0x32, 'h')[0], 'animation': self.resource_names[handle],
                 'flags': self.read(actor + 0x10, 'I')[0],
                 'secondary_flags': self.read(actor + 0x78, 'I')[0],
                 'scale_x': self.read(actor + 0x64, 'f')[0], 'scale_y': self.read(actor + 0x68, 'f')[0],
                 'height': self.read(actor + 0x3c, 'f')[0],
                 'collision_radius': self.read(actor + 0x94, 'f')[0],
                 'choreography': self.read(instance + 0x14, 'I')[0],
                 'frame': self.read(instance + 0x1c, 'I')[0], 'angle_offset': self.read(instance + 0xc, 'h')[0]}
        return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--exe', default='inputs/OUTLAWS_CD1/OUTLAWS/OLWIN.EXE')
    parser.add_argument('--output', default='testdata/object-state-reference.json')
    args = parser.parse_args()
    assets = archive('inputs/OUTLAWS_CD1/OUTLAWS/OUTLAWS.LAB')
    assets.update(archive('inputs/OUTLAWS_CD1/OUTLAWS/OLOBJ.LAB'))
    geometry = archive('inputs/OUTLAWS_CD1/OUTLAWS/OLGEO.LAB')
    sector_indices = {int(value, 16): i for i, value in enumerate(re.findall(r'^\s*SECTOR\s+(\S+)', geometry['HIDEOUT.LVT'].decode(), re.M))}
    definitions = []
    for row in geometry['HIDEOUT.OBT'].decode().splitlines():
        match = re.search(r'NAME:\s*(\S+)\s+ID:\s*(\S+)\s+SECTOR:\s*(\S+)\s+'
                          r'X:\s*(\S+)\s+Y:\s*(\S+)\s+Z:\s*(\S+)\s+'
                          r'PCH:\s*(\S+)\s+YAW:\s*(\S+)\s+ROL:\s*(\S+)\s+FLAGS:\s*(\d+)\s+(\d+)', row)
        if match is None:
            continue
        name, oid, sid, *numbers = match.groups()
        if int(sid, 16) not in VISIBLE_IDS or name == 'PLAYER' or int(numbers[6]) & 1:
            continue
        definitions.append((name, int(oid, 16), int(sid, 16), numbers))
    ref = ObjectReference(args.exe)
    ignored = []
    for name in dict.fromkeys(d[0] for d in definitions):
        function, animation = '', name + '.NWX'
        if name + '.ITM' in assets:
            function, resource = ref.item(name + '.ITM', assets[name + '.ITM'])
            if function:
                animation = resource
        if function in ('GEN_NEW', 'NODE_NEW'):
            ignored.append(name)
            continue
        if animation in assets:
            handle = ref.load(assets[animation])
            ref.resources[animation] = handle
            ref.resource_names[handle] = animation
        else:
            ignored.append(name)
    sectors = {}
    result = []
    for name, oid, sid, numbers in definitions:
        if name in ignored:
            continue
        if sid not in sectors:
            sector = ref.allocate(0xd0)
            ref.write(sector, 'I', (sector & 0xffff) + 0x20000)
            # 0046ca70 only requests collision prep if this pointer isnull.
            # Existing scene preparation provides it beforeobjectloading.
            ref.write(sector + 0xa0, 'I', ref.allocate(4))
            sectors[sid] = sector
        position = [float(s) for s in numbers[:3]]
        rotation = [struct.unpack('<f', struct.pack('<f', float(s)))[0] for s in numbers[3:6]]
        angles = [((int(x * 45.5112) + 32768) & 0xffff) - 32768 for x in rotation]
        try:
            state = ref.construct(name, sectors[sid], position, int(numbers[6]), angles, oid)
        except Exception:
            print('failed', name, oid, ref.last_hook, hex(ref.cpu.reg_read(UC_X86_REG_EIP)), [hex(a) for a in ref.trace], flush=True)
            raise
        if state:
            state['sector_id'] = sid
            state['sector'] = sector_indices[sid]
            state['difficulty_flags'] = int(numbers[7])
            result.append(state)
            print(name, hex(state['flags']), hex(state['secondary_flags']), state['height'], flush=True)
    output = {'executable_sha256': EXECUTABLE_SHA256, 'actors': result,
              'ignored': ignored, 'snapshot': 'factory completion before actor/animation ticks'}
    packed = b''.join(struct.pack('<10I', r['id'], r['flags'], r['secondary_flags'],
                                  bits(r['scale_x']), bits(r['scale_y']), bits(r['height']),
                                  r['choreography'], r['frame'], r['yaw'] & 0xffff, r['angle_offset'] & 0xffff) for r in result)
    output['state_sha256'] = hashlib.sha256(packed).hexdigest()
    output['collision_radius_sha256'] = hashlib.sha256(b''.join(
        struct.pack('<If', r['id'], r['collision_radius']) for r in result)).hexdigest()
    Path(args.output).write_text(json.dumps(output, indent=2) + '\n')
    print('sha256', output['state_sha256'], flush=True)


if __name__ == '__main__':
    main()
