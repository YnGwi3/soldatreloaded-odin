package match

import "core:log"
import "core:math"

import rl "vendor:raylib"

import sim "../../../core/game"
import net "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../draw"
import "../online"
import "../sound"

// The client's Super Soldat Mates map view: whichever of the six real fight maps the
// server picked, loaded with its own polygons and art, up to six render-only core
// soldiers fed from the frame, and the core world's own weapon drops and bullets
// reconstructed from the frame. The shared world renderer draws the map, scenery,
// gosteks, guns and bullets; the Super Soldat Mates adds its kits and metal effects itself. The
// camera auto-zooms from the spread of every active fighter.

Ssf3_Msg_Kind :: enum {
	None,
	Killed_Foe,
	Killed_By,
	Double_Kill,
	Triple_Kill,
	Multi_Kill,
}

SSF3_View :: struct {
	loaded:   bool,
	polymap:  res.Poly_Map,
	art:      draw.Art,
	game:     sim.Game,
	frame:    draw.Frame,
	before:   draw.Snapshot,
	sparks:   draw.Sparks,
	camera:   draw.Camera,
	placed:   bool,
	min, max: utils.Vec2,
	spawns:   [net.SSF3_MAX_FIGHTERS]utils.Vec2,
	map_name: net.Map_Name, // the fight map currently loaded
	// Render-only position smoothing: the server's 60Hz positions ease into each
	// other, so the native-size gosteks move smoothly at any draw rate. Teleports (respawn,
	// stock loss, countdown placement) snap instead.
	smooth_pos:   [net.SSF3_MAX_FIGHTERS]utils.Vec2,
	smooth_lives: [net.SSF3_MAX_FIGHTERS]u8,
	smooth_ready: [net.SSF3_MAX_FIGHTERS]bool,
	smooth_time:  f64,
	sfx_serial:   u32,
	sfx_valid:    bool,
	move_ready:   [net.SSF3_MAX_FIGHTERS]bool,
	move_legs:    [net.SSF3_MAX_FIGHTERS]res.Animation_Id,
	move_frame:   [net.SSF3_MAX_FIGHTERS]u8,
	move_state:   [net.SSF3_MAX_FIGHTERS]net.SSF3_Fighter_State,
	corpse_active: [net.SSF3_MAX_FIGHTERS]bool,
	was_alive:     [net.SSF3_MAX_FIGHTERS]bool,
	msg_kind:      Ssf3_Msg_Kind,
	msg_other:     u8,
	msg_until:     f64,
	weapon_seen:   [net.SSF3_MAX_FIGHTERS]bool,
	weapon_last:   [net.SSF3_MAX_FIGHTERS]res.Weapon,
}

@(private = "file")
ssf3_view_pick_spawns :: proc(polymap: ^res.Poly_Map, spawns: ^[net.SSF3_MAX_FIGHTERS]utils.Vec2) {
	found: [2]bool
	for sp in polymap.spawnpoints {
		if !sp.active do continue
		if sp.kind == .Alpha && !found[0] {
			spawns[0], found[0] = sp.pos, true
		} else if sp.kind == .Bravo && !found[1] {
			spawns[1], found[1] = sp.pos, true
		}
	}
	for sp in polymap.spawnpoints {
		if !sp.active || sp.kind == .Alpha_Flag || sp.kind == .Bravo_Flag || sp.kind == .Yellow_Flag do continue
		if int(sp.kind) >= int(res.Spawn_Kind.Grenade_Kit) do continue
		if !found[0] {
			spawns[0], found[0] = sp.pos, true
		} else if !found[1] && sp.pos != spawns[0] {
			spawns[1], found[1] = sp.pos, true
		}
	}
	if !found[0] do spawns[0] = {-50 * sim.FIGHT_MAP_SCALE, 0}
	if !found[1] do spawns[1] = {50 * sim.FIGHT_MAP_SCALE, 0}
	for i in 2 ..< net.SSF3_MAX_FIGHTERS {
		spawns[i] = spawns[i % 2] + {f32(i - 1) * 18, 0}
	}
}

// Load the chosen fight map, its art and the render-only world; another map replaces
// the old one. False if the map can't be loaded (the overlay then falls back to the
// plain underlay).
ssf3_view_ensure :: proc(match: ^Match, map_name_in: string) -> bool {
	v := &match.ssf3_view
	map_name := map_name_in
	if map_name == "" do map_name = sim.FIGHT_MAPS[0].name
	if v.loaded && utils.short_string_text(&v.map_name) == map_name do return true
	if v.loaded {
		draw.art_destroy(&v.art)
		res.map_destroy(&v.polymap)
		v^ = {}
	}
	polymap, loaded := res.map_load(sim.DATA_DIR, map_name)
	if !loaded {
		log.errorf("Super Soldat Mates: cannot load the map %s", map_name)
		return false
	}
	res.map_scale(&polymap, sim.FIGHT_MAP_SCALE)
	v.polymap = polymap
	// Framing bounds are the visible map, not the huge Bloody_Deadly catch floor below it.
	v.min, v.max = {1e9, 1e9}, {-1e9, -1e9}
	for p in v.polymap.polygons {
		if p.type == .Deadly || p.type == .Bloody_Deadly do continue
		for vertex in p.vertices {
			v.min.x = min(v.min.x, vertex.x)
			v.min.y = min(v.min.y, vertex.y)
			v.max.x = max(v.max.x, vertex.x)
			v.max.y = max(v.max.y, vertex.y)
		}
	}
	if info, known := sim.fight_map_by_name(map_name); known {
		for i in 0 ..< net.SSF3_MAX_FIGHTERS do v.spawns[i] = info.starts[i] * sim.FIGHT_MAP_SCALE
	} else {
		ssf3_view_pick_spawns(&v.polymap, &v.spawns)
	}
	dirs := online.map_art_dirs(map_name)
	if !match.ssf3_art_loaded {
		draw.ssf3_art_load(&match.ssf3_art)
		match.ssf3_art_loaded = true
	}
	draw.art_load(&v.art, match.mod, &v.polymap, dirs[:], fight_layers = true)
	// The gosteks are drawn twice their normal size in the Super Soldat Mates; the map, camera
	// and physics stay at 1x.
	v.art.gostek_scale = sim.FIGHT_GOSTEK_SCALE
	v.art.no_team_colors = true
	// Poses come straight from the core animation ids/frames the server sends; no
	// velocity-driven air clips are needed.
	free(v.art.air_animations)
	v.art.air_animations = nil

	v.game = {}
	v.game.settings = match.game.settings
	v.game.resources = match.game.resources
	v.game.polymap = v.polymap
	v.game.round = sim.round_init(&v.game.settings)
	sim.world_init(&v.game.world, &v.polymap, match.game.world.gravity, seed = 1)
	v.game.world.rules = match.game.world.rules
	draw.sparks_init(&v.sparks)
	utils.short_string_set(&v.map_name, map_name)
	v.loaded = true
	return true
}

ssf3_view_destroy :: proc(match: ^Match) {
	v := &match.ssf3_view
	if !v.loaded do return
	draw.art_destroy(&v.art)
	res.map_destroy(&v.polymap)
	v^ = {}
}

// One fighter of the render world, from its wire frame: active, dressed as the player,
// with the exact core animation ids/frames, jet, stance, weapon and aim flags. A hidden
// opponent (Predator's invisibility) is kept in place but not drawn.
@(private = "file")
ssf3_view_fighter :: proc(v: ^SSF3_View, match: ^Match, side: int, ff: ^net.SSF3_Fighter_Frame, look: sim.Look, local: bool) {
	sol := &v.game.world.soldiers[sim.Soldier_Id(side)]
	// Keep the chain/dreadlock Verlet points from the previous frame: resetting them to
	// zero made dog tags and rasta hair float at the map origin for a moment.
	old_swing, old_swing_old := sol.pose.swing, sol.pose.swing_old
	was_fresh := old_swing[1] == {} && old_swing[3] == {}
	sol^ = {}
	sol.pose.swing, sol.pose.swing_old = old_swing, old_swing_old
	hidden := (ff.kits & net.SSF3_KIT_PREDATOR) != 0 && !local
	sol.active = ff.active && ff.health > 0 && !hidden
	sol.team = sim.fight_team(side)
	sol.gear = .Jets
	sol.player.look = look
	dir := f32(-1) if ff.facing_left else f32(1)
	sol.body.pos = {ff.x, ff.y}
	sol.body.old_pos = {ff.x, ff.y}
	sol.body.direction = i8(dir)
	sol.body.old_direction = i8(dir)
	sol.body.on_ground = ff.state != .Jump
	sol.body.jet_fuel = 1 if ff.jetting else 0
	sol.controls.buttons = {.Jet} if ff.jetting else {}
	ax, ay := ff.aim_x, ff.aim_y
	if ax == 0 && ay == 0 {
		ax, ay = dir, -0.08
	}
	sol.controls.aim = {ff.x + ax * 100, ff.y + ay * 100}
	switch ff.state {
	case .Crouch: sol.controls.stance = .Crouch
	case .Prone:  sol.controls.stance = .Prone
	case .Idle, .Walk, .Jump, .Attack, .Block, .Hit, .KO, .Roll, .Cannon:
		sol.controls.stance = .Stand
	}
	sol.arsenal.primary = sim.weapon_state(&v.game.resources, ff.weapon)
	sol.arsenal.grenades = 0
	sol.antics.helmet = 1
	legs := res.Animation_Id(clamp(ff.legs, 0, u8(len(res.Animation_Id) - 1)))
	body := res.Animation_Id(clamp(ff.body, 0, u8(len(res.Animation_Id) - 1)))
	sol.pose.legs = {id = legs, frame = i32(max(ff.legs_frame, 1)), speed = max(v.game.resources.animations[legs].speed, 1)}
	sol.pose.body = {id = body, frame = i32(max(ff.body_frame, 1)), speed = max(v.game.resources.animations[body].speed, 1)}
	sol.vitals.health = f32(ff.health)
	sol.vitals.cease_fire = -1
	// Settle a newly seen fighter's hanging points at once, and advance the swing every
	// frame even while Predator hides the drawing.
	steps := 45 if was_fresh else 1
	for _ in 0 ..< steps do sim.soldier_swing(&v.game.world, &v.game.resources, sol)
}

// Auto-zoom for the active fighters: their bounding spread (the far two's distance) is
// the zoom variable, with a small padding on each view axis. No upper or lower cap:
// clustered fighters become big, detailed close-ups; spread-out ones shrink as the view
// pulls back.
SSF3_ZOOM_PAD_X :: f32(80)
SSF3_ZOOM_PAD_Y :: f32(90)

ssf3_auto_zoom :: proc(base_world_w, base_world_h, base_zoom, dx, dy: f32) -> f32 {
	distance := math.sqrt(dx * dx + dy * dy)
	fit_x := base_world_w / max(distance + SSF3_ZOOM_PAD_X, 1.0)
	fit_y := base_world_h / max(distance + SSF3_ZOOM_PAD_Y, 1.0)
	return base_zoom * min(fit_x, fit_y)
}

// World position to the overlay's view units (for the kit icons).
ssf3_view_world_to_ui :: proc(match: ^Match, pos: utils.Vec2) -> (x, y: f32) {
	v := &match.ssf3_view
	cam := v.camera
	return (pos.x - cam.pos.x) * cam.zoom + cam.view.x / 2, (pos.y - cam.pos.y) * cam.zoom + cam.view.y / 2
}

// Footsteps, jumps and landing thuds derived from the frame's animation state.
@(private = "file")
ssf3_move_sounds :: proc(match: ^Match, frame: ^net.Msg_SSF3_Frame, v: ^SSF3_View, listener: utils.Vec2) {
	if match.sounds == nil do return
	for side in 0 ..< net.SSF3_MAX_FIGHTERS {
		ff := &frame.fighters[side]
		if !ff.active || ff.health <= 0 || !v.move_ready[side] {
			if !ff.active || ff.health <= 0 do v.move_ready[side] = false
			if ff.active && ff.health > 0 {
				v.move_ready[side] = true
				v.move_legs[side] = res.Animation_Id(clamp(ff.legs, 0, u8(len(res.Animation_Id) - 1)))
				v.move_frame[side] = ff.legs_frame
				v.move_state[side] = ff.state
			}
			continue
		}
		legs := res.Animation_Id(clamp(ff.legs, 0, u8(len(res.Animation_Id) - 1)))
		frame_i := ff.legs_frame
		prev_legs, prev_frame, prev_state := v.move_legs[side], v.move_frame[side], v.move_state[side]
		at := utils.Vec2{ff.x, ff.y}
		running := (legs == .Run || legs == .Run_Back) && prev_legs == legs
		if running && ((prev_frame < 16 && frame_i >= 16) || (prev_frame < 32 && frame_i >= 32) || frame_i < prev_frame) {
			sound.ssf3_move_sound(match.sounds, "step.wav", at, listener, 0.05)
		}
		if prev_state != .Jump && ff.state == .Jump {
			sound.ssf3_move_sound(match.sounds, "jump.wav", at, listener, 0.05)
		} else if prev_state == .Jump && ff.state != .Jump {
			sound.ssf3_move_sound(match.sounds, "fall.wav", at, listener, 0.05)
		}
		v.move_legs[side] = legs
		v.move_frame[side] = frame_i
		v.move_state[side] = ff.state
	}
}

// Refresh the render world and camera from the SSF3 frame. Called once a frame from
// match_draw while the overlay is visible.
ssf3_view_update :: proc(match: ^Match, state: ^net.Msg_SSF3_State, frame: ^net.Msg_SSF3_Frame, view: draw.View) -> bool {
	if !ssf3_view_ensure(match, utils.short_string_text(&state.map_name)) do return false
	v := &match.ssf3_view
	look := ssf3_player_look(match)
	offline := ssf3_offline_active(match)
	now := rl.GetTime()
	dt := now - v.smooth_time
	v.smooth_time = now
	if dt < 0 || dt > 0.25 do dt = 1.0 / 60.0
	ease := clamp(1 - f32(math.exp(-f32(dt) * 35)), 0.0, 0.9)
	// A fresh round or countdown clears the previous round's corpses.
	if state.phase == .Waiting || state.phase == .Countdown {
		for side in 0 ..< net.SSF3_MAX_FIGHTERS {
			if v.corpse_active[side] {
				v.corpse_active[side] = false
				v.game.world.corpses[side] = {}
				v.game.world.soldiers[side].active = false
			}
			v.was_alive[side] = false
		}
		v.msg_kind = .None
		v.msg_other = net.SSF3_NO_SLOT
		v.msg_until = 0
	}
	for side in 0 ..< net.SSF3_MAX_FIGHTERS do v.game.world.soldiers[side].active = false
	for side in 0 ..< net.SSF3_MAX_FIGHTERS {
		ff := &frame.fighters[side]
		if state.practice && side == 1 && state.phase == .Waiting do ff.active = false
		alive := ff.active && ff.health > 0
		if !alive {
			v.smooth_ready[side] = false
			if v.corpse_active[side] {
				v.game.world.soldiers[side].active = true // keep the ragdoll drawing/simulating
				continue
			}
			if v.was_alive[side] {
				id := sim.Soldier_Id(side)
				sol := &v.game.world.soldiers[id]
				sol.active = true
				sol.vitals.dead = true
				sol.vitals.health = f32(ff.death_health)
				sol.vitals.death.pos = sol.body.pos
				sol.vitals.death.velocity = {ff.death_vx, ff.death_vy}
				sol.vitals.death.part = ff.death_part
				sol.vitals.death.fire = 0
				draw.gore_burst(&v.sparks, sol.body.pos, sol.vitals.death.velocity)
				v.corpse_active[side] = true
				v.was_alive[side] = false
			}
			continue
		}
		if v.corpse_active[side] {
			v.corpse_active[side] = false
			v.game.world.corpses[side] = {}
		}
		v.was_alive[side] = true
		if state.phase == .Waiting && !state.practice {
			ff.x, ff.y = v.spawns[side].x, v.spawns[side].y
			ff.facing_left = side % 2 == 1
			ff.legs = u8(res.Animation_Id.Stand)
			ff.body = u8(res.Animation_Id.Stand)
			ff.legs_frame, ff.body_frame = 1, 1
			ff.state = .Idle
			ff.jetting = false
			ff.weapon = .Punch
		}
		target := utils.Vec2{ff.x, ff.y}
		snap := !v.smooth_ready[side] || state.phase == .Waiting || ff.lives != v.smooth_lives[side] ||
			utils.length(target - v.smooth_pos[side]) > 160
		if snap {
			v.smooth_pos[side] = target
			v.smooth_ready[side] = true
		} else {
			v.smooth_pos[side] += (target - v.smooth_pos[side]) * ease
		}
		v.smooth_lives[side] = ff.lives
		ff.x, ff.y = v.smooth_pos[side].x, v.smooth_pos[side].y
		local := (offline && side == 0) || (!offline && ff.slot != net.SSF3_NO_SLOT && ff.slot == u8(match.me))
		fighter_look := look
		if !local && !offline && ff.slot != net.SSF3_NO_SLOT {
			for i in 0 ..< int(state.roster_count) {
				if state.roster[i].slot == ff.slot {
					fighter_look = state.roster_looks[i]
					break
				}
			}
		}
		ssf3_view_fighter(v, match, side, ff, fighter_look, local)
	}

	// Rebuild the drawing-only weapon things and bullets from the frame.
	for &thing in v.game.world.things do thing.kind = .None
	for d in frame.drops {
		if !d.active do continue
		id, ok := sim.thing_create(&v.game.world, &v.game.resources, .Weapon, {d.x, d.y}, d.weapon)
		if !ok do continue
		thing := &v.game.world.things[id]
		thing.flip = d.flip
		sim.thing_tumble(thing, {d.x, d.y}, d.angle, 0, 0, 0)
		thing.timeout = 100000
		thing.resting = true
	}
	// Respawn parachutes: the frame only says which fighters hang from one; the canopy
	// itself is reconstructed above each of them for the core thing renderer.
	for side in 0 ..< net.SSF3_MAX_FIGHTERS {
		ff := &frame.fighters[side]
		if !ff.active || !ff.parachute do continue
		local := (offline && side == 0) || (!offline && ff.slot != net.SSF3_NO_SLOT && ff.slot == u8(match.me))
		if (ff.kits & net.SSF3_KIT_PREDATOR) != 0 && !local do continue
		id, ok := sim.thing_create(&v.game.world, &v.game.resources, .Parachute, {ff.x, ff.y - 35}, owner = sim.Soldier_Id(side))
		if !ok do continue
		thing := &v.game.world.things[id]
		thing.holder = sim.Soldier_Id(side)
		thing.timeout = 100000
		thing.points[3] = {ff.x, ff.y - 18}
		thing.old_points[3] = thing.points[3]
	}
	v.game.world.bullets = {}
	bi := 0
	for bl in frame.bullets {
		if !bl.active || bi >= sim.MAX_BULLETS do continue
		info := &v.game.resources.weapons[bl.weapon]
		b := &v.game.world.bullets[bi]
		b.active = true
		b.owner = sim.Soldier_Id(bl.owner)
		b.weapon = bl.weapon
		b.style = info.bullet_style
		b.pos = {bl.x, bl.y}
		b.old_pos = b.pos
		b.velocity = {bl.vx, bl.vy}
		b.timeout = i32(bl.timeout)
		b.stuck = bl.stuck
		b.damage = info.stats.damage
		bi += 1
	}

	// Camera: auto-zoom from the bounding spread of all active fighters. Close together
	// the view zooms right in; far apart it pulls back, with no artificial zoom limits.
	// It follows the centre of the group and stays inside the map's own bounds.
	cam := &v.camera
	cam.view = {math.round(f32(view.size.x) / f32(view.size.y) * draw.VIEW_HEIGHT), draw.VIEW_HEIGHT}
	target_zoom := view.zoom
	min_x, max_x, min_y, max_y := f32(1e9), f32(-1e9), f32(1e9), f32(-1e9)
	active_count := 0
	for side in 0 ..< net.SSF3_MAX_FIGHTERS {
		ff := &frame.fighters[side]
		if !ff.active || ff.health <= 0 do continue
		min_x, max_x = min(min_x, ff.x), max(max_x, ff.x)
		min_y, max_y = min(min_y, ff.y), max(max_y, ff.y)
		active_count += 1
	}
	mid := utils.Vec2{(min_x + max_x) / 2, (min_y + max_y) / 2} if active_count > 0 else utils.Vec2{}
	if active_count > 0 {
		base_w := cam.view.x / max(view.zoom, 0.01)
		base_h := cam.view.y / max(view.zoom, 0.01)
		if active_count > 1 {
			target_zoom = ssf3_auto_zoom(base_w, base_h, view.zoom, max_x - min_x, max_y - min_y)
		} else {
			target_zoom = view.zoom * 1.60 // a lone waiting champion, close and clear
		}
	}
	if !v.placed {
		cam.zoom = target_zoom
		cam.pos = mid
		v.placed = true
	} else {
		cam.zoom += (target_zoom - cam.zoom) * 0.09
	}
	half_w := cam.view.x / max(cam.zoom, 0.01) / 2
	half_h := cam.view.y / max(cam.zoom, 0.01) / 2
	target := mid
	if v.max.x - v.min.x > 2 * half_w {
		target.x = clamp(target.x, v.min.x + half_w, v.max.x - half_w)
	} else {
		target.x = (v.min.x + v.max.x) / 2
	}
	if v.max.y - v.min.y > 2 * half_h {
		target.y = clamp(target.y, v.min.y + half_h, v.max.y - half_h)
	} else {
		target.y = (v.min.y + v.max.y) / 2
	}
	if v.placed {
		// Hold close to the fighters when zoomed in: the wide follow lerp was the
		// sluggish feel of the old 3x camera.
		follow := clamp(0.22 + (cam.zoom - 1.0) * 0.08, 0.22, 0.60)
		cam.pos += (target - cam.pos) * follow
	}
	cam.prev = cam.pos

	// Once per new frame: play sound cues and advance the locally simulated ragdolls
	// and blood/spark effects (the server does not need to send corpse point data).
	if !v.sfx_valid || frame.sfx_serial != v.sfx_serial {
		v.sfx_valid = true
		v.sfx_serial = frame.sfx_serial
		count := min(int(frame.sfx_count), net.SSF3_SFX_MAX)
		if count > 0 {
			if match.sounds != nil do sound.ssf3_sound_events(match.sounds, frame.sfx[:count], cam.pos)
			for i in 0 ..< count {
				e := &frame.sfx[i]
				if e.kind == .Explosion do draw.sparks_explosion(&v.sparks, {e.x, e.y}, e.weapon)
				if e.kind == .Blood {
					vel := utils.Vec2{}
					if int(e.victim) < net.SSF3_MAX_FIGHTERS && int(e.owner) < net.SSF3_MAX_FIGHTERS &&
					   e.owner != net.SSF3_NO_SLOT && e.owner != e.victim {
						attacker := &frame.fighters[int(e.owner)]
						victim := &frame.fighters[int(e.victim)]
						diff := utils.Vec2{victim.x - attacker.x, victim.y - attacker.y}
						if utils.length(diff) > 0.001 do vel = utils.normalize(diff) * 2.0
					}
					draw.sparks_hit_blood(&v.sparks, {e.x, e.y}, vel)
				}
			}
			local_side := -1
			if offline {
				local_side = 0
			} else {
				for side in 0 ..< net.SSF3_MAX_FIGHTERS {
					ff := &frame.fighters[side]
					if ff.slot != net.SSF3_NO_SLOT && ff.slot == u8(match.me) {
						local_side = side
						break
					}
				}
			}
			if local_side >= 0 {
				for i in 0 ..< count {
					e := &frame.sfx[i]
					switch e.kind {
					case .Kill:
						if int(e.owner) == local_side {
							v.msg_kind = .Killed_Foe
							v.msg_other = e.victim
							v.msg_until = rl.GetTime() + 2.4
						} else if int(e.victim) == local_side {
							v.msg_kind = .Killed_By
							v.msg_other = e.owner
							v.msg_until = rl.GetTime() + 2.4
						}
					case .Double_Kill, .Triple_Kill, .Multi_Kill:
						if int(e.owner) == local_side {
							v.msg_kind = .Double_Kill if e.kind == .Double_Kill else .Triple_Kill if e.kind == .Triple_Kill else .Multi_Kill
							v.msg_other = net.SSF3_NO_SLOT
							v.msg_until = rl.GetTime() + 1.8
						}
					case .None, .Fire, .Hit, .Shield, .Death, .Explosion, .Wall, .Pickup, .Spawn, .Lightsaber_Hit, .Deflect, .Blood:
					}
				}
			}
		}
		// A lightsaber picked up has its own ignition cue from the Pickup event; switching
		// to one from another held weapon (Q) ignites it here once the frame shows it in hand.
		picked_lightsaber: [net.SSF3_MAX_FIGHTERS]bool
		for i in 0 ..< count {
			e := &frame.sfx[i]
			if e.kind == .Pickup && e.weapon == .Lightsaber && int(e.owner) < net.SSF3_MAX_FIGHTERS {
				picked_lightsaber[int(e.owner)] = true
			}
		}
		for side in 0 ..< net.SSF3_MAX_FIGHTERS {
			ff := &frame.fighters[side]
			if match.sounds != nil && v.weapon_seen[side] && ff.active && ff.health > 0 &&
			   ff.weapon == .Lightsaber && v.weapon_last[side] != .Lightsaber &&
			   !picked_lightsaber[side] {
				sound.ssf3_move_sound(match.sounds, "lightsaber-ignition.wav", {ff.x, ff.y}, cam.pos, 0.9)
			}
			v.weapon_seen[side] = true
			v.weapon_last[side] = ff.weapon
		}
		if match.sounds != nil {
			sound.ssf3_sustain(match.sounds, frame, cam.pos)
			ssf3_move_sounds(match, frame, v, cam.pos)
		}
		v.game.world.tick += 1
		// Berserk fighters visibly bleed while the kit burns: five drops off the drawn torso
		// every three frames (20x the old one-every-twelve), unless Predator hides them.
		if state.phase == .Fighting {
			for side in 0 ..< net.SSF3_MAX_FIGHTERS {
				ff := &frame.fighters[side]
				if !ff.active || ff.health <= 0 || (ff.kits & net.SSF3_KIT_BERSERK) == 0 do continue
				local := (offline && side == 0) || (!offline && ff.slot != net.SSF3_NO_SLOT && ff.slot == u8(match.me))
				if (ff.kits & net.SSF3_KIT_PREDATOR) != 0 && !local do continue
				if (int(v.game.world.tick) + side * 5) % 3 != 0 do continue
				sol := &v.game.world.soldiers[sim.Soldier_Id(side)]
				if !sol.active || sol.vitals.dead do continue
				joints := sim.soldier_pose(v.game.resources.animations, sol, sol.body.pos)
				anchor := (joints[0] + joints[1]) * 0.5
				torso := anchor + ((joints[9] + joints[10]) * 0.5 - anchor) * sim.FIGHT_GOSTEK_SCALE
				draw.sparks_berserk_blood(&v.sparks, torso, sol.body.velocity)
			}
		}
		for side in 0 ..< net.SSF3_MAX_FIGHTERS {
			if !v.corpse_active[side] do continue
			out: sim.Tick_Output
			sim.corpse_update(&v.game.world, &v.game.resources, sim.Soldier_Id(side), &out)
		}
		draw.sparks_tick(&v.sparks, &v.game, &v.art, nil, nil)
	}

	draw.snapshot_take(&v.before, &v.game.world)
	draw.frame_build(&v.frame, &v.before, &v.game, 1.0, nil, &v.art)
	return true
}
