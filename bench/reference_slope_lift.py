#!/usr/bin/env python3
"""Run the original slope elevator step (0045ba80) on Shadow Gulch's tilting
lifts and record the slopes after each step.

The level is built with the original scene setup (reference_scene.py). Each
case makes a minimal elevator record (kind, primary sector, slave list, value)
and calls the step with a fixed list of deltas. Network notes are skipped by
leaving the game type at 0. Output goes to ignored testdata/.
"""

import argparse
import hashlib
import json
import struct
from pathlib import Path

from reference_renderer import Reference, bits
from reference_scene import archive_find, read_level, reference_scene

STEP = 0x0045ba80
GAME_TYPE = 0x005bb84c
LIST_HOST = 0x00508f84
LIST_END = 0xfffffff8

# Whole and part turns, both ways, plus one that wraps past a full turn.
DELTAS = [-318.0, -319.0, -321.0, -1.0, 2.75, -0.5, 0.25, 400.25, 16000.0, -16383.5]

CASES = [
    ("ceiling", 0xc, "BOOMCEILING1", ["BOOMCEILING2"]),
    ("floor", 0xb, "BOOMFLOOR", []),
    # A floor lift on sectors that only have ceiling slopes turns nothing.
    ("floor-on-ceiling", 0xb, "BOOMCEILING1", ["BOOMCEILING2"]),
]


def slope_words(reference, sector, offset):
    address = reference.read(sector["address"] + offset, "I")[0]
    return None if address == 0 else [reference.read(address + 8, "h")[0], *reference.read(address + 0xc, "19I")]


def state(reference, sectors, indices):
    return [{"sector": i,
             "floor": slope_words(reference, sectors[i], 0x90),
             "ceiling": slope_words(reference, sectors[i], 0x8c),
             "runtime": reference.read(sectors[i]["address"] + 0xcc, "I")[0]} for i in indices]


def run_case(reference, sectors, kind, primary, slaves):
    by_name = {s["name"].upper(): i for i, s in enumerate(sectors) if s["name"]}
    primary_index = by_name[primary]
    slave_indices = [by_name[name] for name in slaves]

    # List: self pointer, head node at [2], cursor at [4]/[5], lock at [6].
    # Each node is (next, unused, sector); the last points at LIST_END.
    nodes = [reference.allocate(16) for _ in slave_indices]
    for node, following, index in zip(nodes, nodes[1:] + [LIST_END], slave_indices):
        reference.write(node, "III", following, 0, sectors[index]["address"])
    listing = reference.allocate(0x20)
    reference.write(listing, "8I", listing, 0, nodes[0] if nodes else LIST_END, 0, 0, 0, 0, 0)

    elevator = reference.allocate(0x40)
    reference.write(elevator + 4, "I", kind)
    reference.write(elevator + 0xc, "I", sectors[primary_index]["address"])
    reference.write(elevator + 0x28, "I", listing)
    reference.write(elevator + 0x34, "I", elevator + 0x38)
    slope = sectors[primary_index]["address"] + (0x90 if kind == 0xb else 0x8c)
    slope_address = reference.read(slope, "I")[0]
    start = reference.read(slope_address + 8, "h")[0] if slope_address else 0
    reference.write(elevator + 0x38, "f", float(start))

    indices = [primary_index, *slave_indices]
    for i in indices:
        reference.write(sectors[i]["address"] + 0xcc, "I", 0)

    samples = []
    for delta in DELTAS:
        reference.call(STEP, elevator, bits(delta), control=0x027f)
        samples.append({"delta_bits": bits(delta),
                        "value_bits": reference.read(elevator + 0x38, "I")[0],
                        "state": state(reference, sectors, indices)})
    return {"kind": kind, "primary": primary_index, "slaves": slave_indices,
            "start_bits": bits(float(start)), "samples": samples}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("inputs/OUTLAWS_CD2/OUTLAWS"))
    parser.add_argument("--executable", type=Path, default=Path("inputs/OUTLAWS_CD1/OUTLAWS/OLWIN.EXE"))
    parser.add_argument("--output", type=Path, default=Path("testdata/slope-lift-reference.json"))
    args = parser.parse_args()
    archive = (args.data / "OLGEO.LAB").read_bytes()
    executable = args.executable.read_bytes()
    reference = Reference(args.executable)
    reference.write(GAME_TYPE, "I", 0)
    reference.write(LIST_HOST, "I", reference.allocate(128))

    cases = []
    for name, kind, primary, slaves in CASES:
        sectors = read_level(archive_find(archive, "shgulch.lvt"))
        reference_scene(reference, sectors)
        case = run_case(reference, sectors, kind, primary, slaves)
        case["name"] = name
        cases.append(case)

    results = json.dumps(cases, sort_keys=True).encode()
    output = {"executable_sha256": hashlib.sha256(executable).hexdigest(),
              "results_sha256": hashlib.sha256(results).hexdigest(),
              "cases": cases}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(output, indent=1) + "\n")
    print("Results SHA256", output["results_sha256"])
    for case in cases:
        last = case["samples"][-1]["state"][0]
        print(case["name"], "sectors", [case["primary"], *case["slaves"]],
              "last angles", last["floor"] and last["floor"][0], last["ceiling"] and last["ceiling"][0])


if __name__ == "__main__":
    main()
