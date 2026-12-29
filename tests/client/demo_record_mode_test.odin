package client_test

import "core:fmt"
import "core:os"
import "core:testing"

import "../../apps/client/demo"
import "../../apps/client/online"
import "../../core/game"
import net "../../core/network"
import "../../core/utils"

// A clip or mid-round demo is built from a synthetic Map. It must carry the mode and
// rope flag the line had, or a run/rope clip replays as CTF (and the round clock beeps).
@(test)
recorder_join_keeps_run_mode_and_rope :: proc(t: ^testing.T) {
	DIR :: "test_demo_record_mode"
	os.remove_all(DIR)
	defer os.remove_all(DIR)

	for mode in ([2]game.Game_Mode{.Run, .Rope_Run}) {
		line := online.Line{}
		line.round = 3
		line.mode = mode
		line.limit = 7
		line.grenades = 0
		line.rope = mode == .Rope_Run
		line.downroll = true
		line.time_left = 15 * 60 * game.TICK_RATE
		utils.short_string_set(&line.map_name, "ctf_Guardian")
		utils.short_string_set(&line.hostname, "Run test")

		header := demo.Header{date = 1, slot = 0}
		utils.short_string_set(&header.name, "Tester")
		header.map_name = line.map_name
		rec: demo.Recorder
		demo.recorder_open_memory(&rec, header)
		demo.recorder_join(&rec, &line)
		path := utils.temp_path(DIR, fmt.tprintf("clip_%d.srdm", mode))
		testing.expectf(t, demo.recorder_save(&rec, path), "save the %v recording", mode)
		demo.recorder_close(&rec)

		player := new(demo.Player)
		error, opened := demo.player_open(player, path)
		if !testing.expectf(t, opened, "open the %v recording: %s", mode, error) {
			free(player)
			continue
		}
		found := false
		for !found {
			switch record in demo.player_next(player) {
			case []u8:
				b := net.buffer_reader(record)
				kind: net.Msg_Kind
				net.msg_kind(&b, &kind)
				if kind != .Map do continue
				m: net.Msg_Map
				net.msg_map(&b, &m)
				if !net.buffer_done(&b) do continue
				testing.expect_value(t, m.mode, mode)
				testing.expect_value(t, m.rope, line.rope)
				testing.expect_value(t, m.limit, u16(7))
				testing.expect_value(t, m.downroll, true)
				found = true
			case demo.Frame:
			case ^demo.Tick:
			case nil:
				testing.expect(t, false, "the synthetic Map is in the recording")
				found = true
			}
		}
		demo.player_close(player)
		free(player)
	}
}
