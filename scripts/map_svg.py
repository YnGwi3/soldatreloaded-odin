#!/usr/bin/env python3
"""Generate the website's static map SVGs and bounds from the .pms files.

Run from the repository root: python3 scripts/map_svg.py
Each ctf_*.pms becomes platform/internal/web/static/maps/<stem>.svg and bow bounds are
written to bounds.json for the heatmap overlay.
"""
import json
import struct
from pathlib import Path

MAPS = Path("assets/data/maps")
OUT = Path("platform/internal/web/static/maps")


def short_string(data, off, n):
    length = data[off]
    if length > n:
        length = 0
    text = data[off + 1:off + 1 + length].split(b"\0", 1)[0]
    return text.decode("utf-8", "replace"), off + 1 + n


def bgra_to_rgb(b, g, r, a):
    return r, g, b


def parse(path):
    data = path.read_bytes()
    off = 0
    off += 4  # version
    name, off = short_string(data, off, 38)
    texture, off = short_string(data, off, 24)
    sky_top = bgra_to_rgb(*data[off:off + 4]); off += 4
    sky_bottom = bgra_to_rgb(*data[off:off + 4]); off += 4
    off += 4  # jet_fuel
    off += 4  # grenade_packs, medikits, weather, steps
    off += 4  # random_id
    count, = struct.unpack_from("<i", data, off); off += 4
    polys = []
    for _ in range(count):
        base = off
        off += 121
        pts = []
        cols = []
        for k in range(3):
            x, y, z, rhw, color, u, v = struct.unpack_from("<4f4s2f", data, base + k * 28)
            b, g, r, a = color
            pts.append((x, y))
            cols.append((r, g, b))
        typ = data[base + 120]
        if typ == 3:
            continue
        if not all(abs(x) < 100000 and abs(y) < 100000 for x, y in pts):
            continue
        r = sum(c[0] for c in cols) // 3
        g = sum(c[1] for c in cols) // 3
        b = sum(c[2] for c in cols) // 3
        polys.append((pts, (r, g, b), typ))
    return name, texture, sky_top, sky_bottom, polys


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    bounds = {}
    for path in sorted(MAPS.glob("ctf_*.pms")):
        name, texture, sky_top, sky_bottom, polys = parse(path)
        if not polys:
            continue
        xs = [x for pts, _, _ in polys for x, y in pts]
        ys = [y for pts, _, _ in polys for x, y in pts]
        minx, maxx = min(xs), max(xs)
        miny, maxy = min(ys), max(ys)
        w, h = max(maxx - minx, 1), max(maxy - miny, 1)
        bounds[path.stem] = {
            "min_x": minx, "min_y": miny,
            "width": w, "height": h,
        }
        lines = [
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{minx:.2f} {miny:.2f} {w:.2f} {h:.2f}" preserveAspectRatio="xMidYMid meet">',
            '<defs><linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">',
            f'<stop offset="0" stop-color="rgb({sky_top[0]},{sky_top[1]},{sky_top[2]})"/>',
            f'<stop offset="1" stop-color="rgb({sky_bottom[0]},{sky_bottom[1]},{sky_bottom[2]})"/>',
            f'</linearGradient></defs><rect x="{minx:.2f}" y="{miny:.2f}" width="{w:.2f}" height="{h:.2f}" fill="url(#sky)"/>',
        ]
        for pts, (r, g, b), typ in polys:
            p = " ".join(f"{x:.2f},{y:.2f}" for x, y in pts)
            stroke = f"rgb({max(r-28,0)},{max(g-28,0)},{max(b-28,0)})"
            lines.append(f'<polygon points="{p}" fill="rgb({r},{g},{b})" stroke="{stroke}" stroke-width="1.5" stroke-linejoin="round"/>')
        lines.append('</svg>')
        (OUT / f"{path.stem}.svg").write_text("\n".join(lines))
    (OUT / "bounds.json").write_text(json.dumps(bounds, indent=2, sort_keys=True))
    print(f"generated {len(bounds)} maps")


if __name__ == "__main__":
    main()
