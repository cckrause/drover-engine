#!/usr/bin/env python3
"""Make golden snapshots: the original renderer's frames for every spot in a spot list.

Each spot gives a level, disc, eye position, sector, turn and look up/down.
Frames are written as paletted PNGs that keep the exact color numbers, plus
a manifest with each frame's SHA-256. Output stays in testdata/, never in git.
"""
import argparse
import json
import re
import sys
import struct
import zlib
from pathlib import Path

from reference_frame import run
from reference_scene import archive_find
from reference_walls import pcx

WIDTH, HEIGHT = 640, 480


def pcx_palette(data):
    if len(data) < 769 or data[-769] != 12:
        raise ValueError('PCX file has no 256-color palette')
    return data[-768:]


def write_png(path, pixels, palette):
    def chunk(kind, body):
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body))

    rows = b''.join(b'\0' + pixels[y * WIDTH:(y + 1) * WIDTH] for y in range(HEIGHT))
    path.write_bytes(b'\x89PNG\r\n\x1a\n' +
                     chunk(b'IHDR', struct.pack('>IIBBBBB', WIDTH, HEIGHT, 8, 3, 0, 0, 0)) +
                     chunk(b'PLTE', palette) +
                     chunk(b'IDAT', zlib.compress(rows, 9)) +
                     chunk(b'IEND', b''))


def level_palette(data, level):
    raw = archive_find((data / 'OLGEO.LAB').read_bytes(), level + '.lvt').decode('ascii')
    match = re.search(r'^\s*PALETTE:\s*(\S+)', raw, re.M)
    if match is None:
        raise ValueError(f'{level} has no PALETTE entry')
    return pcx_palette(archive_find((data / 'OUTLAWS.LAB').read_bytes(), match[1] + '.pcx'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--spots', type=Path, default=Path('bench/spots.json'))
    parser.add_argument('--output', type=Path, default=Path('testdata/golden/render'))
    parser.add_argument('--only', help='Make only the spot with this name')
    args = parser.parse_args()
    spots = json.loads(args.spots.read_text())['spots']
    args.output.mkdir(parents=True, exist_ok=True)
    manifest_path = args.output / 'manifest.json'
    manifest = json.loads(manifest_path.read_text()) if manifest_path.exists() else {}
    for spot in spots:
        if args.only and spot['name'] != args.only:
            continue
        name, level, disc = spot['name'], spot['level'], spot['disc']
        scratch = args.output / 'raw' / (name + '.json')
        # Levels whose starting lift positions the script cannot set yet are
        # drawn as built; the manifest records which, so drover matches it.
        starting_state = True
        for attempt in (True, False):
            try:
                run(attempt, spot['yaw'], scratch, level=level, disc=disc,
                    position=(spot['x'], spot['y'], spot['z']), pitch=spot['pitch'], sector=spot['sector'])
                starting_state = attempt
                break
            except ValueError as error:
                if not attempt:
                    raise
                print(f'{name}: {error}; drawing the level as built')
        result = json.loads(scratch.read_text())
        pixels = scratch.with_suffix('.bin').read_bytes()
        palette = level_palette(Path(f'inputs/OUTLAWS_CD{disc}/OUTLAWS'), level)
        write_png(args.output / (name + '.png'), pixels, palette)
        manifest[name] = {'sha256': result['sha256'], 'sector_visits': len(result['visits']),
                          'sectors_seen': len(set(result['visits'])), 'starting_state': starting_state,
                          'spot': spot}
        print(f"{name}: {result['sha256'][:16]}  {len(result['visits'])} visits")
        sys.stdout.flush()
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')


if __name__ == '__main__':
    main()
