#!/usr/bin/env python3
"""Pick bench spots from find_spots.py results and write bench/spots.json.

Per level: the player start's deepest direction, then the views that show
the most rooms, at least --spacing units apart so they are different places.
"""
import argparse
import json
import math
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidates', type=Path, default=Path('testdata/golden/render/candidates'))
    parser.add_argument('--output', type=Path, default=Path('bench/spots.json'))
    parser.add_argument('--deep', type=int, default=3, help='Deep views per level besides the start')
    parser.add_argument('--spacing', type=float, default=64.0)
    parser.add_argument('--skip', default='gallery,shoot,indy', help='Levels to leave out (small side levels)')
    args = parser.parse_args()
    spots = []
    for path in sorted(args.candidates.glob('*.json')):
        found = json.loads(path.read_text())
        tries = found['tries']
        level = found['level']
        if level in args.skip.split(','):
            continue
        picked = []
        starts = [t for t in tries if t['kind'] == 'start']
        if starts:
            picked.append(('start', starts[0]))
        for candidate in tries:
            if len(picked) >= args.deep + (1 if starts else 0):
                break
            if candidate['kind'] != 'room':
                continue
            if all(math.dist((candidate['x'], candidate['z']), (p['x'], p['z'])) >= args.spacing for _, p in picked):
                picked.append((f'deep-{len(picked) + (0 if starts else 1)}', candidate))
        for label, t in picked:
            spots.append({'name': f'{level}-{label}', 'level': level, 'disc': t['disc'],
                          'x': t['x'], 'y': t['y'], 'z': t['z'], 'yaw': t['yaw'], 'pitch': t['pitch'],
                          'sector': t['sector'], 'rooms_seen': t['sectors_seen'], 'room_visits': t['sector_visits'],
                          'depth': t['depth']})
    args.output.write_text(json.dumps({'spots': spots}, indent=2) + '\n')
    print(f'{len(spots)} spots from {len(list(args.candidates.glob("*.json")))} levels')


if __name__ == '__main__':
    main()
