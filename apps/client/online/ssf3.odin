package online

import "core:fmt"
import "core:strings"

import sim "../../../core/game"
import network "../../../core/network"
import "../../../core/utils"

// The gather waiting room's SSF3 1v1 fighting minigame, as the client's screens see it.
// The server owns the fight (MSG_SSF3_State, MSG_SSF3_Frame); this turns that into the
// fighter descriptions, roles, button states and readable status lines shared by the
// Gather page (menu/account.odin), the in-match queue panel and the SSF3 overlay
// (match/ssf3.odin). No drawing here, so both the menu and the match can use it.
//
//   SSF3 runs on the real Soldat movement: the server steps each fighter with the core
//   soldier state machines on a flat arena, with 2x horizontal motion, 6x gravity and 4x
//   stronger side-jump lift; the no-fuel Soldat jet/backflip gets its horizontal speed
//   burst, with wall collisions as the rest of the game. SSF3 adds the melee buttons and
//   their hit detection, health, rounds and the super powers on top; punches and powers
//   combine with moving, rolling and jumping, and projectiles leave from the hands.
//   Forward means toward
//   the opponent; mouse aim turns the fighter. LMB light, MMB secondary, M4 heavy, M5
//   block (J/K/U/L alternates); the secondary power has a 3 s cooldown. The overlay's
//   guide and the in-game Gather tab show the custom power loadout: each player picks a
//   primary special and a secondary power (no named characters).
//   Primary specials (server-detected), named by the chosen power:
//     Hadouken          Down, Forward + Light
//     Shoryuken         Forward, Down + Heavy
//     Electric Thunder  Down, Down + Light
//     Yoga Fire         Back, Down + Heavy
//   The two directions may be held together or come in either order, and a held Down
//   satisfies the double-Down, so real-play input still gets the move.
//   Secondary powers (U, on the ground, 3 s cooldown):
//     Shoryuken, Hadouken, Rolling Attack, Yoga Flame.
//   Throw/projectile powers deal 80% of base damage; melee powers full damage.
//   Practice: the waiting champion can start a solo practice against an idle Training Dummy
//   (no rating, continuous: a KO resets both, the clock stays full); a real player joining
//   ends the practice and starts a rated match. The champion may change fighter during
//   practice. `Msg_SSF3_State.practice` says which it is.

SSF3_Role :: enum {
	None,
	Champion,
	Challenger,
	Queued,
}

SSF3_Fighter_Info :: struct {
	name:      string,
	special:   string, // the primary special's name
	hint:      string, // the primary special's input, in the fighting keys (Light/Heavy; bound in Settings)
	secondary: string, // the U power's name
	color:     utils.Rgba,
}

SSF3_FIGHTERS :: [network.SSF3_Fighter]SSF3_Fighter_Info {
	.Ryu     = {"Ryu", "Hadouken", "Down, Forward + Light", "Shoryuken", {120, 170, 255, 255}},
	.Ken     = {"Ken", "Shoryuken", "Forward, Down + Heavy", "Hadouken", {255, 120, 72, 255}},
	.Blanka  = {"Blanka", "Electric Thunder", "Down, Down + Light", "Rolling Attack", {112, 224, 128, 255}},
	.Dhalsim = {"Dhalsim", "Yoga Fire", "Back, Down + Heavy", "Yoga Flame", {240, 200, 84, 255}},
}

SSF3_Power_Kind :: enum {
	Melee,
	Throw,
}

SSF3_Power_Info :: struct {
	name:        string,
	hint:        string,
	kind:        SSF3_Power_Kind,
	base_damage: i32,
	damage:      i32,
}

// Training powers are custom-mixed. A throw/projectile gets the ranged ratio; melee gets
// the full ratio. The menu shows the resulting damage for each choice.
SSF3_MELEE_DAMAGE_RATIO :: f32(1.0)
SSF3_THROW_DAMAGE_RATIO :: f32(0.8)

ssf3_power_damage :: proc(base: i32, kind: SSF3_Power_Kind) -> i32 {
	ratio := SSF3_MELEE_DAMAGE_RATIO if kind == .Melee else SSF3_THROW_DAMAGE_RATIO
	return i32(f32(base) * ratio + 0.5)
}

ssf3_primary_power_info :: proc(power: network.SSF3_Primary_Power) -> SSF3_Power_Info {
	info: SSF3_Power_Info
	switch power {
	case .Hadouken:
		info = {"Hadouken", "Down, Forward + Light", .Throw, 11, 0}
	case .Shoryuken:
		info = {"Shoryuken", "Forward, Down + Heavy", .Melee, 14, 0}
	case .Electric_Thunder:
		info = {"Electric Thunder", "Down, Down + Light", .Melee, 10, 0}
	case .Yoga_Fire:
		info = {"Yoga Fire", "Back, Down + Heavy", .Throw, 12, 0}
	}
	info.damage = ssf3_power_damage(info.base_damage, info.kind)
	return info
}

ssf3_secondary_power_info :: proc(power: network.SSF3_Secondary_Power) -> SSF3_Power_Info {
	info: SSF3_Power_Info
	switch power {
	case .Shoryuken:
		info = {"Shoryuken", "Secondary", .Melee, 15, 0}
	case .Hadouken:
		info = {"Hadouken", "Secondary", .Throw, 12, 0}
	case .Rolling_Attack:
		info = {"Rolling Attack", "Secondary", .Melee, 13, 0}
	case .Yoga_Flame:
		info = {"Yoga Flame", "Secondary", .Melee, 13, 0}
	}
	info.damage = ssf3_power_damage(info.base_damage, info.kind)
	return info
}

ssf3_primary_power_character :: proc(power: network.SSF3_Primary_Power) -> network.SSF3_Fighter {
	switch power {
	case .Hadouken:         return .Ryu
	case .Shoryuken:        return .Ken
	case .Electric_Thunder: return .Blanka
	case .Yoga_Fire:        return .Dhalsim
	}
	return .Ryu
}

ssf3_secondary_power_character :: proc(power: network.SSF3_Secondary_Power) -> network.SSF3_Fighter {
	switch power {
	case .Shoryuken:     return .Ryu
	case .Hadouken:      return .Ken
	case .Rolling_Attack: return .Blanka
	case .Yoga_Flame:    return .Dhalsim
	}
	return .Ryu
}

ssf3_character_primary_power :: proc(f: network.SSF3_Fighter) -> network.SSF3_Primary_Power {
	switch f {
	case .Ryu:     return .Hadouken
	case .Ken:     return .Shoryuken
	case .Blanka:  return .Electric_Thunder
	case .Dhalsim: return .Yoga_Fire
	}
	return .Hadouken
}

ssf3_character_secondary_power :: proc(f: network.SSF3_Fighter) -> network.SSF3_Secondary_Power {
	switch f {
	case .Ryu:     return .Shoryuken
	case .Ken:     return .Hadouken
	case .Blanka:  return .Rolling_Attack
	case .Dhalsim: return .Yoga_Flame
	}
	return .Shoryuken
}

// The server's tunables, for the one frame before the first frame arrives (the frame
// itself carries the timer every tick). Only the fallback display reads these.
SSF3_COUNTDOWN_TICKS :: 3 * sim.TICK_RATE
SSF3_ROUND_TICKS :: 60 * sim.TICK_RATE
SSF3_ROUND_END_TICKS :: 2 * sim.TICK_RATE
SSF3_MATCH_END_TICKS :: 4 * sim.TICK_RATE
SSF3_SECONDARY_COOLDOWN_TICKS :: 3 * sim.TICK_RATE // the server's 3 s power cooldown

// The loadout this client picks for the next online join, kept for the session so the
// in-game Gather tab and overlay picker stay in step.
@(private = "file")
online_primary_power := network.SSF3_Primary_Power.Hadouken
@(private = "file")
online_secondary_power := network.SSF3_Secondary_Power.Shoryuken

@(private = "file")
offline_primary_power := network.SSF3_Primary_Power.Hadouken
@(private = "file")
offline_secondary_power := network.SSF3_Secondary_Power.Shoryuken

ssf3_online_primary_pick :: proc() -> network.SSF3_Primary_Power {
	return online_primary_power
}

ssf3_online_primary_set :: proc(power: network.SSF3_Primary_Power) {
	if int(power) < 0 || int(power) >= network.SSF3_PRIMARY_COUNT do return
	online_primary_power = power
}

ssf3_online_secondary_pick :: proc() -> network.SSF3_Secondary_Power {
	return online_secondary_power
}

ssf3_online_secondary_set :: proc(power: network.SSF3_Secondary_Power) {
	if int(power) < 0 || int(power) >= network.SSF3_SECONDARY_COUNT do return
	online_secondary_power = power
}

// The legacy gostek archetype for a loadout (used only as the wire/DB style field).
ssf3_fighter_pick :: proc() -> network.SSF3_Fighter {
	return ssf3_primary_power_character(online_primary_power)
}

ssf3_offline_primary_pick :: proc() -> network.SSF3_Primary_Power {
	return offline_primary_power
}

ssf3_offline_primary_set :: proc(power: network.SSF3_Primary_Power) {
	offline_primary_power = power
}

ssf3_offline_secondary_pick :: proc() -> network.SSF3_Secondary_Power {
	return offline_secondary_power
}

ssf3_offline_secondary_set :: proc(power: network.SSF3_Secondary_Power) {
	offline_secondary_power = power
}

ssf3_fighter_info :: proc(f: network.SSF3_Fighter) -> SSF3_Fighter_Info {
	switch f {
	case .Ryu:     return SSF3_FIGHTERS[.Ryu]
	case .Ken:     return SSF3_FIGHTERS[.Ken]
	case .Blanka:  return SSF3_FIGHTERS[.Blanka]
	case .Dhalsim: return SSF3_FIGHTERS[.Dhalsim]
	}
	return SSF3_FIGHTERS[.Ryu]
}

ssf3_fighter_name :: proc(f: network.SSF3_Fighter) -> string {
	return ssf3_fighter_info(f).name
}

ssf3_fighter_special :: proc(f: network.SSF3_Fighter) -> string {
	return ssf3_fighter_info(f).special
}

ssf3_fighter_hint :: proc(f: network.SSF3_Fighter) -> string {
	return ssf3_fighter_info(f).hint
}

ssf3_fighter_secondary :: proc(f: network.SSF3_Fighter) -> string {
	return ssf3_fighter_info(f).secondary
}

// The same hint, short enough for a fighter card in the Gather page's four-across row
// at the narrowest page; the selected fighter's full hint sits under the cards.
ssf3_fighter_card_hint :: proc(f: network.SSF3_Fighter) -> string {
	switch f {
	case .Ryu:     return "Down, Fwd + Light"
	case .Ken:     return "Fwd, Down + Heavy"
	case .Blanka:  return "Down, Down + Light"
	case .Dhalsim: return "Back, Down + Heavy"
	}
	return ""
}

ssf3_fighter_color :: proc(f: network.SSF3_Fighter) -> utils.Rgba {
	return ssf3_fighter_info(f).color
}

// The fighting input bits from what is held: movement, the four attacks, the jet/prone
// triggers and the aim direction. `dir` carries left/right/up/down and the aim bits
// (AIM_LEFT/AIM_RIGHT, from the mouse cursor's side of the fighter; none leaves the
// server's auto-facing); `buttons` carries light/heavy/block/secondary; `extra` carries
// the held jet and prone bits (the server treats a fresh press as the trigger, so both
// are sent while held).
ssf3_input_bits :: proc(left, right, up, down, light, heavy, block, secondary: bool, jet := false, prone := false, kick := false, aim_left := false, aim_right := false) -> (dir, buttons, extra: u8) {
	if left do dir |= network.SSF3_INPUT_LEFT
	if right do dir |= network.SSF3_INPUT_RIGHT
	if up do dir |= network.SSF3_INPUT_UP
	if down do dir |= network.SSF3_INPUT_DOWN
	if aim_left do dir |= network.SSF3_INPUT_AIM_LEFT
	else if aim_right do dir |= network.SSF3_INPUT_AIM_RIGHT
	if light do buttons |= network.SSF3_INPUT_LIGHT
	if heavy do buttons |= network.SSF3_INPUT_HEAVY
	if block do buttons |= network.SSF3_INPUT_BLOCK
	if secondary do buttons |= network.SSF3_INPUT_SECONDARY
	if jet do extra |= network.SSF3_INPUT_JET
	if prone do extra |= network.SSF3_INPUT_PRONE
	if kick do extra |= network.SSF3_INPUT_KICK
	return
}

// The U power's cooldown as the overlay shows it: READY, or the seconds left to one
// decimal. `secondary_cd` is the server's ticks remaining (0 when ready).
ssf3_secondary_ready :: proc(cd: u16) -> bool {
	return cd == 0
}

ssf3_secondary_text :: proc(cd: u16) -> string {
	if cd == 0 do return "READY"
	return fmt.tprintf("%.1fs", f32(cd) / f32(sim.TICK_RATE))
}

// How far the cooldown bar is filled: 1 when ready, 0 just after the power was used.
ssf3_secondary_fill :: proc(cd: u16) -> f32 {
	return 1 - clamp(f32(cd) / f32(SSF3_SECONDARY_COOLDOWN_TICKS), 0, 1)
}

// My place in SSF3: the waiting/current champion, the current challenger, or the
// challenger queue (with its index, 0 first). `state.active` false is nobody's: the
// server clears every role when SSF3 ends.
ssf3_role_of :: proc(state: ^network.Msg_SSF3_State, slot: u8) -> (role: SSF3_Role, queue_index: int) {
	queue_index = -1
	if !state.active || slot == network.SSF3_NO_SLOT do return .None, -1
	if state.champion.slot == slot do return .Champion, -1
	if state.challenger.slot == slot do return .Challenger, -1
	count := min(int(state.queue_count), network.SSF3_QUEUE_MAX)
	for i in 0 ..< count {
		if state.queue[i].slot == slot do return .Queued, i
	}
	return .None, -1
}

// The player entry for `slot`, if it is in SSF3.
ssf3_entry_of :: proc(state: ^network.Msg_SSF3_State, slot: u8) -> (entry: network.SSF3_Player, role: SSF3_Role, queue_index: int) {
	role, queue_index = ssf3_role_of(state, slot)
	switch role {
	case .Champion:   entry = state.champion
	case .Challenger: entry = state.challenger
	case .Queued:
		if queue_index >= 0 && queue_index < network.SSF3_QUEUE_MAX do entry = state.queue[queue_index]
	case .None:
	}
	return
}

// The powers the picker highlights for `slot`: a participant's chosen loadout from the
// server's state, else this client's local picks (for the next join).
ssf3_selected_powers :: proc(state: ^network.Msg_SSF3_State, known: bool, slot: u8) -> (primary: network.SSF3_Primary_Power, secondary: network.SSF3_Secondary_Power) {
	if known {
		entry, role, _ := ssf3_entry_of(state, slot)
		if role != .None do return entry.primary_power, entry.secondary_power
	}
	return ssf3_online_primary_pick(), ssf3_online_secondary_pick()
}

// A player entry's loadout as one short label, e.g. "Hadouken + Shoryuken".
ssf3_power_text :: proc(primary: network.SSF3_Primary_Power, secondary: network.SSF3_Secondary_Power) -> string {
	return fmt.tprintf("%s + %s", ssf3_primary_power_info(primary).name, ssf3_secondary_power_info(secondary).name)
}

ssf3_player_power_text :: proc(p: ^network.SSF3_Player) -> string {
	return ssf3_power_text(p.primary_power, p.secondary_power)
}

// The primary/secondary power chip labels, including the damage the server applies
// (throw powers use the 0.8 ratio).
ssf3_primary_chip_label :: proc(power: network.SSF3_Primary_Power) -> string {
	info := ssf3_primary_power_info(power)
	return fmt.tprintf("%s %d", info.name, info.damage)
}

ssf3_secondary_chip_label :: proc(power: network.SSF3_Secondary_Power) -> string {
	info := ssf3_secondary_power_info(power)
	return fmt.tprintf("%s %d", info.name, info.damage)
}

// Whether `slot` may change fighter now: a queue member, the waiting champion, the
// champion during Match_End, and the champion during practice can; the two fighters
// cannot while a rated match is live. A player not in SSF3 only changes the local pick
// (nothing is sent).
ssf3_can_select :: proc(state: ^network.Msg_SSF3_State, known: bool, slot: u8) -> bool {
	if !known || !state.active do return true
	role, _ := ssf3_role_of(state, slot)
	switch role {
	case .None, .Queued: return true
	case .Champion:      return state.phase == .Waiting || state.phase == .Match_End || state.practice
	case .Challenger:    return false
	}
	return true
}

// Whether `slot` may join SSF3 / the challenger queue now, and why not when not.
ssf3_can_join :: proc(state: ^network.Msg_SSF3_State, known: bool, slot: u8, signed_in: bool) -> (ok: bool, note: string) {
	if !known do return false, "Waiting for the SSF3 state from the server."
	if !signed_in do return false, "Sign in on the Gather page to join SSF3."
	if state.active {
		role, _ := ssf3_role_of(state, slot)
		if role != .None do return false, "You're already in SSF3."
		if state.practice do return true, "" // a challenger ends the champion's practice
		if state.phase != .Waiting && int(state.queue_count) >= network.SSF3_QUEUE_MAX {
			return false, "The challenger queue is full (8)."
		}
	}
	return true, ""
}

// Whether `slot` may leave SSF3 now, and why not when not.
ssf3_can_leave :: proc(state: ^network.Msg_SSF3_State, known: bool, slot: u8) -> (ok: bool, note: string) {
	if !known || !state.active do return false, "You're not in SSF3."
	role, _ := ssf3_role_of(state, slot)
	if role == .None do return false, "You're not in SSF3."
	return true, ""
}

// Ticks (the frame's timer) as whole seconds left, rounded up so a countdown reads 3, 2, 1
// and a 60-second round starts at 0:60 -> 1:00... shown as 1:00 -> 1:00 or 0:59.
ssf3_seconds :: proc(ticks: u16) -> int {
	if ticks == 0 do return 0
	return (int(ticks) + sim.TICK_RATE - 1) / sim.TICK_RATE
}

// A countdown's number: 3, 2 or 1.
ssf3_countdown :: proc(ticks: u16) -> int {
	return max(ssf3_seconds(ticks), 1)
}

// The round clock as m:ss: 0:60 shows as 1:00; 0 as 0:00.
ssf3_clock :: proc(ticks: u16) -> string {
	secs := ssf3_seconds(ticks)
	return fmt.tprintf("%d:%02d", secs / 60, secs % 60)
}

ssf3_phase_text :: proc(phase: network.SSF3_Phase) -> string {
	switch phase {
	case .Inactive:  return "IDLE"
	case .Waiting:   return "WAITING FOR CHALLENGER"
	case .Countdown: return "COUNTDOWN"
	case .Fighting:  return "FIGHT"
	case .Round_End: return "ROUND OVER"
	case .Match_End: return "MATCH RESULT"
	}
	return ""
}

// The challenger queue as one readable line.
ssf3_queue_text :: proc(state: ^network.Msg_SSF3_State) -> string {
	count := min(int(state.queue_count), network.SSF3_QUEUE_MAX)
	if count == 0 do return "Challenger queue: empty"
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "Challenger queue (%d): ", count)
	for i in 0 ..< count {
		if i > 0 do strings.write_string(&b, ", ")
		p := &state.queue[i]
		name := utils.short_string_text(&p.name)
		if name == "" do name = "?"
		fmt.sbprintf(&b, "%s", name)
	}
	return strings.to_string(b)
}

// The winner's rating line, or empty for a draw; "Unrated" when the server couldn't rate it.
ssf3_mmr_text :: proc(state: ^network.Msg_SSF3_State) -> string {
	if state.winner_slot == network.SSF3_NO_SLOT do return ""
	if state.winner_mmr == 0 do return "Unrated (no MMR)"
	sign := "+" if state.winner_gain >= 0 else ""
	return fmt.tprintf("MMR %d (%s%d)", state.winner_mmr, sign, state.winner_gain)
}

// A short line on what SSF3 is doing, for the Gather page's and the queue panel's status.
// The overlay draws its own, fuller, scoreboard; this is the readable summary asked of
// the menu.
ssf3_status :: proc(state: ^network.Msg_SSF3_State, frame_known: bool, frame: ^network.Msg_SSF3_Frame) -> string {
	if !state.active do return "Idle · first in is champion; winner stays; challengers queue."
	champ := utils.short_string_text(&state.champion.name)
	if champ == "" do champ = "-"
	cf := ssf3_player_power_text(&state.champion)
	chall := utils.short_string_text(&state.challenger.name)
	if chall == "" do chall = "-"
	chf := ssf3_player_power_text(&state.challenger)
	if state.practice {
		return fmt.tprintf("Practice vs Training Dummy · no rating · champion: %s (%s)", champ, cf)
	}
	switch state.phase {
	case .Inactive:
		return "Idle."
	case .Waiting:
		return fmt.tprintf("Waiting for a challenger · champion: %s (%s)", champ, cf)
	case .Countdown:
		n := ssf3_countdown(SSF3_COUNTDOWN_TICKS)
		if frame != nil && frame_known && frame.phase == .Countdown && frame.timer_ticks > 0 {
			n = ssf3_countdown(frame.timer_ticks)
		}
		return fmt.tprintf("Round %d · countdown %d · %s (%s) vs %s (%s)", state.round, n, champ, cf, chall, chf)
	case .Fighting:
		timer := ""
		if frame != nil && frame_known && frame.phase == .Fighting do timer = fmt.tprintf(" · %s", ssf3_clock(frame.timer_ticks))
		return fmt.tprintf("Round %d%s · %s (%s) %d - %d %s (%s)", state.round, timer, champ, cf, state.champion_rounds, state.challenger_rounds, chall, chf)
	case .Round_End:
		return fmt.tprintf("Round %d over · %s (%s) %d - %d %s (%s)", state.round, champ, cf, state.champion_rounds, state.challenger_rounds, chall, chf)
	case .Match_End:
		if state.winner_slot != network.SSF3_NO_SLOT {
			w := utils.short_string_text(&state.winner_name)
			l := utils.short_string_text(&state.loser_name)
			mmr := ssf3_mmr_text(state)
			if mmr != "" do return fmt.tprintf("Match over · %s beat %s · %s", w, l, mmr)
			return fmt.tprintf("Match over · %s beat %s", w, l)
		}
		return fmt.tprintf("Match over · draw · %s (%s) stays champion", champ, cf)
	}
	return ""
}
