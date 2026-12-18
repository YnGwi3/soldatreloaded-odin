#!/usr/bin/env python3
"""Generate the SSF3 fighting pose animations from the Soldat keyframe skeleton.

The .poa format is Soldat's: per frame, for each skeleton point, raw X, depth Y (unused)
and Z. The game parses the pose to (x, y) = (-3*raw_x/1.1, -3*raw_z), so this script
works in a readable pose space: x to the right (the fighter faces +x), h above the
ground. The leg/arm points and their art are documented in client/draw/gostek.odin.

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
        cur[p] = (-3 * x / 1.1, -3 * z)
        i += 4
    if cur:
        frames.append(cur)
    return frames


def write(name, frames):
    out = []
    for frame in frames:
        for p in range(1, 21):
            x, y = frame.get(p, (0.0, 0.0))
            raw_x = -x * 1.1 / 3
            raw_z = -y / 3
            out += [str(p), f"{raw_x:.8g}", "0", f"{raw_z:.8g}"]
        out.append("NEXTFRAME")
    out.append("ENDFILE")
    (ANIMS / name).write_text("\n".join(out) + "\n")
    print(f"{name}: {len(frames)} frames")


def lerp(a, b, t):
    return a + (b - a) * t


def blend(a, b, t):
    return {p: (lerp(a[p][0], b[p][0], t), lerp(a[p][1], b[p][1], t)) for p in range(1, 21)}


# Base body from the real Soldat punch stance (bije.poa frame 1) and the standing pose.
BIJE = parse(ANIMS / "bije.poa")
STOI = parse(ANIMS / "stoi.poa")
BODY_BASE = BIJE[0]
LEG_BASE = STOI[0]

# Arm anchors in readable pose space, relaxed guard. Right hand P16/P20, left P15/P19.
GUARD = {
    10: (-2.6, 14.2), 11: (2.8, 13.8),
    13: (2.2, 12.6), 14: (2.0, 13.6),
    15: (4.2, 14.2), 19: (5.8, 14.8),
    16: (3.8, 13.0), 20: (5.2, 13.2),
}


def body_pose(arms, torso=None):
    """A body frame: the punch stance's body with this pose's arms (and optional torso)."""
    frame = dict(BODY_BASE)
    if torso is None:
        torso = BODY_BASE
    # The head (P9/P12), shoulders, chest and waist come from the stance/torso; body
    # point numbering: P7/P8 waist, P9/P12 head, P10/P11 shoulders, P13-P16 arms, P19/P20
    # hand direction points.
    for p in (7, 8, 9, 10, 11, 12):
        frame[p] = torso[p]
    frame.update(arms)
    return frame


def arm_pose(right_hand, right_elbow, left_hand, left_elbow):
    """Arm points from a right/left hand and elbow position, with the hand's toe point
    pointing two units further along the forearm."""
    rh, re = right_hand, right_elbow
    lh, le = left_hand, left_elbow
    rd = (rh[0] - re[0], rh[1] - re[1])
    ld = (lh[0] - le[0], lh[1] - le[1])
    rl = max((rd[0] ** 2 + rd[1] ** 2) ** 0.5, 0.001)
    ll = max((ld[0] ** 2 + ld[1] ** 2) ** 0.5, 0.001)
    return {
        10: GUARD[10], 11: GUARD[11],
        13: re, 14: le,
        15: lh, 19: (lh[0] + ld[0] / ll * 1.7, lh[1] + ld[1] / ll * 1.7),
        16: rh, 20: (rh[0] + rd[0] / rl * 1.7, rh[1] + rd[1] / rl * 1.7),
    }


def make_guard(n=4):
    return [body_pose(GUARD) for _ in range(n)]


def make_jab():
    # Guard -> quick straight right -> recover.
    hit = arm_pose((8.6, 14.2), (4.2, 13.8), (4.0, 14.3), (2.0, 13.6))
    wind = arm_pose((2.0, 12.8), (1.8, 12.8), (4.2, 14.2), (2.0, 13.6))
    frames = [
        body_pose(GUARD),
        body_pose(wind),
        body_pose(blend_arms(wind, hit, 0.55)),
        body_pose(hit),
        body_pose(hit),
        body_pose(blend_arms(hit, GUARD, 0.55)),
        body_pose(GUARD),
    ]
    return frames


def make_hook():
    # Guard -> wind right arm back -> heavy sweeping right -> recover.
    wind = arm_pose((0.0, 13.0), (0.6, 12.4), (4.2, 14.2), (2.0, 13.6))
    hit = arm_pose((9.0, 13.2), (5.0, 13.6), (3.6, 14.0), (1.8, 13.4))
    follow = arm_pose((7.6, 12.0), (4.8, 12.6), (3.6, 14.0), (1.8, 13.4))
    # torso leans into the heavy swing
    lean = dict(BODY_BASE)
    lean[7] = (2.2, 10.7); lean[8] = (2.3, 10.8)
    lean[9] = (0.6, 15.3); lean[10] = (3.5, 14.2); lean[11] = (-2.0, 13.7); lean[12] = (1.0, 18.2)
    frames = [
        body_pose(GUARD),
        body_pose(wind),
        body_pose(blend_arms(wind, hit, 0.45)),
        body_pose(blend_arms(wind, hit, 0.8), lean),
        body_pose(hit, lean),
        body_pose(hit, lean),
        body_pose(blend_arms(follow, GUARD, 0.35), lean),
        body_pose(blend_arms(follow, GUARD, 0.75)),
        body_pose(GUARD),
    ]
    return frames


def blend_arms(a, b, t):
    return {p: (lerp(a[p][0], b[p][0], t), lerp(a[p][1], b[p][1], t)) for p in a}


def make_cast():
    # Both hands gather at the chest, then thrust forward (Hadouken / projectile).
    gather = arm_pose((2.6, 13.0), (1.8, 12.8), (3.2, 13.4), (1.8, 13.4))
    push = arm_pose((7.8, 14.4), (4.2, 14.2), (6.8, 15.0), (3.4, 14.8))
    lean = dict(BODY_BASE)
    lean[7] = (2.1, 10.7); lean[8] = (2.2, 10.8)
    lean[9] = (0.6, 15.3); lean[10] = (3.4, 14.2); lean[11] = (-2.1, 13.6); lean[12] = (0.9, 18.2)
    frames = [
        body_pose(GUARD),
        body_pose(blend_arms(GUARD, gather, 0.7)),
        body_pose(gather),
        body_pose(blend_arms(gather, push, 0.6)),
        body_pose(push, lean),
        body_pose(push, lean),
        body_pose(blend_arms(push, GUARD, 0.5), lean),
        body_pose(GUARD),
    ]
    return frames


def make_upper():
    # Crouch/windup with the right fist low, then a rising uppercut.
    low = arm_pose((2.2, 10.0), (2.0, 11.2), (4.6, 12.6), (2.4, 12.8))
    hit = arm_pose((5.6, 19.4), (4.2, 15.8), (4.2, 14.0), (2.0, 13.4))
    high = arm_pose((6.2, 20.4), (4.4, 16.2), (4.2, 14.0), (2.0, 13.4))
    crouch = dict(BODY_BASE)
    crouch[7] = (1.6, 9.6); crouch[8] = (1.7, 9.8)
    crouch[9] = (0.4, 13.8); crouch[10] = (2.6, 12.8); crouch[11] = (-2.4, 12.4); crouch[12] = (0.7, 16.6)
    rise = dict(BODY_BASE)
    rise[7] = (1.8, 11.0); rise[8] = (1.9, 11.2)
    rise[9] = (0.6, 15.8); rise[10] = (3.2, 14.8); rise[11] = (-2.4, 14.0); rise[12] = (1.0, 18.8)
    frames = [
        body_pose(GUARD),
        body_pose(blend_arms(GUARD, low, 0.7), crouch),
        body_pose(low, crouch),
        body_pose(blend_arms(low, hit, 0.55), blend(BODY_BASE, rise, 0.5)),
        body_pose(hit, rise),
        body_pose(high, rise),
        body_pose(blend_arms(high, GUARD, 0.5), rise),
        body_pose(GUARD),
    ]
    return frames


def make_electric():
    # Arms spread in front, shaking with the electric charge; alternating frames.
    a = arm_pose((5.2, 14.2), (3.0, 13.2), (5.4, 15.2), (2.8, 14.0))
    b = arm_pose((6.0, 13.6), (3.4, 12.8), (4.8, 14.8), (2.6, 13.8))
    frames = [
        body_pose(GUARD),
        body_pose(blend_arms(GUARD, a, 0.7)),
        body_pose(a), body_pose(b), body_pose(a), body_pose(b), body_pose(a),
        body_pose(blend_arms(a, GUARD, 0.5)),
        body_pose(GUARD),
    ]
    return frames


def make_flame():
    # Hands to the mouth, then a forward flame breath; torso rocks back and forward.
    inhale = arm_pose((2.0, 16.6), (1.8, 14.8), (1.4, 16.2), (0.8, 14.6))
    exhale = arm_pose((7.4, 14.6), (4.2, 14.4), (6.2, 15.2), (3.4, 14.8))
    back = dict(BODY_BASE)
    back[7] = (1.2, 10.9); back[8] = (1.3, 11.1)
    back[9] = (0.0, 15.6); back[10] = (2.2, 14.3); back[11] = (-3.2, 13.9); back[12] = (0.4, 18.6)
    fwd = dict(BODY_BASE)
    fwd[7] = (2.0, 10.7); fwd[8] = (2.1, 10.8)
    fwd[9] = (0.8, 15.3); fwd[10] = (3.6, 14.1); fwd[11] = (-2.0, 13.4); fwd[12] = (1.2, 18.1)
    frames = [
        body_pose(GUARD),
        body_pose(blend_arms(GUARD, inhale, 0.7), back),
        body_pose(inhale, back),
        body_pose(blend_arms(inhale, exhale, 0.6), fwd),
        body_pose(exhale, fwd),
        body_pose(exhale, fwd),
        body_pose(blend_arms(exhale, GUARD, 0.5), fwd),
        body_pose(GUARD),
    ]
    return frames


def make_kick():
    # 14 frames: draw the front (left) leg back/cocked, snap a low front kick forward,
    # hold the extended foot, then recover. The back (right) leg stays planted.
    stand = dict(LEG_BASE) # full 20-point frame; only the leg points are read for legs

    def leg(frame, foot, knee, toe, hip=None, support=None):
        out = dict(stand)
        if hip is not None:
            out[6] = hip
        out[2], out[3], out[18] = foot, knee, toe
        if support is not None:
            out[4], out[1], out[17] = support
        return out

    # windup: pull the front foot up/back, knee bent
    cock = leg(None, (2.4, 2.4), (3.9, 5.2), (3.1, 3.1), hip=(1.3, 8.4))
    # extend: the whole leg swings forward at shin height
    kick = leg(None, (11.4, 4.2), (7.3, 6.0), (13.1, 4.8), hip=(1.8, 8.5), support=((-1.6, 3.6), (-4.3, 0.1), (-1.8, 0.1)))
    over = leg(None, (11.8, 4.7), (7.6, 6.3), (13.6, 5.3), hip=(1.9, 8.6), support=((-1.5, 3.6), (-4.3, 0.1), (-1.8, 0.1)))
    frames = [
        stand,
        blend(stand, cock, 0.7),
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
        stand,
    ]
    return frames


def main():
    write("ssf3_guard.poa", make_guard())
    write("ssf3_jab.poa", make_jab())
    write("ssf3_hook.poa", make_hook())
    write("ssf3_cast.poa", make_cast())
    write("ssf3_upper.poa", make_upper())
    write("ssf3_electric.poa", make_electric())
    write("ssf3_flame.poa", make_flame())
    write("ssf3_kick.poa", make_kick())


if __name__ == "__main__":
    main()
