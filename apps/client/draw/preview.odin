package draw

import "core:math"

import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

import sim "../../../core/game"
import res "../../../core/resources"
import "../../../core/utils"

// A gostek on its own, out of any game: the main menu's player page shows the soldier as
// it is dressed and armed, standing. It has the gostek's art (every style's), the
// animations it stands by and the skeleton its chain and hair hang by. From the C
// client's ui/mainmenu.c (preview).

Preview :: struct {
	atlas:      Atlas,
	gostek:     Gostek_Art,
	animations: ^res.Animations, // none if data/ hasn't them: nothing is drawn
	skeleton:   res.Skeleton,
}

// What the preview's soldier wears and carries.
Dress :: struct {
	look:          sim.Look,
	primary:       res.Weapon,
	secondary:     res.Weapon,
	grenade_color: Maybe(utils.Rgba), // the belt's grenades flat in this colour; nil for their art
}

preview_load :: proc(preview: ^Preview, mod: res.Mod) {
	preview.atlas = {side = ATLAS_SIDE}
	gostek_load(&preview.gostek, {mod, &preview.atlas, source_listings()})
	preview.animations, _ = res.animations_load(sim.DATA_DIR)
	preview.skeleton, _ = res.skeleton_load(sim.DATA_DIR, "gostek.po", res.GOSTEK_SCALE)
}

preview_destroy :: proc(preview: ^Preview) {
	poa_hair_destroy(&preview.gostek.poa)
	atlas_destroy(&preview.atlas)
	free(preview.animations)
	res.skeleton_destroy(&preview.skeleton)
	preview^ = {}
}

// The soldier standing with its feet at `at`, in window pixels, `scale` window pixels
// to a world unit: facing right, aiming a little up, at full health with one grenade
// on its belt and its headgear on, as the C menu stands it.
draw_preview :: proc(preview: ^Preview, dress: Dress, at: [2]f32, scale: f32, facing_left := false) {
	if preview.animations == nil do return
	soldier := sim.Soldier {
		active = true,
		team = .None,
		body = {direction = -1 if facing_left else 1},
		controls = {aim = {-60, -12} if facing_left else {60, -12}},
		pose = {legs = {id = .Stand, frame = 1}, body = {id = .Stand, frame = 1}},
		arsenal = {primary = {weapon = dress.primary}, secondary = {weapon = dress.secondary}, grenades = 1},
		antics = {helmet = 1}, // on the head, so the chosen headgear shows
		vitals = {health = sim.DEFAULT_HEALTH, cease_fire = -1},
		player = {look = dress.look},
	}
	figure := preview_figure(preview, &soldier)
	draw_preview_soldier(preview, &soldier, &figure, dress, at, scale)
}

// The SSF3 minigame's fighting poses: the gostek's own animations, one per frame state.
Fighter_Pose :: enum {
	Stand,
	Walk,
	Jump,
	Crouch,
	Attack_Light,
	Attack_Heavy,
	Block,
	Hit,
	KO,
	Roll,   // a Soldat roll: tucked round on the ground
	Cannon, // an airborne cannonball: the roll tumbling through the air
	Prone,  // lying prone, or the airborne superman glide
}

// A fighter in the SSF3 overlay: the same gostek preview as the menu's, in a fighting
// pose. `at` is its feet in window pixels, `scale` window pixels to a world unit, and
// `frame` the 1-based animation frame (clamped to the animation's own frames). The
// caller sets the weapon to fists (dress.primary = .Punch) so it stands empty-handed.
// `spin`, in radians, turns the whole figure about its middle (a cannonball's tumble).
draw_fighter_preview :: proc(preview: ^Preview, dress: Dress, at: [2]f32, scale: f32, facing_left: bool, pose: Fighter_Pose, frame: i32, spin := f32(0), airborne := false) {
	if preview.animations == nil do return
	legs, body: res.Animation_Id = .Stand, .Stand
	legs_frame, body_frame: i32 = 1, 1
	stance: sim.Stance = .Stand
	grounded := true
	switch pose {
	case .Stand:
	case .Walk:
		legs, legs_frame = .Run, frame
	case .Jump:
		legs, legs_frame, grounded = .Jump, frame, false
	case .Crouch:
		legs, legs_frame, stance = .Crouch, 15, .Crouch
	case .Attack_Light:
		body, body_frame = .Punch, frame
	case .Attack_Heavy:
		body, body_frame = .Melee, frame
	case .Block:
		body, body_frame = .Hands_Up_Aim, frame
	case .Hit:
		body, body_frame = .Recoil, frame
	case .KO:
		legs, legs_frame, body, body_frame, stance = .Prone, 26, .Prone, 26, .Prone
	case .Roll:
		// Soldat's own roll/tumble animation (skokdolobrot.poa): both halves turn the
		// gostek over, so the pose is tucked without an extra spin.
		legs, legs_frame, body, body_frame = .Roll, frame, .Roll, frame
	case .Cannon:
		// The same tumble in the air; the caller adds the flip's spin and speed trail.
		legs, legs_frame, body, body_frame, grounded = .Roll, frame, .Roll, frame, false
	case .Prone:
		// Soldat's prone pose: flat on the ground, or the superman glide in the air.
		legs, legs_frame, body, body_frame, stance = .Prone, 26, .Prone, 26, .Prone
		grounded = !airborne
	}
	// one frame past the animation's own end would index a frame it has not got
	legs_frame = clamp(legs_frame, 1, preview.animations[legs].frame_count)
	body_frame = clamp(body_frame, 1, preview.animations[body].frame_count)
	soldier := sim.Soldier {
		active = true,
		team = .None,
		body = {direction = -1 if facing_left else 1, on_ground = grounded},
		controls = {aim = {-60, -12} if facing_left else {60, -12}, stance = stance},
		pose = {legs = {id = legs, frame = legs_frame}, body = {id = body, frame = body_frame}},
		arsenal = {primary = {weapon = dress.primary}, secondary = {weapon = dress.secondary}, grenades = 1},
		antics = {helmet = 1},
		vitals = {health = sim.DEFAULT_HEALTH, cease_fire = -1},
		player = {look = dress.look},
	}
	figure := preview_figure(preview, &soldier)
	draw_preview_soldier(preview, &soldier, &figure, dress, at, scale, spin)
}

// The same fighter, with the exact Soldat legs/body animations and frames the server's
// core soldier is playing (SSF3 movement runs on the ordinary game state machines).
draw_fighter_soldat :: proc(preview: ^Preview, dress: Dress, at: [2]f32, scale: f32, facing_left: bool, legs_id: res.Animation_Id, legs_frame: i32, body_id: res.Animation_Id, body_frame: i32, spin := f32(0), airborne := false) {
	if preview.animations == nil do return
	lf := clamp(legs_frame, 1, preview.animations[legs_id].frame_count)
	bf := clamp(body_frame, 1, preview.animations[body_id].frame_count)
	stance: sim.Stance = .Stand
	#partial switch legs_id {
	case .Crouch, .Crouch_Run, .Crouch_Run_Back: stance = .Crouch
	case .Prone, .Prone_Move, .Get_Up: stance = .Prone
	}
	soldier := sim.Soldier {
		active = true,
		team = .None,
		body = {direction = -1 if facing_left else 1, on_ground = !airborne},
		controls = {aim = {-60, -12} if facing_left else {60, -12}, stance = stance},
		pose = {legs = {id = legs_id, frame = lf}, body = {id = body_id, frame = bf}},
		arsenal = {primary = {weapon = dress.primary}, secondary = {weapon = dress.secondary}, grenades = 1},
		antics = {helmet = 1},
		vitals = {health = sim.DEFAULT_HEALTH, cease_fire = -1},
		player = {look = dress.look},
	}
	figure := preview_figure(preview, &soldier)
	draw_preview_soldier(preview, &soldier, &figure, dress, at, scale, spin)
}

// The figure of a preview soldier: its pose's joints, and the chain's and the
// dreadlocks' points at rest, as the swing would settle them on a soldier standing
// still: each end hanging straight down from its anchor by its constraint's length.
@(private = "file")
preview_figure :: proc(preview: ^Preview, soldier: ^sim.Soldier) -> (figure: Figure) {
	figure = Figure{clip = true} // a full gun (or empty hands)
	joints := sim.soldier_pose(preview.animations, soldier, {0, 0})
	copy(figure.points[:], joints[:])
	swing := figure.points[len(joints):]
	swing[0] = joints[8]
	swing[2] = joints[8] + (joints[11] - joints[8]) * 50
	for k in 0 ..< 2 {
		rest: f32
		if c := len(preview.skeleton.constraints) - 2 + k; c >= 0 {
			pair := preview.skeleton.constraints[c]
			rest = utils.length(preview.skeleton.points[pair[1]] - preview.skeleton.points[pair[0]])
		}
		swing[2 * k + 1] = swing[2 * k] + {0, rest}
	}
	return
}

@(private = "file")
draw_preview_soldier :: proc(preview: ^Preview, soldier: ^sim.Soldier, figure: ^Figure, dress: Dress, at: [2]f32, scale: f32, spin := f32(0)) {
	if spin != 0 {
		// Turn about the middle of the body (about 12 world units above the feet), not the
		// feet, so an airborne tumble spins in place.
		pivot := f32(12)
		rl.BeginMode2D({offset = {at.x, at.y - pivot * scale}, target = {0, -pivot}, rotation = spin * 180 / math.PI, zoom = scale})
	} else {
		rl.BeginMode2D({offset = at, zoom = scale})
	}
	rl.BeginBlendMode(.ALPHA_PREMULTIPLY)
	rlgl.DisableBackfaceCulling() // a mirrored sprite faces either way
	draw_gostek(&preview.gostek, soldier, figure, dress.look.shirt, dress.grenade_color)
	rl.EndBlendMode() // draws what is batched, before the culling comes back
	rlgl.EnableBackfaceCulling()
	rl.EndMode2D()
}
