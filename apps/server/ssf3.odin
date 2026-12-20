package server

import "core:container/small_array"
import "core:log"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// The Super Soldat Mates (SSF3 in the code and wire): the waiting room's stock
// free-for-all for up to six fighters, played on one of six real Soldat fight maps
// (game.FIGHT_MAPS), picked at random each match, with core soldier movement and weapons.
//
// The gather server runs one lobby while the gather phase is Idle. Joining puts a signed-in
// player in the roster (up to six; the rest wait in the queue). The first round starts when
// two are in, and later joiners enter the live round. The fight opens with everyone under
// parachutes and some guns already on the floor. A round is 1:30 with 3 stocks; deaths
// wait 5 seconds then respawn under a parachute behind a 5-second shield. The fighter with
// the most round points wins (+2 a kill, +1 the top damage dealer on a selfkill, -1 a
// selfkill; ties to kills, stocks then less damage). A match ends after its single round;
// the winner stays as the waiting champion and the others leave the roster (they may
// rejoin). The ~4-second Match_End holds the result.
//
// Leaving during a live match forfeits the leaver's stocks; the others carry on until one
// remains. If the lobby empties it goes inactive. SSF3 runs independently of the
// waiting-room deathmatch: they share the idle waiting room and can run at the same time.
// A player joins one or the other, but a gather starting cancels the unfinished SSF3 match
// and ends the deathmatch without rating them.
//
// Separate from gather MMR, ssf3_ratings is written in one transaction per finished
// match: every participant's kills, deaths, damage, shots and win are added and their
// free-for-all TrueSkill rating is updated from their kills (the deathmatch mechanic).
// Practice and matches without kills record no rating movement; guests/missing accounts or
// a DB failure keep the game result and log the error.
//
// The wire: Msg_SSF3_Action (reliable) for join/leave/practice, Msg_SSF3_Input
// (unreliable) from the fighters, Msg_SSF3_State (reliable) on every change and on
// hello, and Msg_SSF3_Frame (unreliable) every tick while a match exists, to everyone
// joined (spectators included).

// Tunables. The timer numbers are chosen for a 60-tick server.
SSF3_ROUND_SECONDS :: game.FIGHT_ROUND_SECONDS
SSF3_COUNTDOWN_TICKS :: 3 * game.TICK_RATE
SSF3_ROUND_END_TICKS :: 2 * game.TICK_RATE
SSF3_MATCH_END_TICKS :: 4 * game.TICK_RATE
SSF3_INPUT_WINDOW :: 25 // ticks a special's directional sequence stays valid
SSF3_MAX_ROUNDS :: 1
SSF3_ROUND_WINS :: 1
SSF3_START_HEALTH :: 100
SSF3_STAGE_MIN :: f32(0.0)
SSF3_STAGE_MAX :: f32(2000.0)
SSF3_START_X_0 :: f32(500.0)
SSF3_START_X_1 :: f32(1500.0)
SSF3_BLOCK_DAMAGE_PERCENT :: i32(20)
SSF3_PROJECTILE_Y :: f32(165.0) // chest/hand height (the stage's y_scale, not the feet)
SSF3_PROJECTILE_HALF_WIDTH :: f32(40.0)
SSF3_PROJECTILE_HALF_HEIGHT :: f32(26.0)
SSF3_HAND_HEIGHT :: f32(165.0) // standing hand height above the feet, in stage units
SSF3_HAND_FORWARD :: f32(40.0) // standing hand reach ahead of the feet
SSF3_HURT_PAD :: f32(3.0) // gostek hurtbox padding around its skeleton
SSF3_CORE_X_SCALE :: f32(9.0) // core gostek horizontal units -> SSF3 stage units
SSF3_CORE_Y_SCALE :: f32(11.7) // core gostek vertical units -> SSF3 stage units
SSF3_JET_BOOST_SPEED :: f32(18.214) // horizontal burst on the normal Soldat jet/backflip move
SSF3_SECONDARY_COOLDOWN :: 180             // 3 seconds at 60 ticks/s

SSF3_QUEUE_MAX :: net.SSF3_QUEUE_MAX
SSF3_PROJECTILES_MAX :: net.SSF3_PROJECTILES_MAX
SSF3_NO_SLOT :: net.SSF3_NO_SLOT
SSF3_FIGHTER_COUNT :: net.SSF3_FIGHTER_COUNT
SSF3_DUMMY_NAME :: "Training Dummy"

// ── The simulation's data ─────────────────────────────────────────────────────────

// A projectile in flight (Hadouken or Yoga Fire). `owner` is the fighter index (0/1).
SSF3_Projectile :: struct {
	active:    bool,
	owner:     u8,
	x, y:      f32,
	vx:        f32,
	kind:      u8, // character / special flavour, for the client's colour and shape
	damage:    i32,
	hitstun:   int,
	blockstun: int,
	pushback:  f32,
}

// One fighter during a match. Up to six roster players fight free-for-all; index 0 is
// the champion, 1 the challenger, 2..5 the extra fighters.
SSF3_Fighter_Sim :: struct {
	active:         bool, // taking part in the current match (practice's dummy included)
	slot:           u8,
	account_id:     i64, // captured at match start, for the rating write
	name:           net.Name,
	character:      net.SSF3_Fighter, // legacy gostek archetype (derived from the primary power)
	primary_power:  net.SSF3_Primary_Power,
	secondary_power: net.SSF3_Secondary_Power,
	x, y:           f32,
	vx:             f32, // horizontal velocity, mirrored from the core soldier
	vy:             f32,
	facing_left:    bool,
	health:         i32,
	state:          net.SSF3_Fighter_State,
	attack:         net.SSF3_Attack,
	attack_frame:   int, // ticks since the attack began
	attack_hit:     bool,
	attack_spawned: bool,
	hitstun:        int,
	blockstun:      int,
	blocking:       bool,
	grounded:       bool,
	crouching:      bool,
	jetting:        bool, // the jet is firing this tick (frame.jetting: flames)
	fuel:           u8, // jet fuel left, 0..100
	legs:           u8, // core Soldat legs animation id and frame
	legs_frame:     u8,
	body_anim:      u8, // core Soldat body animation id and frame
	body_frame:     u8,
	attack_dir:     f32, // facing direction when the attack started (+1 right, -1 left)
	// The core gostek's current hurtbox in stage coordinates, refreshed from its pose each
	// tick. Attacks test this box rather than the fighter's feet point, so jumping and
	// crouching actually move the body out of a strike.
	hurt_x0, hurt_x1, hurt_y0, hurt_y1: f32,
	secondary_cd:   int, // ticks until the secondary power is ready; 0 ready
	combo:          u8, // current combo count of the exchange (on both frames)
	input:          net.Msg_SSF3_Input,
	prev_input:     net.Msg_SSF3_Input,
	hist:           [SSF3_INPUT_WINDOW]u8, // facing-relative direction symbols, oldest first
	hist_len:       int,
	weapon:         res.Weapon, // the core primary slot in hand (the Super Soldat Mates's secondary)
	ammo:           u16, // charges/bullets left in the held weapon
	aim_x, aim_y:   f32, // unit aim direction
	berserk_ticks:  int,
	predator_ticks: int,
	lives:          u8, // stocks left in the round (3 at the start)
	kills:          i32, // kills this round
	points:         i32, // round score: 2 a kill, +1 top damage on a suicide, -1 a selfkill
	damage_taken:   i32, // total health lost this round, for the 90s tie-break
	shield_ticks:   int, // remaining shield-up ticks (0.5s, or 5s after a stock loss)
	shield_cd:      int, // ticks until the shield may be used again
	respawn_ticks:  int, // ticks left before a lost stock comes back
	death_health:   i32, // core health at death (negative: gore tiers)
	death_part:     u8,  // core hit part at death, for the corpse's cuts
	death_vx:       f32,
	death_vy:       f32,
	parachute:      bool, // hanging from a respawn parachute
}

// A Berserk or Predator kit falling or lying on the stage of the Super Soldat Mates.
// The Vest enum value is kept for wire compatibility but is no longer dropped.
SSF3_Kit_Drop :: struct {
	active:  bool,
	kind:    game.Fight_Kit_Kind,
	x, y:    f32,
	vy:      f32,
	resting: bool,
	timeout: int,
}

// One account's Super Soldat Mates stats in the match being played, kept by account so a
// fighter who leaves and is replaced still gets the match's numbers saved. Mirrors the
// waiting-room deathmatch's Gather_DM_Player.
SSF3_Match_Player :: struct {
	account_id:   i64,
	name:         net.Name,
	kills:        i64,
	deaths:       i64,
	damage_dealt: i64,
	damage_taken: i64,
	headshots:    i64,
	shots_fired:  i64,
	shots_hit:    i64,
	won:          i64,
}

// The whole SSF3 lobby and, while a match exists, its simulation and last result.
SSF3 :: struct {
	active:            bool,
	phase:             net.SSF3_Phase,
	practice:          bool, // solo practice against the Training Dummy
	map_name:          net.Map_Name, // the fight map chosen for this match/practice
	round:             int, // 1..3, current/next round
	champion:          net.SSF3_Player,
	challenger:        net.SSF3_Player,
	roster:            [game.FIGHT_MAX_FIGHTERS]net.SSF3_Player,
	roster_count:      int,
	queue:             [SSF3_QUEUE_MAX]net.SSF3_Player,
	queue_count:       int,
	champion_rounds:   u8,
	challenger_rounds: u8,
	// While Countdown/Fighting/Round_End/Match_End: the match's up to six fighters and
	// their projectiles.
	fighters:          [game.FIGHT_MAX_FIGHTERS]SSF3_Fighter_Sim,
	round_wins:        [game.FIGHT_MAX_FIGHTERS]u8,
	kit_drops:         [net.SSF3_KIT_DROPS_MAX]SSF3_Kit_Drop,
	kit_cycle:         int,
	weapon_drop_timer: int,
	kit_drop_timer:    int,
	projectiles:       [SSF3_PROJECTILES_MAX]SSF3_Projectile,
	sfx:               [net.SSF3_SFX_MAX]net.SSF3_Sfx,
	sfx_count:         int,
	sfx_serial:        u32,
	sim_accum:         int, // fractional simulation steps (now 1 step per 60Hz tick)
	kill_streak:       [game.FIGHT_MAX_FIGHTERS]u8,
	kill_streak_tick:  [game.FIGHT_MAX_FIGHTERS]u32,
	match_players:     [MAX_PLAYERS]SSF3_Match_Player,
	damage_by:         [game.FIGHT_MAX_FIGHTERS][game.FIGHT_MAX_FIGHTERS]i32, // [victim][attacker] this life
	match_player_count: int,
	match_started_at:  i64,
	match_recorded:    bool,
	timer:             u16, // ticks left in the current phase or round
	total_health:      [game.FIGHT_MAX_FIGHTERS]i32, // health left summed over finished rounds
	// Last match result, held during Match_End and cleared for the next match/waiting.
	winner_slot:       u8,
	winner_name:       net.Name,
	winner_fighter:    net.SSF3_Fighter,
	loser_name:        net.Name,
	loser_fighter:     net.SSF3_Fighter,
	winner_mmr:        u32,
	loser_mmr:         u32,
	winner_gain:       i32,
	state_dirty:       bool,
}

// ── Small helpers ─────────────────────────────────────────────────────────────────

// Queue a Super Soldat Mates sound cue for the next frame (shot, hit, death, explosion, wall,
// pickup or respawn), capped to what one frame carries.
ssf3_sfx_add :: proc(s: ^SSF3, kind: net.SSF3_Sfx_Kind, weapon: res.Weapon, pos: utils.Vec2, owner := u8(net.SSF3_NO_SLOT), victim := u8(net.SSF3_NO_SLOT)) {
	if kind == .None || s.sfx_count >= net.SSF3_SFX_MAX do return
	s.sfx[s.sfx_count] = {kind = kind, weapon = weapon, owner = owner, victim = victim, x = pos.x, y = pos.y}
	s.sfx_count += 1
}

ssf3_player_empty :: proc() -> net.SSF3_Player {
	return net.SSF3_Player{slot = SSF3_NO_SLOT, fighter = .Ryu, primary_power = .Hadouken, secondary_power = .Shoryuken}
}

// The solo practice opponent: a real dummy on the wire (name and fighter) but no player
// slot, so no input, account, queue place or rating can ever belong to it.
ssf3_dummy_player :: proc() -> net.SSF3_Player {
	p := net.SSF3_Player{slot = SSF3_NO_SLOT, fighter = .Ryu, primary_power = .Hadouken, secondary_power = .Shoryuken}
	utils.short_string_set(&p.name, SSF3_DUMMY_NAME)
	return p
}

ssf3_player_present :: proc(p: net.SSF3_Player) -> bool {
	return p.slot != SSF3_NO_SLOT
}

// A player entry for `slot` with the chosen powers. `fighter` is the legacy gostek
// archetype used by the DB history and base normal stats; it follows the primary power.
ssf3_player_of :: proc(sv: ^Server, slot: game.Soldier_Id, primary: net.SSF3_Primary_Power, secondary: net.SSF3_Secondary_Power) -> net.SSF3_Player {
	p := net.SSF3_Player{
		slot = u8(slot),
		fighter = ssf3_character_for_primary(primary),
		name = sv.players[slot].name,
		primary_power = primary,
		secondary_power = secondary,
	}
	return p
}

ssf3_clear_roles :: proc(s: ^SSF3) {
	s.champion = ssf3_player_empty()
	s.challenger = ssf3_player_empty()
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.roster[i] = ssf3_player_empty()
	s.roster_count = 0
	for i in 0 ..< SSF3_QUEUE_MAX do s.queue[i] = ssf3_player_empty()
	s.queue_count = 0
}

// Keep the legacy champion/challenger and their round counters in step with the roster
// for clients that still read them.
ssf3_sync_legacy :: proc(s: ^SSF3) {
	s.champion = s.roster[0] if s.roster_count > 0 else ssf3_player_empty()
	s.challenger = s.roster[1] if s.roster_count > 1 else ssf3_player_empty()
	s.champion_rounds = s.round_wins[0] if s.roster_count > 0 else 0
	s.challenger_rounds = s.round_wins[1] if s.roster_count > 1 else 0
}

ssf3_roster_add :: proc(sv: ^Server, slot: game.Soldier_Id, primary: net.SSF3_Primary_Power, secondary: net.SSF3_Secondary_Power) -> int {
	s := &sv.gather.ssf3
	if s.roster_count >= game.FIGHT_MAX_FIGHTERS do return -1
	idx := s.roster_count
	s.roster[idx] = ssf3_player_of(sv, slot, primary, secondary)
	s.roster_count += 1
	ssf3_sync_legacy(s)
	return idx
}

ssf3_roster_find :: proc(s: ^SSF3, slot: u8) -> int {
	for i in 0 ..< s.roster_count {
		if s.roster[i].slot == slot do return i
	}
	return -1
}

ssf3_roster_remove_at :: proc(s: ^SSF3, index: int) {
	if index < 0 || index >= s.roster_count do return
	for i in index ..< s.roster_count - 1 do s.roster[i] = s.roster[i + 1]
	s.roster_count -= 1
	s.roster[s.roster_count] = ssf3_player_empty()
	ssf3_sync_legacy(s)
}

ssf3_active_fighter_count :: proc(s: ^SSF3) -> int {
	count := 0
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active && s.fighters[i].health > 0 do count += 1
	}
	return count
}

ssf3_active_fighter_indices :: proc(s: ^SSF3) -> int {
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active do return i
	}
	return -1
}

// Fighters still in the stock match (a stock left), including one who just lost a
// life and is being placed back at a stage start.
ssf3_living_with_lives :: proc(s: ^SSF3) -> int {
	count := 0
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active && s.fighters[i].lives > 0 do count += 1
	}
	return count
}

// The only fighter with a stock left; -1 when none or several.
ssf3_sole_with_lives :: proc(s: ^SSF3) -> int {
	found := -1
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active && s.fighters[i].lives > 0 {
			if found >= 0 do return -1
			found = i
		}
	}
	return found
}

// The only fighter still standing (health above zero), or -1.
ssf3_sole_alive_index :: proc(s: ^SSF3) -> int {
	found := -1
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active && s.fighters[i].health > 0 {
			if found >= 0 do return -1
			found = i
		}
	}
	return found
}

ssf3_clear_result :: proc(s: ^SSF3) {
	s.winner_slot = SSF3_NO_SLOT
	s.winner_name = {}
	s.winner_fighter = .Ryu
	s.loser_name = {}
	s.loser_fighter = .Ryu
	s.winner_mmr = 0
	s.loser_mmr = 0
	s.winner_gain = 0
}

ssf3_mark_dirty :: proc(s: ^SSF3) {
	s.state_dirty = true
}

// Pick one of the six fight maps at random for the next match/practice.
ssf3_pick_map :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	idx := game.fight_map_pick(&sv.rng)
	utils.short_string_set(&s.map_name, game.FIGHT_MAPS[idx].name)
	s.state_dirty = true
}

// Whether `slot` is currently the champion, the challenger, or waiting in the queue.
ssf3_is_participant :: proc(s: ^SSF3, slot: u8) -> bool {
	if ssf3_roster_find(s, slot) >= 0 do return true
	for i in 0 ..< s.queue_count {
		if s.queue[i].slot == slot do return true
	}
	return false
}

ssf3_slot_online :: proc(sv: ^Server, p: net.SSF3_Player) -> bool {
	if !ssf3_player_present(p) do return false
	if int(p.slot) >= MAX_PLAYERS do return false
	return sv.players[game.Soldier_Id(p.slot)].joined
}

ssf3_pop_queue :: proc(s: ^SSF3) -> net.SSF3_Player {
	p := s.queue[0]
	for i in 0 ..< s.queue_count - 1 do s.queue[i] = s.queue[i + 1]
	s.queue_count -= 1
	s.queue[s.queue_count] = ssf3_player_empty()
	return p
}

ssf3_queue_remove_at :: proc(s: ^SSF3, index: int) {
	if index < 0 || index >= s.queue_count do return
	for i in index ..< s.queue_count - 1 do s.queue[i] = s.queue[i + 1]
	s.queue_count -= 1
	s.queue[s.queue_count] = ssf3_player_empty()
}

ssf3_queue_find :: proc(s: ^SSF3, slot: u8) -> int {
	for i in 0 ..< s.queue_count {
		if s.queue[i].slot == slot do return i
	}
	return -1
}

// The live match slot of a player, if it is one of the active fighters.
ssf3_fighter_index :: proc(s: ^SSF3, slot: game.Soldier_Id) -> int {
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active && s.fighters[i].slot == u8(slot) do return i
	}
	return -1
}

// ── State and frame on the wire ───────────────────────────────────────────────────

ssf3_state_of :: proc(sv: ^Server) -> net.Msg_SSF3_State {
	s := &sv.gather.ssf3
	m: net.Msg_SSF3_State
	m.active = s.active
	m.phase = s.phase
	m.practice = s.practice
	m.map_name = s.map_name
	m.round = u8(clamp(s.round, 1, SSF3_MAX_ROUNDS))
	m.queue_count = u8(clamp(s.queue_count, 0, SSF3_QUEUE_MAX))
	for i in 0 ..< s.queue_count do m.queue[i] = s.queue[i]
	m.roster_count = u8(clamp(s.roster_count, 0, game.FIGHT_MAX_FIGHTERS))
	for i in 0 ..< s.roster_count {
		m.roster[i] = s.roster[i]
		if int(s.roster[i].slot) < game.MAX_PLAYERS {
			m.roster_looks[i] = sv.game.world.soldiers[game.Soldier_Id(s.roster[i].slot)].player.look
		}
	}
	ssf3_sync_legacy(s)
	m.champion = s.champion
	m.challenger = s.challenger
	m.champion_rounds = s.champion_rounds
	m.challenger_rounds = s.challenger_rounds
	m.winner_slot = s.winner_slot
	m.winner_name = s.winner_name
	m.winner_fighter = s.winner_fighter
	m.loser_name = s.loser_name
	m.loser_fighter = s.loser_fighter
	m.winner_mmr = s.winner_mmr
	m.loser_mmr = s.loser_mmr
	m.winner_gain = s.winner_gain
	return m
}

ssf3_tell_state :: proc(sv: ^Server, peer: net.Peer) {
	m := ssf3_state_of(sv)
	net.net_send_message(peer, .SSF3_State, net.msg_ssf3_state, &m)
}

// Send the current SSF3 state reliably to every joined player.
ssf3_send_state :: proc(sv: ^Server) {
	for &player in sv.players {
		if !player.joined do continue
		ssf3_tell_state(sv, player.peer)
	}
}

// Send the state if it changed since the last flush, and clear the flag.
ssf3_flush_state :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if !s.state_dirty do return
	s.state_dirty = false
	ssf3_send_state(sv)
}

ssf3_frame_timer :: proc(f: ^SSF3_Fighter_Sim) -> u16 {
	switch f.state {
	case .Attack: return u16(clamp(f.attack_frame, 0, 65535))
	case .Hit:    return u16(clamp(f.hitstun, 0, 65535))
	case .Block:  return u16(clamp(f.blockstun, 0, 65535))
	case .Idle, .Walk, .Jump, .Crouch, .KO, .Prone, .Roll, .Cannon:
	}
	return 0
}

ssf3_frame_of :: proc(sv: ^Server) -> net.Msg_SSF3_Frame {
	s := &sv.gather.ssf3
	m: net.Msg_SSF3_Frame
	m.phase = s.phase
	m.round = u8(clamp(s.round, 1, SSF3_MAX_ROUNDS))
	m.timer_ticks = s.timer
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		e := &m.fighters[i]
		e.active = f.active
		e.slot = f.slot
		e.lives = f.lives
		e.points = f.points
		e.shield = f.shield_ticks > 0
		e.parachute = f.parachute
		e.character = f.character
		e.x = f.x
		e.y = f.y
		e.facing_left = f.facing_left
		e.health = u16(clamp(f.health, 0, 65535))
		e.state = f.state
		e.attack = f.attack
		e.timer = ssf3_frame_timer(f)
		e.hitstun = u16(clamp(f.hitstun, 0, 65535))
		e.blocking = f.blocking
		e.combo = f.combo
		e.secondary_cd = u16(clamp(f.secondary_cd, 0, 65535))
		e.jetting = f.jetting
		e.fuel = f.fuel
		e.legs = f.legs
		e.legs_frame = f.legs_frame
		e.body = f.body_anim
		e.body_frame = f.body_frame
		e.primary_power = f.primary_power
		e.secondary_power = f.secondary_power
		e.weapon = f.weapon
		e.ammo = f.ammo
		if f.berserk_ticks > 0 do e.kits |= net.SSF3_KIT_BERSERK
		if f.predator_ticks > 0 do e.kits |= net.SSF3_KIT_PREDATOR
		e.aim_x, e.aim_y = f.aim_x, f.aim_y
		e.death_health = f.death_health
		e.death_part = f.death_part
		e.death_vx, e.death_vy = f.death_vx, f.death_vy
	}
	for i in 0 ..< SSF3_PROJECTILES_MAX {
		p := &s.projectiles[i]
		e := &m.projectiles[i]
		e.active = p.active
		e.owner = p.owner
		e.x = p.x
		e.y = p.y
		e.kind = p.kind
	}
	// Weapon things lying in the arena world (drops and landed knives).
	drop_i := 0
	for &thing in sv.ssf3_arena.world.things {
		if thing.kind != .Weapon || drop_i >= net.SSF3_DROPS_MAX do continue
		mid := (thing.points[0] + thing.points[1]) * 0.5
		e := &m.drops[drop_i]
		e.active = true
		e.weapon = thing.weapon
		e.x, e.y = mid.x, mid.y
		e.flip = thing.flip
		e.angle = game.thing_angle(&thing)
		drop_i += 1
	}
	for &drop, i in s.kit_drops {
		if !drop.active do continue
		m.kits[i] = {active = true, kind = drop.kind, x = drop.x, y = drop.y}
	}
	bullet_i := 0
	for &bullet in sv.ssf3_arena.world.bullets {
		if !bullet.active || bullet_i >= net.SSF3_BULLETS_MAX do continue
		e := &m.bullets[bullet_i]
		e.active = true
		e.owner = u8(bullet.owner)
		e.weapon = bullet.weapon
		e.x, e.y = bullet.pos.x, bullet.pos.y
		e.vx, e.vy = bullet.velocity.x, bullet.velocity.y
		e.timeout = u16(clamp(bullet.timeout, 0, 65535))
		e.stuck = bullet.stuck
		bullet_i += 1
	}
	m.sfx_count = u8(clamp(s.sfx_count, 0, net.SSF3_SFX_MAX))
	for i in 0 ..< int(m.sfx_count) do m.sfx[i] = s.sfx[i]
	return m
}

ssf3_match_phase :: proc(phase: net.SSF3_Phase) -> bool {
	switch phase {
	case .Countdown, .Fighting, .Round_End, .Match_End:
		return true
	case .Inactive, .Waiting:
		return false
	}
	return false
}

// Send one frame to every joined player (spectators included) while a match exists.
ssf3_send_frame_if_match :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if !ssf3_match_phase(s.phase) do return
	m := ssf3_frame_of(sv)
	m.sfx_serial = s.sfx_serial
	s.sfx_serial += 1
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .SSF3_Frame, net.msg_ssf3_frame, &m)
	if bytes == nil do return
	for &player in sv.players {
		if !player.joined do continue
		net.net_send(player.peer, .SSF3_Frame, bytes)
	}
}

// ── Movement input ────────────────────────────────────────────────────────────────

// The core movement buttons of an SSF3 input. The jet is held; prone is a fresh press,
// as Soldat's one-shot prone button. Attack buttons in the wire input are ignored: SSF3
// is movement-only on the real map for now.
ssf3_move_buttons :: proc(input: net.Msg_SSF3_Input, new_prone: bool) -> game.Buttons {
	buttons: game.Buttons
	if (input.dir & net.SSF3_INPUT_LEFT) != 0 do buttons += {.Left}
	if (input.dir & net.SSF3_INPUT_RIGHT) != 0 do buttons += {.Right}
	if (input.dir & net.SSF3_INPUT_UP) != 0 do buttons += {.Jump}
	if (input.dir & net.SSF3_INPUT_DOWN) != 0 do buttons += {.Crouch}
	if (input.extra & net.SSF3_INPUT_JET) != 0 do buttons += {.Jet}
	if new_prone do buttons += {.Prone}
	return buttons
}

// ── Match and round lifecycle ─────────────────────────────────────────────────────

// Reset one fighter's simulation values without touching whether it is active.
ssf3_fighter_reset_values :: proc(f: ^SSF3_Fighter_Sim, i: int) {
	f.x = SSF3_START_X_0 if i == 0 else SSF3_START_X_1
	f.y = 0.0
	f.vx = 0.0
	f.vy = 0.0
	f.facing_left = i % 2 == 1
	f.health = SSF3_START_HEALTH
	f.state = .Idle
	f.attack = .None
	f.attack_frame = 0
	f.attack_hit = false
	f.attack_spawned = false
	f.hitstun = 0
	f.blockstun = 0
	f.blocking = false
	f.grounded = true
	f.crouching = false
	f.jetting = false
	f.fuel = 0
	f.legs = 0
	f.legs_frame = 1
	f.body_anim = 0
	f.body_frame = 1
	f.attack_dir = 0.0
	f.secondary_cd = 0
	f.combo = 0
	f.input = {}
	f.prev_input = {}
	f.hist_len = 0
	f.weapon = .Punch
	f.aim_x, f.aim_y = 0, 0
	f.berserk_ticks = 0
	f.predator_ticks = 0
	f.shield_ticks = 0
	f.shield_cd = 0
	f.respawn_ticks = 0
}

ssf3_reset_round_state :: proc(s: ^SSF3) {
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		ssf3_fighter_reset_values(&s.fighters[i], i)
		s.fighters[i].lives = game.FIGHT_LIVES
		s.fighters[i].damage_taken = 0
		s.fighters[i].kills = 0
		s.fighters[i].points = 0
	}
	s.damage_by = {}
	s.projectiles = {}
	s.kit_drops = {}
	s.kit_cycle = 0
	s.weapon_drop_timer = game.FIGHT_WEAPON_DROP_TICKS
	s.kit_drop_timer = game.FIGHT_KIT_DROP_TICKS
	s.sim_accum = 0
	s.kill_streak = {}
	s.kill_streak_tick = {}
}

ssf3_setup_fighters :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if s.map_name.length == 0 do ssf3_pick_map(sv)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		f.active = false
		f.slot = SSF3_NO_SLOT
		f.name = {}
		f.account_id = 0
		f.character = .Ryu
		f.primary_power = .Hadouken
		f.secondary_power = .Shoryuken
	}
	count := min(s.roster_count, game.FIGHT_MAX_FIGHTERS)
	if s.practice do count = min(count, 1)
	for i in 0 ..< count {
		p := s.roster[i]
		f := &s.fighters[i]
		f.active = true
		f.slot = p.slot
		f.character = p.fighter
		f.primary_power = p.primary_power
		f.secondary_power = p.secondary_power
		f.name = p.name
		if int(p.slot) < MAX_PLAYERS {
			pl := &sv.players[game.Soldier_Id(p.slot)]
			if pl.joined do f.account_id = pl.account_id
		}
	}
	if s.practice {
		f := &s.fighters[1]
		f.active = true
		f.slot = SSF3_NO_SLOT
		f.character = .Ryu
		f.primary_power = .Hadouken
		f.secondary_power = .Shoryuken
		utils.short_string_set(&f.name, SSF3_DUMMY_NAME)
		f.account_id = 0
	}
	ssf3_reset_round_state(s)
	ssf3_arena_reset(sv)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active {
			ssf3_arena_mirror(sv, i)
			if !s.practice do _ = ssf3_fighter_match_player(s, i)
		}
	}
}

// Start a match between the current roster's fighters: reset the score, put them on the
// stage and open the 3-second Countdown.
ssf3_begin_match :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	ssf3_pick_map(sv)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.round_wins[i] = 0
	s.champion_rounds = 0
	s.challenger_rounds = 0
	s.round = 1
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.total_health[i] = 0
	ssf3_clear_result(s)
	s.match_players = {}
	s.match_player_count = 0
	s.match_started_at = i64(time.to_unix_seconds(time.now()))
	s.match_recorded = false
	ssf3_setup_fighters(sv)
	ssf3_arena_open_drop(sv)
	s.phase = .Countdown
	s.timer = u16(SSF3_COUNTDOWN_TICKS)
	s.state_dirty = true
}

// Start solo practice against the Training Dummy: the champion stays, challenger becomes
// the dummy, and the normal Countdown/Fighting machinery runs. No round wins or result.
ssf3_start_practice :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	// Practice is the champion alone against the dummy.
	if s.roster_count > 1 {
		keep := s.roster[0]
		for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.roster[i] = ssf3_player_empty()
		s.roster[0] = keep
		s.roster_count = 1
	}
	ssf3_sync_legacy(s)
	s.practice = true
	s.challenger = ssf3_dummy_player()
	ssf3_begin_match(sv)
	s.state_dirty = true
	ssf3_flush_state(sv)
}

// Stop practice: back to the champion waiting alone. Champion stays, dummy and any live
// practice state are cleared, rounds back to zero.
ssf3_stop_practice :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.practice = false
	s.challenger = ssf3_player_empty()
	ssf3_sync_legacy(s)
	s.phase = .Waiting
	s.round = 1
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.round_wins[i] = 0
	s.champion_rounds = 0
	s.challenger_rounds = 0
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.total_health[i] = 0
	s.timer = 0
	ssf3_reset_round_state(s)
	ssf3_arena_reset(sv)
	ssf3_clear_result(s)
	s.state_dirty = true
	ssf3_flush_state(sv)
}

ssf3_begin_fighting :: proc(s: ^SSF3) {
	s.phase = .Fighting
	s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		f.prev_input = f.input // a button held from the countdown isn't a new press
		f.hist_len = 0
	}
	s.state_dirty = true
}

ssf3_start_next_round :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.round += 1
	ssf3_reset_round_state(s)
	ssf3_arena_reset(sv)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].active do ssf3_arena_mirror(sv, i)
	}
	s.phase = .Countdown
	s.timer = u16(SSF3_COUNTDOWN_TICKS)
	s.state_dirty = true
}

// End the current round: credit the round win (or none for a draw), add both fighters'
// remaining health to the match total for the tie-break, and open the 2-second Round_End.
ssf3_finish_round :: proc(s: ^SSF3, winner: int) {
	if winner >= 0 && winner < game.FIGHT_MAX_FIGHTERS {
		if s.round_wins[winner] < 255 do s.round_wins[winner] += 1
	}
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if f.active do s.total_health[i] += max(f.health, i32(0))
		if f.health <= 0 {
			f.health = 0
			f.state = .KO
		} else {
			f.state = .Idle
		}
		f.attack = .None
		f.attack_frame = 0
		f.attack_hit = false
		f.attack_spawned = false
		f.hitstun = 0
		f.blockstun = 0
		f.blocking = false
		f.combo = 0
		f.attack_dir = 0.0
		f.secondary_cd = 0
		f.input = {}
		f.prev_input = {}
		f.hist_len = 0
	}
	s.projectiles = {}
	s.kit_drops = {}
	ssf3_sync_legacy(s)
	s.phase = .Round_End
	s.timer = u16(SSF3_ROUND_END_TICKS)
	s.state_dirty = true
}

// One stock round (1:30): the round's winner is already chosen by last player standing
// or by lives then damage at the clock. Decide the match from that single round.
ssf3_after_round :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	winner, tied := -1, false
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.round_wins[i] == 0 do continue
		if winner >= 0 {
			tied = true
		} else {
			winner = i
		}
	}
	if winner >= 0 && !tied {
		ssf3_finish_decisive(sv, winner)
	} else {
		ssf3_finish_draw(sv)
	}
}

// ── Rating writes ─────────────────────────────────────────────────────────────────

SSF3_Rating_Result :: struct {
	ok:            bool,
	winner_before: i32,
	winner_after:  i32,
	gain:          i32,
}

// One row of ssf3_ratings: a free-for-all TrueSkill rating and the career counters behind
// its deathmatch-style leaderboard entry.
SSF3_DB_Row :: struct {
	mmr:          i64,
	mu:           f64,
	sigma:        f64,
	games:        i64,
	wins:         i64,
	losses:       i64,
	kills:        i64,
	deaths:       i64,
	damage_dealt: i64,
	damage_taken: i64,
	headshots:    i64,
	shots_fired:  i64,
	shots_hit:    i64,
}

ssf3_fighter_name :: proc(f: net.SSF3_Fighter) -> string {
	switch f {
	case .Ryu:     return "Ryu"
	case .Ken:     return "Ken"
	case .Blanka:  return "Blanka"
	case .Dhalsim: return "Dhalsim"
	}
	return "Ryu"
}

// The legacy gostek archetype for a primary power (DB history and normal stats).
ssf3_character_for_primary :: proc(primary: net.SSF3_Primary_Power) -> net.SSF3_Fighter {
	switch primary {
	case .Hadouken:         return .Ryu
	case .Shoryuken:        return .Ken
	case .Electric_Thunder: return .Blanka
	case .Yoga_Fire:        return .Dhalsim
	}
	return .Ryu
}

// The same melee/throw ratios the training builder shows: projectiles and throws deal
// 80% of their base damage, melee powers full damage.
ssf3_MELEE_POWER_RATIO :: f32(1.0)
ssf3_THROW_POWER_RATIO :: f32(0.8)

ssf3_power_damage :: proc(base: i32, throw: bool) -> i32 {
	ratio := ssf3_THROW_POWER_RATIO if throw else ssf3_MELEE_POWER_RATIO
	return i32(f32(base) * ratio + 0.5)
}

ssf3_primary_power_damage :: proc(primary: net.SSF3_Primary_Power) -> i32 {
	switch primary {
	case .Hadouken:         return ssf3_power_damage(11, true)
	case .Shoryuken:        return ssf3_power_damage(14, false)
	case .Electric_Thunder: return ssf3_power_damage(10, false)
	case .Yoga_Fire:        return ssf3_power_damage(12, true)
	}
	return 0
}

ssf3_secondary_power_damage :: proc(secondary: net.SSF3_Secondary_Power) -> i32 {
	switch secondary {
	case .Shoryuken:      return ssf3_power_damage(15, false)
	case .Hadouken:       return ssf3_power_damage(12, true)
	case .Rolling_Attack: return ssf3_power_damage(13, false)
	case .Yoga_Flame:     return ssf3_power_damage(13, false)
	}
	return 0
}

ssf3_primary_power_of :: proc(f: net.SSF3_Fighter) -> net.SSF3_Primary_Power {
	switch f {
	case .Ryu:     return .Hadouken
	case .Ken:     return .Shoryuken
	case .Blanka:  return .Electric_Thunder
	case .Dhalsim: return .Yoga_Fire
	}
	return .Hadouken
}

ssf3_secondary_power_of :: proc(f: net.SSF3_Fighter) -> net.SSF3_Secondary_Power {
	switch f {
	case .Ryu:     return .Shoryuken
	case .Ken:     return .Hadouken
	case .Blanka:  return .Rolling_Attack
	case .Dhalsim: return .Yoga_Flame
	}
	return .Shoryuken
}

ssf3_db_read_row :: proc(conn: ^Sqlite, account_id: i64) -> (row: SSF3_DB_Row, ok: bool) {
	row = {mmr = 1000, mu = TRUESKILL_MU, sigma = TRUESKILL_SIGMA}
	stmt := gdb_prepare(conn, `
		SELECT mmr, mu, sigma, games, wins, losses, kills, deaths,
		       damage_dealt, damage_taken, headshots, shots_fired, shots_hit
		FROM ssf3_ratings WHERE account_id = ?`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return row, false
	found, good := gdb_step(stmt)
	if !good do return row, false
	if found {
		row.mmr = gdb_col_i64(stmt, 0)
		row.mu = gdb_col_f64(stmt, 1)
		row.sigma = gdb_col_f64(stmt, 2)
		row.games = gdb_col_i64(stmt, 3)
		row.wins = gdb_col_i64(stmt, 4)
		row.losses = gdb_col_i64(stmt, 5)
		row.kills = gdb_col_i64(stmt, 6)
		row.deaths = gdb_col_i64(stmt, 7)
		row.damage_dealt = gdb_col_i64(stmt, 8)
		row.damage_taken = gdb_col_i64(stmt, 9)
		row.headshots = gdb_col_i64(stmt, 10)
		row.shots_fired = gdb_col_i64(stmt, 11)
		row.shots_hit = gdb_col_i64(stmt, 12)
	}
	return row, true
}

ssf3_db_save_row :: proc(conn: ^Sqlite, account_id: i64, row: SSF3_DB_Row, now: i64) -> bool {
	stmt, prepared := gdb_prepare(conn, `
		INSERT OR REPLACE INTO ssf3_ratings (
			account_id, mmr, mu, sigma, games, wins, losses, kills, deaths,
			damage_dealt, damage_taken, headshots, shots_fired, shots_hit, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
	if !prepared || stmt == nil do return false
	defer gdb_finalize(stmt)
	good := gdb_bind_i64(stmt, 1, account_id) &&
		gdb_bind_i64(stmt, 2, row.mmr) &&
		gdb_bind_f64(stmt, 3, row.mu) &&
		gdb_bind_f64(stmt, 4, row.sigma) &&
		gdb_bind_i64(stmt, 5, row.games) &&
		gdb_bind_i64(stmt, 6, row.wins) &&
		gdb_bind_i64(stmt, 7, row.losses) &&
		gdb_bind_i64(stmt, 8, row.kills) &&
		gdb_bind_i64(stmt, 9, row.deaths) &&
		gdb_bind_i64(stmt, 10, row.damage_dealt) &&
		gdb_bind_i64(stmt, 11, row.damage_taken) &&
		gdb_bind_i64(stmt, 12, row.headshots) &&
		gdb_bind_i64(stmt, 13, row.shots_fired) &&
		gdb_bind_i64(stmt, 14, row.shots_hit) &&
		gdb_bind_i64(stmt, 15, now)
	if good do _, good = gdb_step(stmt)
	return good
}

// Record one completed Super Soldat Mates match: every participant's kills/deaths/damage
// and win, and the separate free-for-all TrueSkill rating updated from their kills (the
// same mechanic as the waiting-room deathmatch). The caller owns nothing; this wraps its
// writes in one transaction. A match with no kills still records the stats, but moves no
// rating; the same is true of deathmatch.
ssf3_db_record_match :: proc(db: ^Gather_DB, players: []SSF3_Match_Player, winner_account: i64, ended_at: i64) -> (res: SSF3_Rating_Result) {
	if db.conn == nil || len(players) == 0 || len(players) > MAX_PLAYERS do return
	if !gather_db_begin(db) do return
	ok := true
	rows: [MAX_PLAYERS]SSF3_DB_Row
	ratings: [MAX_PLAYERS]TrueSkill_Rating
	kills: [MAX_PLAYERS]i64
	max_kills: i64
	winner_index := -1
	for p, i in players {
		if p.account_id == 0 do continue // impossible: participants are accounts, kept for parity
		row, row_ok := ssf3_db_read_row(db.conn, p.account_id)
		if !row_ok {
			ok = false
			break
		}
		rows[i] = row
		ratings[i] = {row.mu, row.sigma}
		kills[i] = p.kills
		if p.kills > max_kills do max_kills = p.kills
		if p.account_id == winner_account do winner_index = i
	}
	rated := ok && max_kills > 0
	if rated && !trueskill_ffa_update(ratings[:len(players)], kills[:len(players)]) do ok = false
	winner_before, winner_after: i64
	if ok {
		for p, i in players {
			row := rows[i]
			if p.account_id == winner_account do winner_before = row.mmr
			if rated {
				row.mu = ratings[i].mu
				row.sigma = ratings[i].sigma
				row.mmr = i64(trueskill_mmr(row.mu))
			}
			row.games += 1
			if p.won != 0 {
				row.wins += 1
			} else {
				row.losses += 1
			}
			row.kills += p.kills
			row.deaths += p.deaths
			row.damage_dealt += p.damage_dealt
			row.damage_taken += p.damage_taken
			row.headshots += p.headshots
			row.shots_fired += p.shots_fired
			row.shots_hit += p.shots_hit
			if p.account_id == winner_account do winner_after = row.mmr
			if !ssf3_db_save_row(db.conn, p.account_id, row, ended_at) {
				ok = false
				break
			}
		}
	}
	if !ok {
		gather_db_rollback(db)
		return {}
	}
	if !gather_db_commit(db) {
		gather_db_rollback(db)
		return {}
	}
	res = {
		ok = true,
		winner_before = i32(winner_before),
		winner_after = i32(winner_after),
		gain = i32(winner_after - winner_before),
	}
	if winner_index < 0 {
		res.winner_before = 0
		res.winner_after = 0
		res.gain = 0
	}
	return
}

// Record the finished match from the server's per-account tally. Called once, before the
// Match_End roster is cleared. Returns zero when practice or already recorded.
ssf3_record_match :: proc(sv: ^Server, winner_index: int) -> (res: SSF3_Rating_Result) {
	s := &sv.gather.ssf3
	if s.practice || s.match_recorded || sv.gather.db.conn == nil do return
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if s.fighters[i].account_id != 0 do _ = ssf3_fighter_match_player(s, i)
	}
	if s.match_player_count == 0 do return
	winner_account: i64
	if winner_index >= 0 && winner_index < game.FIGHT_MAX_FIGHTERS do winner_account = s.fighters[winner_index].account_id
	for i in 0 ..< s.match_player_count do s.match_players[i].won = 0
	if winner_account != 0 {
		for i in 0 ..< s.match_player_count {
			if s.match_players[i].account_id == winner_account do s.match_players[i].won = 1
		}
	}
	now := i64(time.to_unix_seconds(time.now()))
	res = ssf3_db_record_match(&sv.gather.db, s.match_players[:s.match_player_count], winner_account, now)
	s.match_recorded = true
	return
}

// ── Finishing a match ─────────────────────────────────────────────────────────────

// End the match with a decisive winner (a KO/timeout/tie-break win or a forfeit). The
// winner becomes champion, the loser leaves the system, the rating is written, and the
// 4-second Match_End holds the result.
ssf3_finish_decisive :: proc(sv: ^Server, winner_index: int) {
	s := &sv.gather.ssf3
	if s.practice do return // practice never rates or records a result
	if winner_index < 0 || winner_index >= game.FIGHT_MAX_FIGHTERS do return
	w := &s.fighters[winner_index]
	loser_index := -1
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if i == winner_index do continue
		if s.fighters[i].active || s.fighters[i].slot != SSF3_NO_SLOT {
			loser_index = i
			break
		}
	}
	l := &s.fighters[loser_index] if loser_index >= 0 else nil
	s.winner_slot = w.slot
	s.winner_name = w.name
	s.winner_fighter = w.character
	if l != nil {
		s.loser_name = l.name
		s.loser_fighter = l.character
	} else {
		s.loser_name = {}
		s.loser_fighter = .Ryu
	}
	s.winner_mmr = 0
	s.loser_mmr = 0
	s.winner_gain = 0
	if res := ssf3_record_match(sv, winner_index); res.ok {
		s.winner_mmr = u32(max(res.winner_after, i32(0)))
		s.winner_gain = res.gain
	} else if w.account_id != 0 && sv.gather.db.conn != nil {
		log.errorf("ssf3: the rating for account %d couldn't be saved", w.account_id)
	}

	// The winner stays as the sole roster player; the rest of the free-for-all has
	// left the system (they may rejoin). The Match_End pause holds the result.
	winner := net.SSF3_Player{slot = w.slot, fighter = w.character, name = w.name, primary_power = w.primary_power, secondary_power = w.secondary_power}
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		s.roster[i] = ssf3_player_empty()
		if i != winner_index {
			s.fighters[i].active = false
			s.fighters[i].health = 0
		}
	}
	s.roster[0] = winner
	s.roster_count = 1
	ssf3_sync_legacy(s)
	s.phase = .Match_End
	s.timer = u16(SSF3_MATCH_END_TICKS)
	s.state_dirty = true
}

// End the match as a draw: no rating is written; the champion stays and the drawn
// challenger returns to the back of the queue (or becomes a spectator if it is full).
ssf3_finish_draw :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if s.practice do return
	_ = ssf3_record_match(sv, -1)
	ssf3_clear_result(s)
	if s.roster_count > 0 {
		keeper := s.roster[0]
		for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
			s.roster[i] = ssf3_player_empty()
			if i > 0 {
				s.fighters[i].active = false
				s.fighters[i].health = 0
			}
		}
		s.roster[0] = keeper
		s.roster_count = 1
	} else {
		s.roster_count = 0
	}
	ssf3_sync_legacy(s)
	s.phase = .Match_End
	s.timer = u16(SSF3_MATCH_END_TICKS)
	s.state_dirty = true
}

// After Match_End: clear the result; if the champion is gone promote from the queue; the
// next queued challenger starts a new match or the champion waits alone.
ssf3_after_match_end :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.practice = false // practice never reaches Match_End, but never leak the flag into a lobby
	ssf3_clear_result(s)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		s.round_wins[i] = 0
		s.total_health[i] = 0
	}
	s.round = 1
	// The winner should be the sole roster player. If they left, the queue (or emptiness)
	// decides the next champion.
	if s.roster_count == 0 || !ssf3_slot_online(sv, s.roster[0]) {
		if s.queue_count > 0 {
			for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.roster[i] = ssf3_player_empty()
			s.roster[0] = ssf3_pop_queue(s)
			s.roster_count = 1
		} else {
			ssf3_deactivate(sv)
			return
		}
	}
	// Trim any stale roster entries, then take the next queued player as the challenger.
	for i in s.roster_count ..< game.FIGHT_MAX_FIGHTERS do s.roster[i] = ssf3_player_empty()
	if s.roster_count > 1 do s.roster_count = 1
	if s.queue_count > 0 {
		s.roster[1] = ssf3_pop_queue(s)
		s.roster_count = 2
		ssf3_sync_legacy(s)
		ssf3_begin_match(sv)
	} else {
		s.phase = .Waiting
		ssf3_sync_legacy(s)
		s.state_dirty = true
	}
}

// The champion left while no match was undecided (waiting, or the result pause): promote
// the next queued player, or start a new match with them, or go inactive when empty.
ssf3_promote_champion :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.practice = false // practice cannot survive a champion change
	s.projectiles = {}
	s.kit_drops = {}
	s.timer = 0
	ssf3_clear_result(s)
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		s.round_wins[i] = 0
		s.total_health[i] = 0
	}
	s.round = 1
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.roster[i] = ssf3_player_empty()
	s.roster_count = 0
	if s.queue_count > 0 {
		s.roster[0] = ssf3_pop_queue(s)
		s.roster_count = 1
		if s.queue_count > 0 {
			s.roster[1] = ssf3_pop_queue(s)
			s.roster_count = 2
			ssf3_sync_legacy(s)
			ssf3_begin_match(sv)
		} else {
			s.phase = .Waiting
			ssf3_sync_legacy(s)
			s.state_dirty = true
		}
	} else {
		ssf3_deactivate(sv)
	}
}

// ── Deactivation, cancellation and reset ──────────────────────────────────────────

// SSF3 has no participants left: it goes inactive. The deathmatch keeps its own round
// and pause state untouched; gather_dm_tick continues it independently.
ssf3_deactivate :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.active = false
	s.phase = .Inactive
	s.practice = false
	s.round = 1
	ssf3_clear_roles(s)
	ssf3_clear_result(s)
	s.champion_rounds = 0
	s.challenger_rounds = 0
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		s.round_wins[i] = 0
		s.total_health[i] = 0
	}
	s.projectiles = {}
	s.kit_drops = {}
	s.timer = 0
	s.state_dirty = true
	ssf3_flush_state(sv)
}

// A gather started (or the gather reset): clear SSF3 with no rating for an unfinished
// match. The gather's interrupt already ended the idle deathmatch and map.
ssf3_cancel :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	was := s.active || s.phase != .Inactive || s.winner_slot != SSF3_NO_SLOT || s.practice
	s^ = {}
	ssf3_clear_roles(s)
	ssf3_clear_result(s)
	s.phase = .Inactive
	s.round = 1
	s.state_dirty = was
	if was do ssf3_flush_state(sv)
}

// Initial state and gather reset to idle: SSF3 is inactive.
ssf3_reset :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	was := s.active || s.phase != .Inactive || s.winner_slot != SSF3_NO_SLOT || s.practice
	s^ = {}
	ssf3_clear_roles(s)
	ssf3_clear_result(s)
	s.phase = .Inactive
	s.round = 1
	s.state_dirty = was
	if was do ssf3_flush_state(sv)
}

// ── Player actions ────────────────────────────────────────────────────────────────

// A player leaves SSF3 of their own accord (.Leave): queued members just leave the queue;
// a waiting champion is replaced from the queue; a fighter leaving a match forfeits it.
ssf3_leave_internal :: proc(sv: ^Server, slot: game.Soldier_Id, announce: bool) -> bool {
	s := &sv.gather.ssf3
	if !s.active do return false
	n := u8(slot)
	qidx := ssf3_queue_find(s, n)
	if qidx >= 0 {
		ssf3_queue_remove_at(s, qidx)
		s.state_dirty = true
		if announce do tell(sv, slot, "You left the Super Soldat Mates queue.")
		return true
	}
	ri := ssf3_roster_find(s, n)
	if ri < 0 do return false
	if s.practice {
		// Leaving practice is leaving SSF3: no forfeit to the dummy and no rating.
		s.practice = false
		s.challenger = ssf3_player_empty()
		s.projectiles = {}
		s.kit_drops = {}
		s.timer = 0
		ssf3_promote_champion(sv)
		s.state_dirty = true
		return true
	}
	switch s.phase {
	case .Waiting, .Match_End:
		if s.roster_count > 0 && s.roster[ri].slot == n {
			// Remove the player from the lobby/result roster.
			ssf3_roster_remove_at(s, ri)
			s.state_dirty = true
			if s.roster_count == 0 {
				ssf3_promote_champion(sv)
			}
		}
	case .Countdown, .Fighting, .Round_End:
		// In a live match a leaver is knocked out at once and removed from the roster;
		// the other fighters carry on until one remains.
		if ri < game.FIGHT_MAX_FIGHTERS {
			f := &s.fighters[ri]
			f.health = 0
			f.state = .KO
			f.input = {}
			f.lives = 0
			f.active = false
			f.slot = SSF3_NO_SLOT
			if sv.ssf3_arena.ready do sv.ssf3_arena.world.soldiers[game.Soldier_Id(ri)].active = false
		}
		s.roster[ri] = ssf3_player_empty()
		ssf3_sync_legacy(s)
		s.state_dirty = true
		if ssf3_living_with_lives(s) <= 1 {
			winner := ssf3_sole_with_lives(s)
			if winner >= 0 {
				ssf3_finish_decisive(sv, winner)
			} else {
				ssf3_finish_draw(sv)
			}
		}
	case .Inactive:
	}
	return true
}

// A player leaves SSF3 of their own accord (.Leave).
ssf3_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	s := &sv.gather.ssf3
	if !s.active {
		tell(sv, slot, "The Super Soldat Mates isn't running.")
		return
	}
	if ssf3_leave_internal(sv, slot, false) {
		tell(sv, slot, "You left the Super Soldat Mates.")
		ssf3_flush_state(sv)
	} else {
		tell(sv, slot, "You're not in the Super Soldat Mates.")
	}
}

// .Select_Fighter: powers and specials were removed from SSF3, so there is nothing to
// change; old clients that still send it are told so harmlessly.
ssf3_select_powers :: proc(sv: ^Server, slot: game.Soldier_Id, primary_in: net.SSF3_Primary_Power, secondary_in: net.SSF3_Secondary_Power) {
	tell(sv, slot, "The Super Soldat Mates has no powers; fight with the weapons dropping from the sky.")
}

// .Practice: toggle solo practice against the Training Dummy. Inactive (or active with no
// champion): the sender joins as champion through the normal .Join activation path and
// practice starts. The waiting champion starts practice (keeping their current fighter),
// or stops it when already practising. Anyone else is told practice is unavailable.
ssf3_practice_action :: proc(sv: ^Server, slot: game.Soldier_Id, primary_in: net.SSF3_Primary_Power, secondary_in: net.SSF3_Secondary_Power) {
	s := &sv.gather.ssf3
	player := &sv.players[slot]
	n := u8(slot)
	primary, secondary := primary_in, secondary_in
	if int(primary) >= net.SSF3_PRIMARY_COUNT do primary = .Hadouken
	if int(secondary) >= net.SSF3_SECONDARY_COUNT do secondary = .Shoryuken

	if s.practice && s.champion.slot == n {
		ssf3_stop_practice(sv)
		tell(sv, slot, "Practice stopped.")
		return
	}

	if !s.active || !ssf3_player_present(s.champion) {
		if !s.active {
			s.practice = false // clear any stale flag; .Join activates cleanly
			ssf3_join(sv, slot, primary, secondary)
		} else {
			// Active without a champion (defensive): make the sender the champion first.
			s.practice = false
			if player.dm_joined do gather_dm_leave(sv, slot)
			if qidx := ssf3_queue_find(s, n); qidx >= 0 do ssf3_queue_remove_at(s, qidx)
			for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
				s.roster[i] = ssf3_player_empty()
				s.round_wins[i] = 0
				s.total_health[i] = 0
			}
			s.roster_count = 0
			ssf3_roster_add(sv, slot, primary, secondary)
			s.phase = .Waiting
			s.round = 1
			s.projectiles = {}
			s.kit_drops = {}
			ssf3_clear_result(s)
			s.state_dirty = true
		}
		if s.active && s.phase == .Waiting && s.champion.slot == n && !s.practice {
			ssf3_start_practice(sv)
			tell(sv, slot, "Practice started. Press Practice again to stop.")
		}
		return
	}

	if s.champion.slot == n && s.phase == .Waiting && !s.practice {
		ssf3_start_practice(sv)
		tell(sv, slot, "Practice started. Press Practice again to stop.")
		return
	}
	tell(sv, slot, "Practice is unavailable right now (only the waiting champion can start it).")
}

// .Join: the first participant becomes the waiting champion; the second becomes the
// challenger and starts a match after the Countdown; later joiners wait in the queue.
ssf3_join :: proc(sv: ^Server, slot: game.Soldier_Id, primary_in: net.SSF3_Primary_Power, secondary_in: net.SSF3_Secondary_Power) {
	g := &sv.gather
	s := &g.ssf3
	player := &sv.players[slot]
	primary, secondary := primary_in, secondary_in
	if int(primary) >= net.SSF3_PRIMARY_COUNT do primary = .Hadouken
	if int(secondary) >= net.SSF3_SECONDARY_COUNT do secondary = .Shoryuken
	if ssf3_is_participant(s, u8(slot)) {
		tell(sv, slot, "You're already in the Super Soldat Mates.")
		return
	}
	// A player plays one mini-game at a time: joining SSF3 leaves their own deathmatch
	// place, while the deathmatch continues for everyone else.
	if player.dm_joined do gather_dm_leave(sv, slot)
	if !s.active {
		// SSF3 starts alongside the idle deathmatch, which keeps its round and pause state.
		s.active = true
		s.phase = .Waiting
		ssf3_pick_map(sv)
		s.round = 1
		for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
			s.roster[i] = ssf3_player_empty()
			s.round_wins[i] = 0
			s.total_health[i] = 0
		}
		s.roster_count = 0
		s.queue_count = 0
		s.champion_rounds = 0
		s.challenger_rounds = 0
		s.projectiles = {}
		s.kit_drops = {}
		ssf3_clear_result(s)
		ssf3_roster_add(sv, slot, primary, secondary)
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You are the Super Soldat Mates champion. Waiting for a challenger.")
		return
	}
	if s.practice {
		// A real challenger ends solo practice and starts a normal match at once.
		s.practice = false
		if ssf3_roster_add(sv, slot, primary, secondary) < 0 {
			tell(sv, slot, "The Super Soldat Mates queue is full (8).")
			return
		}
		ssf3_begin_match(sv)
		ssf3_flush_state(sv)
		tell(sv, slot, "Practice ended. You joined the Super Soldat Mates.")
		return
	}
	switch s.phase {
	case .Inactive:
	case .Waiting:
		if s.roster_count == 0 || !ssf3_player_present(s.roster[0]) {
			for i in 0 ..< game.FIGHT_MAX_FIGHTERS do s.roster[i] = ssf3_player_empty()
			s.roster_count = 0
			ssf3_roster_add(sv, slot, primary, secondary)
			s.state_dirty = true
			ssf3_flush_state(sv)
			return
		}
		if ssf3_roster_add(sv, slot, primary, secondary) < 0 {
			tell(sv, slot, "The Super Soldat Mates is full (6); wait for the next match.")
			return
		}
		if s.roster_count >= 2 do ssf3_begin_match(sv)
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You joined the Super Soldat Mates.")
	case .Countdown, .Fighting, .Round_End:
		if s.roster_count < game.FIGHT_MAX_FIGHTERS {
			idx := ssf3_roster_add(sv, slot, primary, secondary)
			if idx >= 0 {
				p := s.roster[idx]
				f := &s.fighters[idx]
				f.active = true
				f.slot = p.slot
				f.character = p.fighter
				f.primary_power = p.primary_power
				f.secondary_power = p.secondary_power
				f.name = p.name
				f.account_id = player.account_id
				ssf3_fighter_reset_values(f, idx)
				f.lives = game.FIGHT_LIVES
				f.kills = 0
				f.points = 0
				f.damage_taken = 0
				s.damage_by[idx] = {}
				for v in 0 ..< game.FIGHT_MAX_FIGHTERS do s.damage_by[v][idx] = 0
				_ = ssf3_fighter_match_player(s, idx)
				ssf3_arena_initial_fighter(sv, idx)
				ssf3_arena_mirror(sv, idx)
				s.state_dirty = true
				ssf3_flush_state(sv)
				tell(sv, slot, "You joined the Super Soldat Mates.")
				return
			}
		}
		if s.queue_count >= SSF3_QUEUE_MAX {
			tell(sv, slot, "The Super Soldat Mates queue is full (8).")
			return
		}
		s.queue[s.queue_count] = ssf3_player_of(sv, slot, primary, secondary)
		s.queue_count += 1
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You joined the Super Soldat Mates queue.")
	case .Match_End:
		if s.queue_count >= SSF3_QUEUE_MAX {
			tell(sv, slot, "The Super Soldat Mates queue is full (8).")
			return
		}
		s.queue[s.queue_count] = ssf3_player_of(sv, slot, primary, secondary)
		s.queue_count += 1
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You joined the Super Soldat Mates queue.")
	}
}

// A player leaving the server: queue removal, champion promotion, or a forfeit win for
// the opponent when a fighter leaves an undecided match.
ssf3_player_left :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	if !g.enabled || !g.ssf3.active do return
	if ssf3_leave_internal(sv, slot, false) {
		g.ssf3.state_dirty = true
		ssf3_flush_state(sv)
	}
}

// .SSF3_Action from the line: join, leave or pick a fighter while the gather is idle.
ssf3_action :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if sv.gather.lobby {
		tell(sv, slot, "Super Soldat Mates is not available in the public lobby.")
		return
	}
	if !sv.gather.enabled {
		tell(sv, slot, "The Super Soldat Mates is the gather server's waiting room.")
		return
	}
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_SSF3_Action
	net.msg_kind(&b, &kind)
	net.msg_ssf3_action(&b, &m)
	if !net.buffer_done(&b) do return
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	if sv.gather.active || sv.gather.phase != .Idle {
		tell(sv, slot, "The Super Soldat Mates opens while the gather is idle.")
		return
	}
	switch m.action {
	case .Join:
		ssf3_join(sv, slot, m.primary_power, m.secondary_power)
	case .Leave:
		ssf3_leave(sv, slot)
	case .Select_Fighter:
		ssf3_select_powers(sv, slot, m.primary_power, m.secondary_power)
	case .Practice:
		ssf3_practice_action(sv, slot, m.primary_power, m.secondary_power)
	}
}

// .SSF3_Input from the line: unreliable fighter input; only the two current fighters'
// inputs are accepted.
ssf3_input :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if !sv.gather.enabled do return
	b := net.buffer_reader(e.data[:e.size])
	kind: net.Msg_Kind
	m: net.Msg_SSF3_Input
	net.msg_kind(&b, &kind)
	net.msg_ssf3_input(&b, &m)
	if !net.buffer_done(&b) do return
	player := &sv.players[slot]
	if !player.joined || player.account_id == 0 do return
	s := &sv.gather.ssf3
	if !s.active || !ssf3_match_phase(s.phase) do return
	if sv.gather.active || sv.gather.phase != .Idle do return
	idx := ssf3_fighter_index(s, slot)
	if idx < 0 do return
	s.fighters[idx].input = m
}

// The core buttons of a fight input: movement plus the held weapon's trigger.
// Light or secondary held fires/stabs/chainsaws; heavy (held) drops or throws the
// weapon, which is how the normal knife and shuriken are thrown.
ssf3_combat_buttons :: proc(input: net.Msg_SSF3_Input, new_prone, new_change, new_reload: bool) -> game.Buttons {
	buttons := ssf3_move_buttons(input, new_prone)
	if (input.buttons & (net.SSF3_INPUT_LIGHT | net.SSF3_INPUT_SECONDARY)) != 0 do buttons += {.Fire}
	if (input.buttons & net.SSF3_INPUT_HEAVY) != 0 do buttons += {.Drop}
	if new_change do buttons += {.Change}
	if new_reload do buttons += {.Reload}
	return buttons
}

// A kit starts falling high over the main stage. The two kits cycle Berserk and
// Predator, the first 30 seconds into the round.
ssf3_spawn_kit_drop :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	if !arena.ready do return
	slot := -1
	for &d, i in s.kit_drops {
		if !d.active {
			slot = i
			break
		}
	}
	if slot < 0 do return
	min_x, max_x := f32(1e9), f32(-1e9)
	for pos in arena.spawns {
		min_x, max_x = min(min_x, pos.x), max(max_x, pos.x)
	}
	x := min_x + (max_x - min_x) * game.rng_float(&arena.world.rng)
	s.kit_drops[slot] = {
		active  = true,
		kind    = game.fight_kit_cycle(s.kit_cycle),
		x       = x,
		y       = arena.ground_y - 420,
		timeout = game.FIGHT_KIT_DROP_TICKS * 2,
	}
	s.kit_cycle += 1
}

// Fall the kits, let a fighter walk into one, and turn it into its timed effect.
ssf3_step_kit_drops :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	arena := &sv.ssf3_arena
	for &drop in s.kit_drops {
		if !drop.active do continue
		if !drop.resting {
			drop.vy += arena.world.gravity
			drop.y += drop.vy
			if drop.y >= arena.ground_y {
				drop.y = arena.ground_y
				drop.vy = 0
				drop.resting = true
			}
		}
		if drop.timeout > 0 do drop.timeout -= 1
		if drop.timeout == 0 {
			drop.active = false
			continue
		}
		for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
			f := &s.fighters[i]
			if !f.active || f.health <= 0 do continue
			if s.practice && f.slot == SSF3_NO_SLOT do continue // the Training Dummy ignores kits
			sol := &arena.world.soldiers[game.Soldier_Id(i)]
			if !sol.active || sol.vitals.dead do continue
			if utils.length(utils.Vec2{drop.x, drop.y} - sol.body.pos) > game.FIGHT_KIT_PICKUP_RADIUS do continue
			switch drop.kind {
			case .Berserk:  f.berserk_ticks = game.FIGHT_BERSERK_TICKS
			case .Predator: f.predator_ticks = game.FIGHT_PREDATOR_TICKS
			case .Vest, .None:
			}
			drop.active = false
			ssf3_sfx_add(s, .Pickup, .Punch, {drop.x, drop.y}, u8(i))
			s.state_dirty = true
			break
		}
	}
}

// The match record for an account, made on first sight. Practice and the dummy have no
// account and write no stats.
ssf3_match_player :: proc(s: ^SSF3, account_id: i64, name: net.Name) -> ^SSF3_Match_Player {
	if account_id == 0 do return nil
	for i in 0 ..< s.match_player_count {
		if s.match_players[i].account_id == account_id do return &s.match_players[i]
	}
	if s.match_player_count >= MAX_PLAYERS do return nil
	p := &s.match_players[s.match_player_count]
	p^ = {account_id = account_id, name = name}
	s.match_player_count += 1
	return p
}

ssf3_fighter_match_player :: proc(s: ^SSF3, fighter_index: int) -> ^SSF3_Match_Player {
	if fighter_index < 0 || fighter_index >= game.FIGHT_MAX_FIGHTERS do return nil
	f := &s.fighters[fighter_index]
	return ssf3_match_player(s, f.account_id, f.name)
}

// The guns whose shots count toward a player's accuracy; melee and thrown arms do not.
ssf3_counted_shot :: proc(weapon: res.Weapon) -> bool {
	#partial switch weapon {
	case .Punch, .Knife, .Lightsaber, .Chainsaw, .Frag_Grenade, .Thrown_Knife:
		return false
	}
	return true
}

// Find the nearest living opponent for automatic facing and aim.
ssf3_nearest_opponent :: proc(s: ^SSF3, i: int) -> int {
	best, best_dist := -1, f32(max(f32))
	for j in 0 ..< game.FIGHT_MAX_FIGHTERS {
		if j == i || !s.fighters[j].active || s.fighters[j].health <= 0 do continue
		d := utils.length(utils.Vec2{s.fighters[j].x - s.fighters[i].x, s.fighters[j].y - s.fighters[i].y})
		if d < best_dist {
			best_dist, best = d, j
		}
	}
	return best
}

// The round's winner is the fighter with the most points. Ties go to more kills, then
// more stocks left, then less damage taken; a full tie is a draw (-1).
@(private = "file")
ssf3_round_points_winner :: proc(s: ^SSF3) -> int {
	winner := -1
	best_points, best_kills: i32
	best_lives: i32
	best_damage: i32
	tied := false
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if f.slot == SSF3_NO_SLOT && (!f.active || s.practice) do continue
		lives := i32(f.lives)
		better := winner < 0 || f.points > best_points ||
			(f.points == best_points && (f.kills > best_kills ||
			(f.kills == best_kills && (lives > best_lives ||
			(lives == best_lives && f.damage_taken < best_damage)))))
		if better {
			winner, best_points, best_kills, best_lives, best_damage = i, f.points, f.kills, lives, f.damage_taken
			tied = false
		} else if winner >= 0 && f.points == best_points && f.kills == best_kills &&
		          lives == best_lives && f.damage_taken == best_damage {
			tied = true
		}
	}
	if tied do return -1
	return winner
}

// Turn the core world's events into compact sound cues for the clients.
ssf3_collect_sfx :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	sabered: [game.FIGHT_MAX_FIGHTERS]bool
	now := sv.ssf3_arena.world.tick
	for ruling in small_array.slice(&sv.ssf3_arena.output.rulings) {
		#partial switch r in ruling {
		case game.Damage:
			attacker_i, target_i := int(r.attacker), int(r.target)
			if target_i >= 0 && target_i < game.FIGHT_MAX_FIGHTERS && r.amount > 0 && r.health_before > 0 {
				owner := u8(net.SSF3_NO_SLOT)
				if attacker_i >= 0 && attacker_i < game.FIGHT_MAX_FIGHTERS do owner = u8(attacker_i)
				ssf3_sfx_add(s, .Blood, r.weapon, r.pos, owner, u8(target_i))
			}
			if attacker_i < game.FIGHT_MAX_FIGHTERS && target_i < game.FIGHT_MAX_FIGHTERS &&
			   r.attacker != r.target {
				if r.weapon == .Lightsaber {
					sabered[target_i] = true
					ssf3_sfx_add(s, .Lightsaber_Hit, .Lightsaber, r.pos, u8(r.attacker))
				}
				counted := min(r.amount, r.health_before) if r.amount > 0 && r.health_before > 0 else 0
				if counted > 0 {
					if attacker := ssf3_fighter_match_player(s, attacker_i); attacker != nil {
						if target := ssf3_fighter_match_player(s, target_i); target != nil {
							damage := i64(counted + 0.5)
							attacker.damage_dealt += damage
							target.damage_taken += damage
							attacker.shots_hit += 1
							if r.part == 12 do attacker.headshots += 1
						}
					}
					s.damage_by[target_i][attacker_i] += i32(counted + 0.5)
				}
			}
		case game.Kill:
			target_i := int(r.target)
			killer_i := int(r.killer)
			if target_i < game.FIGHT_MAX_FIGHTERS {
				if target := ssf3_fighter_match_player(s, target_i); target != nil do target.deaths += 1
			}
			if r.killer == r.target {
				if target_i >= 0 && target_i < game.FIGHT_MAX_FIGHTERS {
					s.fighters[target_i].points -= 1
					best, best_damage := -1, i32(0)
					for a in 0 ..< game.FIGHT_MAX_FIGHTERS {
						if a == target_i do continue
						attacker := &s.fighters[a]
						if attacker.slot == SSF3_NO_SLOT && !attacker.active do continue
						damage := s.damage_by[target_i][a]
						if damage > best_damage {
							best_damage, best = damage, a
						}
					}
					if best >= 0 do s.fighters[best].points += 1
					s.damage_by[target_i] = {}
				}
				continue
			}
			if target_i >= 0 && target_i < game.FIGHT_MAX_FIGHTERS do s.damage_by[target_i] = {}
			if killer_i < 0 || killer_i >= game.FIGHT_MAX_FIGHTERS do continue
			if killer := ssf3_fighter_match_player(s, killer_i); killer != nil do killer.kills += 1
			s.fighters[killer_i].kills += 1
			s.fighters[killer_i].points += 2
			k := killer_i
			if s.kill_streak[k] > 0 && now - s.kill_streak_tick[k] <= u32(game.FIGHT_MULTI_WINDOW_TICKS) {
				s.kill_streak[k] += 1
			} else {
				s.kill_streak[k] = 1
			}
			s.kill_streak_tick[k] = now
			ssf3_sfx_add(s, .Kill, r.weapon, r.pos, u8(k), u8(r.target))
			switch s.kill_streak[k] {
			case 2:          ssf3_sfx_add(s, .Double_Kill, .Punch, r.pos, u8(k))
			case 3:          ssf3_sfx_add(s, .Triple_Kill, .Punch, r.pos, u8(k))
			case 4 ..= 255:  ssf3_sfx_add(s, .Multi_Kill, .Punch, r.pos, u8(k))
			}
		}
	}
	for event in small_array.slice(&sv.ssf3_arena.output.events) {
		#partial switch e in event {
		case game.Shot_Fired:
			if e.shot.weapon == .Lightsaber do ssf3_sfx_add(s, .Fire, .Lightsaber, e.shot.pos, u8(e.shot.owner))
		case game.Fired:
			if int(e.soldier) < game.FIGHT_MAX_FIGHTERS && ssf3_counted_shot(e.weapon) {
				if p := ssf3_fighter_match_player(s, int(e.soldier)); p != nil do p.shots_fired += 1
			}
			ssf3_sfx_add(s, .Fire, e.weapon, e.pos, u8(e.soldier))
		case game.Blood:
			if s.fighters[e.target].shield_ticks > 0 {
				ssf3_sfx_add(s, .Shield, .Punch, e.pos, u8(e.target))
			} else if int(e.target) < game.FIGHT_MAX_FIGHTERS && sabered[int(e.target)] {
				// the lightsaber hit already queued its own Star Wars cue
			} else {
				ssf3_sfx_add(s, .Hit, .Punch, e.pos, u8(e.target))
			}
		case game.Explosion:
			ssf3_sfx_add(s, .Explosion, e.weapon, e.pos, u8(e.owner))
		case game.Wall_Hit:
			ssf3_sfx_add(s, .Wall, e.weapon, e.pos)
		case game.Ricochet:
			if e.deflected do ssf3_sfx_add(s, .Deflect, .Shuriken, e.pos)
			else do ssf3_sfx_add(s, .Wall, .Punch, e.pos)
		case game.Grenade_Bounce:
			if e.deflected do ssf3_sfx_add(s, .Deflect, .Shuriken, e.pos)
		case game.Thing_Hit:
			if e.thing == .Weapon do ssf3_sfx_add(s, .Wall, .Punch, e.pos)
		case game.Corpse_Landed:
			ssf3_sfx_add(s, .Hit, .Punch, e.pos, u8(e.soldier))
		}
	}
}

// ── The fighting tick ─────────────────────────────────────────────────────────────

// One tick of the fight. Returns with phase Round_End when a round is decided, or leaves
// Fighting running; the caller sends the frame and flushes the state.
ssf3_step_fighting :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if s.phase != .Fighting do return

	// Round clock (1:30). Practice has no round clock: the timer is held at its full value.
	if s.practice {
		s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
	} else if s.timer > 0 {
		s.timer -= 1
	}

	// Timed sky drops: a weapon every 343 ticks (about 5.7 seconds), a kit every 30 seconds.
	if s.weapon_drop_timer > 0 do s.weapon_drop_timer -= 1
	if s.weapon_drop_timer == 0 {
		ssf3_arena_spawn_weapon_drop(sv)
		s.weapon_drop_timer = game.FIGHT_WEAPON_DROP_TICKS
	}
	if s.kit_drop_timer > 0 do s.kit_drop_timer -= 1
	if s.kit_drop_timer == 0 {
		ssf3_spawn_kit_drop(sv)
		s.kit_drop_timer = game.FIGHT_KIT_DROP_TICKS
	}

	// Timed kit effects and shields count down.
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if !f.active do continue
		if f.berserk_ticks > 0 do f.berserk_ticks -= 1
		if f.predator_ticks > 0 do f.predator_ticks -= 1
		if f.shield_ticks > 0 do f.shield_ticks -= 1
		if f.shield_cd > 0 do f.shield_cd -= 1
	}
	ssf3_step_kit_drops(sv)

	if !ssf3_arena_ensure(sv) do return
	arena := &sv.ssf3_arena
	// Stock losses wait five seconds before the sky respawn; dead fighters stay
	// inactive in the core world and are not commanded meanwhile.
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if !f.active || f.respawn_ticks <= 0 do continue
		f.respawn_ticks -= 1
		if f.respawn_ticks == 0 {
			ssf3_fighter_reset_values(f, i)
			ssf3_arena_respawn_fighter(sv, i)
			f.shield_ticks = game.FIGHT_RESPAWN_SHIELD_TICKS
			f.shield_cd = game.FIGHT_RESPAWN_SHIELD_TICKS
			ssf3_arena_mirror(sv, i)
			ssf3_sfx_add(s, .Spawn, .Punch, {f.x, f.y}, u8(i))
		}
	}
	commands: [game.MAX_PLAYERS]game.Command
	prev_health: [game.FIGHT_MAX_FIGHTERS]i32
	prev_weapon: [game.FIGHT_MAX_FIGHTERS]res.Weapon
	prev_ammo: [game.FIGHT_MAX_FIGHTERS]i32

	// Aim, facing, shield press and the core buttons each fighter uses this tick.
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if !f.active || f.respawn_ticks > 0 do continue
		input := f.input
		// The shield: a fresh Block press starts 0.5s of immunity, then a 2s wait.
		new_shield := (input.buttons & net.SSF3_INPUT_BLOCK) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_BLOCK) == 0
		if new_shield && f.shield_cd <= 0 {
			f.shield_ticks = game.FIGHT_SHIELD_TICKS
			f.shield_cd = game.FIGHT_SHIELD_COOLDOWN_TICKS
		}
		ax, ay := input.aim_x, input.aim_y
		if length := utils.length({ax, ay}); length > 0.001 {
			ax, ay = ax / length, ay / length
		} else if other := ssf3_nearest_opponent(s, i); other >= 0 {
			dir: f32 = -1 if s.fighters[other].x < f.x else 1
			if s.fighters[other].x == f.x do dir = -1 if f.facing_left else 1
			ax, ay = dir, -0.08
			mag := utils.length({ax, ay})
			ax, ay = ax / mag, ay / mag
		} else {
			ax = -1 if f.facing_left else 1
			ay = -0.08
		}
		f.aim_x, f.aim_y = ax, ay
		f.facing_left = ax < 0

		new_prone := (input.extra & net.SSF3_INPUT_PRONE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_PRONE) == 0
		new_change := (input.extra & net.SSF3_INPUT_CHANGE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_CHANGE) == 0
		new_reload := (input.extra & net.SSF3_INPUT_RELOAD) != 0 && (f.prev_input.extra & net.SSF3_INPUT_RELOAD) == 0
		buttons := ssf3_combat_buttons(input, new_prone, new_change, new_reload)
		sol := &arena.world.soldiers[game.Soldier_Id(i)]
		aim := utils.Vec2{sol.body.pos.x + ax * 120, sol.body.pos.y + ay * 120}
		commands[game.Soldier_Id(i)] = game.Command{buttons = buttons, aim = aim, sequence = arena.world.tick}
		prev_health[i] = f.health
		prev_weapon[i] = sol.arsenal.primary.weapon
		prev_ammo[i] = sol.arsenal.primary.ammo
	}
	s.sim_accum += game.FIGHT_SIM_SPEED_NUM
	steps := s.sim_accum / game.FIGHT_SIM_SPEED_DEN
	s.sim_accum %= game.FIGHT_SIM_SPEED_DEN
	for _ in 0 ..< steps {
		ssf3_arena_world_step(sv, &commands)
		ssf3_collect_sfx(sv)
	}

	// Mirror and count the damage actually taken this tick (for the 90s tie-break).
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if !f.active do continue
		sol := &arena.world.soldiers[game.Soldier_Id(i)]
		// A weapon whose last charge/bullet was spent disappears from the hand; the
		// melee knife is the exception (it has no charge budget).
		if prev_ammo[i] > 0 && sol.arsenal.primary.weapon == prev_weapon[i] && sol.arsenal.primary.ammo == 0 &&
		   prev_weapon[i] != .Knife && prev_weapon[i] != .Lightsaber && prev_weapon[i] != .Punch {
			sol.arsenal.primary = game.weapon_state(arena.resources, .Punch)
		}
		ssf3_arena_mirror(sv, i)
		if f.health < prev_health[i] && prev_health[i] > 0 do f.damage_taken += prev_health[i] - f.health
		f.prev_input = f.input
	}

	// Death removes one of the three stocks. With stocks left the fighter respawns at a
	// stage start at once; the third death eliminates them from the round.
	practice_restart := false
	for i in 0 ..< game.FIGHT_MAX_FIGHTERS {
		f := &s.fighters[i]
		if !f.active || f.health > 0 || f.respawn_ticks > 0 do continue
		if f.lives > 0 do f.lives -= 1
		sol := &arena.world.soldiers[game.Soldier_Id(i)]
		health := sol.vitals.health
		part := sol.vitals.death.part
		// Head and limb kills always meet Soldat's head-chop gore tier, so their body
		// parts come apart; other deaths keep their real core health (blasts can gib).
		if (part == 12 || (part >= 1 && part <= 4)) && health > game.HEADCHOP_DEATH_HEALTH do health = game.HEADCHOP_DEATH_HEALTH
		f.death_health = i32(clamp(health, -32000, 0))
		f.death_part = part
		f.death_vx = sol.vitals.death.velocity.x
		f.death_vy = sol.vitals.death.velocity.y
		ssf3_sfx_add(s, .Death, .Punch, {f.x, f.y}, u8(i))
		if f.lives > 0 {
			f.respawn_ticks = game.FIGHT_RESPAWN_TICKS
			f.health = 0
			f.state = .KO
			f.shield_ticks = 0
			f.shield_cd = 0
			f.input = {}
			f.prev_input = {}
			if arena.ready do arena.world.soldiers[game.Soldier_Id(i)].active = false
		} else if s.practice {
			practice_restart = true
		} else {
			f.active = false
			f.health = 0
			f.state = .KO
			if arena.ready do arena.world.soldiers[game.Soldier_Id(i)].active = false
		}
	}
	if practice_restart {
		ssf3_reset_round_state(s)
		ssf3_arena_reset(sv)
		ssf3_arena_open_drop(sv)
		s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
		return
	}
	if s.practice do return

	remaining := ssf3_living_with_lives(s)
	if remaining <= 1 {
		ssf3_finish_round(s, ssf3_round_points_winner(s))
		return
	}
	if s.timer == 0 {
		ssf3_finish_round(s, ssf3_round_points_winner(s))
	}
}

// The gather tick's SSF3 step: flush state, simulate while idle, and send frames while a
// match exists. The deathmatch has its own tick and keeps running alongside SSF3.
ssf3_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.enabled do return
	s := &g.ssf3
	s.sfx_count = 0
	if g.active || g.phase != .Idle {
		if s.active do ssf3_cancel(sv)
		ssf3_flush_state(sv)
		return
	}
	if !s.active {
		ssf3_flush_state(sv)
		return
	}
	switch s.phase {
	case .Inactive:
	case .Waiting:
	case .Countdown:
		if s.timer > 0 do s.timer -= 1
		if s.timer == 0 do ssf3_begin_fighting(s)
		ssf3_send_frame_if_match(sv)
	case .Fighting:
		ssf3_step_fighting(sv)
		ssf3_send_frame_if_match(sv)
	case .Round_End:
		if s.timer > 0 do s.timer -= 1
		if s.timer == 0 do ssf3_after_round(sv)
		ssf3_send_frame_if_match(sv)
	case .Match_End:
		if s.timer > 0 do s.timer -= 1
		if s.timer == 0 do ssf3_after_match_end(sv)
		ssf3_send_frame_if_match(sv)
	}
	ssf3_flush_state(sv)
}
