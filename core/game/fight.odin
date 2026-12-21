package game

import "../resources"

import "../utils"

// Super Soldat Mates (SSM): the real Soldat maps it
// picks from at random, one per match, with the two starting spots for each. The maps
// ship no Soldat spawn points, so the stage starts are given here on their main
// platforms, slightly above the surface; the arena settles the fighters onto the map's
// own polygons before the round starts.

FIGHT_MAP_COUNT :: 6
FIGHT_MAX_FIGHTERS :: 6
FIGHT_SIM_SPEED_NUM :: 1 // one core simulation step per 60Hz server tick (1:1 Soldat speed)
FIGHT_SIM_SPEED_DEN :: 1
FIGHT_MAP_SCALE :: f32(2.0 / 3.0) // the fight maps are 1.5x smaller than original; gosteks and movement stay 1:1
FIGHT_JET_SCALE :: f32(0.0075) // Super Soldat Mates jets carry 0.75% of the map's real fuel (effectively none)
FIGHT_SOLDIER_GRAVITY_SCALE :: f32(1.0) // stock Soldat soldier gravity (no map-scale compensation)
FIGHT_WEAPON_DROP_TICKS :: 171 // twice the previous 343-tick rate, rounded to whole ticks (about 2.9s)
FIGHT_KIT_DROP_TICKS :: 30 * TICK_RATE
FIGHT_INITIAL_WEAPONS :: 4 // guns already lying on the floor when a fight starts
FIGHT_LIVES :: 3
FIGHT_ROUND_SECONDS :: 90
FIGHT_SHIELD_TICKS :: 30 // 0.5s of blocking damage
FIGHT_SHIELD_COOLDOWN_TICKS :: 120 // 2s between shield uses
FIGHT_RESPAWN_TICKS :: 300 // 5s wait before a stock respawns
FIGHT_RESPAWN_SHIELD_TICKS :: 300 // 5s spawn shield after a stock loss
FIGHT_RESPAWN_ABOVE :: f32(300) // respawn this far above the living fighters
FIGHT_GOSTEK_SCALE :: f32(1) // native Soldat gostek, hitbox, bullet and drop scale
FIGHT_DAMAGE_SCALE :: f32(0.2) // all Super Soldat Mates damage is one fifth of its weapon/base value
FIGHT_USSOCOM_DAMAGE_SCALE :: f32(0.2) // USSOCOM is one fifth of normal, before FIGHT_DAMAGE_SCALE
FIGHT_AK_DAMAGE_SCALE :: f32(0.6) // AK-74 does three times USSOCOM's bullet damage (1.5x the old value)
FIGHT_CHAINSAW_DAMAGE :: f32(13.5) // chainsaw stock 9, +50%
FIGHT_KNIFE_HEAD_MULTIPLIER :: f32(3.0) // knife headshots are twice the old 1.5x head damage
FIGHT_RUGER_DAMAGE :: f32(25.0) // Ruger torso hit: 25% of a full life, before the 1.5/0.5 part modifiers
FIGHT_BARRETT_DAMAGE :: f32(50.0) // Barrett torso hit: 50% of a full life, before the part modifiers
FIGHT_DESERT_EAGLES_DAMAGE :: f32(4.9) // each Desert Eagles bullet: 7% * 0.7 of a full life, before the part modifiers
FIGHT_WEAPON_GRAVITY_SCALE :: f32(1.2) // loose Fight Game weapons fall a little heavier
FIGHT_DAMAGE_CAP :: f32(50.0) // LAW blasts hit for (and are capped at) 50% of a life
FIGHT_M79_DAMAGE_CAP :: f32(100.0) // M79 blasts hit for (and are capped at) a full life
FIGHT_WEAPON_PICKUP_RADIUS :: f32(18)
FIGHT_KIT_PICKUP_RADIUS :: f32(26)
FIGHT_WEAPON_LIFETIME_TICKS :: 10 * TICK_RATE
FIGHT_WEAPON_PICKUP_RESIST_TICKS :: 30
FIGHT_KNIFE_LIFETIME_TICKS :: 600 * TICK_RATE // knives are melee and stay around
FIGHT_MULTI_WINDOW_TICKS :: 4 * TICK_RATE // double/triple/multi-kill window, in simulation ticks

Fight_Map :: struct {
	name:   string,
	title:  string,
	spawns: [2]utils.Vec2,
	starts: [6]utils.Vec2, // up to six fighters, spread along the main stage
}

FIGHT_MAPS := [FIGHT_MAP_COUNT]Fight_Map{
	{
		name = "SMB_PeachsCastle",
		title = "PEACH'S CASTLE",
		spawns = {{-140, -8}, {-84, -8}},
		starts = {{-140, -8}, {-84, -8}, {-28, -8}, {28, -8}, {84, -8}, {140, -8}},
	},
	{
		name = "SMB_SectorZ",
		title = "SECTOR Z",
		spawns = {{-140, -16}, {-84, -16}},
		starts = {{-140, -16}, {-84, -16}, {-28, -16}, {28, -16}, {84, -16}, {140, -16}},
	},
	{
		name = "SMB_DreamLand",
		title = "DREAM LAND",
		spawns = {{-224, -40}, {224, -40}},
		starts = {{-224, -40}, {224, -40}, {-320, -40}, {-64, -40}, {64, -40}, {320, -40}},
	},
	{
		name = "SMB_HyruleCastle",
		title = "HYRULE CASTLE",
		spawns = {{-165, 36}, {250, 36}},
		starts = {{-165, 36}, {250, 36}, {-260, 36}, {-50, 36}, {60, 36}, {320, 36}},
	},
	{
		name = "SMB_PlanetZebes",
		title = "PLANET ZEBES",
		spawns = {{-400, 0}, {400, 0}},
		starts = {{-400, 0}, {400, 0}, {-240, 0}, {-80, 0}, {80, 0}, {240, 0}},
	},
	{
		name = "SMB_SaffronCity",
		title = "SAFFRON CITY",
		spawns = {{-240, -20}, {240, -20}},
		starts = {{-240, -20}, {240, -20}, {-140, -20}, {-40, -20}, {40, -20}, {140, -20}},
	},
}

// A stock respawn comes down from the sky over the stage. Some fight maps have solid
// decoration overhead (Peach's castle bricks); nudge the x along the stage until the
// spawn point is clear, or lift it above the obstruction, so the parachute is not born
// inside a polygon.
fight_respawn_clear :: proc(polymap: ^resources.Poly_Map, preferred: utils.Vec2, min_x, max_x: f32) -> utils.Vec2 {
	lo := min(min_x, max_x) + 20
	hi := max(min_x, max_x) - 20
	if lo > hi do return preferred
	if _, inside := resources.inside_solid(polymap, preferred, false); !inside do return preferred
	for i in 0 ..< 16 {
		side := f32(1) if i % 2 == 0 else f32(-1)
		offset := side * f32(i / 2 + 1) * 32
		candidate := utils.Vec2{clamp(preferred.x + offset, lo, hi), preferred.y}
		if _, inside := resources.inside_solid(polymap, candidate, false); !inside do return candidate
	}
	pos := preferred
	for _ in 0 ..< 32 {
		pos.y -= 24
		if _, inside := resources.inside_solid(polymap, pos, false); !inside do return pos
	}
	return preferred
}

// The info of a fight map by file name (without .pms), if it is one of the six.
fight_map_by_name :: proc(name: string) -> (info: Fight_Map, ok: bool) {
	for m in FIGHT_MAPS {
		if m.name == name do return m, true
	}
	return {}, false
}

// The display title of a fight map; the file name itself when unknown.
fight_map_title :: proc(name: string) -> string {
	if info, ok := fight_map_by_name(name); ok do return info.title
	return name
}

// A random map index from the server's or trainer's own Rng.
fight_map_pick :: proc(rng: ^Rng) -> int {
	return rng_below(rng, FIGHT_MAP_COUNT)
}

// A fighter's team slot: every slot is distinct, so all six can hurt one another in a
// free-for-all. None at the end still wounds (the core skips only equal non-None teams).
fight_team :: proc(index: int) -> resources.Team {
	switch index {
	case 0: return .Alpha
	case 1: return .Bravo
	case 2: return .Charlie
	case 3: return .Delta
	}
	return .None
}

// The weapons that fall from the sky, in the order they are rolled.
FIGHT_SECONDARY_WEAPONS :: [12]resources.Weapon{
	.USSOCOM, .Desert_Eagles, .AK74, .Ruger77, .Barrett, .LAW,
	.M79, .Spas12, .Chainsaw, .Knife, .Shuriken, .Lightsaber,
}

// The ammo a landed gun starts with in the Fight Game. USSOCOM has twelve bullets,
// Desert Eagles three trigger pulls (each a pair of 7% bullets), the AK-74 ten, the
// Ruger two, the LAW uncharged (no rocket), the M79 uncharged (one grenade loaded by R),
// the Barrett uncharged (one round loaded by R), the Spas-12 three shells, the chainsaw
// fifty charges; knife and
// shuriken keep their normal Soldat amounts. The last round removes the gun from hand.
fight_secondary_ammo :: proc(weapon: resources.Weapon, resources: ^Resources) -> i32 {
	#partial switch weapon {
	case .USSOCOM:       return 12
	case .Desert_Eagles: return 3
	case .AK74:          return 10
	case .Ruger77:       return 2
	case .Barrett:       return 0
	case .LAW:      return 0
	case .M79:      return 0
	case .Spas12:   return 3
	case .Chainsaw: return 50
	}
	return resources.weapons[weapon].stats.ammo
}

// The guns with fixed pickups do not reload or recharge in the Fight Game: their pickup's
// ammo is all they ever have. LAW and M79 come uncharged (0 rounds) but can be loaded with
// the normal reload key; LAW then fires when crouched or prone, while M79 fires standing
// and its single round removes the gun. Knife and shuriken behave normally too.
fight_secondary_no_recharge :: proc(weapon: resources.Weapon) -> bool {
	#partial switch weapon {
	case .USSOCOM, .Desert_Eagles, .AK74, .Ruger77, .Spas12, .Chainsaw:
		return true
	}
	return false
}

// The kits that fall 30 seconds after a round starts, and every 30 seconds after.
Fight_Kit_Kind :: enum u8 {
	None,
	Berserk,
	Vest,
	Predator,
}

FIGHT_KIT_COUNT :: 2
FIGHT_BERSERK_TICKS :: 7 * TICK_RATE
FIGHT_PREDATOR_TICKS :: 14 * TICK_RATE

// The next kit in the cycle: Berserk, then Predator, then again. Vest remains an enum
// value only so the wire's kit kind numbers do not shift for existing clients.
fight_kit_cycle :: proc(index: int) -> Fight_Kit_Kind {
	if index % FIGHT_KIT_COUNT == 0 do return .Berserk
	return .Predator
}

fight_kit_title :: proc(kind: Fight_Kit_Kind) -> string {
	switch kind {
	case .Berserk:  return "BERSERK KIT"
	case .Vest:     return "VEST KIT"
	case .Predator: return "PREDATOR KIT"
	case .None:
	}
	return ""
}
