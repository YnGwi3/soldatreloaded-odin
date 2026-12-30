package game

import sa "core:container/small_array"

// The referee: what only the machine with authority (the server) does. It judges the
// events of a step into rulings and applies each at once, so a soldier killed by a
// bullet is dead before the things move, as in Soldat.

// What the machine with authority has that others don't.
Authority :: struct {
	history: History,
}

// Judges the events not yet judged, in the order they happened. A hit lands as the C
// game's wounds pass lands it: its shove and its spray on every machine, and with
// authority the wound, before the next hit's shove (a soldier it kills is not shoved by
// the next).
judge :: proc(world: ^World, resources: ^Resources, authority: ^Authority, out: ^Tick_Output) {
	// the deaths asked from outside land first, as the C game's mail is read before the
	// tick's own
	for asked in sa.slice(&world.kills_asked) {
		soldier := &world.soldiers[asked.soldier]
		if !soldier.active || soldier.vitals.dead do continue
		hit_land(world, resources, authority, Hit{
			shooter = asked.soldier,
			target  = asked.soldier,
			weapon  = .Punch, // none: the original's HealthHit with a What of -1 (ServerCommands.pas)
			amount  = BRUTAL_KILL_WOUND if asked.brutal else KILL_WOUND,
			pos     = soldier.body.pos,
		}, out, full_wave = asked.full_wave)
	}
	sa.clear(&world.kills_asked)

	events := sa.slice(&out.events)
	for event in events[out.judged:] {
		#partial switch e in event {
		case Hit:     hit_land(world, resources, authority, e, out)
		case Suicide: hit_land(world, resources, authority, suicide_hit(world, e.soldier), out)
		}
	}
	out.judged = len(events)

	// a stuck shuriken a soldier walked up to is taken up again
	for &bullet, i in world.bullets {
		if bullet.active && bullet.style == .Shuriken && bullet.stuck do judge_shuriken_pickup(world, resources, Bullet_Id(i), authority, out)
	}
}

// The server's tick on every soldier, whoever moves it: the dead respawned when their
// time is up, and those off the map at once; spawn protection running out. Then the
// waves' clock, after the tick's deaths, as in OpenSoldat's frame.
judge_lives :: proc(world: ^World, resources: ^Resources, out: ^Tick_Output) {
	defer {
		world.wave -= 1
		if world.wave < 1 do world.wave = wave_time(world)
	}
	for &soldier, i in world.soldiers {
		if !soldier.active || soldier.team == .Spectator do continue // neither alive nor to be respawned
		id := Soldier_Id(i)
		vitals := &soldier.vitals

		if vitals.dead {
			// a corpse slid off the map (CheckSkeletonOutOfBounds) is placed again at once;
			// else the count runs out, checked before it is counted down
			corpse := &world.corpses[i]
			if vitals.respawn_counter < 1 || (corpse.active && corpse_out_of_bounds(world.polymap, corpse)) {
				judge_respawn(world, resources, id, out)
			} else {
				vitals.respawn_counter -= 1
			}
			continue
		}
		if soldier_out_of_bounds(world.polymap, soldier.body.pos) {
			judge_respawn(world, resources, id, out)
			continue
		}

		if vitals.cease_fire > -1 do vitals.cease_fire -= 1
	}
}

// How often the dead come back together (UpdateWaveRespawnTime): a second a player,
// spectators and bots too; past the minimum wave, the maximum outright, as OpenSoldat
// has it. Less the minimum, which every death waits besides; a tick at least, so at the
// defaults, with one or two players, each death waits the minimum alone.
@(private = "file")
wave_time :: proc(world: ^World) -> i32 {
	players: i32
	for soldier in world.soldiers do if soldier.active do players += 1
	time := players * TICK_RATE
	if time > world.rules.respawn_min_wave do time = world.rules.respawn_max_wave
	return max(time - world.rules.respawn_min_wave, 1)
}

// A new life on one of the team's spawn points, with the guns chosen, of those on (a
// bot's choice is its profile's, which the host never checked).
@(private = "file")
judge_respawn :: proc(world: ^World, resources: ^Resources, id: Soldier_Id, out: ^Tick_Output) {
	soldier := &world.soldiers[id]
	pos := soldier_spawn_point(world, id, soldier.team)
	loadout := loadout_allowed(soldier.loadout, world.rules.guns_off)
	if world.rules.force_rope do loadout.gear = .Rope
	respawn := Respawn {
		target    = id,
		life      = soldier.vitals.life + 1,
		team      = soldier.team,
		primary   = loadout.primary,
		secondary = loadout.secondary,
		gear      = loadout.gear,
		pos       = pos,
	}
	rule(world, resources, respawn, out)
}

// Records a ruling and carries it out.
rule :: proc(world: ^World, resources: ^Resources, ruling: Ruling, out: ^Tick_Output) {
	sa.push_back(&out.rulings, ruling)
	apply_ruling(world, resources, ruling)
}

// A hit lands (the C game's damage_apply): its shove and spray on every machine, then,
// where this machine decides, its wound.
@(private = "file")
hit_land :: proc(world: ^World, resources: ^Resources, authority: ^Authority, hit: Hit, out: ^Tick_Output, full_wave := false) {
	if !world.soldiers[hit.target].active do return
	soldier_shove(world, resources, hit)
	if authority != nil do judge_hit(world, resources, hit, out, full_wave)
}

// A death asked for from outside the step: by the player's own word (/kill), or an
// admin's. The original's /kill is a wound of 150 by the gun in hand, which kills
// without tearing the body apart; /brutalkill one of 3423, which does. Landed by the
// referee at the next step; nothing for one not alive. full_wave makes that death wait
// the whole respawn_max_wave alone, instead of joining the wave running, without
// moving anyone else's wait: /kill's.
Kill_Asked :: struct {
	soldier:   Soldier_Id,
	brutal:    bool,
	full_wave: bool,
}

KILL_WOUND :: 150.0
BRUTAL_KILL_WOUND :: 3423.0

world_ask_kill :: proc(world: ^World, id: Soldier_Id, brutal: bool, full_wave := false) {
	if sa.space(world.kills_asked) > 0 do sa.push_back(&world.kills_asked, Kill_Asked{id, brutal, full_wave})
}

// Suicide is a hit on oneself, applied like any other, and a brutal one.
@(private = "file")
suicide_hit :: proc(world: ^World, id: Soldier_Id) -> Hit {
	return {shooter = id, target = id, weapon = .Punch, amount = 4.0 * DEFAULT_HEALTH, pos = world.soldiers[id].body.pos}
}

// Whether a hit wounds at all: a teammate's doesn't, though it still shoves. There is no
// friendly fire.
wounds :: proc(world: ^World, hit: Hit) -> bool {
	target := &world.soldiers[hit.target]
	attacker := &world.soldiers[hit.shooter]
	if target.team != .None && target.team == attacker.team && hit.target != hit.shooter do return false
	return true
}

// What a hit would take off its target's health: none where it does not wound. Every
// machine asks it, to foresee a kill a bullet goes on through. The Fight Game's per-team
// Berserk and other damage multipliers apply here, so kills are foreseen with them too.
hit_damage :: proc(world: ^World, hit: Hit) -> f32 {
	if !wounds(world, hit) do return 0
	// The map's special polygons hit their victim with itself: that is not an attack,
	// even though its part marker is the same 12 a headshot uses.
	polygon_hit := hit.shooter == hit.target && hit.part == POLYGON_HIT_PART
	// A Fight Game shield blocks attack/blast/bullet damage, but not the map's deadly
	// floor or lava.
	if world.rules.shield[hit.target] && !polygon_hit do return 0
	amount := hit.amount
	// The Fight Game's stock damage: a landed punch takes 35% of one life, the knife
	// (thrown or held) 50%, the chainsaw 9% a hit; those hits are then cut to one fifth,
	// so a punch takes 7% and a knife 10%. M79 and LAW blasts are full-force hits capped
	// at 50% of a life. Head shots take 1.5x, legs and feet half for guns; map polygons
	// keep their own lethal hits.
	if world.rules.fight_flat_damage && !polygon_hit {
		fixed_percent := false
		#partial switch hit.weapon {
		case .Punch:                             amount = 35.0
		case .Knife, .Thrown_Knife, .Lightsaber: amount = 50.0
		case .Chainsaw:                          amount = FIGHT_CHAINSAW_DAMAGE
		case .Ruger77:
			amount, fixed_percent = FIGHT_RUGER_DAMAGE, true
		case .Barrett:
			amount, fixed_percent = FIGHT_BARRETT_DAMAGE, true
		case .Desert_Eagles:
			amount, fixed_percent = FIGHT_DESERT_EAGLES_DAMAGE, true
		case .M79:                               amount = FIGHT_M79_DAMAGE_CAP
		case .LAW:                               amount = FIGHT_DAMAGE_CAP
		}
		if hit.weapon != .M79 && hit.weapon != .LAW {
			if hit.weapon == .USSOCOM {
				amount *= FIGHT_USSOCOM_DAMAGE_SCALE
			} else if hit.weapon == .AK74 {
				amount *= FIGHT_AK_DAMAGE_SCALE
			}
			if hit.part == 12 {
				amount *= FIGHT_KNIFE_HEAD_MULTIPLIER if hit.weapon == .Knife || hit.weapon == .Thrown_Knife else 1.5
			} else if hit.part >= 1 && hit.part <= 4 {
				amount *= 0.5
			}
			if !fixed_percent do amount *= FIGHT_DAMAGE_SCALE
		}
	}
	if scale := world.rules.damage_dealt[hit.shooter]; scale > 0 do amount *= scale
	if scale := world.rules.damage_taken[hit.target]; scale > 0 do amount *= scale
	// LAW blasts stay capped at 50% after kit multipliers; M79 is capped at a full life.
	if world.rules.fight_flat_damage && !polygon_hit && (hit.weapon == .M79 || hit.weapon == .LAW) {
		cap := FIGHT_M79_DAMAGE_CAP if hit.weapon == .M79 else FIGHT_DAMAGE_CAP
		amount = min(amount, cap)
	}
	return amount
}

// The wound of a hit, and the death of a soldier it leaves below 1. A corpse is wounded
// too, which is what tears it apart, but dies once. A wound of less than none heals: a
// regenerating polygon's, as the original's HealthHit takes its -2 (soldier_hurt keeps
// the health at its fullest).
@(private = "file")
judge_hit :: proc(world: ^World, resources: ^Resources, hit: Hit, out: ^Tick_Output, full_wave := false) {
	if hit.amount == 0 || !wounds(world, hit) do return
	target := &world.soldiers[hit.target]
	damage := Damage {
		attacker      = hit.shooter,
		target        = hit.target,
		weapon        = hit.weapon,
		amount        = hit_damage(world, hit),
		part          = hit.part,
		pos           = hit.pos,
		health_before = target.vitals.health,
	}
	rule(world, resources, damage, out)
	// The lightsaber swings at knife/punch speed but can land a damaging hit only once
	// per cooldown; a blocked or zero-damage hit starts none.
	if hit.weapon == .Lightsaber && damage.amount > 0 && hit.shooter != hit.target &&
	   int(hit.shooter) < len(world.soldiers) {
		attacker := &world.soldiers[hit.shooter]
		if attacker.arsenal.primary.weapon == .Lightsaber &&
		   attacker.arsenal.primary.fire_count < LIGHTSABER_HIT_COOLDOWN {
			attacker.arsenal.primary.fire_count = LIGHTSABER_HIT_COOLDOWN
		}
	}
	if target.vitals.dead || target.vitals.health >= 1.0 do return

	// whether the body burns (Sprites.pas Die, "Fire on from bullet")
	fire: u8
	#partial switch hit.weapon {
	case .M79:          if rng_below(&world.rng, 8) == 0 do fire = 2
	case .Frag_Grenade: if rng_below(&world.rng, 12) == 0 do fire = 4
	}
	// the killer's tally with this kill, a suicide's one less (soldier_kill)
	kills := world.soldiers[hit.shooter].tally.kills
	kills = kills + 1 if hit.shooter != hit.target else max(kills - 1, 0)
	// a death joins the wave running; a /kill waits the whole longest wave instead,
	// leaving the wave and everyone else's wait where they are
	respawn := world.wave + world.rules.respawn_min_wave
	if full_wave do respawn = world.rules.respawn_max_wave
	rule(world, resources, Kill {
		killer    = hit.shooter,
		target    = hit.target,
		weapon    = hit.weapon,
		pos       = target.body.pos,
		part      = hit.part,
		impact    = hit.impact,
		fire      = fire,
		distance  = hit.distance,
		airtime   = hit.airtime,
		ricochets = hit.ricochets,
		respawn   = respawn,
		kills     = kills,
	}, out)
}
