# SSF3 Ash-centre playfield

`ctf_Ash.polywonks` is the centre-of-Ash map supplied by the user (made with
[polywonks](https://github.com/urraka/polywonks)); `ash_center.png` is that map
rendered to a 1600x1200 playfield with its own polygons (riverbed texture and
vertex colours), sky and scenery from the classic assets.

`ash_center.png` is framed so the map's ground sits at about 79% of the height,
matching the SSF3 fighter floor (`SSF3_GROUND_Y` 380 of 480); the stage uses it
full-screen at the current fighter scale instead of the old minimap backdrop.

Regenerate from the repository root with:

```sh
python3 scripts/render_ssf3_ash.py assets/data/ssf3/ctf_Ash.polywonks assets/data/ssf3/ash_center.png
```

Requires Python 3 with Pillow and NumPy. The map is Ash by chakapoko maker.
