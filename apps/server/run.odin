package server

import "core:fmt"

import "../../core/game"
import "../../core/resources"
import "../../core/utils"

// The run server's side of Run and Rope Run. The simulation is the ordinary world with
// the run rules (core/game/run.odin); here the server only keeps the run rotation to
// maps with a route and hears finished runs.

// The ten default CTF maps, in the order gathers use. A run server with no explicit
// rotation plays these, each with the route for its mode.
@(rodata)
RUN_DEFAULT_MAPS := [10]string {
	"ctf_Guardian", "ctf_Rotten", "ctf_IceBeam", "ctf_Wretch", "ctf_newLava",
	"ctf_Mint", "ctf_Pod", "ctf_Spark", "ctf_Campeche", "ctf_Blade",
}

// Whether `map_name` has the route for the server's run mode.
run_map_allowed :: proc(sv: ^Server, map_name: string) -> bool {
	if !game.mode_is_run(sv.settings.mode) do return true
	return resources.run_route_available(sv.options.data_dir, map_name, game.run_route_mode_name(sv.settings.mode))
}

// A run finish, after the tick that judged it: the runner was already put back at the
// start by the simulation. This is where a host says it, and records it when accounts
// and a ranking database are configured.
run_after_tick :: proc(sv: ^Server) {
	if !game.mode_is_run(sv.game.settings.mode) do return
	for &player, i in sv.players {
		slot := game.Soldier_Id(i)
		finish, finished := game.run_take_finish(&sv.game.run, slot)
		if !finished do continue
		if !player.joined do continue
		server_say(sv, fmt.tprintf("%s finished %s in %s", utils.short_string_text(&player.name),
			utils.short_string_text(&sv.map_name), run_time_text(finish.ticks)))
		run_record_finish(sv, &player, finish)
	}
}

// A time as a run result reads: seconds and thousandths, or minutes before them.
run_time_text :: proc(ticks: i32) -> string {
	ms := (max(ticks, 0) * 1000 + game.TICK_RATE / 2) / game.TICK_RATE
	if ms >= 60_000 do return fmt.tprintf("%d:%02d.%03d", ms / 60_000, ms / 1000 % 60, ms % 1000)
	return fmt.tprintf("%d.%03d", ms / 1000, ms % 1000)
}
