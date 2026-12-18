#!/usr/bin/env python3
"""Render the attached centre-of-Ash polywonks map to the SSF3 playfield image.
Uses the map's own polygons (riverbed texture + vertex colours), sky and scenery.
Run from the repo root: python3 build/render_ssf3_ash.py <input.polywonks> <out.png>
"""
import sys, os, math, xml.etree.ElementTree as ET
import numpy as np
from PIL import Image

src = sys.argv[1] if len(sys.argv) > 1 else 'build/ctf_Ash.polywonks'
out = sys.argv[2] if len(sys.argv) > 2 else 'assets/data/ssf3/ash_center.png'
root = ET.parse(src).getroot()
classic = 'assets/mods/classic'
res = {}
for e in root.iter():
    if e.tag in ('image', 'texture'):
        res[e.attrib['id']] = e.attrib
def asset_path(rid):
    r = res[rid]
    stem = r['export-name'].rsplit('.', 1)[0]
    dirs = ['scenery-gfx', 'textures'] if r['export-name'].lower().endswith(('.bmp', '.png')) and rid.startswith('image') else ['textures', 'scenery-gfx']
    for d in dirs:
        for ext in ('.png', '.bmp', '.PNG'):
            p = os.path.join(classic, d, stem + ext)
            if os.path.exists(p): return p
    return None

# Bounds from all vertices.
xs=[]; ys=[]
for v in root.iter('vertex'):
    xs.append(float(v.attrib['x'])); ys.append(float(v.attrib['y']))
x0, x1 = min(xs) - 10, max(xs) + 10
y0, y1 = min(ys) - 10, max(ys) + 10
S = 4.0  # pixels per map unit
W, H = int(round((x1 - x0) * S)), int(round((y1 - y0) * S))
def sx(x): return (x - x0) * S
def sy(y): return (y - y0) * S

def hexrgb(s):
    s=s.lstrip('#'); return tuple(int(s[i:i+2], 16) for i in (0,2,4)) if len(s)>=6 else (0,0,0)
top = np.array(hexrgb(root.attrib.get('color-top', '#c5b158')), dtype=np.float32)
bot = np.array(hexrgb(root.attrib.get('color-bottom', '#070914')), dtype=np.float32)
grad = np.linspace(0, 1, H, dtype=np.float32)[:, None, None]
arr = (top[None, None, :] * (1 - grad) + bot[None, None, :] * grad).repeat(W, axis=1)
arr = np.concatenate([arr, np.full((H, W, 1), 255, np.float32)], axis=2).astype(np.uint8)
img = Image.fromarray(arr, 'RGBA')
tex_cache = {}
def load_img(path):
    if path not in tex_cache: tex_cache[path] = Image.open(path).convert('RGBA')
    return tex_cache[path]

def draw_tri(tri):
    vs = list(tri.findall('vertex'))
    if len(vs) != 3: return
    pts=[]; uvs=[]; cols=[]
    for v in vs:
        pts.append((float(v.attrib['x']), float(v.attrib['y'])))
        uvs.append((float(v.attrib.get('u', 0)), float(v.attrib.get('v', 0))))
        cols.append(hexrgb(v.attrib.get('color', '#ffffff')))
    texid = tri.attrib.get('texture')
    if not texid or texid not in res: return
    tp = asset_path(texid)
    if not tp: return
    tex = load_img(tp)
    tw, th = tex.size
    # texture coordinates in repeats: u = x / original_width (512 for riverbed? width attr 128?)
    # polywonks attr width is one tile size in map units; sample with wrapping.
    tile_w = float(res[texid].get('width') or tw)
    tile_h = float(res[texid].get('height') or th)
    # Vertex uv are already x/width, y/height in repeats; map to pixel via texture size.
    p0, p1, p2 = pts
    uv0, uv1, uv2 = uvs
    # destination triangle bounds in image coords
    xs_ = [sx(p[0]) for p in pts]; ys_ = [sy(p[1]) for p in pts]
    minx, maxx = max(0, int(math.floor(min(xs_)))), min(W, int(math.ceil(max(xs_))) + 1)
    miny, maxy = max(0, int(math.floor(min(ys_)))), min(H, int(math.ceil(max(ys_))) + 1)
    if minx >= maxx or miny >= maxy: return
    yy, xx = np.mgrid[miny:maxy, minx:maxx]
    # barycentric coordinates
    d = (p1[1]-p2[1])*(p0[0]-p2[0]) + (p2[0]-p1[0])*(p0[1]-p2[1])
    if abs(d) < 1e-9: return
    px = (xx + 0.5) / S + x0; py = (yy + 0.5) / S + y0
    a = ((p1[1]-p2[1])*(px-p2[0]) + (p2[0]-p1[0])*(py-p2[1])) / d
    b = ((p2[1]-p0[1])*(px-p2[0]) + (p0[0]-p2[0])*(py-p2[1])) / d
    c = 1 - a - b
    eps = -1e-4
    mask = (a >= eps) & (b >= eps) & (c >= eps)
    if not mask.any(): return
    u = a*uv0[0] + b*uv1[0] + c*uv2[0]
    v = a*uv0[1] + b*uv1[1] + c*uv2[1]
    # uv repeats -> texture pixels (wrap)
    tx = np.mod(u * tw, tw).astype(np.int32) % tw
    ty = np.mod(v * th, th).astype(np.int32) % th
    srcpix = np.asarray(tex, dtype=np.float32)[ty, tx]
    # vertex colour modulation (per barycentric)
    col = np.zeros((maxy-miny, maxx-minx, 3), np.float32)
    for k, cc in enumerate(cols):
        w = (a,b,c)[k][..., None]
        col += w * np.array(cc, np.float32)
    col = np.clip(col, 0, 255)
    rgb = np.clip(srcpix[..., :3] * (col / 255.0), 0, 255)
    alpha = srcpix[..., 3:4]
    alpha = np.where(mask[..., None], alpha, 0)
    # alpha composite over existing region
    region = np.asarray(img.crop((minx, miny, maxx, maxy)), dtype=np.float32)
    a_ = alpha / 255.0
    out_rgb = rgb * a_ + region[..., :3] * (1 - a_)
    img.paste(Image.fromarray(np.concatenate([out_rgb, region[..., 3:4]], axis=2).astype(np.uint8), 'RGBA'), (minx, miny))

for layer in root.findall('layer'):
    typ = layer.attrib.get('type')
    if typ in ('polygons-front', 'polygons-back'):
        for tri in layer.findall('triangle'):
            draw_tri(tri)
    elif typ in ('scenery-middle', 'scenery-front', 'scenery-back'):
        for sc in layer.findall('scenery'):
            rid = sc.attrib.get('image')
            if not rid or rid not in res: continue
            p = asset_path(rid)
            if not p: continue
            im = load_img(p)
            w = float(sc.attrib.get('width') or im.width); h = float(sc.attrib.get('height') or im.height)
            x = float(sc.attrib['x']); y = float(sc.attrib['y'])
            rot = float(sc.attrib.get('rotation', '0').rstrip('°'))
            # draw centered at x,y, rotated (Soldat rotation positive clockwise in screen space)
            tw_, th_ = max(1, int(round(w * S))), max(1, int(round(h * S)))
            im2 = im.resize((tw_, th_))
            # rotate about center
            im2 = im2.rotate(-rot, expand=True)
            cx_, cy_ = sx(x), sy(y)
            img.alpha_composite(im2, (int(round(cx_ - im2.width/2)), int(round(cy_ - im2.height/2))))

# Crop to the SSF3 playfield: centre of the map, ground (map y~760) at ~79% of the
# height so the fighter floor (SSF3_GROUND_Y 380 of 480) stands on the Ash ground.
CROP = (-360.0, -20.0, 558.0, 814.0)  # x0, x1, y0, y1 in map units
box = (int(round((CROP[0]-x0)*S)), int(round((CROP[2]-y0)*S)),
       int(round((CROP[1]-x0)*S)), int(round((CROP[3]-y0)*S)))
img = img.crop(box).resize((1600, 1200), Image.LANCZOS)
img.save(out)
print('wrote', out, img.size, 'crop map', CROP)
