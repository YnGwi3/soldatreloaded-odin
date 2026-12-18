#!/usr/bin/env python3
"""Prepare the SSF3 special/power VFX sheets from the Brackeys VFX bundle.

Source: the CC0 Brackeys VFX bundle the user placed in ../sparks/brackeys_vfx_bundle.zip
(unzipped in ../sparks/extracted). Only the pre-drawn sprites used by SSF3 are converted:
each source sheet is cut into its grid cells, downscaled to a small game-sized cell and
saved as a transparent PNG sheet under assets/data/ssf3/sparks. Two palette variants are
made for the blue fireball and the green electric ring.

Run from the repository root:  python3 scripts/ssf3_sparks.py
"""
from pathlib import Path

from PIL import Image

SRC = Path("../sparks/extracted")
OUT = Path("assets/data/ssf3/sparks")

# name: (source file, columns, rows, frames to keep, output cell px)
SHEETS = {
    "fire_point":         ("fire_point_6x5.png", 6, 5, 30, 64),
    "wavy_blue":          ("wavy_blue_6x5.png", 6, 5, 30, 64),
    "electric_ring":      ("electric_ring_6x5.png", 6, 5, 30, 96),
    "big_hit":            ("big_hit_6x5.png", 6, 5, 12, 96),
    "blood_impact":       ("blood_impact_6x5.png", 6, 5, 30, 48),
}


def extract(src, cols, rows, frames, cell):
    im = Image.open(SRC / src).convert("RGBA")
    sw, sh = im.size
    cw, ch = sw / cols, sh / rows
    out = Image.new("RGBA", (cols * cell, ((frames + cols - 1) // cols) * cell), (0, 0, 0, 0))
    for i in range(frames):
        col, row = i % cols, i // cols
        box = (round(col * cw), round(row * ch), round((col + 1) * cw), round((row + 1) * ch))
        frame = im.crop(box).resize((cell, cell), Image.LANCZOS)
        out.paste(frame, (col * cell, row * cell), frame)
    return out


def recolor(im, fn):
    px = im.load()
    for y in range(im.height):
        for x in range(im.width):
            r, g, b, a = px[x, y]
            if a:
                px[x, y] = (*fn(r, g, b), a)
    return im


def blue_fire(r, g, b):
    # orange/yellow fire -> cyan/blue, keeping the white-hot cores white
    return (b, g, r)


def green_ring(r, g, b):
    # blue electric ring -> Blanka's green: swap red and blue then lift green slightly
    rr, gg, bb = b, max(g, b // 2), r
    return (rr, gg, bb)


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for name, (src, cols, rows, frames, cell) in SHEETS.items():
        im = extract(src, cols, rows, frames, cell)
        im.save(OUT / f"{name}.png", optimize=True)
        print(f"{name}.png: {cols}x{rows}, {frames} frames, {cell}px cell")
        if name == "fire_point":
            recolor(im.copy(), blue_fire).save(OUT / "fire_blue.png", optimize=True)
            print("fire_blue.png: blue palette variant")
        if name == "electric_ring":
            recolor(im.copy(), green_ring).save(OUT / "electric_green.png", optimize=True)
            print("electric_green.png: green palette variant")
    (OUT / "LICENSE.txt").write_text(
        "SSF3 special/power VFX sheets derived from the Brackeys VFX Bundle (CC0).\n"
        "Source: brackeys_vfx_bundle/predrawn: fire_point, wavy_blue, electric_ring,\n"
        "big_hit and blood_impact; cells downscaled for the game.\n"
        "CREDIT: pre-drawn spritesheets by CodeManu (https://codemanu.itch.io/vfx-free-pack),\n"
        "via Brackeys VFX Bundle. CC0.\n"
    )


if __name__ == "__main__":
    main()
