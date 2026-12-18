package server

import "core:log"
import "core:math"
import "core:time"

import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// SSF3: the waiting room's 1v1 fighting minigame.
//
// The gather server runs a single winner-stays lobby while gather phase is Idle:
//   - Join puts a signed-in player in the system. The first is the waiting champion; the
//     second joins as challenger and a best-of-three match starts after a 3-second
//     Countdown; later joiners wait in the challenger queue (max 8). Everyone else watches.
//   - A round is 60 seconds, 100 health each, on a 0..2000 stage, with Soldat-style
//     momentum movement (run, variable jump, roll, cannonball/inverse cannonball), block,
//     light/heavy attacks, four character specials and a cooldown secondary power; the
//     first to two round wins takes the match.
//     A round on time goes to the higher health, equal health is a drawn round; after
//     three rounds the tie-break is round wins, then total health left across the rounds.
//   - The winner stays champion and the loser leaves the system (may rejoin the queue);
//     after a ~4-second Match_End the next queued challenger fights. A draw writes no
//     rating: the champion stays and the challenger returns to the back of the queue (or
//     becomes a spectator if the queue is full).
//   - If the champion leaves while waiting the next queued player is promoted; if either
//     fighter leaves during a match the opponent wins by forfeit and the separate SSF3
//     rating is updated. If the system becomes empty it goes inactive and the idle
//     deathmatch waiting room restarts.
//
// SSF3 has priority over the deathmatch waiting room: the first participant ends the
// idle deathmatch without writing its stats, and deathmatch joins are refused until SSF3
// ends. A gather starting cancels SSF3 without rating an unfinished match.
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
SSF3_GRAVITY :: f32(0.9)
SSF3_BLOCK_DAMAGE_PERCENT :: i32(20)
SSF3_PROJECTILE_Y :: f32(45.0)
SSF3_PROJECTILE_HALF_WIDTH :: f32(40.0)

// Soldat movement and secondary power tunables.
SSF3_GROUND_ACCEL :: f32(0.8)              // run acceleration, units/tick²
SSF3_GROUND_FRICTION :: f32(0.55)          // grounded deceleration without input, units/tick²
SSF3_AIR_CONTROL :: f32(0.4)               // air acceleration toward held direction, units/tick²
SSF3_SHORT_HOP_GRAVITY_MULT :: f32(2.0)    // gravity while rising with W not held
SSF3_ROLL_TICKS :: 18                      // a roll lasts 18 ticks
SSF3_ROLL_SPEED_MULT :: f32(1.6)           // roll burst = 1.6 × character run speed
SSF3_ROLL_MIN_SPEED :: f32(0.2)            // grounded |vx| that still counts as moving for a roll
SSF3_CANNON_SPEED_MULT :: f32(2.2)         // cannonball burst = 2.2 × character run speed
SSF3_CANNON_POP :: f32(4.0)                // minimum upward velocity at the start of a cannonball
SSF3_CANNON_MAX_TICKS :: 50                // a cannonball times out after 50 ticks in the air
SSF3_INVERSE_BONUS :: f32(1.07)            // inverse landing: forward momentum × 1.07
SSF3_INVERSE_STEP :: f32(5.0)              // inverse landing: extra forward step, stage units
SSF3_INVERSE_FLASH_TICKS :: 18             // `inverse` stays true this many ticks after landing
SSF3_SECONDARY_COOLDOWN :: 180             // 3 seconds at 60 ticks/s

// Soldat flat-ground jet movement (no fuel: the jet button is a held movement trigger).
SSF3_SIDE_JUMP_SPEED :: f32(3.2)           // side jump: horizontal boost in the held direction
SSF3_BACKJUMP_SPEED :: f32(2.4)            // backjump: counter-momentum in the held direction
SSF3_MINI_BACKFLIP_TICKS :: 4              // a backflip pressed this early in the jump is a mini
SSF3_AIR_JET_THRUST :: f32(1.2)            // jump thrust while the jet is held (no fuel)
SSF3_AIR_JET_MAX_RISE :: f32(8.0)          // cap on continuous jump jet rise speed
SSF3_GROUND_JET_LIFT :: f32(6.0)           // lifting off the ground with the jet held
SSF3_SEMI_SPEED_MULT :: f32(1.5)           // semi-cannonball horizontal burst (higher arc)
SSF3_SEMI_POP :: f32(10.0)                 // semi-cannonball upward pop
SSF3_BACKFLIP_SPEED :: f32(6.5)            // backflip: backward speed (opposite facing)
SSF3_BACKFLIP_LIFT :: f32(14.0)            // backflip: upward boost
SSF3_BACKFLIP_MINI_MULT :: f32(0.55)       // mini backflip scales the backward speed
SSF3_BACKFLIP_MINI_LIFT :: f32(9.0)        // mini backflip lift
SSF3_BACKFLIP_HOLD_THRUST :: f32(1.2)      // holding jet during a backflip adds upward momentum
SSF3_BACKFLIP_MAX_RISE :: f32(20.0)        // cap on the backflip hold rise speed
SSF3_JET_ROLL_LIFT :: f32(5.0)             // jet roll takeoff / re-lift
SSF3_JET_ROLL_GRAVITY_MULT :: f32(0.5)     // reduced gravity while jet-rolling in the air
SSF3_ROLL_HARD_SPEED_MULT :: f32(1.7)      // hard roll: burst the other way
SSF3_PRONE_CRAWL_SPEED :: f32(1.8)         // prone: slow crawl speed
SSF3_SUPERMAN_SPEED :: f32(7.0)            // superman glide: horizontal speed
SSF3_SUPERMAN_LIFT :: f32(3.0)             // superman: takeoff lift from prone on the ground
SSF3_SUPERMAN_GRAVITY_MULT :: f32(0.25)    // superman glide: slower fall
SSF3_SUPERMAN_MAX_FALL :: f32(1.5)         // superman glide: cap on the fall speed

SSF3_QUEUE_MAX :: net.SSF3_QUEUE_MAX
SSF3_PROJECTILES_MAX :: net.SSF3_PROJECTILES_MAX
SSF3_NO_SLOT :: net.SSF3_NO_SLOT
SSF3_FIGHTER_COUNT :: net.SSF3_FIGHTER_COUNT
SSF3_DUMMY_NAME :: "Training Dummy"

// The kind of airborne jet move in progress while state == .Cannon. Cannon and Semi use
// the inverse landing rule; Backflip lands without it and adds hold thrust while jetting.
SSF3_Air_Mode :: enum u8 {
	None,
	Cannon,
	Semi,
	Backflip,
}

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
	character:      net.SSF3_Fighter,
	x, y:           f32,
	vx:             f32, // horizontal momentum (run, roll, cannonball, pushback)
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
	roll_ticks:     int, // ticks left in a roll; state .Roll while > 0
	cannon_ticks:   int, // ticks left in a cannonball; state .Cannon while > 0
	air_mode:       SSF3_Air_Mode, // which airborne jet move .Cannon is playing
	jump_ticks:     int, // ticks airborne since the jump takeoff (for the mini backflip)
	roll_facing_left: bool, // facing when the roll began: a mouse-facing flip reverses the roll
	prone_superman: bool, // superman glide was active: releasing the jet stands up in the air
	jet_trigger_pending: bool, // jumped with the jet already held: the first air tick triggers it
	jetting:        bool, // the jet is firing this tick (frame.jetting: flames)
	jump_boost:     bool, // this airborne arc is a real jump (W-held variable height applies)
	attack_dir:     f32, // facing direction when the attack started (+1 right, -1 left)
	secondary_cd:   int, // ticks until the secondary power is ready; 0 ready
	inverse_ticks:  int, // ticks left on the `inverse` landing flash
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
	restart_dm_pending: bool, // deactivated: gather_tick restarts the idle deathmatch
}

// ── Small helpers ─────────────────────────────────────────────────────────────────

ssf3_player_empty :: proc() -> net.SSF3_Player {
	return net.SSF3_Player{slot = SSF3_NO_SLOT, fighter = .Ryu}
}

// The solo practice opponent: a real dummy on the wire (name and fighter) but no player
// slot, so no input, account, queue place or rating can ever belong to it.
ssf3_dummy_player :: proc() -> net.SSF3_Player {
	p := net.SSF3_Player{slot = SSF3_NO_SLOT, fighter = .Ryu}
	utils.short_string_set(&p.name, SSF3_DUMMY_NAME)
	return p
}

ssf3_player_present :: proc(p: net.SSF3_Player) -> bool {
	return p.slot != SSF3_NO_SLOT
}

ssf3_player_of :: proc(sv: ^Server, slot: game.Soldier_Id, fighter: net.SSF3_Fighter) -> net.SSF3_Player {
	return net.SSF3_Player{slot = u8(slot), fighter = fighter, name = sv.players[slot].name}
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
	case .Roll:   return u16(clamp(f.roll_ticks, 0, 65535))
	case .Cannon: return u16(clamp(f.cannon_ticks, 0, 65535))
	case .Idle, .Walk, .Jump, .Crouch, .KO, .Prone:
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
		e.inverse = f.inverse_ticks > 0
		e.jetting = f.jetting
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

ssf3_speed :: proc(c: net.SSF3_Fighter) -> f32 {
	switch c {
	case .Ryu:     return 4.0
	case .Ken:     return 4.6
	case .Blanka:  return 5.4
	case .Dhalsim: return 3.2
	}
	return 4.0
}

ssf3_jump_speed :: proc(c: net.SSF3_Fighter) -> f32 {
	switch c {
	case .Ryu:     return 16.0
	case .Ken:     return 16.5
	case .Blanka:  return 17.5
	case .Dhalsim: return 14.0
	}
	return 16.0
}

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
}

// The frame data of one attack for one character. Tuned so a light hit's recovery leaves
// enough time to press heavy and chain before the light's hitstun ends.
ssf3_attack_def :: proc(character: net.SSF3_Fighter, attack: net.SSF3_Attack) -> SSF3_Attack_Def {
	switch attack {
	case .Light:
		return {
			startup = 4, active = 4, recovery = 7,
			damage = ssf3_light_damage(character), range = ssf3_reach(character),
			hitstun = 22, blockstun = 10, pushback = 10.0,
		}
	case .Heavy:
		return {
			startup = 7, active = 5, recovery = 14,
			damage = ssf3_heavy_damage(character), range = ssf3_reach(character),
			hitstun = 26, blockstun = 14, pushback = 16.0,
		}
	case .Special:
		switch character {
		case .Ryu: // Hadouken
			return {startup = 8, active = 2, recovery = 18, damage = 11, hitstun = 20, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 9.0}
		case .Ken: // Shoryuken
			return {startup = 5, active = 6, recovery = 18, damage = 14, range = 70.0, hitstun = 28, blockstun = 16, pushback = 18.0}
		case .Blanka: // Electric Thunder
			return {startup = 5, active = 8, recovery = 16, damage = 10, range = 68.0, hitstun = 22, blockstun = 14, pushback = 12.0}
		case .Dhalsim: // Yoga Fire
			return {startup = 9, active = 2, recovery = 20, damage = 12, hitstun = 22, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 8.0}
		}
	case .Secondary:
		switch character {
		case .Ryu: // Shoryuken: close rising uppercut, high damage and strong hitstun.
			return {startup = 4, active = 7, recovery = 20, damage = 15, range = 75.0, hitstun = 32, blockstun = 18, pushback = 20.0, hop_vy = 7.0}
		case .Ken: // Hadouken: fast projectile.
			return {startup = 7, active = 2, recovery = 16, damage = 12, hitstun = 22, blockstun = 12, pushback = 14.0, projectile = true, projectile_speed = 10.0}
		case .Blanka: // Rolling Attack: quick forward-moving hit/ball.
			return {startup = 4, active = 6, recovery = 14, damage = 13, range = 85.0, hitstun = 26, blockstun = 14, pushback = 16.0, advance = 4.0}
		case .Dhalsim: // Yoga Flame: short-range flame burst with long reach.
			return {startup = 6, active = 6, recovery = 20, damage = 13, range = 150.0, hitstun = 26, blockstun = 14, pushback = 16.0}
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
// character's special:
//   Ryu     Down, Forward + Light  → Hadouken
//   Ken     Forward, Down + Heavy  → Shoryuken
//   Blanka  Down, Down + Light     → Electric Thunder
//   Dhalsim Back, Down + Heavy     → Yoga Fire
ssf3_special_match :: proc(f: ^SSF3_Fighter_Sim, button: net.SSF3_Attack) -> bool {
	switch f.character {
	case .Ryu:
		if button != .Light do return false
		first := -1
		for i in 0 ..< f.hist_len {
			if ssf3_dir_is_down(f.hist[i]) {
				first = i
				break
			}
		}
		if first < 0 do return false
		for j in first + 1 ..< f.hist_len {
			if ssf3_dir_is_forward(f.hist[j]) do return true
		}
		return false
	case .Ken:
		if button != .Heavy do return false
		first := -1
		for i in 0 ..< f.hist_len {
			if ssf3_dir_is_forward(f.hist[i]) {
				first = i
				break
			}
		}
		if first < 0 do return false
		for j in first + 1 ..< f.hist_len {
			if ssf3_dir_is_down(f.hist[j]) do return true
		}
		return false
	case .Blanka:
		if button != .Light do return false
		downs := 0
		for i in 0 ..< f.hist_len {
			if ssf3_dir_is_down(f.hist[i]) do downs += 1
		}
		return downs >= 2
	case .Dhalsim:
		if button != .Heavy do return false
		first := -1
		for i in 0 ..< f.hist_len {
			if ssf3_dir_is_back(f.hist[i]) {
				first = i
				break
			}
		}
		if first < 0 do return false
		for j in first + 1 ..< f.hist_len {
			if ssf3_dir_is_down(f.hist[j]) do return true
		}
		return false
	}
	return false
}

// ── Simulation primitives ─────────────────────────────────────────────────────────

ssf3_push_input :: proc(f: ^SSF3_Fighter_Sim, sym: u8) {
	if f.hist_len < SSF3_INPUT_WINDOW {
		f.hist[f.hist_len] = sym
		f.hist_len += 1
		return
	}
	for i in 0 ..< SSF3_INPUT_WINDOW - 1 do f.hist[i] = f.hist[i + 1]
	f.hist[SSF3_INPUT_WINDOW - 1] = sym
}

ssf3_clamp_x :: proc(f: ^SSF3_Fighter_Sim) {
	f.x = clamp(f.x, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
}

// Move by the current horizontal momentum; hitting a stage wall stops the momentum.
ssf3_integrate_x :: proc(f: ^SSF3_Fighter_Sim) -> bool {
	f.x += f.vx
	if f.x < SSF3_STAGE_MIN {
		f.x = SSF3_STAGE_MIN
		f.vx = 0
		return true
	}
	if f.x > SSF3_STAGE_MAX {
		f.x = SSF3_STAGE_MAX
		f.vx = 0
		return true
	}
	return false
}

// Horizontal friction toward a stop (no input / blocking / crouching / stunned).
ssf3_apply_ground_friction :: proc(f: ^SSF3_Fighter_Sim) {
	if abs(f.vx) <= SSF3_GROUND_FRICTION {
		f.vx = 0
		return
	}
	if f.vx > 0 {
		f.vx -= SSF3_GROUND_FRICTION
	} else {
		f.vx += SSF3_GROUND_FRICTION
	}
}

// One grounded running tick: accelerate toward the held direction up to the character's
// run speed; keep faster roll/cannon momentum while holding that same direction; brake
// faster when turning around; apply friction without input. True when moving (Walk).
ssf3_ground_move :: proc(f: ^SSF3_Fighter_Sim, dir: f32, speed: f32) -> bool {
	if dir != 0 {
		target := dir * speed
		if f.vx * dir < 0 {
			// Turning around: brake harder, then accelerate the other way.
			f.vx += dir * (SSF3_GROUND_ACCEL + SSF3_GROUND_FRICTION)
			if f.vx * dir > speed do f.vx = target
		} else if abs(f.vx) < speed {
			f.vx += dir * SSF3_GROUND_ACCEL
			if abs(f.vx) > speed do f.vx = target
		}
		// Same direction and at/above run speed: preserve the burst momentum.
	} else {
		ssf3_apply_ground_friction(f)
	}
	ssf3_integrate_x(f)
	return dir != 0 || abs(f.vx) > 0.05
}

// Air control nudges vx toward the held direction's run speed without reducing faster
// momentum; with no input the air momentum is preserved.
ssf3_air_control :: proc(f: ^SSF3_Fighter_Sim, dir: f32, speed: f32) {
	if dir == 0 do return
	target := dir * speed
	if dir > 0 {
		if f.vx < target do f.vx = min(f.vx + SSF3_AIR_CONTROL, target)
	} else {
		if f.vx > target do f.vx = max(f.vx - SSF3_AIR_CONTROL, target)
	}
}

ssf3_apply_gravity :: proc(f: ^SSF3_Fighter_Sim) {
	if f.grounded && f.y <= 0.0 do return
	f.vy -= SSF3_GRAVITY
	f.y += f.vy
	if f.y <= 0.0 {
		f.y = 0.0
		f.vy = 0.0
		f.grounded = true
		if f.state == .Jump do f.state = .Idle
	}
}

// Gravity for a real jump: full height while W is held, a short hop after releasing it.
ssf3_apply_jump_gravity :: proc(f: ^SSF3_Fighter_Sim, up_held: bool) {
	if f.grounded && f.y <= 0.0 do return
	mult := f32(1.0)
	if f.jump_boost && f.vy > 0.0 && !up_held do mult = SSF3_SHORT_HOP_GRAVITY_MULT
	f.vy -= SSF3_GRAVITY * mult
	f.y += f.vy
	if f.y <= 0.0 {
		f.y = 0.0
		f.vy = 0.0
		f.grounded = true
		f.jump_boost = false
		if f.state == .Jump do f.state = .Idle
	}
}

// A cannonball landed: facing the direction of travel (toward the opponent) is an inverse
// cannonball (7% forward momentum plus a 5-unit step and an 18-tick `inverse` flash);
// landing while moving away from the opponent is a regular cannonball.
ssf3_cannon_land :: proc(f: ^SSF3_Fighter_Sim) {
	// Backflips are not cannonballs: no inverse bonus or flash, and no extra step.
	if f.air_mode == .Backflip {
		f.inverse_ticks = 0
		f.air_mode = .None
		f.cannon_ticks = 0
		f.roll_ticks = 0
		f.jump_boost = false
		f.jump_ticks = 0
		f.jetting = false
		f.prone_superman = false
		return
	}
	forward := (f.vx > 0.0 && !f.facing_left) || (f.vx < 0.0 && f.facing_left)
	if forward {
		f.vx *= SSF3_INVERSE_BONUS
		if f.vx > 0.0 {
			f.x = clamp(f.x + SSF3_INVERSE_STEP, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
		} else {
			f.x = clamp(f.x - SSF3_INVERSE_STEP, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
		}
		f.inverse_ticks = SSF3_INVERSE_FLASH_TICKS
	} else {
		f.inverse_ticks = 0
	}
	f.cannon_ticks = 0
	f.roll_ticks = 0
	f.jump_boost = false
	f.air_mode = .None
	f.jump_ticks = 0
	f.jetting = false
	f.prone_superman = false
}

// A jump takeoff: full/half/aborted height comes from holding or releasing W in the air;
// holding a direction at takeoff makes it a side jump (toward facing) or a backjump
// (away from facing, counteracting current momentum). Preserves momentum otherwise.
ssf3_jump_takeoff :: proc(f: ^SSF3_Fighter_Sim, dir_x: f32) {
	facing_dir := f32(-1.0) if f.facing_left else f32(1.0)
	if dir_x != 0.0 {
		if dir_x == facing_dir {
			if f.vx * dir_x < SSF3_SIDE_JUMP_SPEED do f.vx = dir_x * SSF3_SIDE_JUMP_SPEED
		} else {
			if f.vx * dir_x < SSF3_BACKJUMP_SPEED do f.vx = dir_x * SSF3_BACKJUMP_SPEED
		}
	}
	f.vy = ssf3_jump_speed(f.character)
	f.y = 0.01
	f.grounded = false
	f.state = .Jump
	f.crouching = false
	f.jump_boost = true
	f.jump_ticks = 0
	f.roll_ticks = 0
	f.cannon_ticks = 0
	f.air_mode = .None
	f.prone_superman = false
	f.jet_trigger_pending = false
	f.jetting = false
}

// Start the best standing attack the fresh inputs allow: primary specials, then the
// secondary on a ready cooldown, then heavy, then light. Returns false if none starts.
ssf3_try_start_attack :: proc(f: ^SSF3_Fighter_Sim) -> bool {
	input := f.input
	new_light := (input.buttons & net.SSF3_INPUT_LIGHT) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_LIGHT) == 0
	new_heavy := (input.buttons & net.SSF3_INPUT_HEAVY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_HEAVY) == 0
	new_secondary := (input.buttons & net.SSF3_INPUT_SECONDARY) != 0 && (f.prev_input.buttons & net.SSF3_INPUT_SECONDARY) == 0
	attack := net.SSF3_Attack.None
	if new_light && ssf3_special_match(f, .Light) {
		attack = .Special
	} else if new_heavy && ssf3_special_match(f, .Heavy) {
		attack = .Special
	} else if new_secondary && f.secondary_cd == 0 {
		attack = .Secondary
	} else if new_heavy {
		attack = .Heavy
	} else if new_light {
		attack = .Light
	}
	if attack == .None do return false
	ssf3_begin_attack(f, attack)
	up_held := (input.dir & net.SSF3_INPUT_UP) != 0
	f.crouching = (input.dir & net.SSF3_INPUT_DOWN) != 0 && !up_held
	f.blocking = false
	return true
}

// Start one attack: locks movement, applies any forward step / upward hop and starts the
// secondary cooldown.
ssf3_begin_attack :: proc(f: ^SSF3_Fighter_Sim, attack: net.SSF3_Attack) {
	def := ssf3_attack_def(f.character, attack)
	f.attack = attack
	f.attack_frame = 0
	f.attack_hit = false
	f.attack_spawned = false
	f.state = .Attack
	f.attack_dir = f32(-1.0) if f.facing_left else f32(1.0)
	f.vx = 0.0
	f.roll_ticks = 0
	f.cannon_ticks = 0
	f.jump_boost = false
	f.air_mode = .None
	f.jetting = false
	f.prone_superman = false
	f.jet_trigger_pending = false
	if attack == .Secondary {
		f.secondary_cd = SSF3_SECONDARY_COOLDOWN
	}
	if def.step != 0.0 {
		f.x = clamp(f.x + f.attack_dir * def.step, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
	}
	if def.hop_vy > 0.0 {
		f.vy = def.hop_vy
		f.y = max(f.y, 0.01)
		f.grounded = false
	}
}

ssf3_spawn_projectile :: proc(s: ^SSF3, owner_idx: int, def: SSF3_Attack_Def) {
	f := &s.fighters[owner_idx]
	for i in 0 ..< SSF3_PROJECTILES_MAX {
		p := &s.projectiles[i]
		if p.active do continue
		dir := f32(-1.0) if f.facing_left else f32(1.0)
		p.active = true
		p.owner = u8(owner_idx)
		p.x = f.x + dir * 40.0
		p.y = SSF3_PROJECTILE_Y
		p.vx = dir * def.projectile_speed
		p.kind = u8(f.character)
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
ssf3_apply_hit :: proc(s: ^SSF3, attacker, target: int, damage: i32, hitstun, blockstun: int, pushback: f32) -> bool {
	att := &s.fighters[attacker]
	tgt := &s.fighters[target]
	if tgt.state == .KO || tgt.health <= 0 do return false
	away := f32(1.0) if att.x <= tgt.x else f32(-1.0)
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
		tgt.roll_ticks = 0
		tgt.cannon_ticks = 0
		tgt.air_mode = .None
		tgt.jump_ticks = 0
		tgt.prone_superman = false
		tgt.jetting = false
		tgt.jet_trigger_pending = false
		tgt.jump_boost = false
		tgt.crouching = false
		tgt.x = clamp(tgt.x + away * pushback * 0.6, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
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
	tgt.roll_ticks = 0
	tgt.cannon_ticks = 0
	tgt.air_mode = .None
	tgt.jump_ticks = 0
	tgt.prone_superman = false
	tgt.jetting = false
	tgt.jet_trigger_pending = false
	tgt.jump_boost = false
	tgt.crouching = false
	tgt.state = .Hit
	tgt.x = clamp(tgt.x + away * pushback, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
	if tgt.health <= 0 do tgt.state = .KO
	return true
}

ssf3_in_melee_range :: proc(att: ^SSF3_Fighter_Sim, tgt: ^SSF3_Fighter_Sim, def: SSF3_Attack_Def) -> bool {
	if tgt.state == .KO || tgt.health <= 0 do return false
	dx := tgt.x - att.x
	if att.facing_left {
		if dx > 20.0 do return false
	} else {
		if dx < -20.0 do return false
	}
	if abs(dx) > def.range do return false
	if abs(tgt.y - att.y) > 120.0 do return false
	return true
}

ssf3_projectile_hits :: proc(p: ^SSF3_Projectile, tgt: ^SSF3_Fighter_Sim) -> bool {
	if tgt.state == .KO || tgt.health <= 0 do return false
	if abs(tgt.x - p.x) > SSF3_PROJECTILE_HALF_WIDTH do return false
	if tgt.y > 100.0 do return false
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
		f.roll_ticks = 0
		f.cannon_ticks = 0
		f.air_mode = .None
		f.jump_ticks = 0
		f.roll_facing_left = false
		f.prone_superman = false
		f.jet_trigger_pending = false
		f.jetting = false
		f.jump_boost = false
		f.attack_dir = 0.0
		f.secondary_cd = 0
		f.inverse_ticks = 0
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
		f.name = p.name
		f.account_id = 0
		if int(p.slot) < MAX_PLAYERS {
			pl := &sv.players[game.Soldier_Id(p.slot)]
			if pl.joined do f.account_id = pl.account_id
		}
	}
	ssf3_reset_round_state(s)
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
	ssf3_clear_result(s)
	s.state_dirty = true
	ssf3_flush_state(sv)
}

// Changing fighter during practice: update the live champion fighter and drop any
// transient state from the old character so every fighter can be tried at once. The
// dummy and the champion's position/health are left alone.
ssf3_practice_reset_fighter :: proc(s: ^SSF3) {
	f := &s.fighters[0]
	f.character = s.champion.fighter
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
	f.roll_ticks = 0
	f.cannon_ticks = 0
	f.jump_boost = false
	f.inverse_ticks = 0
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

ssf3_start_next_round :: proc(s: ^SSF3) {
	s.round += 1
	ssf3_reset_round_state(s)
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
		f.roll_ticks = 0
		f.cannon_ticks = 0
		f.jump_boost = false
		f.attack_dir = 0.0
		f.secondary_cd = 0 // the secondary power is ready again next round
		f.inverse_ticks = 0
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
	ssf3_start_next_round(s)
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
	s.champion = net.SSF3_Player{slot = w.slot, fighter = w.character, name = w.name}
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
		s.queue[s.queue_count] = net.SSF3_Player{slot = ch.slot, fighter = ch.character, name = ch.name}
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

// SSF3 has no participants left: it goes inactive and the gather's idle deathmatch
// waiting room is restarted by gather_tick.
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
	s.restart_dm_pending = true
	ssf3_flush_state(sv)
}

// A gather started (or the gather reset): clear SSF3 with no rating for an unfinished
// match and without restarting the deathmatch (the gather/idle map takes over).
ssf3_cancel :: proc(sv: ^Server) {
	s := &sv.gather.ssf3
	was := s.active || s.phase != .Inactive || s.winner_slot != SSF3_NO_SLOT || s.practice
	s^ = {}
	ssf3_clear_roles(s)
	ssf3_clear_result(s)
	s.phase = .Inactive
	s.round = 1
	s.state_dirty = was
	s.restart_dm_pending = false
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
	s.restart_dm_pending = false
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
// may change fighter; fighters in a match cannot.
ssf3_select_fighter :: proc(sv: ^Server, slot: game.Soldier_Id, fighter: net.SSF3_Fighter) {
	if int(fighter) >= SSF3_FIGHTER_COUNT {
		tell(sv, slot, "Unknown fighter.")
		return
	}
	s := &sv.gather.ssf3
	n := u8(slot)
	qidx := ssf3_queue_find(s, n)
	if qidx >= 0 {
		s.queue[qidx].fighter = fighter
		s.state_dirty = true
		ssf3_flush_state(sv)
		return
	}
	if s.champion.slot == n && (s.phase == .Waiting || s.phase == .Match_End || s.practice) {
		s.champion.fighter = fighter
		if s.practice {
			// Practice allows switching on the live champion between Countdown/Fighting.
			ssf3_practice_reset_fighter(s)
		}
		s.state_dirty = true
		ssf3_flush_state(sv)
		return
	}
	if ssf3_is_participant(s, n) {
		tell(sv, slot, "You can't change fighter during a match.")
	} else {
		tell(sv, slot, "Choose a fighter when you join SSF3.")
	}
}

// .Practice: toggle solo practice against the Training Dummy. Inactive (or active with no
// champion): the sender joins as champion through the normal .Join activation path and
// practice starts. The waiting champion starts practice (keeping their current fighter),
// or stops it when already practising. Anyone else is told practice is unavailable.
ssf3_practice_action :: proc(sv: ^Server, slot: game.Soldier_Id, fighter: net.SSF3_Fighter) {
	s := &sv.gather.ssf3
	player := &sv.players[slot]
	n := u8(slot)
	chosen := fighter
	if int(chosen) >= SSF3_FIGHTER_COUNT do chosen = .Ryu

	if s.practice && s.champion.slot == n {
		ssf3_stop_practice(sv)
		tell(sv, slot, "Practice stopped.")
		return
	}

	if !s.active || !ssf3_player_present(s.champion) {
		if !s.active {
			s.practice = false // clear any stale flag; .Join activates cleanly
			ssf3_join(sv, slot, chosen)
		} else {
			// Active without a champion (defensive): make the sender the champion first.
			s.practice = false
			if player.dm_joined do gather_dm_drop_player(sv, slot)
			if qidx := ssf3_queue_find(s, n); qidx >= 0 do ssf3_queue_remove_at(s, qidx)
			s.champion = ssf3_player_of(sv, slot, chosen)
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
ssf3_join :: proc(sv: ^Server, slot: game.Soldier_Id, fighter: net.SSF3_Fighter) {
	g := &sv.gather
	s := &g.ssf3
	player := &sv.players[slot]
	chosen := fighter
	if int(chosen) >= SSF3_FIGHTER_COUNT do chosen = .Ryu
	if ssf3_is_participant(s, u8(slot)) {
		tell(sv, slot, "You're already in SSF3.")
		return
	}
	// Joining SSF3 drops the player's own deathmatch state (SSF3 activates by cancelling
	// the whole waiting-room deathmatch).
	if player.dm_joined do gather_dm_drop_player(sv, slot)
	if !s.active {
		// SSF3 takes the waiting room: end the idle deathmatch without writing its stats.
		gather_dm_cancel(sv)
		s.active = true
		s.phase = .Waiting
		s.round = 1
		s.champion = ssf3_player_of(sv, slot, chosen)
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
		s.challenger = ssf3_player_of(sv, slot, chosen)
		ssf3_begin_match(sv)
		ssf3_flush_state(sv)
		tell(sv, slot, "Practice ended. You are the SSF3 challenger.")
		return
	}
	switch s.phase {
	case .Inactive:
	case .Waiting:
		if !ssf3_player_present(s.champion) {
			s.champion = ssf3_player_of(sv, slot, chosen)
			s.state_dirty = true
			ssf3_flush_state(sv)
			return
		}
		s.challenger = ssf3_player_of(sv, slot, chosen)
		ssf3_begin_match(sv)
		ssf3_flush_state(sv)
		tell(sv, slot, "You are the SSF3 challenger.")
	case .Countdown, .Fighting, .Round_End, .Match_End:
		if s.queue_count >= SSF3_QUEUE_MAX {
			tell(sv, slot, "The SSF3 queue is full (8).")
			return
		}
		s.queue[s.queue_count] = ssf3_player_of(sv, slot, chosen)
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
		ssf3_join(sv, slot, m.fighter)
	case .Leave:
		ssf3_leave(sv, slot)
	case .Select_Fighter:
		ssf3_select_fighter(sv, slot, m.fighter)
	case .Practice:
		ssf3_practice_action(sv, slot, m.fighter)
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

	// Stuns, the secondary cooldown and the inverse flash count down; a hitstun ending
	// resets the combo on both frames.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		if f.secondary_cd > 0 do f.secondary_cd -= 1
		if f.inverse_ticks > 0 do f.inverse_ticks -= 1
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

	// Per-fighter input, movement and attack starts.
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
		up_held := (input.dir & net.SSF3_INPUT_UP) != 0
		down_held := (input.dir & net.SSF3_INPUT_DOWN) != 0 && !up_held
		new_up := up_held && (f.prev_input.dir & net.SSF3_INPUT_UP) == 0
		new_down := down_held && (f.prev_input.dir & net.SSF3_INPUT_DOWN) == 0
		jet_held := (input.extra & net.SSF3_INPUT_JET) != 0
		new_jet := jet_held && (f.prev_input.extra & net.SSF3_INPUT_JET) == 0
		new_prone := (input.extra & net.SSF3_INPUT_PRONE) != 0 && (f.prev_input.extra & net.SSF3_INPUT_PRONE) == 0
		facing_dir: f32 = -1.0 if f.facing_left else 1.0
		f.jetting = false
		if !jet_held do f.jet_trigger_pending = false
		dir_x: f32 = 0.0
		if (input.dir & net.SSF3_INPUT_LEFT) != 0 && (input.dir & net.SSF3_INPUT_RIGHT) == 0 {
			dir_x = -1.0
		} else if (input.dir & net.SSF3_INPUT_RIGHT) != 0 && (input.dir & net.SSF3_INPUT_LEFT) == 0 {
			dir_x = 1.0
		}

		if f.state == .KO {
			f.prev_input = input
			continue
		}
		if f.hitstun > 0 {
			f.state = .Hit
			if !f.grounded || f.y > 0.0 {
				ssf3_apply_gravity(f)
			} else {
				ssf3_apply_ground_friction(f)
				ssf3_integrate_x(f)
			}
			f.prev_input = input
			continue
		}
		if f.blockstun > 0 {
			f.state = .Block
			f.blocking = true
			if !f.grounded || f.y > 0.0 {
				ssf3_apply_gravity(f)
			} else {
				ssf3_apply_ground_friction(f)
				ssf3_integrate_x(f)
			}
			f.prev_input = input
			continue
		}

		// Finish an attack in progress (or keep advancing it).
		if f.attack != .None {
			f.attack_frame += 1
			def := ssf3_attack_def(f.character, f.attack)
			total := def.startup + def.active + def.recovery
			if f.attack_frame >= total {
				f.attack = .None
				f.attack_frame = 0
				f.attack_hit = false
				f.attack_spawned = false
				f.attack_dir = 0.0
				f.state = .Idle
				f.prev_input = input
				continue
			}
			// A forward-moving attack (Blanka's Rolling Attack) advances along the direction
			// it started in while it is in startup/active, not recovery.
			if def.advance != 0.0 && f.attack_frame < def.startup + def.active {
				f.x = clamp(f.x + f.attack_dir * def.advance, SSF3_STAGE_MIN, SSF3_STAGE_MAX)
			}
			if !f.grounded || f.y > 0.0 do ssf3_apply_gravity(f)
			f.state = .Attack
			f.prev_input = input
			continue
		}

		// Roll in progress: a crouched burst that cannot attack, block or use the
		// secondary; a fresh jump cancels it into a jump that keeps the roll momentum.
		// A fresh light/heavy press that matches the character's primary special cancels
		// the roll into that Special (Ryu's Down,Forward+Light and Blanka's Down,Down+Light
		// must keep working while running, where the first S starts the roll). Normal
		// attacks and the secondary stay ignored during a roll. Jet during the roll gives
		// a jet roll (lifted, not ground-stuck) or, pushing opposite to the roll with jet,
		// a hard roll the other way; a mouse-facing flip reverses the roll (inverse roll).
		if f.roll_ticks > 0 || f.state == .Roll {
			special_cancel := net.SSF3_Attack.None
			if new_light && ssf3_special_match(f, .Light) {
				special_cancel = .Special
			} else if new_heavy && ssf3_special_match(f, .Heavy) {
				special_cancel = .Special
			}
			if special_cancel != .None {
				ssf3_begin_attack(f, special_cancel)
				f.crouching = down_held
				f.blocking = false
				f.prev_input = input
				continue
			}
			if new_up {
				ssf3_jump_takeoff(f, 0.0)
				f.prev_input = input
				continue
			}
			if f.roll_facing_left != f.facing_left {
				// Inverse roll: a facing flip mid-roll (mouse crossing) reverses the roll.
				f.vx = -f.vx
				f.roll_facing_left = f.facing_left
			}
			hard_roll := false
			if jet_held && dir_x != 0.0 && f.vx * dir_x < 0.0 {
				// Hard roll: opposite momentum + S+dir+jet cancels and rolls the other way.
				f.vx = dir_x * ssf3_speed(f.character) * SSF3_ROLL_HARD_SPEED_MULT
				f.roll_ticks = SSF3_ROLL_TICKS
				f.roll_facing_left = f.facing_left
				f.jetting = true
				hard_roll = true
			}
			if jet_held && !hard_roll {
				// Jet roll: lift off and keep rolling (never stuck to the ground).
				f.jetting = true
				if f.grounded || f.y <= 0.0 {
					f.vy = SSF3_JET_ROLL_LIFT
					f.y = 0.01
					f.grounded = false
				} else {
					f.vy -= SSF3_GRAVITY * SSF3_JET_ROLL_GRAVITY_MULT
					f.y += f.vy
					if f.y <= 0.0 {
						f.y = 0.0
						f.vy = 0.0
						f.grounded = true
					}
				}
			} else if !f.grounded || f.y > 0.0 {
				// No jet (or a hard roll): normal gravity; an airborne roll can land and
				// keep rolling on the ground.
				f.vy -= SSF3_GRAVITY
				f.y += f.vy
				if f.y <= 0.0 {
					f.y = 0.0
					f.vy = 0.0
					f.grounded = true
				}
			}
			f.state = .Roll
			f.crouching = true
			f.blocking = false
			f.air_mode = .None
			hit_wall := ssf3_integrate_x(f)
			f.roll_ticks -= 1
			if hit_wall || f.roll_ticks <= 0 {
				// The burst ends: into run speed (friction follows), at the wall, or into
				// a fall if the jet roll was still airborne.
				f.roll_ticks = 0
				f.crouching = false
				f.jump_boost = false
				f.state = .Idle if f.grounded else .Jump
				if f.grounded {
					spd := ssf3_speed(f.character)
					f.vx = clamp(f.vx, -spd, spd)
				}
			}
			f.prev_input = input
			continue
		}

		// Prone (X, fresh press) and superman: toggles lying down on the ground or in the
		// air; jet while prone gives the horizontal superman glide with slower fall.
		was_prone := f.state == .Prone
		if new_prone || was_prone {
			if !was_prone {
				// Enter prone: on the ground, or in the air (cancels a flip/air arc).
				f.state = .Prone
				f.attack = .None
				f.attack_frame = 0
				f.attack_hit = false
				f.attack_spawned = false
				f.attack_dir = 0.0
				f.roll_ticks = 0
				f.cannon_ticks = 0
				f.air_mode = .None
				f.jump_boost = false
				f.crouching = false
				f.blocking = false
				f.jetting = false
				f.prone_superman = false
				f.jet_trigger_pending = false
			} else if new_prone {
				// Fresh X while prone: stand (in the air, stand up and fall).
				f.state = .Idle if f.grounded else .Jump
				f.crouching = false
				f.blocking = false
				f.jetting = false
				f.prone_superman = false
				f.jump_boost = false
				f.prev_input = input
				continue
			}
			if f.grounded && f.y <= 0.0 {
				if new_up {
					ssf3_jump_takeoff(f, dir_x)
					f.prev_input = input
					continue
				}
				if new_light || new_heavy || new_secondary {
					// Attacks cancel prone into a standing attack.
					f.state = .Idle
					f.crouching = false
					f.grounded = true
					f.y = 0.0
					f.vy = 0.0
					if ssf3_try_start_attack(f) {
						f.prev_input = input
						continue
					}
					f.prev_input = input
					continue
				}
				if jet_held {
					// Superman takeoff from the ground: glide horizontally; next tick's
					// airborne prone branch applies the slow fall.
					f.vy = SSF3_SUPERMAN_LIFT
					f.y = 0.01
					f.grounded = false
					f.state = .Prone
					f.crouching = false
					f.blocking = false
					f.jetting = true
					f.prone_superman = true
					target := dir_x
					if target == 0.0 do target = facing_dir
					if f.vx * target < SSF3_SUPERMAN_SPEED do f.vx = target * SSF3_SUPERMAN_SPEED
					_ = ssf3_integrate_x(f)
					f.prev_input = input
					continue
				}
				// Grounded prone without jet: slow crawl; block does not work prone.
				f.state = .Prone
				f.crouching = true
				f.blocking = false
				f.jetting = false
				f.air_mode = .None
				f.jump_boost = false
				f.prone_superman = false
				f.grounded = true
				f.y = 0.0
				f.vy = 0.0
				if dir_x != 0.0 {
					f.vx = dir_x * SSF3_PRONE_CRAWL_SPEED
				} else if f.vx > 0.0 {
					f.vx = max(f.vx - SSF3_PRONE_CRAWL_SPEED, 0.0)
				} else if f.vx < 0.0 {
					f.vx = min(f.vx + SSF3_PRONE_CRAWL_SPEED, 0.0)
				}
				_ = ssf3_integrate_x(f)
				f.prev_input = input
				continue
			}
			// Airborne prone.
			if new_up {
				f.state = .Jump
				f.jump_boost = false
				f.crouching = false
				f.jetting = false
				f.prone_superman = false
				f.prev_input = input
				continue
			}
			if jet_held {
				f.state = .Prone
				f.crouching = false
				f.blocking = false
				f.jetting = true
				f.prone_superman = true
				target := dir_x
				if target == 0.0 do target = facing_dir
				if f.vx * target < SSF3_SUPERMAN_SPEED do f.vx = target * SSF3_SUPERMAN_SPEED
				_ = ssf3_integrate_x(f)
				// Horizontal glide: slow fall, clamped to a gentle descent.
				f.vy -= SSF3_GRAVITY * SSF3_SUPERMAN_GRAVITY_MULT
				if f.vy < -SSF3_SUPERMAN_MAX_FALL do f.vy = -SSF3_SUPERMAN_MAX_FALL
				f.y += f.vy
				if f.y <= 0.0 {
					// The held superman skims just above the floor instead of landing.
					f.y = 0.01
					f.vy = 0.0
					f.grounded = false
					f.state = .Prone
				}
				f.prev_input = input
				continue
			}
			if f.prone_superman {
				// Releasing the jet in the superman stands up in the air.
				f.state = .Jump
				f.jump_boost = false
				f.crouching = false
				f.jetting = false
				f.prone_superman = false
				f.prev_input = input
				continue
			}
			// Airborne vulnerable prone (entered in the air, jet not yet pressed): fall.
			f.state = .Prone
			f.blocking = false
			f.jetting = false
			_ = ssf3_integrate_x(f)
			f.vy -= SSF3_GRAVITY
			f.y += f.vy
			if f.y <= 0.0 {
				f.y = 0.0
				f.vy = 0.0
				f.grounded = true
				f.state = .Prone
				f.prone_superman = false
			}
			f.prev_input = input
			continue
		}

		// Airborne: a fresh jet press starts a backflip (W held, moving opposite facing),
		// a semi-cannonball (W held otherwise) or a cannonball (W released); holding the jet
		// thrusts in a normal jump and adds lift to a backflip. No fuel is ever consumed.
		if !f.grounded || f.y > 0.0 {
			f.jump_ticks += 1
			trigger_jet := new_jet || f.jet_trigger_pending
			f.jet_trigger_pending = false
			if trigger_jet && jet_held {
				// Fresh jet press in the air: backflip / semi-cannonball / cannonball.
				air_dir := dir_x
				if air_dir == 0.0 do air_dir = facing_dir
				backflip := up_held && dir_x != 0.0 && dir_x * facing_dir < 0.0
				mini := backflip && f.jump_ticks <= SSF3_MINI_BACKFLIP_TICKS
				f.state = .Cannon
				f.cannon_ticks = SSF3_CANNON_MAX_TICKS
				f.roll_ticks = 0
				f.jump_boost = false
				f.crouching = false
				f.blocking = false
				f.inverse_ticks = 0
				f.prone_superman = false
				f.jetting = true
				if backflip {
					back_dir := -facing_dir
					back_speed := SSF3_BACKFLIP_SPEED
					lift := SSF3_BACKFLIP_LIFT
					if mini {
						back_speed *= SSF3_BACKFLIP_MINI_MULT
						lift = SSF3_BACKFLIP_MINI_LIFT
					}
					if f.vx * back_dir < back_speed do f.vx = back_dir * back_speed
					if mini {
						f.vy = lift // a mini backflip cuts the jump's rise to a small pop
					} else if f.vy < lift {
						f.vy = lift
					}
					f.air_mode = .Backflip
				} else if up_held {
					f.vx = air_dir * ssf3_speed(f.character) * SSF3_SEMI_SPEED_MULT
					if f.vy < SSF3_SEMI_POP do f.vy = SSF3_SEMI_POP
					f.air_mode = .Semi
				} else {
					f.vx = air_dir * ssf3_speed(f.character) * SSF3_CANNON_SPEED_MULT
					f.vy = SSF3_CANNON_POP
					f.air_mode = .Cannon
				}
				f.y = max(f.y, 0.01)
				f.prev_input = input
				continue
			}
			if f.state == .Cannon {
				// Backflip/semi/cannon family: fixed burst; jetting while held; gravity.
				if jet_held {
					f.jetting = true
					if f.air_mode == .Backflip {
						// Holding the jet during a backflip increases upward momentum.
						f.vy = min(f.vy + SSF3_BACKFLIP_HOLD_THRUST, SSF3_BACKFLIP_MAX_RISE)
					}
				}
				f.vy -= SSF3_GRAVITY
				f.y += f.vy
				_ = ssf3_integrate_x(f)
				if f.y <= 0.0 {
					f.y = 0.0
					f.vy = 0.0
					f.grounded = true
					ssf3_cannon_land(f)
					f.jetting = false
					if down_held {
						f.state = .Crouch
						f.crouching = true
					} else {
						f.state = .Idle
						f.crouching = false
					}
				} else {
					if f.cannon_ticks > 0 do f.cannon_ticks -= 1
					if f.cannon_ticks == 0 {
						// Max time: fall normally; this landing is not a cannonball landing.
						f.state = .Jump
						f.jump_boost = false
						f.air_mode = .None
						f.jetting = false
					}
				}
				f.prev_input = input
				continue
			}
			// Normal airborne movement: air control and gravity; holding the jet thrusts.
			ssf3_air_control(f, dir_x, ssf3_speed(f.character))
			_ = ssf3_integrate_x(f)
			f.state = .Jump
			mult := f32(1.0)
			if f.jump_boost && f.vy > 0.0 && !up_held do mult = SSF3_SHORT_HOP_GRAVITY_MULT
			f.vy -= SSF3_GRAVITY * mult
			if jet_held {
				f.vy = min(f.vy + SSF3_AIR_JET_THRUST, SSF3_AIR_JET_MAX_RISE)
				f.jetting = true
			}
			f.y += f.vy
			if f.y <= 0.0 {
				f.y = 0.0
				f.vy = 0.0
				f.grounded = true
				f.state = .Idle
				f.jump_boost = false
				f.jump_ticks = 0
				f.jetting = false
			}
			f.prev_input = input
			continue
		}

		// Grounded and free: block first (hold), then attacks/secondary, jump, roll, crouch, run.
		if (input.buttons & net.SSF3_INPUT_BLOCK) != 0 {
			f.blocking = true
			f.state = .Block
			f.crouching = false
			f.jetting = false
			ssf3_apply_ground_friction(f)
			ssf3_integrate_x(f)
			f.prev_input = input
			continue
		}

		// Primary specials take priority, then the secondary on a ready cooldown, then
		// basic light/heavy. The secondary cannot start while cooling down.
		if ssf3_try_start_attack(f) {
			f.prev_input = input
			continue
		}

		// Jump: W held gives full height, early release a half/aborted hop; holding a
		// direction makes it a side jump (toward facing) or backjump (away from facing).
		if new_up && !down_held {
			ssf3_jump_takeoff(f, dir_x)
			// A jump pressed while the jet is already held fires that jet on the first air
			// tick (jumping out of a roll/prone with the jet held just keeps thrusting).
			f.jet_trigger_pending = jet_held
			f.prev_input = input
			continue
		}

		// Soldat roll: a fresh S press while moving on the ground. Standing still with S
		// held stays a crouch. An attack/secondary press suppresses the roll that tick, so
		// quarter-circle specials still start while running. With no direction held the
		// roll follows the facing (release the opposite direction, then roll = glide roll).
		moving_on_ground := dir_x != 0.0 || abs(f.vx) >= SSF3_ROLL_MIN_SPEED
		if new_down && moving_on_ground && !new_secondary {
			roll_dir := dir_x
			if roll_dir == 0.0 do roll_dir = facing_dir
			f.roll_ticks = SSF3_ROLL_TICKS
			f.roll_facing_left = f.facing_left
			if jet_held && dir_x != 0.0 && f.vx * dir_x < 0.0 {
				// Hard roll straight out of opposite momentum: a grounded burst the other way.
				f.vx = dir_x * ssf3_speed(f.character) * SSF3_ROLL_HARD_SPEED_MULT
				f.jetting = true
			} else {
				f.vx = roll_dir * ssf3_speed(f.character) * SSF3_ROLL_SPEED_MULT
				if jet_held {
					// Jet roll from the first tick: lift already.
					f.jetting = true
					f.vy = SSF3_JET_ROLL_LIFT
					f.y = 0.01
					f.grounded = false
				}
			}
			f.crouching = true
			f.state = .Roll
			f.blocking = false
			f.jump_boost = false
			f.air_mode = .None
			f.prev_input = input
			continue
		}

		// Ground jet: holding (or first pressing) the jet lifts off; the air branch then
		// thrusts or turns it into a flip/cannonball. Works forever: there is no fuel.
		if jet_held {
			f.vy = SSF3_GROUND_JET_LIFT
			f.y = 0.01
			f.grounded = false
			f.state = .Jump
			f.crouching = false
			f.blocking = false
			f.jump_boost = false
			f.jump_ticks = 0
			f.air_mode = .None
			f.jetting = true
			f.jet_trigger_pending = false
			f.prev_input = input
			continue
		}

		if down_held {
			f.crouching = true
			f.state = .Crouch
			f.jetting = false
			ssf3_apply_ground_friction(f)
			ssf3_integrate_x(f)
			f.prev_input = input
			continue
		}

		// Run/walk with momentum.
		f.crouching = false
		f.jetting = false
		moving := ssf3_ground_move(f, dir_x, ssf3_speed(f.character))
		f.state = .Walk if moving else .Idle
		f.prev_input = input
	}

	// Active melee attacks and projectile spawns.
	for i in 0 ..< 2 {
		f := &s.fighters[i]
		if f.attack == .None || f.attack_frame == 0 do continue
		def := ssf3_attack_def(f.character, f.attack)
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
			if ssf3_apply_hit(s, i, 1 - i, def.damage, def.hitstun, def.blockstun, def.pushback) {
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
			if ssf3_apply_hit(s, int(p.owner), 1 - int(p.owner), p.damage, p.hitstun, p.blockstun, p.pushback) {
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
// match exists. `gather_tick` restarts the idle deathmatch when `restart_dm_pending` is set.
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
