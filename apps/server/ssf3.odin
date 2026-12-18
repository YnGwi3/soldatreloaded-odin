package server

import "core:log"
import "core:math"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// SSF3: the waiting room's 1v1 fighting minigame.
//
// The gather server runs a single winner-stays lobby while gather phase is Idle:
//   - Join puts a signed-in player in the system. The first is the waiting champion; the
//     second joins as challenger and a best-of-three match starts after a 3-second
//     Countdown; later joiners wait in the challenger queue (max 8). Everyone else watches.
//   - A round is 60 seconds, 100 health each, on a 0..2000 flat arena. Both fighters move
//     with the game's real core Soldier simulation (terrain-free core map, 2x horizontal
//     motion, 6x gravity, 4x stronger side-jump lift; run/jump/crouch-roll/prone/jet state
//     machines and solid walls; the no-fuel Soldat jet/backflip gets a horizontal speed
//     burst), stepped in ssf3_arena.odin. On top
//     of that movement SSF3 has block, light/heavy attacks, four character specials and a
//     cooldown secondary power; punches and powers combine with moving, rolling and air;
//     projectiles leave from the hands; the first to two round wins takes the match.
//     A round on time goes to the higher health, equal health is a drawn round; after
//     three rounds the tie-break is round wins, then total health left across the rounds.
//   - The winner stays champion and the loser leaves the system (may rejoin the queue);
//     after a ~4-second Match_End the next queued challenger fights. A draw writes no
//     rating: the champion stays and the challenger returns to the back of the queue (or
//     becomes a spectator if the queue is full).
//   - If the champion leaves while waiting the next queued player is promoted; if either
//     fighter leaves during a match the opponent wins by forfeit and the separate SSF3
//     rating is updated. If the system becomes empty it goes inactive.
//
// SSF3 runs independently of the waiting-room deathmatch: they share the idle waiting
// room and can run at the same time. A player joins one or the other (joining SSF3
// leaves the deathmatch, and a deathmatch join asks an SSF3 participant to leave first),
// but the other game is never cancelled. A gather starting cancels SSF3 and ends the
// deathmatch without rating unfinished matches.
//
// Separate from gather MMR, ssf3_ratings and ssf3_matches are written in one transaction
// per decisive match (Elo K=32); guests/missing accounts or a DB failure keep the game
// result, log the error, and leave the rating fields zero.
//
// The wire: Msg_SSF3_Action (reliable) for join/leave/select, Msg_SSF3_Input
// (unreliable) from the two fighters, Msg_SSF3_State (reliable) on every change and on
// hello, and Msg_SSF3_Frame (unreliable) every tick while a match exists, to everyone
// joined (spectators included). Fighter 0 is the champion, fighter 1 the challenger.

// Tunables. The timer, damage and window numbers are chosen for a 60-tick server.
SSF3_ROUND_SECONDS :: 60
SSF3_COUNTDOWN_TICKS :: 3 * game.TICK_RATE
SSF3_ROUND_END_TICKS :: 2 * game.TICK_RATE
SSF3_MATCH_END_TICKS :: 4 * game.TICK_RATE
SSF3_INPUT_WINDOW :: 25 // ticks a special's directional sequence stays valid
SSF3_MAX_ROUNDS :: 3
SSF3_ROUND_WINS :: 2
SSF3_START_HEALTH :: 100
SSF3_ELO_K :: 32.0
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

// One fighter during a match. Fighter 0 is the champion, fighter 1 the challenger.
SSF3_Fighter_Sim :: struct {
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
}

// The whole SSF3 lobby and, while a match exists, its simulation and last result.
SSF3 :: struct {
	active:            bool,
	phase:             net.SSF3_Phase,
	practice:          bool, // solo practice against the Training Dummy
	round:             int, // 1..3, current/next round
	champion:          net.SSF3_Player,
	challenger:        net.SSF3_Player,
	queue:             [SSF3_QUEUE_MAX]net.SSF3_Player,
	queue_count:       int,
	champion_rounds:   u8,
	challenger_rounds: u8,
	// While Countdown/Fighting/Round_End/Match_End: the match's two fighters (0 champion,
	// 1 challenger) and their projectiles.
	fighters:          [2]SSF3_Fighter_Sim,
	projectiles:       [SSF3_PROJECTILES_MAX]SSF3_Projectile,
	timer:             u16, // ticks left in the current phase or round
	total_health:      [2]i32, // health left summed over this match's finished rounds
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
	for i in 0 ..< SSF3_QUEUE_MAX do s.queue[i] = ssf3_player_empty()
	s.queue_count = 0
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

// Whether `slot` is currently the champion, the challenger, or waiting in the queue.
ssf3_is_participant :: proc(s: ^SSF3, slot: u8) -> bool {
	if s.champion.slot == slot do return true
	if s.challenger.slot == slot do return true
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

// The live champion/challenger role for a slot, if it is one of the two fighters.
ssf3_fighter_index :: proc(s: ^SSF3, slot: game.Soldier_Id) -> int {
	for i in 0 ..< 2 {
		if s.fighters[i].slot == u8(slot) do return i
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
	m.round = u8(clamp(s.round, 1, SSF3_MAX_ROUNDS))
	m.queue_count = u8(clamp(s.queue_count, 0, SSF3_QUEUE_MAX))
	for i in 0 ..< s.queue_count do m.queue[i] = s.queue[i]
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
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		e := &m.fighters[i]
		e.slot = f.slot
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
	buf: [net.MTU]u8
	bytes := net.build(buf[:], .SSF3_Frame, net.msg_ssf3_frame, &m)
	if bytes == nil do return
	for &player in sv.players {
		if !player.joined do continue
		net.net_send(player.peer, .SSF3_Frame, bytes)
	}
}

// ── Character numbers and attack moves ────────────────────────────────────────────

ssf3_reach :: proc(c: net.SSF3_Fighter) -> f32 {
	switch c {
	case .Ryu:     return 75.0
	case .Ken:     return 70.0
	case .Blanka:  return 62.0
	case .Dhalsim: return 120.0 // longer normal reach
	}
	return 75.0
}

ssf3_light_damage :: proc(c: net.SSF3_Fighter) -> i32 {
	switch c {
	case .Ryu:     return 5
	case .Ken:     return 4
	case .Blanka:  return 4
	case .Dhalsim: return 5
	}
	return 5
}

ssf3_heavy_damage :: proc(c: net.SSF3_Fighter) -> i32 {
	switch c {
	case .Ryu:     return 10
	case .Ken:     return 11
	case .Blanka:  return 9
	case .Dhalsim: return 10
	}
	return 10
}

ssf3_kick_damage :: proc(c: net.SSF3_Fighter) -> i32 {
	switch c {
	case .Ryu, .Dhalsim: return 8
	case .Ken, .Blanka: return 7
	}
	return 7
}

SSF3_Attack_Def :: struct {
	startup:        int,
	active:         int,
	recovery:       int,
	damage:         i32,
	range:          f32,
	hitstun:        int,
	blockstun:      int,
	pushback:       f32,
	projectile:     bool,
	projectile_speed: f32,
	step:           f32, // forward x step applied when the attack starts
	hop_vy:         f32, // upward velocity applied when the attack starts (airborne uppercut)
	advance:        f32, // forward x movement per tick during startup+active (rolling attack)
	hit_height:     f32, // vertical centre of a melee strike above the attacker's feet
	hit_half_height: f32, // vertical half-height of its melee hurtbox window
}

// The frame data of one attack. The legacy gostek archetype supplies the normal/kick
// numbers and reach; the chosen primary/secondary powers drive the specials and their
// melee/throw damage ratios. Tuned so a light hit's recovery leaves enough time to press
// heavy and chain before the light's hitstun ends.
ssf3_attack_def :: proc(character: net.SSF3_Fighter, primary: net.SSF3_Primary_Power, secondary: net.SSF3_Secondary_Power, attack: net.SSF3_Attack) -> SSF3_Attack_Def {
	switch attack {
	case .Light:
		return {
			startup = 4, active = 4, recovery = 7,
			damage = ssf3_light_damage(character), range = ssf3_reach(character),
			hitstun = 22, blockstun = 10, pushback = 10.0,
			hit_height = 175.0, hit_half_height = 30.0,
		}
	case .Heavy:
		return {
			startup = 7, active = 5, recovery = 14,
			damage = ssf3_heavy_damage(character), range = ssf3_reach(character),
			hitstun = 26, blockstun = 14, pushback = 16.0,
			hit_height = 175.0, hit_half_height = 32.0,
		}
	case .Kick:
		return {
			startup = 6, active = 4, recovery = 12,
			damage = ssf3_kick_damage(character), range = 82.0,
			hitstun = 24, blockstun = 12, pushback = 14.0,
			hit_height = 42.0, hit_half_height = 30.0,
		}
	case .Special:
		switch primary {
		case .Hadouken:
			return {startup = 8, active = 2, recovery = 18, damage = ssf3_primary_power_damage(.Hadouken), hitstun = 20, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 9.0}
		case .Shoryuken:
			return {startup = 5, active = 6, recovery = 18, damage = ssf3_primary_power_damage(.Shoryuken), range = 85.0, hitstun = 28, blockstun = 16, pushback = 18.0, hit_height = 165.0, hit_half_height = 85.0}
		case .Electric_Thunder:
			return {startup = 5, active = 8, recovery = 16, damage = ssf3_primary_power_damage(.Electric_Thunder), range = 85.0, hitstun = 22, blockstun = 14, pushback = 12.0, hit_height = 95.0, hit_half_height = 90.0}
		case .Yoga_Fire:
			return {startup = 9, active = 2, recovery = 20, damage = ssf3_primary_power_damage(.Yoga_Fire), hitstun = 22, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 8.0}
		}
	case .Secondary:
		switch secondary {
		case .Shoryuken:
			return {startup = 4, active = 7, recovery = 20, damage = ssf3_secondary_power_damage(.Shoryuken), range = 75.0, hitstun = 32, blockstun = 18, pushback = 20.0, hop_vy = 7.0, hit_height = 150.0, hit_half_height = 90.0}
		case .Hadouken:
			return {startup = 7, active = 2, recovery = 16, damage = ssf3_secondary_power_damage(.Hadouken), hitstun = 22, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 10.0}
		case .Rolling_Attack:
			return {startup = 4, active = 6, recovery = 14, damage = ssf3_secondary_power_damage(.Rolling_Attack), range = 85.0, hitstun = 26, blockstun = 14, pushback = 16.0, advance = 4.0, hit_height = 45.0, hit_half_height = 35.0}
		case .Yoga_Flame:
			return {startup = 6, active = 6, recovery = 20, damage = ssf3_secondary_power_damage(.Yoga_Flame), range = 150.0, hitstun = 26, blockstun = 14, pushback = 16.0, hit_height = 115.0, hit_half_height = 70.0}
		}
	case .None:
	}
	return {}
}

// ── Facing-relative direction history and specials ────────────────────────────────

SSF3_Dir :: enum u8 {
	Neutral,
	Forward,
	Back,
	Up,
	Down,
	Down_Forward,
	Down_Back,
	Up_Forward,
	Up_Back,
}

ssf3_dir_symbol :: proc(f: ^SSF3_Fighter_Sim, dir_bits: u8) -> u8 {
	forward_bit := net.SSF3_INPUT_LEFT if f.facing_left else net.SSF3_INPUT_RIGHT
	back_bit := net.SSF3_INPUT_RIGHT if f.facing_left else net.SSF3_INPUT_LEFT
	down := (dir_bits & net.SSF3_INPUT_DOWN) != 0 && (dir_bits & net.SSF3_INPUT_UP) == 0
	up := (dir_bits & net.SSF3_INPUT_UP) != 0 && !down
	forward := (dir_bits & forward_bit) != 0 && (dir_bits & back_bit) == 0
	back := (dir_bits & back_bit) != 0 && (dir_bits & forward_bit) == 0
	if down {
		if forward do return u8(SSF3_Dir.Down_Forward)
		if back do return u8(SSF3_Dir.Down_Back)
		return u8(SSF3_Dir.Down)
	}
	if up {
		if forward do return u8(SSF3_Dir.Up_Forward)
		if back do return u8(SSF3_Dir.Up_Back)
		return u8(SSF3_Dir.Up)
	}
	if forward do return u8(SSF3_Dir.Forward)
	if back do return u8(SSF3_Dir.Back)
	return u8(SSF3_Dir.Neutral)
}

ssf3_dir_is_down :: proc(sym: u8) -> bool {
	d := SSF3_Dir(sym)
	return d == .Down || d == .Down_Forward || d == .Down_Back
}

ssf3_dir_is_forward :: proc(sym: u8) -> bool {
	d := SSF3_Dir(sym)
	return d == .Forward || d == .Down_Forward || d == .Up_Forward
}

ssf3_dir_is_back :: proc(sym: u8) -> bool {
	d := SSF3_Dir(sym)
	return d == .Back || d == .Down_Back || d == .Up_Back
}

// Whether this attack press, with the fighter's last-25-tick direction history, is the
// character's special. The two directions may be held together or come in either order
// (and a held Down counts for Blanka's double-Down), so real-play input never loses it:
//   Ryu     Down, Forward + Light  → Hadouken
//   Ken     Forward, Down + Heavy  → Shoryuken
//   Blanka  Down, Down + Light     → Electric Thunder
//   Dhalsim Back, Down + Heavy     → Yoga Fire
ssf3_special_match :: proc(f: ^SSF3_Fighter_Sim, button: net.SSF3_Attack) -> bool {
	has_down, has_forward, has_back := false, false, false
	for i in 0 ..< f.hist_len {
		if ssf3_dir_is_down(f.hist[i]) do has_down = true
		if ssf3_dir_is_forward(f.hist[i]) do has_forward = true
		if ssf3_dir_is_back(f.hist[i]) do has_back = true
	}
	switch f.character {
	case .Ryu:     return button == .Light && has_down && has_forward
	case .Ken:     return button == .Heavy && has_forward && has_down
	case .Blanka:  return button == .Light && has_down
	case .Dhalsim: return button == .Heavy && has_back && has_down
	}
	return false
}

// ── Simulation primitives ─────────────────────────────────────────────────────────

// The movement half of an SSF3 input, as the core game's buttons. The jet is held; the
// prone key is a fresh press, as Soldat's one-shot prone button.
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

ssf3_push_input :: proc(f: ^SSF3_Fighter_Sim, sym: u8) {
	if f.hist_len < SSF3_INPUT_WINDOW {
		f.hist[f.hist_len] = sym
		f.hist_len += 1
		return
	}
	for i in 0 ..< SSF3_INPUT_WINDOW - 1 do f.hist[i] = f.hist[i + 1]
	f.hist[SSF3_INPUT_WINDOW - 1] = sym
}

// Start the best standing attack the fresh inputs allow: primary specials, then the
// secondary on a ready cooldown, then heavy, then light. Returns false if none starts.
ssf3_try_start_attack :: proc(sv: ^Server, i: int) -> bool {
	f := &sv.gather.ssf3.fighters[i]
	input := f.input
	new_light := (input.buttons & net.SSF3_INPUT_LIGHT) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_LIGHT) == 0
	new_heavy := (input.buttons & net.SSF3_INPUT_HEAVY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_HEAVY) == 0
	new_secondary := (input.buttons & net.SSF3_INPUT_SECONDARY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_SECONDARY) == 0
	new_kick := (input.extra & net.SSF3_INPUT_KICK) != 0 && (f.prev_input.extra & net.SSF3_INPUT_KICK) == 0
	attack := net.SSF3_Attack.None
	if new_light && ssf3_special_match(f, .Light) {
		attack = .Special
	} else if new_heavy && ssf3_special_match(f, .Heavy) {
		attack = .Special
	} else if new_secondary && f.secondary_cd == 0 {
		attack = .Secondary
	} else if new_kick {
		attack = .Kick
	} else if new_heavy {
		attack = .Heavy
	} else if new_light {
		attack = .Light
	}
	if attack == .None do return false
	ssf3_begin_attack(sv, i, attack)
	up_held := (input.dir & net.SSF3_INPUT_UP) != 0
	f.crouching = (input.dir & net.SSF3_INPUT_DOWN) != 0 && !up_held
	f.blocking = false
	return true
}

// Start one attack: applies any forward step / upward hop and starts the secondary
// cooldown. It never cancels the core movement: running, rolling, prone, jumping and
// the air jet all continue while the punch/power plays.
ssf3_begin_attack :: proc(sv: ^Server, i: int, attack: net.SSF3_Attack) {
	s := &sv.gather.ssf3
	f := &s.fighters[i]
	def := ssf3_attack_def(f.character, f.primary_power, f.secondary_power, attack)
	f.attack = attack
	f.attack_frame = 0
	f.attack_hit = false
	f.attack_spawned = false
	f.state = .Attack
	f.attack_dir = f32(-1.0) if f.facing_left else f32(1.0)
	if attack == .Secondary {
		f.secondary_cd = SSF3_SECONDARY_COOLDOWN
	}
	if sv.ssf3_arena.ready {
		sol := &sv.ssf3_arena.world.soldiers[game.Soldier_Id(i)]
		if def.step != 0.0 {
			sol.body.pos.x = clamp(sol.body.pos.x + f.attack_dir * def.step, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
			f.x = sol.body.pos.x
		}
		if def.hop_vy > 0.0 {
			hop := -def.hop_vy * 0.25
			if sol.body.velocity.y > hop do sol.body.velocity.y = hop
			if sol.body.on_ground {
				sol.body.on_ground = false
				f.grounded = false
			}
		}
	}
}

// The fighter's hand in stage units, so projectiles leave from the current gostek pose:
// standing/running/jumping use its hand height above the feet, crouched/prone/rolling
// hands are lower and closer, and the airborne height (y) is added on top.
ssf3_hand_pos :: proc(f: ^SSF3_Fighter_Sim, dir: f32) -> (x, y: f32) {
	height, forward := SSF3_HAND_HEIGHT, SSF3_HAND_FORWARD
	legs := res.Animation_Id(f.legs)
	#partial switch legs {
	case .Crouch, .Crouch_Run, .Crouch_Run_Back:
		height *= 0.62
		forward *= 0.85
	case .Prone, .Prone_Move, .Get_Up:
		height *= 0.32
		forward *= 1.2
	case .Roll, .Roll_Back:
		height *= 0.50
		forward *= 0.55
	}
	if f.state == .Prone {
		height *= 0.55
		forward *= 1.1
	}
	return f.x + dir * forward, f.y + height
}

ssf3_spawn_projectile :: proc(s: ^SSF3, owner_idx: int, def: SSF3_Attack_Def) {
	f := &s.fighters[owner_idx]
	for i in 0 ..< SSF3_PROJECTILES_MAX {
		p := &s.projectiles[i]
		if p.active do continue
		dir := f32(-1.0) if f.facing_left else f32(1.0)
		p.active = true
		p.owner = u8(owner_idx)
		p.x, p.y = ssf3_hand_pos(f, dir)
		p.vx = dir * def.projectile_speed
		p.kind = u8(f.character)
		if f.attack == .Special {
			switch f.primary_power {
			case .Hadouken: p.kind = 0
			case .Yoga_Fire: p.kind = 3
			case .Shoryuken, .Electric_Thunder:
			}
		} else if f.attack == .Secondary && f.secondary_power == .Hadouken {
			p.kind = 1
		}
		p.damage = def.damage
		p.hitstun = def.hitstun
		p.blockstun = def.blockstun
		p.pushback = def.pushback
		return
	}
}

// Apply one hit from fighter `attacker` to fighter `target`: chip damage and blockstun
// when the target is blocking, otherwise full damage, hitstun, pushback and the combo
// counter. True when the target was hit (or blocked) and the attack is spent.
ssf3_apply_hit :: proc(sv: ^Server, attacker, target: int, damage: i32, hitstun, blockstun: int, pushback: f32) -> bool {
	s := &sv.gather.ssf3
	att := &s.fighters[attacker]
	tgt := &s.fighters[target]
	if tgt.state == .KO || tgt.health <= 0 do return false
	away := f32(1.0) if att.x <= tgt.x else f32(-1.0)
	push_target :: proc(sv: ^Server, target: int, away, pushback: f32) {
		if !sv.ssf3_arena.ready do return
		s := &sv.gather.ssf3
		sol := &sv.ssf3_arena.world.soldiers[game.Soldier_Id(target)]
		ssf3_arena_cancel_action(sv, target)
		sol.body.pos.x = clamp(sol.body.pos.x + away * pushback, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
		sol.body.old_pos.x = sol.body.pos.x
		sol.body.velocity.x = 0
		s.fighters[target].x = sol.body.pos.x
		s.fighters[target].vx = 0
	}
	if tgt.blocking {
		chip := max(i32(1), (damage * SSF3_BLOCK_DAMAGE_PERCENT + 50) / 100)
		tgt.health = max(tgt.health - chip, 0)
		tgt.blockstun = blockstun
		tgt.hitstun = 0
		tgt.state = .Block
		tgt.attack = .None
		tgt.attack_frame = 0
		tgt.attack_hit = false
		tgt.attack_spawned = false
		tgt.attack_dir = 0
		tgt.vx = 0
		tgt.jetting = false
		tgt.crouching = false
		push_target(sv, target, away, pushback * 0.6)
		att.combo = 0
		tgt.combo = 0
		if tgt.health <= 0 do tgt.state = .KO
		return true
	}
	// A clean hit: consecutive hits while the opponent is in hitstun build the combo.
	combo: u8 = 1
	if tgt.hitstun > 0 do combo = u8(min(int(tgt.combo) + 1, 255))
	att.combo = combo
	tgt.combo = combo
	tgt.health = max(tgt.health - damage, 0)
	tgt.hitstun = hitstun
	tgt.blockstun = 0
	tgt.blocking = false
	tgt.attack = .None
	tgt.attack_frame = 0
	tgt.attack_hit = false
	tgt.attack_spawned = false
	tgt.attack_dir = 0
	tgt.vx = 0
	tgt.jetting = false
	tgt.crouching = false
	tgt.state = .Hit
	push_target(sv, target, away, pushback)
	if tgt.health <= 0 do tgt.state = .KO
	return true
}

ssf3_in_melee_range :: proc(att: ^SSF3_Fighter_Sim, tgt: ^SSF3_Fighter_Sim, def: SSF3_Attack_Def) -> bool {
	if tgt.state == .KO || tgt.health <= 0 do return false
	y0, y1 := tgt.hurt_y0, tgt.hurt_y1
	if y1 <= y0 {
		top := f32(180.0)
		if tgt.crouching || tgt.state == .Crouch do top = 108.0
		else if tgt.state == .Roll || tgt.state == .Prone do top = 68.0
		y0, y1 = tgt.y, tgt.y + top
	}
	dx := tgt.x - att.x
	if att.facing_left {
		if dx > 20.0 do return false
	} else {
		if dx < -20.0 do return false
	}
	if abs(dx) > def.range do return false
	center := att.y + def.hit_height
	// A crouching attacker's high punches and uppercuts come out lower too; low kicks and
	// rolling attacks are already near the floor.
	if att.crouching && def.hit_height > 100.0 do center -= 45.0
	if y1 < center - def.hit_half_height || y0 > center + def.hit_half_height do return false
	return true
}

ssf3_projectile_hits :: proc(p: ^SSF3_Projectile, tgt: ^SSF3_Fighter_Sim) -> bool {
	if tgt.state == .KO || tgt.health <= 0 do return false
	y0, y1 := tgt.hurt_y0, tgt.hurt_y1
	if y1 <= y0 {
		top := f32(180.0)
		if tgt.crouching || tgt.state == .Crouch do top = 108.0
		else if tgt.state == .Roll || tgt.state == .Prone do top = 68.0
		y0, y1 = tgt.y, tgt.y + top
	}
	if abs(tgt.x - p.x) > SSF3_PROJECTILE_HALF_WIDTH do return false
	if p.y + SSF3_PROJECTILE_HALF_HEIGHT < y0 || p.y - SSF3_PROJECTILE_HALF_HEIGHT > y1 do return false
	return true
}

// ── Match and round lifecycle ─────────────────────────────────────────────────────

ssf3_reset_round_state :: proc(s: ^SSF3) {
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		f.x = SSF3_START_X_0 if i == 0 else SSF3_START_X_1
		f.y = 0.0
		f.vx = 0.0
		f.vy = 0.0
		f.facing_left = i == 1 // champion faces right, challenger faces the champion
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
	}
	s.projectiles = {}
}

ssf3_setup_fighters :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	for i in 0 ..< 2 {
		p := s.champion if i == 0 else s.challenger
		f := &s.fighters[i]
		f.slot = p.slot
		f.character = p.fighter
		f.primary_power = p.primary_power
		f.secondary_power = p.secondary_power
		f.name = p.name
		f.account_id = 0
		if int(p.slot) < MAX_PLAYERS {
			pl := &sv.players[game.Soldier_Id(p.slot)]
			if pl.joined do f.account_id = pl.account_id
		}
	}
	ssf3_reset_round_state(s)
	ssf3_arena_reset(sv)
}

// Start a match between the current champion and challenger: reset the score, put the two
// fighters on the stage and open the 3-second Countdown.
ssf3_begin_match :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.champion_rounds = 0
	s.challenger_rounds = 0
	s.round = 1
	s.total_health = {0, 0}
	ssf3_clear_result(s)
	ssf3_setup_fighters(sv)
	s.phase = .Countdown
	s.timer = u16(SSF3_COUNTDOWN_TICKS)
	s.state_dirty = true
}

// Start solo practice against the Training Dummy: the champion stays, challenger becomes
// the dummy, and the normal Countdown/Fighting machinery runs. No round wins or result.
ssf3_start_practice :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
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
	s.phase = .Waiting
	s.round = 1
	s.champion_rounds = 0
	s.challenger_rounds = 0
	s.total_health = {0, 0}
	s.timer = 0
	ssf3_reset_round_state(s)
	ssf3_arena_reset(sv)
	ssf3_clear_result(s)
	s.state_dirty = true
	ssf3_flush_state(sv)
}

// Changing fighter during practice: update the live champion fighter and drop any
// transient state from the old character so every fighter can be tried at once. The
// dummy and the champion's position/health are left alone.
ssf3_practice_reset_fighter :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	f := &s.fighters[0]
	f.character = s.champion.fighter
	f.primary_power = s.champion.primary_power
	f.secondary_power = s.champion.secondary_power
	f.state = .Idle
	f.attack = .None
	f.attack_frame = 0
	f.attack_hit = false
	f.attack_spawned = false
	f.attack_dir = 0.0
	f.hitstun = 0
	f.blockstun = 0
	f.blocking = false
	f.crouching = false
	f.secondary_cd = 0
	f.vx = 0.0
	f.vy = 0.0
	f.y = 0.0
	f.grounded = true
	f.combo = 0
	f.input = {}
	f.prev_input = {}
	f.hist_len = 0
	s.fighters[1].combo = 0
	s.projectiles = {}
	ssf3_arena_cancel_action(sv, 0)
	if sv.ssf3_arena.ready {
		sol := &sv.ssf3_arena.world.soldiers[0]
		sol.body.pos.y = SSF3_FLOOR_Y - SSF3_BODY_FEET_OFFSET
		sol.body.old_pos.y = sol.body.pos.y
		sol.body.velocity = {}
		sol.body.forces = {}
		sol.body.on_ground = true
		sol.body.on_ground_last = true
		sol.body.on_ground_permanent = true
	}
}

ssf3_begin_fighting :: proc(s: ^SSF3) {
	s.phase = .Fighting
	s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
	for i in 0 ..< 2 {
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
	s.phase = .Countdown
	s.timer = u16(SSF3_COUNTDOWN_TICKS)
	s.state_dirty = true
}

// End the current round: credit the round win (or none for a draw), add both fighters'
// remaining health to the match total for the tie-break, and open the 2-second Round_End.
ssf3_finish_round :: proc(s: ^SSF3, winner: int) {
	if winner == 0 {
		if s.champion_rounds < 255 do s.champion_rounds += 1
	} else if winner == 1 {
		if s.challenger_rounds < 255 do s.challenger_rounds += 1
	}
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		s.total_health[i] += max(f.health, i32(0))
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
		f.vx = 0.0
		f.vy = 0.0
		f.y = 0.0
		f.grounded = true
		f.crouching = false
		f.attack_dir = 0.0
		f.secondary_cd = 0 // the secondary power is ready again next round
		f.input = {}
		f.prev_input = {}
		f.hist_len = 0
	}
	s.projectiles = {}
	s.phase = .Round_End
	s.timer = u16(SSF3_ROUND_END_TICKS)
	s.state_dirty = true
}

// After a round's pause: either the match is decided (2 round wins, or three rounds done
// with the round-wins and then total-health tie-breaks) or the next round begins.
ssf3_after_round :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if s.champion_rounds >= SSF3_ROUND_WINS || s.challenger_rounds >= SSF3_ROUND_WINS {
		winner := 0 if s.champion_rounds > s.challenger_rounds else 1
		ssf3_finish_decisive(sv, winner)
		return
	}
	if s.round >= SSF3_MAX_ROUNDS {
		if s.champion_rounds != s.challenger_rounds {
			winner := 0 if s.champion_rounds > s.challenger_rounds else 1
			ssf3_finish_decisive(sv, winner)
			return
		}
		if s.total_health[0] != s.total_health[1] {
			winner := 0 if s.total_health[0] > s.total_health[1] else 1
			ssf3_finish_decisive(sv, winner)
			return
		}
		ssf3_finish_draw(sv)
		return
	}
	ssf3_start_next_round(sv)
}

// ── Rating writes ─────────────────────────────────────────────────────────────────

SSF3_Rating_Row :: struct {
	mmr:    i32,
	games:  i32,
	wins:   i32,
	losses: i32,
}

SSF3_Rating_Result :: struct {
	ok:            bool,
	winner_before: i32,
	winner_after:  i32,
	loser_before:  i32,
	loser_after:   i32,
	gain:          i32,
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

ssf3_db_read_rating :: proc(db: ^Gather_DB, account_id: i64) -> (row: SSF3_Rating_Row, ok: bool) {
	row = {mmr = 1000, games = 0, wins = 0, losses = 0}
	if db.conn == nil || account_id == 0 do return row, false
	stmt := gdb_prepare(db.conn, `SELECT mmr, games, wins, losses FROM ssf3_ratings WHERE account_id = ?`) or_return
	defer gdb_finalize(stmt)
	if !gdb_bind_i64(stmt, 1, account_id) do return row, false
	found, good := gdb_step(stmt)
	if !good do return row, false
	if found {
		row.mmr = i32(gdb_col_i64(stmt, 0))
		row.games = i32(gdb_col_i64(stmt, 1))
		row.wins = i32(gdb_col_i64(stmt, 2))
		row.losses = i32(gdb_col_i64(stmt, 3))
	}
	return row, true
}

// One decisive match's separate SSF3 rating update: read both rows (default 1000/0/0/0),
// Elo K=32, write both ratings and the match row in one transaction. False (and the DB
// rollback) on any error; the caller keeps the game result and logs the failure.
ssf3_db_record_result :: proc(db: ^Gather_DB, winner_account, loser_account: i64, winner_fighter, loser_fighter: net.SSF3_Fighter, winner_rounds, loser_rounds: int, ended_at: i64) -> (res: SSF3_Rating_Result) {
	if db.conn == nil || winner_account == 0 || loser_account == 0 do return
	if !gather_db_begin(db) do return
	ok := true
	w_row, w_ok := ssf3_db_read_rating(db, winner_account)
	l_row, l_ok := ssf3_db_read_rating(db, loser_account)
	if !w_ok || !l_ok do ok = false
	if !ok {
		gather_db_rollback(db)
		return
	}
	winner_before := w_row.mmr
	loser_before := l_row.mmr
	expected := 1.0 / (1.0 + math.pow(10.0, (f64(loser_before) - f64(winner_before)) / 400.0))
	delta := SSF3_ELO_K * (1.0 - expected)
	winner_after := i32(math.round(f64(winner_before) + delta))
	loser_after := i32(math.round(f64(loser_before) - delta))
	if winner_after < 0 do winner_after = 0
	if loser_after < 0 do loser_after = 0
	res = {
		ok = true,
		winner_before = winner_before,
		winner_after = winner_after,
		loser_before = loser_before,
		loser_after = loser_after,
		gain = winner_after - winner_before,
	}
	// Winner's rating row.
	wstmt, wprep := gdb_prepare(db.conn, `
		INSERT OR REPLACE INTO ssf3_ratings (account_id, mmr, games, wins, losses, updated_at)
		VALUES (?, ?, ?, ?, ?, ?)`)
	if !wprep || wstmt == nil {
		ok = false
	} else {
		good := gdb_bind_i64(wstmt, 1, winner_account) &&
			gdb_bind_i64(wstmt, 2, i64(winner_after)) &&
			gdb_bind_i64(wstmt, 3, i64(w_row.games + 1)) &&
			gdb_bind_i64(wstmt, 4, i64(w_row.wins + 1)) &&
			gdb_bind_i64(wstmt, 5, i64(w_row.losses)) &&
			gdb_bind_i64(wstmt, 6, ended_at)
		if good do _, good = gdb_step(wstmt)
		gdb_finalize(wstmt)
		ok = ok && good
	}
	// Loser's rating row.
	if ok {
		lstmt, lprep := gdb_prepare(db.conn, `
			INSERT OR REPLACE INTO ssf3_ratings (account_id, mmr, games, wins, losses, updated_at)
			VALUES (?, ?, ?, ?, ?, ?)`)
		if !lprep || lstmt == nil {
			ok = false
		} else {
			good := gdb_bind_i64(lstmt, 1, loser_account) &&
				gdb_bind_i64(lstmt, 2, i64(loser_after)) &&
				gdb_bind_i64(lstmt, 3, i64(l_row.games + 1)) &&
				gdb_bind_i64(lstmt, 4, i64(l_row.wins)) &&
				gdb_bind_i64(lstmt, 5, i64(l_row.losses + 1)) &&
				gdb_bind_i64(lstmt, 6, ended_at)
			if good do _, good = gdb_step(lstmt)
			gdb_finalize(lstmt)
			ok = ok && good
		}
	}
	// The match row.
	if ok {
		mstmt, mprep := gdb_prepare(db.conn, `
			INSERT INTO ssf3_matches (
				winner_account_id, loser_account_id, winner_fighter, loser_fighter,
				winner_mmr_before, winner_mmr_after, loser_mmr_before, loser_mmr_after,
				winner_rounds, loser_rounds, ended_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
		if !mprep || mstmt == nil {
			ok = false
		} else {
			good := gdb_bind_i64(mstmt, 1, winner_account) &&
				gdb_bind_i64(mstmt, 2, loser_account) &&
				gdb_bind_text(mstmt, 3, ssf3_fighter_name(winner_fighter)) &&
				gdb_bind_text(mstmt, 4, ssf3_fighter_name(loser_fighter)) &&
				gdb_bind_i64(mstmt, 5, i64(winner_before)) &&
				gdb_bind_i64(mstmt, 6, i64(winner_after)) &&
				gdb_bind_i64(mstmt, 7, i64(loser_before)) &&
				gdb_bind_i64(mstmt, 8, i64(loser_after)) &&
				gdb_bind_i64(mstmt, 9, i64(winner_rounds)) &&
				gdb_bind_i64(mstmt, 10, i64(loser_rounds)) &&
				gdb_bind_i64(mstmt, 11, ended_at)
			if good do _, good = gdb_step(mstmt)
			gdb_finalize(mstmt)
			ok = ok && good
		}
	}
	if !ok {
		gather_db_rollback(db)
		res = {}
		return
	}
	if !gather_db_commit(db) {
		gather_db_rollback(db)
		res = {}
		return
	}
	return
}

// ── Finishing a match ─────────────────────────────────────────────────────────────

// End the match with a decisive winner (a KO/timeout/tie-break win or a forfeit). The
// winner becomes champion, the loser leaves the system, the rating is written, and the
// 4-second Match_End holds the result.
ssf3_finish_decisive :: proc(sv: ^Server, winner_index: int) {
	s := &sv.gather.ssf3
	if s.practice do return // practice never rates or records a result
	if winner_index != 0 && winner_index != 1 do return
	loser_index := 1 - winner_index
	w := &s.fighters[winner_index]
	l := &s.fighters[loser_index]
	winner_rounds := int(s.challenger_rounds) if winner_index == 1 else int(s.champion_rounds)
	loser_rounds := int(s.champion_rounds) if winner_index == 1 else int(s.challenger_rounds)

	s.winner_slot = w.slot
	s.winner_name = w.name
	s.winner_fighter = w.character
	s.loser_name = l.name
	s.loser_fighter = l.character
	s.winner_mmr = 0
	s.loser_mmr = 0
	s.winner_gain = 0
	now := i64(time.to_unix_seconds(time.now()))
	if res := ssf3_db_record_result(&sv.gather.db, w.account_id, l.account_id, w.character, l.character, winner_rounds, loser_rounds, now); res.ok {
		s.winner_mmr = u32(max(res.winner_after, i32(0)))
		s.loser_mmr = u32(max(res.loser_after, i32(0)))
		s.winner_gain = res.gain
	} else if w.account_id != 0 && l.account_id != 0 && sv.gather.db.conn != nil {
		log.errorf("ssf3: the rating for account %d vs %d couldn't be saved", w.account_id, l.account_id)
	}

	// The winner is the champion; no challenger is active while the result stands; the
	// loser has left the system (they may rejoin the queue).
	s.champion = net.SSF3_Player{slot = w.slot, fighter = w.character, name = w.name, primary_power = w.primary_power, secondary_power = w.secondary_power}
	s.challenger = ssf3_player_empty()
	s.champion_rounds = u8(clamp(winner_rounds, 0, 255))
	s.challenger_rounds = u8(clamp(loser_rounds, 0, 255))
	s.phase = .Match_End
	s.timer = u16(SSF3_MATCH_END_TICKS)
	s.state_dirty = true
}

// End the match as a draw: no rating is written; the champion stays and the drawn
// challenger returns to the back of the queue (or becomes a spectator if it is full).
ssf3_finish_draw :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if s.practice do return
	ch := &s.fighters[1]
	if ch.slot != SSF3_NO_SLOT && s.queue_count < SSF3_QUEUE_MAX {
		s.queue[s.queue_count] = net.SSF3_Player{slot = ch.slot, fighter = ch.character, name = ch.name, primary_power = ch.primary_power, secondary_power = ch.secondary_power}
		s.queue_count += 1
	}
	ssf3_clear_result(s)
	s.challenger = ssf3_player_empty()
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
	s.champion_rounds = 0
	s.challenger_rounds = 0
	s.round = 1
	if !ssf3_slot_online(sv, s.champion) {
		if s.queue_count > 0 {
			s.champion = ssf3_pop_queue(s)
		} else {
			ssf3_deactivate(sv)
			return
		}
	}
	if s.queue_count > 0 {
		s.challenger = ssf3_pop_queue(s)
		ssf3_begin_match(sv)
	} else {
		s.phase = .Waiting
		s.challenger = ssf3_player_empty()
		s.total_health = {0, 0}
		s.state_dirty = true
	}
}

// The champion left while no match was undecided (waiting, or the result pause): promote
// the next queued player, or start a new match with them, or go inactive when empty.
ssf3_promote_champion :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	s.practice = false // practice cannot survive a champion change
	s.projectiles = {}
	s.timer = 0
	ssf3_clear_result(s)
	s.champion_rounds = 0
	s.challenger_rounds = 0
	s.round = 1
	s.total_health = {0, 0}
	if s.queue_count > 0 {
		s.champion = ssf3_pop_queue(s)
		if s.queue_count > 0 {
			s.challenger = ssf3_pop_queue(s)
			ssf3_begin_match(sv)
		} else {
			s.phase = .Waiting
			s.challenger = ssf3_player_empty()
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
	s.total_health = {0, 0}
	s.projectiles = {}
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
ssf3_leave :: proc(sv: ^Server, slot: game.Soldier_Id) {
	s := &sv.gather.ssf3
	if !s.active {
		tell(sv, slot, "SSF3 isn't running.")
		return
	}
	n := u8(slot)
	qidx := ssf3_queue_find(s, n)
	if qidx >= 0 {
		ssf3_queue_remove_at(s, qidx)
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You left the SSF3 queue.")
		return
	}
	if s.champion.slot == n {
		if s.practice {
			// Leaving practice is leaving SSF3: no forfeit to the dummy and no rating.
			s.practice = false
			s.challenger = ssf3_player_empty()
			s.projectiles = {}
			s.timer = 0
			ssf3_promote_champion(sv)
		} else {
			switch s.phase {
			case .Inactive:
			case .Waiting, .Match_End:
				ssf3_promote_champion(sv)
			case .Countdown, .Fighting, .Round_End:
				ssf3_finish_decisive(sv, 1) // the challenger wins by forfeit
			}
		}
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You left SSF3.")
		return
	}
	if s.challenger.slot == n {
		switch s.phase {
		case .Inactive, .Waiting:
			// No active match; clear the stale challenger role defensively.
			s.challenger = ssf3_player_empty()
			s.state_dirty = true
		case .Countdown, .Fighting, .Round_End:
			ssf3_finish_decisive(sv, 0) // the champion wins by forfeit
			s.state_dirty = true
		case .Match_End:
			s.challenger = ssf3_player_empty()
			s.state_dirty = true
		}
		ssf3_flush_state(sv)
		tell(sv, slot, "You left SSF3.")
		return
	}
	tell(sv, slot, "You're not in SSF3.")
}

// .Select_Fighter: a queue member, the waiting champion, or the champion during Match_End
// may change their primary special and secondary power; fighters in a match cannot.
ssf3_select_powers :: proc(sv: ^Server, slot: game.Soldier_Id, primary_in: net.SSF3_Primary_Power, secondary_in: net.SSF3_Secondary_Power) {
	primary, secondary := primary_in, secondary_in
	if int(primary) >= net.SSF3_PRIMARY_COUNT do primary = .Hadouken
	if int(secondary) >= net.SSF3_SECONDARY_COUNT do secondary = .Shoryuken
	s := &sv.gather.ssf3
	n := u8(slot)
	qidx := ssf3_queue_find(s, n)
	if qidx >= 0 {
		s.queue[qidx].primary_power = primary
		s.queue[qidx].secondary_power = secondary
		s.queue[qidx].fighter = ssf3_character_for_primary(primary)
		s.state_dirty = true
		ssf3_flush_state(sv)
		return
	}
	if s.champion.slot == n && (s.phase == .Waiting || s.phase == .Match_End || s.practice) {
		s.champion.primary_power = primary
		s.champion.secondary_power = secondary
		s.champion.fighter = ssf3_character_for_primary(primary)
		if s.practice {
			// Practice allows switching on the live champion between Countdown/Fighting.
			ssf3_practice_reset_fighter(sv)
		}
		s.state_dirty = true
		ssf3_flush_state(sv)
		return
	}
	if ssf3_is_participant(s, n) {
		tell(sv, slot, "You can't change powers during a match.")
	} else {
		tell(sv, slot, "Choose your powers when you join SSF3.")
	}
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
			s.champion = ssf3_player_of(sv, slot, primary, secondary)
			s.challenger = ssf3_player_empty()
			s.phase = .Waiting
			s.round = 1
			s.champion_rounds = 0
			s.challenger_rounds = 0
			s.total_health = {0, 0}
			s.projectiles = {}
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
		tell(sv, slot, "You're already in SSF3.")
		return
	}
	// A player plays one mini-game at a time: joining SSF3 leaves their own deathmatch
	// place, while the deathmatch continues for everyone else.
	if player.dm_joined do gather_dm_leave(sv, slot)
	if !s.active {
		// SSF3 starts alongside the idle deathmatch, which keeps its round and pause state.
		s.active = true
		s.phase = .Waiting
		s.round = 1
		s.champion = ssf3_player_of(sv, slot, primary, secondary)
		s.challenger = ssf3_player_empty()
		s.queue_count = 0
		s.champion_rounds = 0
		s.challenger_rounds = 0
		s.total_health = {0, 0}
		s.projectiles = {}
		ssf3_clear_result(s)
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You are the SSF3 champion. Waiting for a challenger.")
		return
	}
	if s.practice {
		// A real challenger ends solo practice and starts a normal rated match at once.
		s.practice = false
		s.challenger = ssf3_player_of(sv, slot, primary, secondary)
		ssf3_begin_match(sv)
		ssf3_flush_state(sv)
		tell(sv, slot, "Practice ended. You are the SSF3 challenger.")
		return
	}
	switch s.phase {
	case .Inactive:
	case .Waiting:
		if !ssf3_player_present(s.champion) {
			s.champion = ssf3_player_of(sv, slot, primary, secondary)
			s.state_dirty = true
			ssf3_flush_state(sv)
			return
		}
		s.challenger = ssf3_player_of(sv, slot, primary, secondary)
		ssf3_begin_match(sv)
		ssf3_flush_state(sv)
		tell(sv, slot, "You are the SSF3 challenger.")
	case .Countdown, .Fighting, .Round_End, .Match_End:
		if s.queue_count >= SSF3_QUEUE_MAX {
			tell(sv, slot, "The SSF3 queue is full (8).")
			return
		}
		s.queue[s.queue_count] = ssf3_player_of(sv, slot, primary, secondary)
		s.queue_count += 1
		s.state_dirty = true
		ssf3_flush_state(sv)
		tell(sv, slot, "You joined the SSF3 challenger queue.")
	}
}

// A player leaving the server: queue removal, champion promotion, or a forfeit win for
// the opponent when a fighter leaves an undecided match.
ssf3_player_left :: proc(sv: ^Server, slot: game.Soldier_Id) {
	g := &sv.gather
	s := &g.ssf3
	if !g.enabled || !s.active do return
	n := u8(slot)
	qidx := ssf3_queue_find(s, n)
	if qidx >= 0 {
		ssf3_queue_remove_at(s, qidx)
		s.state_dirty = true
		ssf3_flush_state(sv)
		return
	}
	if s.champion.slot == n {
		if s.practice {
			// A champion disconnecting in practice leaves SSF3 normally: no forfeit/rating.
			s.practice = false
			s.challenger = ssf3_player_empty()
			s.projectiles = {}
			s.timer = 0
			ssf3_promote_champion(sv)
		} else {
			switch s.phase {
			case .Inactive:
			case .Waiting, .Match_End:
				ssf3_promote_champion(sv)
			case .Countdown, .Fighting, .Round_End:
				ssf3_finish_decisive(sv, 1) // the challenger wins by forfeit; the rating counts
			}
		}
		s.state_dirty = true
		ssf3_flush_state(sv)
		return
	}
	if s.challenger.slot == n {
		switch s.phase {
		case .Inactive, .Waiting, .Match_End:
			// No undecided match to forfeit.
			s.challenger = ssf3_player_empty()
			s.state_dirty = true
		case .Countdown, .Fighting, .Round_End:
			ssf3_finish_decisive(sv, 0) // the champion wins by forfeit; the rating counts
			s.state_dirty = true
		}
		ssf3_flush_state(sv)
		return
	}
}

// .SSF3_Action from the line: join, leave or pick a fighter while the gather is idle.
ssf3_action :: proc(sv: ^Server, slot: game.Soldier_Id, e: ^net.Event) {
	if !sv.gather.enabled {
		tell(sv, slot, "SSF3 is the gather server's waiting room.")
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
		tell(sv, slot, "SSF3 opens while the gather is idle.")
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

// ── The fighting tick ─────────────────────────────────────────────────────────────

// One tick of the fight. Returns with phase Round_End when a round is decided, or leaves
// Fighting running; the caller sends the frame and flushes the state.
ssf3_step_fighting :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	if s.phase != .Fighting do return

	// Round clock. Practice has no round clock: the timer is held at its full value.
	if s.practice {
		s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
	} else if s.timer > 0 {
		s.timer -= 1
	}

	// Stuns and the secondary cooldown count down; a hitstun ending
	// resets the combo on both frames.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		if f.secondary_cd > 0 do f.secondary_cd -= 1
		if f.hitstun > 0 {
			f.hitstun -= 1
			if f.hitstun == 0 {
				s.fighters[0].combo = 0
				s.fighters[1].combo = 0
				if f.state == .Hit do f.state = .Idle
			}
		}
		if f.blockstun > 0 {
			f.blockstun -= 1
			if f.blockstun == 0 && f.state == .Block && (f.input.buttons & net.SSF3_INPUT_BLOCK) == 0 {
				f.state = .Idle
			}
		}
	}

	// Auto-facing: each fighter turns toward the other, unless the mouse aim sent exactly
	// one aim bit (SSF3_INPUT_AIM_LEFT/RIGHT in dir); that overrides the facing. The aim
	// bits are ignored by movement and the direction-symbol/special history, which only
	// read the low four bits.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		other := 1 - i
		aim_left := (f.input.dir & net.SSF3_INPUT_AIM_LEFT) != 0
		aim_right := (f.input.dir & net.SSF3_INPUT_AIM_RIGHT) != 0
		if aim_left != aim_right {
			f.facing_left = aim_left
			continue
		}
		if s.fighters[other].x < f.x {
			f.facing_left = true
		} else if s.fighters[other].x > f.x {
			f.facing_left = false
		}
	}

	// Per-fighter input, attack starts and the real Soldat movement step. SSF3's own
	// attacks, hits, blocks and KO sit on top of the core soldier: hit/blockstun and KO
	// briefly lock movement, but punches and powers can start and play while running,
	// rolling, prone or airborne, and never cancel the core movement.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		input := f.input
		sym := ssf3_dir_symbol(f, input.dir)
		ssf3_push_input(f, sym)
		f.blocking = false

		// New presses this tick, and the held directions.
		new_light := (input.buttons & net.SSF3_INPUT_LIGHT) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_LIGHT) == 0
		new_heavy := (input.buttons & net.SSF3_INPUT_HEAVY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_HEAVY) == 0
		new_secondary := (input.buttons & net.SSF3_INPUT_SECONDARY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_SECONDARY) == 0
		new_kick := (input.extra & net.SSF3_INPUT_KICK) != 0 && (f.prev_input.extra & net.SSF3_INPUT_KICK) == 0
		new_prone := (input.extra & net.SSF3_INPUT_PRONE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_PRONE) == 0
		dir_x: f32 = 0.0
		if (input.dir & net.SSF3_INPUT_LEFT) != 0 && (input.dir & net.SSF3_INPUT_RIGHT) == 0 {
			dir_x = -1.0
		} else if (input.dir & net.SSF3_INPUT_RIGHT) != 0 && (input.dir & net.SSF3_INPUT_LEFT) == 0 {
			dir_x = 1.0
		}
		facing_dir: f32 = -1.0 if f.facing_left else 1.0

		if !ssf3_arena_ensure(sv) {
			f.prev_input = input
			continue
		}
		ssf3_arena_sync_to_core(sv, i)
		core_sol := &sv.ssf3_arena.world.soldiers[game.Soldier_Id(i)]
		was_backflip := f.legs == u8(res.Animation_Id.Roll_Back) || f.body_anim == u8(res.Animation_Id.Roll_Back)

		buttons := game.Buttons{}
		handled := false
		locked_state := net.SSF3_Fighter_State.Idle

		if f.state == .KO {
			handled, locked_state = true, .KO
		} else if f.hitstun > 0 {
			handled, locked_state = true, .Hit
		} else if f.blockstun > 0 {
			handled, locked_state, f.blocking = true, .Block, true
		} else {
			// Advance the attack in progress, ending it after startup+active+recovery.
			if f.attack != .None {
				f.attack_frame += 1
				def := ssf3_attack_def(f.character, f.primary_power, f.secondary_power, f.attack)
				total := def.startup + def.active + def.recovery
				if f.attack_frame >= total {
					f.attack = .None
					f.attack_frame = 0
					f.attack_hit = false
					f.attack_spawned = false
					f.attack_dir = 0.0
				} else if def.advance != 0.0 && f.attack_frame < def.startup + def.active {
					sol := &sv.ssf3_arena.world.soldiers[game.Soldier_Id(i)]
					sol.body.pos.x = clamp(sol.body.pos.x + f.attack_dir * def.advance, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
					sol.body.old_pos.x = sol.body.pos.x
					f.x = sol.body.pos.x
				}
			}

			// Blocking still needs a free, grounded, standing/walking/crouching fighter.
			grounded_free := f.grounded && (f.state == .Idle || f.state == .Walk || f.state == .Crouch)
			if f.attack == .None && grounded_free && (input.buttons & net.SSF3_INPUT_BLOCK) != 0 {
				f.blocking = true
				handled, locked_state = true, .Block
			} else {
				// Any new attack may start from any movement state: running, rolling, prone
				// or airborne. Movement buttons keep going to the core soldier either way.
				if f.attack == .None && (new_light || new_heavy || new_secondary || new_kick) {
					ssf3_try_start_attack(sv, i)
				}
				if f.attack != .None {
					f.blocking = false
					handled, locked_state = true, .Attack
				}
				buttons = ssf3_move_buttons(input, new_prone)
			}
		}
		core_jetting := ssf3_arena_step(sv, i, buttons, f.facing_left)
		// The normal Soldat jet/backflip keeps its core animation and physics; its one
		// extra is a horizontal speed burst when the Roll_Back flip begins.
		now_backflip := core_sol.pose.legs.id == .Roll_Back || core_sol.pose.body.id == .Roll_Back
		if now_backflip && !was_backflip && f.state != .KO && f.hitstun == 0 && f.blockstun == 0 {
			boost_dir := dir_x if dir_x != 0.0 else -facing_dir
			core_sol.body.velocity.x = boost_dir * SSF3_JET_BOOST_SPEED
		}
		jetting := core_jetting
		ssf3_arena_mirror(sv, i, jetting)
		if handled {
			f.state = locked_state
			f.blocking = locked_state == .Block
		} else {
			sol := &sv.ssf3_arena.world.soldiers[game.Soldier_Id(i)]
			f.state = ssf3_arena_state(sol, f.grounded)
			f.blocking = false
		}
		f.prev_input = input
	}
	if sv.ssf3_arena.ready do sv.ssf3_arena.world.tick += 1

	// Active melee attacks and projectile spawns.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		if f.attack == .None || f.attack_frame == 0 do continue
		def := ssf3_attack_def(f.character, f.primary_power, f.secondary_power, f.attack)
		if f.attack_frame < def.startup || f.attack_frame >= def.startup + def.active do continue
		if def.projectile {
			if !f.attack_spawned {
				f.attack_spawned = true
				ssf3_spawn_projectile(s, i, def)
			}
			continue
		}
		if f.attack_hit do continue
		tgt := &s.fighters[1 - i]
		if ssf3_in_melee_range(f, tgt, def) {
			if ssf3_apply_hit(sv, i, 1 - i, def.damage, def.hitstun, def.blockstun, def.pushback) {
				f.attack_hit = true
			}
		}
	}

	// Projectiles move and hit.
	for i in 0 ..< SSF3_PROJECTILES_MAX {
		p := &s.projectiles[i]
		if !p.active do continue
		p.x += p.vx
		if p.x < -60.0 || p.x > SSF3_STAGE_MAX + 60.0 {
			p.active = false
			continue
		}
		tgt := &s.fighters[1 - int(p.owner)]
		if ssf3_projectile_hits(p, tgt) {
			if ssf3_apply_hit(sv, int(p.owner), 1 - int(p.owner), p.damage, p.hitstun, p.blockstun, p.pushback) {
				p.active = false
			}
		}
	}

	// KO or the round clock running out decides the round.
	ko0 := s.fighters[0].health <= 0
	ko1 := s.fighters[1].health <= 0
	if ko0 || ko1 {
		if s.practice {
			// Continuous practice: a KO resets both fighters at once and Fighting carries on;
			// no round win, no Round_End/Match_End, no result or rating, timer back to full.
			ssf3_reset_round_state(s)
			ssf3_arena_reset(sv)
			s.round = 1
			s.champion_rounds = 0
			s.challenger_rounds = 0
			s.total_health = {0, 0}
			s.timer = u16(SSF3_ROUND_SECONDS * game.TICK_RATE)
			s.state_dirty = true
			return
		}
		if ko0 {
			s.fighters[0].health = 0
			s.fighters[0].state = .KO
			s.fighters[0].attack = .None
		}
		if ko1 {
			s.fighters[1].health = 0
			s.fighters[1].state = .KO
			s.fighters[1].attack = .None
		}
		winner := -1
		if ko0 && !ko1 {
			winner = 1
		} else if ko1 && !ko0 {
			winner = 0
		}
		ssf3_finish_round(s, winner)
		return
	}
	if !s.practice && s.timer == 0 {
		winner := -1
		if s.fighters[0].health > s.fighters[1].health {
			winner = 0
		} else if s.fighters[1].health > s.fighters[0].health {
			winner = 1
		}
		ssf3_finish_round(s, winner)
	}
}

// The gather tick's SSF3 step: flush state, simulate while idle, and send frames while a
// match exists. The deathmatch has its own tick and keeps running alongside SSF3.
ssf3_tick :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.enabled do return
	s := &g.ssf3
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
