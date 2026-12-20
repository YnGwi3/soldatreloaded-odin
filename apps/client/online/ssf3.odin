package online

import "core:fmt"
import "core:strings"

import sim "../../../core/game"
import network "../../../core/network"
import "../../../core/utils"

// The gather waiting room's SSF3 minigame, as the client's screens see it.
//
// The Super Soldat Mates (SSF3 in the code and wire) is a free-for-all for up to six
// fighters on six real Soldat maps picked at random. The server steps them with the
// core world on the map's polygons: normal movement, 0.75% jet fuel, weapon drops
// falling every 343 ticks (about 5.7 seconds), and Berserk/Predator kits every 30 seconds. This file
// turns the server's state and frame into roles, button states and readable status lines
// shared by the Gather page and the Super Soldat Mates overlay.

SSF3_Role :: enum {
	None,
	Champion,
	Challenger,
	Fighter, // one of the extra free-for-all fighters (roster index 2..5)
	Queued,
}

// The server's tunables, for the one frame before the first frame arrives (the frame
// itself carries the timer every tick). Only the fallback display reads these.
SSF3_COUNTDOWN_TICKS :: 3 * sim.TICK_RATE
SSF3_ROUND_TICKS :: 90 * sim.TICK_RATE
SSF3_ROUND_END_TICKS :: 2 * sim.TICK_RATE
SSF3_MATCH_END_TICKS :: 4 * sim.TICK_RATE

// The SSF3 input bits: left/right/up/down in `dir`, the held jet and prone in `extra`,
// Fire (light or secondary) and the Drop/Throw key (heavy), and the world aim vector.
ssf3_input_bits :: proc(left, right, up, down, jet, prone, fire, heavy, change, reload, shield: bool, aim_x, aim_y: f32) -> (dir, buttons, extra: u8, out_aim_x, out_aim_y: f32) {
	if left do dir |= network.SSF3_INPUT_LEFT
	if right do dir |= network.SSF3_INPUT_RIGHT
	if up do dir |= network.SSF3_INPUT_UP
	if down do dir |= network.SSF3_INPUT_DOWN
	if jet do extra |= network.SSF3_INPUT_JET
	if prone do extra |= network.SSF3_INPUT_PRONE
	if change do extra |= network.SSF3_INPUT_CHANGE
	if reload do extra |= network.SSF3_INPUT_RELOAD
	if fire do buttons |= network.SSF3_INPUT_LIGHT
	if heavy do buttons |= network.SSF3_INPUT_HEAVY
	if shield do buttons |= network.SSF3_INPUT_BLOCK
	out_aim_x, out_aim_y = aim_x, aim_y
	return
}

// My place in SSF3: the waiting/current champion, the current challenger, or the
// challenger queue (with its index, 0 first). `state.active` false is nobody's: the
// server clears every role when SSF3 ends.
ssf3_role_of :: proc(state: ^network.Msg_SSF3_State, slot: u8) -> (role: SSF3_Role, queue_index: int) {
	queue_index = -1
	if !state.active || slot == network.SSF3_NO_SLOT do return .None, -1
	if state.roster_count > 0 {
		for i in 0 ..< min(int(state.roster_count), network.SSF3_MAX_FIGHTERS) {
			if state.roster[i].slot == slot {
				if i == 0 do return .Champion, -1
				if i == 1 do return .Challenger, -1
				return .Fighter, -1
			}
		}
	}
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
	case .Champion, .Challenger, .Fighter:
		if state.roster_count > 0 {
			for i in 0 ..< min(int(state.roster_count), network.SSF3_MAX_FIGHTERS) {
				if state.roster[i].slot == slot {
					entry = state.roster[i]
					break
				}
			}
		} else if role == .Champion {
			entry = state.champion
		} else if role == .Challenger {
			entry = state.challenger
		}
	case .Queued:
		if queue_index >= 0 && queue_index < network.SSF3_QUEUE_MAX do entry = state.queue[queue_index]
	case .None:
	}
	return
}

// Whether `slot` may join SSF3 / the challenger queue now, and why not when not.
ssf3_can_join :: proc(state: ^network.Msg_SSF3_State, known: bool, slot: u8, signed_in: bool) -> (ok: bool, note: string) {
	if !known do return false, "Waiting for the Super Soldat Mates state from the server."
	if !signed_in do return false, "Sign in on the Gather page to join the Super Soldat Mates."
	if state.active {
		role, _ := ssf3_role_of(state, slot)
		if role != .None do return false, "You're already in the Super Soldat Mates."
		if state.practice do return true, "" // a challenger ends the champion's practice
		if int(state.roster_count) < network.SSF3_MAX_FIGHTERS &&
		   (state.phase == .Waiting || state.phase == .Countdown || state.phase == .Fighting || state.phase == .Round_End) {
			return true, ""
		}
		if state.phase != .Waiting && int(state.queue_count) >= network.SSF3_QUEUE_MAX {
			return false, "The challenger queue is full (8)."
		}
	}
	return true, ""
}

// Whether `slot` may leave SSF3 now, and why not when not.
ssf3_can_leave :: proc(state: ^network.Msg_SSF3_State, known: bool, slot: u8) -> (ok: bool, note: string) {
	if !known || !state.active do return false, "You're not in the Super Soldat Mates."
	role, _ := ssf3_role_of(state, slot)
	if role == .None do return false, "You're not in the Super Soldat Mates."
	return true, ""
}

// Ticks (the frame's timer) as whole seconds left, rounded up so a countdown reads 3, 2, 1
// and a 60-second round starts at 1:00.
ssf3_seconds :: proc(ticks: u16) -> int {
	if ticks == 0 do return 0
	return (int(ticks) + sim.TICK_RATE - 1) / sim.TICK_RATE
}

// A countdown's number: 3, 2 or 1.
ssf3_countdown :: proc(ticks: u16) -> int {
	return max(ssf3_seconds(ticks), 1)
}

// The round clock as m:ss: 60 seconds shows as 1:00; 0 as 0:00.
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
	if !state.active do return "Idle · up to six fighters; winner stays; challengers queue."
	champ := utils.short_string_text(&state.champion.name)
	if champ == "" do champ = "-"
	chall := utils.short_string_text(&state.challenger.name)
	if chall == "" do chall = "-"
	title := sim.fight_map_title(utils.short_string_text(&state.map_name))
	if state.practice {
		return fmt.tprintf("Practice vs Training Dummy · %s · Super Soldat Mates · no rating · champion: %s", title, champ)
	}
	switch state.phase {
	case .Inactive:
		return "Idle."
	case .Waiting:
		return fmt.tprintf("Waiting for fighters · champion: %s", champ)
	case .Countdown:
		n := ssf3_countdown(SSF3_COUNTDOWN_TICKS)
		if frame != nil && frame_known && frame.phase == .Countdown && frame.timer_ticks > 0 {
			n = ssf3_countdown(frame.timer_ticks)
		}
		return fmt.tprintf("Round %d · countdown %d · %s vs %s", state.round, n, champ, chall)
	case .Fighting:
		timer := ""
		if frame != nil && frame_known && frame.phase == .Fighting do timer = fmt.tprintf(" · %s", ssf3_clock(frame.timer_ticks))
		if state.roster_count > 2 do return fmt.tprintf("Round %d%s · %d fighters · free-for-all", state.round, timer, state.roster_count)
		return fmt.tprintf("Round %d%s · %s %d - %d %s", state.round, timer, champ, state.champion_rounds, state.challenger_rounds, chall)
	case .Round_End:
		return fmt.tprintf("Round %d over · %s %d - %d %s", state.round, champ, state.champion_rounds, state.challenger_rounds, chall)
	case .Match_End:
		if state.winner_slot != network.SSF3_NO_SLOT {
			w := utils.short_string_text(&state.winner_name)
			l := utils.short_string_text(&state.loser_name)
			mmr := ssf3_mmr_text(state)
			if mmr != "" do return fmt.tprintf("Match over · %s beat %s · %s", w, l, mmr)
			return fmt.tprintf("Match over · %s beat %s", w, l)
		}
		return fmt.tprintf("Match over · draw · %s stays champion", champ)
	}
	return ""
}
