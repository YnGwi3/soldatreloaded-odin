#!/usr/bin/env python3
"""Generate the SSF3 kick leg animation (ssf3_kick.poa).

SSF3 keeps Soldat's own punch and melee body animations for light/heavy and the old
special poses; only the foot kick needed its own legs animation. This script builds a
small, bounded leg kick from the standing skeleton (stoi.poa; parsed pose space has x to
the right and y negative upwards): the front leg cocks, the
foot snaps forward at shin height (around x=11, matching the 82-unit kick reach at the
gostek scale), holds, then retracts. The back leg stays planted and every point remains
inside the gostek's normal envelope.

Run from the repository root:  python3 scripts/ssf3_poa.py
"""
from pathlib import Path

ANIMS = Path("assets/data/anims")


def parse(path):
    lines = [l.strip() for l in Path(path).read_text().splitlines() if l.strip()]
    frames, cur, i = [], {}, 0
    while i < len(lines):
        t = lines[i]
        if t == "NEXTFRAME":
            frames.append(cur)
            cur = {}
            i += 1
            continue
        if t == "ENDFILE":
            break
        try:
            p = int(t)
        except ValueError:
            i += 1
            continue
        x, z = float(lines[i + 1]), float(lines[i + 3])
        cur[p] = (-3 * x / 1.1, -3 * z)  # parsed space: x right, y down
        i += 4
    if cur:
        frames.append(cur)
    return frames


def write(name, frames):
    out = []
    for frame in frames:
        for p in range(1, 21):
            x, y = frame.get(p, (0.0, 0.0))
            out += [str(p), f"{-x * 1.1 / 3:.8g}", "0", f"{-y / 3:.8g}"]
        out.append("NEXTFRAME")
    out.append("ENDFILE")
    (ANIMS / name).write_text("\n".join(out) + "\n")
    print(f"{name}: {len(frames)} frames")


def lerp(a, b, t):
    return a + (b - a) * t


def blend(a, b, t):
    return {p: (lerp(a[p][0], b[p][0], t), lerp(a[p][1], b[p][1], t)) for p in range(1, 21)}


def main():
    base = parse(ANIMS / "stoi.poa")[0]
    stand = dict(base)  # P1/P17 back foot, P2/P18 front foot, P3/P4 knees, P5/P6 hips

    def leg(foot, knee, toe, hip=None, support=None):
        out = dict(stand)
        if hip is not None:
            out[6] = hip
        out[2], out[3], out[18] = foot, knee, toe
        if support is not None:
            out[4], out[1], out[17] = support
        return out

    # Parsed pose space has x to the right and y negative upwards (the same as stoi.poa).
    # cock: front knee up, foot tucked under it
    cock = leg((2.3, -2.6), (3.8, -5.2), (2.9, -3.1), hip=(1.3, -8.4))
    # kick: the leg extends forward at shin height, foot and toe leading
    kick = leg((10.6, -4.2), (6.9, -5.6), (12.3, -4.7), hip=(1.7, -8.5), support=((-1.7, -3.6), (-4.2, -0.1), (-1.8, -0.1)))
    over = leg((11.0, -4.6), (7.1, -5.9), (12.8, -5.1), hip=(1.8, -8.6), support=((-1.6, -3.6), (-4.2, -0.1), (-1.8, -0.1)))
    frames = [
        stand,
        blend(stand, cock, 0.6),
        blend(stand, cock, 0.9),
        cock,
        blend(cock, kick, 0.6),
        kick,
        over,
        over,
        kick,
        blend(kick, cock, 0.35),
        blend(kick, cock, 0.7),
        blend(cock, stand, 0.6),
        blend(cock, stand, 0.85),
        stand,
    ]
    write("ssf3_kick.poa", frames)


if __name__ == "__main__":
    main()
