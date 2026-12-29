#!/usr/bin/env python3
"""Write and validate the official run routes.

Run from the repository root: python3 scripts/run_routes.py

The ten maps are the game's default CTF maps. Each keeps its .pms untouched and gets a
Run route and a Rope Run route under assets/data/routes/. A route runs from the alpha
spawn to the bravo flag and back to the alpha flag, with a central checkpoint where the
map has a suitable waypoint. Rope Run adds an elevated free-space checkpoint that asks
for the rope to climb; the two maps without editor waypoints use a clear-air point at
that height. Start and finish come from the map's own spawn points.
"""

import json
import struct
from pathlib import Path

MAPS = Path("assets/data/maps")
OUT = Path("assets/data/routes")

# x, y in map units. Start, checkpoint, bravo flag, finish.
ROUTES = {
    "ctf_Guardian": {
        "run": [(-636, 136), (11, 307), (708, 312), (-732, 320)],
        "rope": [(-636, 136), (46, -42), (708, 312), (-732, 320)],
    },
    "ctf_Rotten": {
        "run": [(509, 300), (28, 75), (-654, 59), (651, 61)],
        "rope": [(509, 300), (67, -258), (-654, 59), (651, 61)],
    },
    "ctf_IceBeam": {
        "run": [(-336, -80), (26, 129), (448, 96), (-448, 96)],
        "rope": [(-336, -80), (151, -48), (448, 96), (-448, 96)],
    },
    "ctf_Wretch": {
        "run": [(-756, -308), (27, -228), (650, -216), (-637, -220)],
        "rope": [(-756, -308), (171, -491), (650, -216), (-637, -220)],
    },
    "ctf_newLava": {
        "run": [(537, -194), (5, -56), (-711, 31), (707, 31)],
        "rope": [(537, -194), (7, -178), (-711, 31), (707, 31)],
    },
    "ctf_Mint": {
        "run": [(-908, -176), (824, 48), (-824, 48)],
        "rope": [(-908, -176), (0, -212), (824, 48), (-824, 48)],
    },
    "ctf_Pod": {
        "run": [(-804, -73), (11, 130), (880, 164), (-880, 164)],
        "rope": [(-804, -73), (189, -196), (880, 164), (-880, 164)],
    },
    "ctf_Spark": {
        "run": [(-793, -21), (765, 218), (-761, 218)],
        "rope": [(-793, -21), (27, -102), (765, 218), (-761, 218)],
    },
    "ctf_Campeche": {
        "run": [(-343, 294), (52, 474), (697, 342), (-703, 342)],
        "rope": [(-343, 294), (270, 123), (697, 342), (-703, 342)],
    },
    "ctf_Blade": {
        "run": [(-607, -308), (64, 2), (353, -80), (-351, -80)],
        "rope": [(-607, -308), (108, -394), (353, -80), (-351, -80)],
    },
}

RADIUS = 30
REVISION = 1
SOLID_TYPES = {0, 2, 4, 5, 6, 7, 8, 9, 18, 19, 20, 22, 23}


def parse_map(name):
    data = (MAPS / f"{name}.pms").read_bytes()
    off = 88
    count, = struct.unpack_from("<i", data, off)
    off += 4
    polygons = []
    for _ in range(count):
        base = off
        off += 121
        points = []
        for k in range(3):
            x, y, _, _, _, _, _ = struct.unpack_from("<4f4s2f", data, base + k * 28)
            points.append((x, y))
        polygons.append((points, data[base + 120]))
    # Sectors: two ints then (2*reach+1)^2 entries of a u16 count and that many indices.
    _, reach = struct.unpack_from("<ii", data, off)
    off += 8
    for _ in range((2 * reach + 1) ** 2):
        n, = struct.unpack_from("<H", data, off)
        off += 2 + 2 * n
    n, = struct.unpack_from("<i", data, off)
    off += 4 + n * 44
    n, = struct.unpack_from("<i", data, off)
    off += 4 + n * 55
    n, = struct.unpack_from("<i", data, off)
    off += 4 + n * 16
    n, = struct.unpack_from("<i", data, off)
    off += 4
    spawns = {}
    for _ in range(n):
        active, x, y, kind = struct.unpack_from("<?3xiii", data, off)
        off += 16
        if active:
            spawns.setdefault(kind, []).append((x, y))
    return polygons, spawns


def in_polygons(polygons, point):
    x, y = point
    for points, kind in polygons:
        if kind not in SOLID_TYPES:
            continue
        (x1, y1), (x2, y2), (x3, y3) = points
        den = (y2 - y3) * (x1 - x3) + (x3 - x2) * (y1 - y3)
        if abs(den) < 1e-9:
            continue
        a = ((y2 - y3) * (x - x3) + (x3 - x2) * (y - y3)) / den
        b = ((y3 - y1) * (x - x3) + (x1 - x3) * (y - y3)) / den
        c = 1 - a - b
        if a >= -0.001 and b >= -0.001 and c >= -0.001:
            return True
    return False


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    written = 0
    for name, modes in ROUTES.items():
        polygons, spawns = parse_map(name)
        for mode, points in modes.items():
            assert len(points) >= 2, (name, mode)
            for i, point in enumerate(points):
                if i > 0:
                    ax, ay = points[i - 1]
                    bx, by = point
                    assert (ax - bx) ** 2 + (ay - by) ** 2 >= RADIUS * RADIUS, (
                        f"{name} {mode}: points {i} and {i + 1} are too close",
                    )
                if 0 < i < len(points) - 1:
                    assert not in_polygons(polygons, point), (
                        f"{name} {mode}: checkpoint {i} is in solid geometry at {point}",
                    )
            route = {
                "format": 1,
                "map": name,
                "mode": mode,
                "revision": REVISION,
                "radius": RADIUS,
                "points": [{"x": x, "y": y} for x, y in points],
            }
            path = OUT / f"{name}.{mode}.json"
            path.write_text(json.dumps(route, indent=2) + "\n")
            written += 1
    print(f"wrote {written} routes for {len(ROUTES)} maps")


if __name__ == "__main__":
    main()
