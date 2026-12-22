#!/usr/bin/env python3
"""Search a level for camera spots with deep views, using the original renderer.

Tries the player start and the middle of the largest walkable rooms, at eye
height, in eight directions. Each try is scored by how many rooms the
original draws. Results go to testdata/golden/render/candidates/LEVEL.json.
"""
import argparse
import json
import math
import re
import time
from pathlib import Path

from reference_frame import prepare, draw
from reference_scene import archive_find

EYE = 5.5          # player height 6 minus head height 0.5
STANDING = 6.0
DIRECTIONS = 8
TURN = 16384


def wall_edges(sector):
    vertices = sector['vertices']
    return [(vertices[w['V1']], vertices[w['V2']]) for w in sector['walls']]


def area(sector):
    return abs(sum(a[0] * b[1] - b[0] * a[1] for a, b in wall_edges(sector))) / 2


def inside(sector, x, z):
    crossings = 0
    for (x1, z1), (x2, z2) in wall_edges(sector):
        if (z1 > z) != (z2 > z) and x < x1 + (z - z1) * (x2 - x1) / (z2 - z1):
            crossings += 1
    return crossings % 2 == 1


def middle(sector):
    edges = wall_edges(sector)
    x = sum(a[0] for a, _ in edges) / len(edges)
    z = sum(a[1] for a, _ in edges) / len(edges)
    return (x, z) if inside(sector, x, z) else None


def player_starts(geo, level, sectors):
    try:
        objects = archive_find(geo, level + '.obt').decode('latin1')
    except ValueError:
        return []
    by_id = {s['id']: i for i, s in enumerate(sectors)}
    starts = []
    for match in re.finditer(r'NAME:\s*PLAYER\s+ID:\s*\S+\s+SECTOR:\s*(\S+)\s+X:\s*(\S+)\s+Y:\s*(\S+)\s+Z:\s*(\S+)\s+PCH:\s*\S+\s+YAW:\s*(\S+)', objects):
        sector = by_id.get(int(match[1], 16))
        if sector is not None:
            starts.append((sector, float(match[2]), float(match[3]), float(match[4]), float(match[5])))
    return starts


def candidates(level_state, geo, level, rooms):
    sectors = level_state.sectors
    found = []
    for sector, x, y, z, degrees in player_starts(geo, level, sectors):
        found.append(('start', sector, x, y + EYE, z, round(degrees * TURN / 360) % TURN))
    walkable = [(area(s), i) for i, s in enumerate(sectors) if s['ceiling'] - s['floor'] >= STANDING + 1 and s['walls']]
    for _, i in sorted(walkable, reverse=True)[:rooms]:
        point = middle(sectors[i])
        if point is not None:
            found.append(('room', i, point[0], sectors[i]['floor'] + EYE, point[1], None))
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('level')
    parser.add_argument('--disc', type=int, default=1)
    parser.add_argument('--rooms', type=int, default=40, help='How many of the largest rooms to try')
    parser.add_argument('--output', type=Path, default=Path('testdata/golden/render/candidates'))
    args = parser.parse_args()
    data = Path(f'inputs/OUTLAWS_CD{args.disc}/OUTLAWS')
    geo = (data / 'OLGEO.LAB').read_bytes()
    try:
        level_state = prepare(True, level=args.level, disc=args.disc)
        starting_state = True
    except ValueError as error:
        print(f'{args.level}: starting positions not supported ({error}); searching the level as built')
        level_state = prepare(False, level=args.level, disc=args.disc)
        starting_state = False
    level_state.save()
    sectors = level_state.sectors
    results = []
    began = time.monotonic()
    for kind, sector, x, y, z, yaw in candidates(level_state, geo, args.level, args.rooms):
        yaws = [yaw] if yaw is not None else [d * TURN // DIRECTIONS for d in range(DIRECTIONS)]
        if kind == 'start':
            yaws = sorted({yaw} | {d * TURN // DIRECTIONS for d in range(DIRECTIONS)})
        for turn in yaws:
            level_state.restore()
            try:
                result = draw(level_state, turn, None, position=(x, y, z), sector=sector)
            except RuntimeError as error:
                print(f'{args.level} sector {sector} yaw {turn}: {error}')
                continue
            seen = set(result['visits'])
            depth = max(math.dist((x, z), middle(sectors[s]) or wall_edges(sectors[s])[0][0]) for s in seen)
            results.append({'kind': kind, 'level': args.level, 'disc': args.disc, 'sector': sector,
                            'x': round(x, 4), 'y': round(y, 4), 'z': round(z, 4), 'yaw': turn, 'pitch': 0,
                            'sector_visits': len(result['visits']), 'sectors_seen': len(seen),
                            'depth': round(depth, 1), 'sha256': result['sha256']})
    results.sort(key=lambda r: (r['sectors_seen'], r['sector_visits']), reverse=True)
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / (args.level + '.json')).write_text(json.dumps(
        {'level': args.level, 'disc': args.disc, 'starting_state': starting_state,
         'seconds': round(time.monotonic() - began), 'tries': results}, indent=2) + '\n')
    best = results[0] if results else None
    print(f'{args.level}: {len(results)} tries in {time.monotonic() - began:.0f} s; best {best and best["sectors_seen"]} rooms seen, depth {best and best["depth"]}')


if __name__ == '__main__':
    main()
