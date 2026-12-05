#!/usr/bin/env python3
"""Execute original OLWIN scene preparation against the shipped Hideout text.

Uses reference_renderer.Reference's isolated x86 emulator. Results contain
derived original-asset data and must remain in ignored testdata/.
"""

import argparse
import hashlib
import json
import re
import struct
from pathlib import Path

from reference_renderer import Reference, bits


def archive_find(data, wanted):
    count = struct.unpack_from("<I", data, 8)[0]
    strings = 16 + count * 16
    for i in range(count):
        name, offset, size, _ = struct.unpack_from("<4I", data, 16 + i * 16)
        name = data[strings + name:data.index(0, strings + name)].decode("ascii")
        if name.lower() == wanted.lower():
            return data[offset:offset + size]
    raise ValueError(wanted)


def read_level(data):
    result = []
    for block in re.split(r"^SECTOR ", data.decode("ascii"), flags=re.M)[1:]:
        def values(key):
            match = re.search(r"^\s*" + key + r"\s+([^\r\n]+)", block, re.M)
            return match[1].split() if match else None

        floor = float(values("FLOOR Y")[0])
        ceiling = float(values("CEILING Y")[0])
        vertices = [tuple(map(float, m)) for m in re.findall(r"^\s*X:\s*(\S+)\s+Z:\s*(\S+)", block, re.M)]
        walls = []
        for wall in re.findall(r"^\s*WALL:([^\r\n]+)", block, re.M):
            raw = wall.split()
            walls.append({key: int(raw[raw.index(key + ":") + 1]) for key in ("V1", "V2", "ADJOIN", "MIRROR", "DADJOIN", "DMIRROR")})
        result.append({"floor": floor, "ceiling": ceiling, "name": (values("NAME") or [""])[0],
                       "ambient": int(values("AMBIENT")[0]), "flags": int(values("FLAGS")[0]) & 0xffffffff,
                       "vertices": vertices, "walls": walls,
                       "floor_slope": values("SLOPEDFLOOR"), "ceiling_slope": values("SLOPEDCEILING")})
    return result


def reference_scene(reference, sectors, prepare=True):
    # Wall setup reports odd wall shapes through the host's message printer.
    # The game installs 00405e00 there; with message flags clear it returns
    # without printing.
    host = reference.allocate(0x80)
    reference.write(host + 0x10, "I", 0x405e00)
    reference.write(0x5b2bd4, "I", host)
    reference.write(0x5bc314, "I", 0)
    base = reference.allocate(len(sectors) * 0xd0)
    for i, sector in enumerate(sectors):
        address = base + i * 0xd0
        sector["address"] = address
        sector["vertex_address"] = reference.allocate(len(sector["vertices"]) * 8)
        sector["wall_address"] = reference.allocate(len(sector["walls"]) * 0xa8)
        reference.write(address, "I", (address & 0xffff) + 0x20000)
        reference.write(address + 0x1c, "I", sector["vertex_address"])
        reference.write(address + 0x18, "i", sector["ambient"])
        reference.write(address + 0x84, "ff", sector["ceiling"], sector["floor"])
        reference.write(address + 0xa4, "I", len(sector["vertices"]))
        reference.write(address + 0xac, "II", len(sector["walls"]), sector["wall_address"])
        reference.write(address + 0xc8, "I", sector["flags"])
        for j, vertex in enumerate(sector["vertices"]):
            reference.write(sector["vertex_address"] + j * 8, "ff", *vertex)
    for sector in sectors:
        for j, wall in enumerate(sector["walls"]):
            address = sector["wall_address"] + j * 0xa8
            wall["address"] = address
            reference.write(address, "I", (address & 0xffff) + 0x30000)
            reference.write(address + 0x14, "I", 1)  # loaded middle texture is non-null
            reference.write(address + 0x74, "III", sector["vertex_address"] + wall["V1"] * 8,
                            sector["vertex_address"] + wall["V2"] * 8, sector["address"])
            for key, mirror, offset in (("ADJOIN", "MIRROR", 0x60), ("DADJOIN", "DMIRROR", 0x68)):
                if wall[key] != -1:
                    other = sectors[wall[key]]
                    reference.write(address + offset, "II", other["address"], other["wall_address"] + wall[mirror] * 0xa8)
    if not prepare:
        return
    slopes = []
    for i, sector in enumerate(sectors):
        for kind, offset in (("floor", 0x90), ("ceiling", 0x8c)):
            definition = sector[kind + "_slope"]
            if definition is None:
                continue
            hinge_sector, hinge_wall, angle = int(definition[0]), int(definition[1]), int(float(definition[2]))
            if hinge_sector >= len(sectors) or hinge_wall >= len(sectors[hinge_sector]["walls"]):
                # A hinge outside the level drops the slope and its sector flag.
                flag = 0x40000000 if kind == "floor" else 0x80000000
                sector["flags"] &= ~flag
                reference.write(sector["address"] + 0xc8, "I", sector["flags"])
                continue
            address = reference.allocate(0x58)
            reference.write(address, "IIh", sectors[hinge_sector]["walls"][hinge_wall]["address"], sector["address"], angle)
            reference.write(sector["address"] + offset, "I", address)
            reference.call(0x004a2580, address, bits(sector[kind]), control=0x027f)
            reference.call(0x004a2660, address, control=0x027f)
            reference.call(0x004a25c0, address, sector["address"], control=0x027f)
            slopes.append({"sector": i, "kind": kind, "bits": list(reference.read(address + 0xc, "19I"))})
    walls = []
    for i, sector in enumerate(sectors):
        for j, wall in enumerate(sector["walls"]):
            address = wall["address"]
            reference.call(0x004cefb0, address, control=0x027f)
            reference.call(0x004cf8d0, address, control=0x027f)
            walls.append({"sector": i, "wall": j, "render_flags": reference.read(address + 0x70, "I")[0],
                          "heights": list(reference.read(address + 0x40, "3I"))})
    slope_bytes = b"".join(struct.pack("<19I", *s["bits"]) for s in slopes)
    wall_bytes = b"".join(struct.pack("<4I", w["render_flags"], *w["heights"]) for w in walls)
    return {"slopes": slopes, "walls": walls, "slope_sha256": hashlib.sha256(slope_bytes).hexdigest(),
            "wall_sha256": hashlib.sha256(wall_bytes).hexdigest()}


def reference_initial_stops(reference, sectors, inf):
    """Call original 0045b970/0045b6f0 for independently parsed first stops."""
    by_name = {s["name"].upper(): s for s in sectors if s["name"]}
    reference.write(0x00508f84, "I", reference.allocate(128))
    changed = []
    for item in re.split(r"^ITEM:", inf.decode("ascii"), flags=re.M)[1:]:
        name = re.search(r"NAME:\s*(\S+)", item)[1].upper()
        for block in re.split(r"CLASS:", item)[1:]:
            match = re.match(r"\s*ELEVATOR\s+(\S+)", block)
            if match is None:
                continue
            kind = match[1].upper()
            if kind in ("VELOCITY_X", "VELOCITY_Y", "VELOCITY_Z"):
                continue  # wind only sets a room's push speed; nothing drawn changes
            sector = by_name[name]
            address = sector["address"]
            start = re.search(r"START:\s*(\d+)", block)
            start = int(start[1]) if start else 0
            stops = [float(s) for s in re.findall(r"STOP:\s*([-\d.]+)", block)]
            if kind == "EXPLODE":
                stops = [reference.read(address + 0x88, "f")[0], reference.read(address + 0x84, "f")[0]] + stops
            if not stops:
                continue
            if kind in ("MOVE_CEILING", "EXPLODE"):
                current = reference.read(address + 0x84, "f")[0]
                callback, type_code = 0x0045b970, 0
            elif kind == "CHANGE_LIGHT":
                current = reference.read(address + 0x18, "i")[0]
                callback, type_code = 0x0045b6f0, 8
            else:
                if stops[start] != 0:
                    raise ValueError(f'Starting position of {kind} in {name} is not supported yet')
                continue
            target = struct.unpack("<f", struct.pack("<f", stops[start]))[0]
            if target == current:
                continue
            elevator = reference.allocate(0x60)
            reference.write(elevator, "II", elevator, type_code)
            reference.write(elevator + 0xc, "I", address)
            reference.write(elevator + 0x34, "If", address + 0x84, current)
            slaves = re.findall(r"SLAVE:\s*(\S+)", block)
            if slaves:
                header = reference.allocate(28)
                nodes = reference.allocate(len(slaves) * 16)
                reference.write(header, "7I", header, 8, nodes, nodes + (len(slaves) - 1) * 16, 0, 0, 0)
                for i, slave in enumerate(slaves):
                    reference.write(nodes + i * 16, "4I", nodes + (i + 1) * 16 if i + 1 < len(slaves) else 0xfffffff8,
                                    0, by_name[slave]["address"], 0)
                reference.write(elevator + 0x28, "I", header)
            reference.call(callback, elevator, bits(target - current), control=0x027f)
            changed.append({"name": name, "kind": kind, "before": current, "after": target, "slaves": slaves})
    data = b"".join(bytes(reference.cpu.mem_read(s["address"] + 0x84, 8)) +
                    bytes(reference.cpu.mem_read(s["address"] + 0x18, 4)) for s in sectors)
    return {"changes": changed, "sector_sha256": hashlib.sha256(data).hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("inputs/OUTLAWS_CD1/OUTLAWS"))
    parser.add_argument("--output", type=Path, default=Path("testdata/scene-reference.json"))
    args = parser.parse_args()
    archive = (args.data / "OLGEO.LAB").read_bytes()
    level = read_level(archive_find(archive, "hideout.lvt"))
    reference = Reference(args.data / "OLWIN.EXE")
    result = reference_scene(reference, level)
    result["initial_stops"] = reference_initial_stops(reference, level, archive_find(archive, "hideout.inf"))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    print(f"Original x86: {len(result['slopes'])} slopes, {len(result['walls'])} walls")
    print("Slope SHA256", result["slope_sha256"])
    print("Wall SHA256", result["wall_sha256"])
    print("Initial stops", result["initial_stops"])


if __name__ == "__main__":
    main()
