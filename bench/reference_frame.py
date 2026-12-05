#!/usr/bin/env python3
"""Execute the original recursive Hideout geometry renderer in isolated x86.

Input is independently read from the shipped text level. Optional object
metadata comes from original constructor verification; costumes use the
original NWX loader. Generated pixels stay under testdata/.
No Windows APIs or native executable code are invoked.
"""
import argparse
import hashlib
import json
import math
import re
import struct
from pathlib import Path
from unicorn import UC_HOOK_CODE, UC_HOOK_MEM_INVALID
from unicorn.x86_const import UC_X86_REG_EIP, UC_X86_REG_ESP
from reference_renderer import Reference, bits
from reference_nwx import WaxReference, archive
from reference_scene import archive_find, read_level, reference_scene, reference_initial_stops
from reference_walls import asset_texture, lab, pcx, set_data


def f32(x):
    return struct.unpack('<f', struct.pack('<f', x))[0]


def color_map(raw):
    # The level's first CMAP entry names the color map file.
    match = re.search(r'^\s*CMAP:\s*(\S+)', raw, re.M)
    if match is None:
        raise ValueError('Level has no CMAP entry')
    return match[1]


def run(initial, yaw, output, objects=None, difficulty="good", viewport_height=480, clear_slope_flags=False, reference=None,
        level='hideout', disc=1, position=(322.36, 2.5, 271.88), pitch=0, sector=410):
    level_state = prepare(initial, objects, reference, level, disc)
    return draw(level_state, yaw, output, objects, difficulty, viewport_height, clear_slope_flags, position, pitch, sector)


ARENA = 0x10000000


class Level:
    """A level loaded into the emulator, with its memory saved for reuse."""

    def __init__(self, **fields):
        self.__dict__.update(fields)

    def save(self):
        # The arena is only saved up to its fill mark; restore zeroes what a
        # frame used beyond it, which leaves memory exactly as a fresh load.
        self.cursor = self.r.cursor
        self.memory = []
        for begin, end, _ in self.r.cpu.mem_regions():
            if begin == ARENA:
                end = self.cursor - 1
            self.memory.append((begin, bytes(self.r.cpu.mem_read(begin, end - begin + 1))))

    def restore(self):
        used = self.r.cursor - self.cursor
        if used > 0:
            self.r.cpu.mem_write(self.cursor, bytes(used))
        self.r.cursor = self.cursor
        for begin, data in self.memory:
            self.r.cpu.mem_write(begin, data)


def prepare(initial, objects=None, reference=None, level='hideout', disc=1):
    data = Path(f'inputs/OUTLAWS_CD{disc}/OUTLAWS')
    set_data(data)
    geo = (data / 'OLGEO.LAB').read_bytes()
    tex = (data / 'OLTEX.LAB').read_bytes()
    system = (data / 'OUTLAWS.LAB').read_bytes()
    raw = archive_find(geo, level + '.lvt').decode('ascii')
    sectors = read_level(raw.encode('ascii'))
    executable = Path('inputs/OUTLAWS_CD1/OUTLAWS/OLWIN.EXE')  # disc 2 has no copy of the program
    r = reference if reference is not None else (WaxReference(executable) if objects else Reference(executable))
    reference_scene(r, sectors)
    if initial:
        reference_initial_stops(r, sectors, archive_find(geo, level + '.inf'))
    vt = r.allocate(0x100)
    code = r.allocate(16)
    # Resource lock/unlock adapters operate only on emulated handles.
    r.cpu.mem_write(code, bytes.fromhex('8b4424048b00c3c331c0c3'))
    r.write(vt + 100, 'II', code, code + 7)
    r.write(vt + 0x10, 'I', 0x405e00)  # the same quiet message printer
    r.write(vt + 0x2c, 'I', code + 8)  # the game clock reads time zero (xor eax,eax; ret)
    r.write(0x5bcf9c, 'I', vt)
    r.write(0x5bcf74, 'I', 0x4dacf0)

    def handle(body):
        h = r.allocate(4)
        r.write(h, 'I', body)
        return h

    def buffer(blob):
        address = r.allocate(len(blob))
        r.cpu.mem_write(address, blob)
        return address

    textures = []
    for name in re.findall(r'^\s*TEXTURE:\s*(\S+)', raw, re.M):
        if name.upper().endswith('.ATX'):
            if name.upper() in lab('OLTEX.LAB'):
                atx = archive_find(tex, name).decode('ascii')
                name = re.search(r'(?im)^\s*TEXTURE\s+([^\s]+)', atx)[1]
            else:
                name = 'DEFAULT.PCX'
        if name.upper() not in lab('OLTEX.LAB'):
            name = 'DEFAULT.PCX'  # the game's stand-in for a missing texture
        width, height, flags, shift, pixels = asset_texture(name.upper())
        header = buffer(struct.pack('<7I', handle(buffer(pixels)), width, height, 1, len(pixels), shift, flags))
        textures.append(handle(header))
    for s, block in zip(sectors, re.split(r'^SECTOR ', raw, flags=re.M)[1:]):
        a = s['address']
        s['id'] = int(block.split()[0], 16)

        def values(key):
            return re.search(r'^\s*' + key + r'\s+([^\r\n]+)', block, re.M)[1].split()

        flags = list(map(int, values('FLAGS')))
        r.write(a + 0xcc, 'I', flags[1] & 0xffffffff)
        transformed = r.allocate(len(s['vertices']) * 8)
        r.write(a + 0xa8, 'I', transformed)
        vadjoin = int(values('VADJOIN')[0])
        if vadjoin >= 0:
            r.write(a + 0x94, 'I', sectors[vadjoin]['address'])
        for kind, texture_offset, uv_offset, angle_offset in [('FLOOR', 0x4c, 0x5c, 0x7c), ('CEILING', 0x50, 0x60, 0x7e)]:
            plane = values(kind + ' Y')
            r.write(a + texture_offset, 'I', textures[int(plane[1])])
            r.write(a + uv_offset, 'f', float(plane[2]))
            r.write(a + uv_offset + 0x10, 'f', float(plane[3]))
            r.write(a + angle_offset, 'H', int(f32(float(plane[4])) * 45.5112) & 0x3fff)
        for wall, definition in zip(s['walls'], re.findall(r'^\s*WALL:([^\r\n]+)', block, re.M)):
            w = wall['address']
            fields = definition.split()
            r.write(w + 4, 'I', int(fields[0], 16))
            for name, texture_offset, uv_offset in [('TOP', 0x10, 0x20), ('MID', 0x14, 0x24), ('BOT', 0x18, 0x28), ('OVERLAY', 0x1c, 0x2c)]:
                index = fields.index(name + ':') + 1
                texture_index = int(fields[index])
                r.write(w + texture_offset, 'I', textures[texture_index] if texture_index >= 0 else 0)
                r.write(w + uv_offset, 'f', f32(f32(float(fields[index+1])) * 8))
                r.write(w + uv_offset + 0x10, 'f', f32(f32(float(fields[index+2])) * 8))
            wall_flags = int(fields[fields.index('FLAGS:') + 1]) & 0xffffffff
            if wall_flags & 0x4000:
                wall_flags |= 0x8800
            r.write(w + 0x80, 'I', wall_flags)
            r.write(w + 0x5c, 'i', int(fields[fields.index('LIGHT:') + 1]))
            first, second = (s['vertices'][wall[key]] for key in ('V1', 'V2'))
            dx, dz = (f32(f32(b) - f32(a)) for a, b in zip(first, second))
            length = f32(math.sqrt(f32(dx * .5 * dx * .5 + dz * .5 * dz * .5)) * 2)
            r.write(w + 0x58, 'f', length)
            angle = r.call(0x4a4790, bits(dx), bits(dz), control=0x027f)
            r.write(w + 0x54, 'H', angle & 0x3fff)
            r.write(w + 0x9c, 'II', transformed + wall['V1'] * 8, transformed + wall['V2'] * 8)
        if r.call(0x4c8da0, a, control=0x027f) == 2:
            r.write(a + 0xcc, 'I', r.read(a + 0xcc, 'I')[0] | 0x40000000)
        r.call(0x4c8d00, a, control=0x027f)
    return Level(r=r, sectors=sectors, raw=raw, system=system, data=data, initial=initial,
                 handle=handle, buffer=buffer)


def draw(level_state, yaw, output, objects=None, difficulty='good', viewport_height=480, clear_slope_flags=False,
         position=(322.36, 2.5, 271.88), pitch=0, sector=410):
    r, sectors, raw, system, data = level_state.r, level_state.sectors, level_state.raw, level_state.system, level_state.data
    initial, handle, buffer = level_state.initial, level_state.handle, level_state.buffer
    width, height = 640, 480
    view = r.view(width, height, position=position, yaw=yaw, pitch=pitch)
    if viewport_height != height:
        if not 0 < viewport_height <= height:
            raise ValueError('Invalid viewport height')
        # 0042d380 default View Box14 selects (0,0,640,440). Projection
        # keeps the physical screen center (320,240), see004a61d0/0049e6b0.
        r.call(0x004a61d0, view, 0, 0, width, viewport_height, control=0x027f)
        r.call(0x0049e540, view, bits(position[0]), bits(position[2]), bits(position[1]), yaw, pitch, 0, control=0x027f)
        r.call(0x004af530, view, control=0x027f)
    pixels = buffer(bytes(width * height))
    r.write(view + 4, 'I', pixels)
    r.write(view + 0x48, 'I', sectors[sector]['address'])
    r.write(view + 0x11c, 'I', handle(buffer(pcx(archive_find(system, color_map(raw) + '.pcx'))[2][:8192])))
    depth_map = r.allocate(128)
    r.call(0x49e100, depth_map, control=0x027f)
    r.write(view + 0x120, 'I', handle(depth_map))
    for offset in (0x14c, 0x150, 0x154, 0x158, 0x15c):
        array = r.allocate(width * 2 * 141)
        r.write(view + offset, 'I', array)
        if offset in (0x150, 0x158):
            r.write(array, 'h' * width, *([viewport_height - 1] * width))
    r.write(view + 0x160, 'III', r.allocate(width * 30 * 12), r.allocate(width * 2), r.allocate(width))
    root = r.allocate(0x50)
    r.write(root + 0x30, 'I', view)
    r.write(root + 0x44, 'I', 1)
    r.write(0x5bcfa4, 'I', root)
    actor_addresses = {}
    if objects:
        metadata = json.loads(objects.read_text())
        assets = archive(data / 'OUTLAWS.LAB')
        assets.update(archive(data / 'OLOBJ.LAB'))
        assets.update(archive(data / 'OLGEO.LAB'))
        costumes = {}
        difficulty_mask = {'good': 0x10000000, 'bad': 0x20000000, 'ugly': 0x80000000}[difficulty]
        for definition in metadata['actors']:
            if definition['difficulty_flags'] & difficulty_mask == 0:
                continue
            filename = definition['animation'].upper()
            if filename not in costumes:
                costumes[filename] = r.load(assets[filename])
            costume = costumes[filename]
            # The instance fields are the recovered constructor00448e00 state.
            instance = r.allocate(0x5c)
            r.write(instance, 'II', instance, costume)
            r.write(instance + 0x0c, 'h', definition['angle_offset'])
            r.write(instance + 0x14, 'I', definition['choreography'])
            r.write(instance + 0x1c, 'II', definition['frame'], 1)
            actor = r.allocate(0xa0)
            sector = sectors[definition['sector']]['address']
            r.write(actor + 0x10, 'I', definition['flags'])
            r.write(actor + 0x20, 'I', r.read(sector + 0x44, 'I')[0])
            position = definition['position']
            if isinstance(position, dict):
                position = [position['x'], position['y'], position['z']]
            r.write(actor + 0x24, 'fff', *position)
            r.write(actor + 0x32, 'h', definition['yaw'])
            r.write(actor + 0x38, 'If', sector, definition['height'])
            r.write(actor + 0x54, 'I', 1)
            r.write(actor + 0x5c, 'IIff', costume, instance, definition['scale_x'], definition['scale_y'])
            r.write(actor + 0x78, 'I', definition['secondary_flags'])
            r.write(sector + 0x44, 'I', actor)
            actor_addresses[actor] = definition['name']
    r.call(0x4bbec0, view)
    r.call(0x49e4e0, view, control=0x027f)
    if clear_slope_flags:
        # Retain slope objects and prepared wall caches, as004c26a0's
        # CLEAR_BITS does. Renderer consumers must test current flags.
        for sector in sectors:
            address = sector['address']
            r.write(address + 0xc8, 'I', r.read(address + 0xc8, 'I')[0] & 0x3fffffff)
    visits = []

    def entered(cpu, address, size, _):
        stack = cpu.reg_read(UC_X86_REG_ESP)
        sector = r.read(stack + 8, 'I')[0]
        visits.append((sector - sectors[0]['address']) // 0xd0)

    def invalid(cpu, access, address, size, value, _):
        raise RuntimeError(f'Invalid reference access {address:08x}, EIP={cpu.reg_read(UC_X86_REG_EIP):08x}')

    hooks = [r.cpu.hook_add(UC_HOOK_CODE, entered, begin=0x49ed00, end=0x49ed00),
             r.cpu.hook_add(UC_HOOK_MEM_INVALID, invalid)]
    try:
        r.call(0x49e840, view)
    finally:
        for hook in hooks:
            r.cpu.hook_del(hook)
    frame = bytes(r.cpu.mem_read(pixels, width * height))
    if output is not None:
        output.parent.mkdir(parents=True, exist_ok=True)
        output.with_suffix('.bin').write_bytes(frame)
    result = {'sha256': hashlib.sha256(frame).hexdigest(), 'visits': visits,
              'seen_walls': [[i, j] for i, sector in enumerate(sectors)
                             for j, wall in enumerate(sector['walls'])
                             if r.read(wall['address'] + 0x84, 'I')[0] & 0x40000000],
              'projected': r.read(0x560968, 'I')[0], 'filtered': r.read(0x549998, 'I')[0],
              'initial_stops': initial, 'yaw': yaw, 'viewport_height': viewport_height,
              'clear_slope_flags': clear_slope_flags}
    if objects:
        count = r.read(0x005bcff8, 'I')[0]
        result['objects'] = [{'name': actor_addresses[r.read(0x005bd410 + 8 * i, 'I')[0]], 'culled': r.read(0x005bd414 + 8 * i, 'I')[0]} for i in range(count)]
    if output is None:
        result['pixels'] = frame
        return result
    output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result))
    return r, view, sectors


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--initial', action='store_true')
    parser.add_argument('--yaw', type=int, default=8035)
    parser.add_argument('--output', type=Path, default=Path('testdata/frame-reference.json'))
    parser.add_argument('--objects', type=Path, help='Actor state JSON independently obtained from original construction')
    parser.add_argument('--difficulty', choices=('good', 'bad', 'ugly'), default='good')
    parser.add_argument('--viewport-height', type=int, default=480)
    parser.add_argument('--clear-slope-flags', action='store_true')
    args = parser.parse_args()
    run(args.initial, args.yaw, args.output, args.objects, args.difficulty, args.viewport_height, args.clear_slope_flags)
