package client_test

import sa "core:container/small_array"
import "core:fmt"
import "core:testing"
import rl "vendor:raylib"

import "../../apps/client/hud"
import match "../../apps/client/match"
import "../../apps/client/online"
import sim "../../core/game"
import net "../../core/network"
import "../../core/utils"

@(test)
gather_accept_list_shows_player_names :: proc(t: ^testing.T) {
	state: net.Msg_Gather_State
	utils.short_string_set(&state.queue_names[0], "Alice")
	utils.short_string_set(&state.queue_names[1], "Bob")

	testing.expect_value(t, match.gather_accept_player_name(&state, 0), "Alice")
	testing.expect_value(t, match.gather_accept_player_name(&state, 1), "Bob")
	testing.expect_value(t, match.gather_accept_player_name(&state, 6), "")
}

// The gather map vote's labels: the heading, the rule, the hotkey hint, the per-map
// tallies and the summary are whole words tied to the visible key badges, never the old
// "A2 B0" or key-number strings.
@(test)
gather_vote_labels_explain_the_vote :: proc(t: ^testing.T) {
	state: net.Msg_Gather_State
	state.phase = .Vote
	state.candidates = 0b111
	state.my_team = .Alpha

	// Map 1: Alpha's pick.
	state.map_number = 1
	state.vote_team = .Alpha
	testing.expect_value(t, match.gather_vote_title(&state), "MAP 1 OF 3 - ALPHA'S PICK")
	testing.expect_value(t, match.gather_vote_rule(&state), "Only Alpha votes. Pick a map; most votes wins.")
	testing.expect_value(t, match.gather_vote_hint(&state), "Press key badge to vote; change until time runs out.")

	// Map 2: Bravo's pick, and a watcher is told only Bravo's votes count.
	state.map_number = 2
	state.vote_team = .Bravo
	testing.expect_value(t, match.gather_vote_title(&state), "MAP 2 OF 3 - BRAVO'S PICK")
	testing.expect_value(t, match.gather_vote_rule(&state), "Only Bravo votes. Pick a map; most votes wins.")
	state.my_team = .Alpha
	testing.expect_value(t, match.gather_vote_hint(&state), "You can follow the count; only Bravo's votes count.")

	// Map 3: all six vote; a spectator follows the count.
	state.map_number = 3
	state.vote_team = .Alpha
	state.my_team = .Alpha
	testing.expect_value(t, match.gather_vote_title(&state), "MAP 3 OF 3 - ALL SIX PLAYERS VOTE")
	testing.expect_value(t, match.gather_vote_rule(&state), "All six players vote. The two played maps are out.")
	testing.expect_value(t, match.gather_vote_hint(&state), "Press key badge to vote; change until time runs out.")
	state.my_team = .None
	testing.expect_value(t, match.gather_vote_hint(&state), "You can follow the count; the six players choose map 3.")
}

@(test)
gather_alpha_side_uses_red :: proc(t: ^testing.T) {
	testing.expect_value(t, match.gather_side_color(.Alpha), rl.Color{222, 54, 54, 255})
	testing.expect_value(t, match.gather_side_hot_color(.Alpha), rl.Color{255, 96, 96, 255})
	testing.expect_value(t, match.gather_side_hot_color(.Bravo), rl.Color{128, 190, 255, 255})
}

// A map button's tally: whole words for a team's vote, both teams named in full and
// coloured for the all-six vote, and the leader(s) marked by pool index.
@(test)
gather_vote_tallies_and_leaders :: proc(t: ^testing.T) {
	state: net.Msg_Gather_State
	state.phase = .Vote
	state.candidates = (u16(1) << 0) | (u16(1) << 1) | (u16(1) << 2)
	state.vote_team = .Alpha
	state.map_number = 1
	state.votes[0] = 1
	state.votes[1] = 2
	state.votes[2] = 0
	testing.expect_value(t, match.gather_vote_tally_text(&state, 0), "1 vote")
	testing.expect_value(t, match.gather_vote_tally_text(&state, 1), "2 votes")
	testing.expect_value(t, match.gather_vote_tally_text(&state, 2), "No votes yet")
	leaders := match.gather_vote_leaders(&state)
	testing.expect(t, leaders[1], "the map with 2 votes is the leader")
	testing.expect(t, !leaders[0] && !leaders[2], "a map with fewer votes is not")
	state.votes[2] = 2
	leaders = match.gather_vote_leaders(&state)
	testing.expect(t, leaders[1] && leaders[2] && !leaders[0], "a tie for the most votes marks both leaders")
	state.votes = {}
	leaders = match.gather_vote_leaders(&state)
	testing.expect(t, !leaders[0] && !leaders[1] && !leaders[2], "nobody leads before any vote")

	// All six: Alpha's and Bravo's counts are named, and the leader is by their total.
	state.map_number = 3
	state.votes_alpha[0] = 2
	state.votes_bravo[0] = 1
	state.votes_alpha[1] = 0
	state.votes_bravo[1] = 2
	state.votes_alpha[2] = 1
	state.votes_bravo[2] = 2
	testing.expect_value(t, match.gather_vote_tally_text(&state, 0), "Alpha 2 · Bravo 1")
	testing.expect_value(t, match.gather_vote_tally_text(&state, 1), "Alpha 0 · Bravo 2")
	testing.expect_value(t, match.gather_vote_tally_text(&state, 2), "Alpha 1 · Bravo 2")
	leaders = match.gather_vote_leaders(&state)
	testing.expect(t, leaders[0] && !leaders[1] && leaders[2], "the all-six leader is the highest Alpha+Bravo total")
}

// The summary names the maps a team voted for, in shown order, with their counts; a
// team without votes says so. Maps 1 and 2 show only the voting team's votes.
@(test)
gather_vote_summary_uses_map_names :: proc(t: ^testing.T) {
	state: net.Msg_Gather_State
	state.phase = .Vote
	state.candidates = (u16(1) << 0) | (u16(1) << 1) | (u16(1) << 2)
	map_names := [3]string{"ctf_Guardian", "ctf_Mint", "ctf_IceBeam"}
	names := map_names[:]

	// Map 3: both teams' votes, by name.
	state.map_number = 3
	state.vote_team = .Alpha
	state.votes_alpha[0] = 2
	state.votes_alpha[1] = 1
	state.votes_bravo[0] = 1
	state.votes_bravo[2] = 1
	testing.expect_value(t, match.gather_vote_summary_text(&state, .Alpha, names), "Alpha: Guardian (2 votes), Mint (1 vote)")
	testing.expect_value(t, match.gather_vote_summary_text(&state, .Bravo, names), "Bravo: Guardian (1 vote), IceBeam (1 vote)")

	// Map 1: one team's vote only; the other team has none.
	state.map_number = 1
	state.vote_team = .Alpha
	state.votes_alpha = {}
	state.votes_bravo = {}
	state.votes[0] = 2
	state.votes[1] = 1
	testing.expect_value(t, match.gather_vote_summary_text(&state, .Alpha, names), "Alpha: Guardian (2 votes), Mint (1 vote)")
	testing.expect_value(t, match.gather_vote_summary_text(&state, .Bravo, names), "Bravo: no votes yet")
	state.votes = {}
	testing.expect_value(t, match.gather_vote_summary_text(&state, .Alpha, names), "Alpha: no votes yet")
}

// The hotkeys still map to the same maps: 1..9, 0 then Q/W/E/R/T, over the visible
// candidates in order (the same list the buttons are drawn from).
@(test)
gather_vote_hotkeys_unchanged :: proc(t: ^testing.T) {
	state: net.Msg_Gather_State
	state.phase = .Vote
	state.map_number = 3
	state.candidates = (u16(1) << 0) | (u16(1) << 2) | (u16(1) << 4)

	testing.expect_value(t, match.gather_vote_key_label(0), "1")
	testing.expect_value(t, match.gather_vote_key_label(9), "0")
	testing.expect_value(t, match.gather_vote_key_label(10), "Q")
	testing.expect_value(t, match.gather_vote_key_label(14), "T")
	testing.expect_value(t, match.gather_vote_number_of_digit(0), 10)
	testing.expect_value(t, match.gather_vote_number_of_digit(7), 7)

	pool_index, ok := match.gather_vote_for_number(&state, 1)
	testing.expect(t, ok && pool_index == 0, "key 1 votes for the first shown map")
	pool_index, ok = match.gather_vote_for_number(&state, 2)
	testing.expect(t, ok && pool_index == 2, "key 2 votes for the second shown map")
	pool_index, ok = match.gather_vote_for_number(&state, 3)
	testing.expect(t, ok && pool_index == 4, "key 3 votes for the third shown map")
	_, ok = match.gather_vote_for_number(&state, 4)
	testing.expect(t, !ok, "a number with no map shown votes for nothing")
}

// The voice channel rule for notices follows the server's relay: Idle and Accept are the
// waiting room's all-chat channel; Vote through Results are team-only. The first channel
// is announced on a gather server (joining the waiting room), a public CTF server only
// announces round changes, and an unchanged channel never repeats.
@(test)
voice_channel_notice_transitions :: proc(t: ^testing.T) {
	state: net.Msg_Gather_State
	state.phase = .Idle
	testing.expect(t, !match.voice_channel_team_only(&state), "the idle gather is all-chat")
	testing.expect_value(t, match.voice_channel_of_gather(&state), hud.Voice_Channel.Waiting)
	state.phase = .Accept
	testing.expect(t, !match.voice_channel_team_only(&state), "the acceptance popup is before the gather starts: all-chat")
	testing.expect_value(t, match.voice_channel_of_gather(&state), hud.Voice_Channel.Waiting)
	for phase in ([5]net.Gather_Phase{.Vote, .Playing, .Between, .Honour, .Results}) {
		state.phase = phase
		testing.expect(t, match.voice_channel_team_only(&state), "an active gather is team-only")
		testing.expect_value(t, match.voice_channel_of_gather(&state), hud.Voice_Channel.Team)
	}

	// Joining a gather server: the first channel seen is announced, whichever it is.
	testing.expect(t, match.voice_channel_should_notify(.Waiting, .Waiting, false, true), "joining the waiting room says so")
	testing.expect(t, match.voice_channel_should_notify(.Waiting, .Team, false, true), "joining an active gather says so")
	// A public server is quiet until its channel changes.
	testing.expect(t, !match.voice_channel_should_notify(.Waiting, .Waiting, false, false), "joining a public server says nothing")
	testing.expect(t, !match.voice_channel_should_notify(.Team, .Team, false, false), "nor does a public round already playing")
	// Changes during the session are announced, and a repeated channel is not.
	testing.expect(t, match.voice_channel_should_notify(.Waiting, .Team, true, true), "entering the team channel")
	testing.expect(t, match.voice_channel_should_notify(.Team, .Waiting, true, true), "returning to the waiting-room channel")
	testing.expect(t, match.voice_channel_should_notify(.Waiting, .Team, true, false), "a public CTF round starting")
	testing.expect(t, !match.voice_channel_should_notify(.Team, .Team, true, true), "no repeated notice")
	testing.expect(t, !match.voice_channel_should_notify(.Waiting, .Waiting, true, false), "no repeated notice in the lobby")
}

// Following a gather's phases through the notice state: joining the waiting room
// announces all-chat, the vote announces the team channel in Alpha's colour, later team
// phases do not repeat it, and the gather's end announces the waiting room again. Each
// notice writes one console line.
@(test)
voice_notice_update_announces_channel_changes :: proc(t: ^testing.T) {
	line: online.Line
	line.gather_known = true
	line.gather.phase = .Idle
	game: sim.Game
	game.settings.mode = .Deathmatch
	m := new(match.Match)
	defer free(m)
	m.mode = .Online
	m.line = &line
	m.game = &game

	match.voice_notice_update(m)
	n := &m.hud.voice_notice
	testing.expect(t, n.known && n.active && n.kind == .Waiting, "joining the waiting room announces all-chat")
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 1)
	match.voice_notice_update(m)
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 1) // the same channel says nothing again

	line.gather.my_team = .Alpha
	line.gather.phase = .Vote
	match.voice_notice_update(m)
	testing.expect(t, n.active && n.kind == .Team, "the vote entering an active gather announces the team channel")
	testing.expect_value(t, n.color, match.gather_side_color(.Alpha))
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 2)
	line.gather.phase = .Playing
	match.voice_notice_update(m)
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 2) // still the team channel

	line.gather.phase = .Idle
	match.voice_notice_update(m)
	testing.expect(t, n.active && n.kind == .Waiting, "the gather ending announces the waiting room again")
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 3)
}

// A public CTF server is silent while joining, announces the team channel when its
// round starts and the lobby again when it ends.
@(test)
voice_notice_public_ctf_round :: proc(t: ^testing.T) {
	line: online.Line
	line.gather_known = false
	game: sim.Game
	game.settings.mode = .CTF
	game.round.phase = sim.Ended{} // outside a played round
	m := new(match.Match)
	defer free(m)
	m.mode = .Online
	m.line = &line
	m.game = &game

	match.voice_notice_update(m)
	n := &m.hud.voice_notice
	testing.expect(t, n.known && !n.active, "joining a public server says nothing")
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 0)

	game.round.phase = sim.Playing{}
	match.voice_notice_update(m)
	testing.expect(t, n.active && n.kind == .Team, "a public CTF round playing is the team channel")
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 1)
	game.round.phase = sim.Ended{}
	match.voice_notice_update(m)
	testing.expect(t, n.active && n.kind == .Waiting, "the round ending returns to all-chat")
	testing.expect_value(t, sa.len(m.hud.feed.scrollback), 2)
}

// The big console's paging is clamped by the page the screen has room for (`big_shown`,
// set by draw_console), not by a fixed 30-line window; a page of 10 out of 20 lines can
// page back over the other 10.
@(test)
big_console_paging_uses_the_screen_page :: proc(t: ^testing.T) {
	feed: hud.Feed
	feed.console_length = 6
	for i in 0 ..< 20 do hud.console_add(&feed, hud.GAME_COLOR, fmt.tprintf("line %d", i))
	testing.expect_value(t, hud.console_scroll_max(&feed), 8) // before the first layout: the 12-line maximum
	feed.big_shown = 10
	testing.expect_value(t, hud.console_scroll_max(&feed), 10)
	feed.big_shown = 5
	testing.expect_value(t, hud.console_scroll_max(&feed), 15)
	feed.big_shown = 12
	testing.expect_value(t, hud.console_scroll_max(&feed), 8)
}
