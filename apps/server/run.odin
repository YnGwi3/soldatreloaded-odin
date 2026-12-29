package server

import "core:fmt"
import "core:strings"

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

// The mode's name in chat and on the site.
run_mode_label :: proc(mode: string) -> string {
	switch mode {
	case "run":  return "run-mode"
	case "rope": return "rope-mode"
	}
	return mode
}

// A map name without its file prefix, as !maps shows it and !vote accepts it.
run_map_title :: proc(name: string) -> string {
	if strings.has_prefix(name, "ctf_") do return name[4:]
	if strings.has_prefix(name, "dm_") do return name[3:]
	return name
}

// The map a run-mode chat command names: its full name or the short name !maps shows,
// in any case.
run_map_named :: proc(sv: ^Server, name: string) -> (known: string, ok: bool) {
	asked := strings.trim_space(name)
	if asked == "" do return
	for map_name in sv.maps {
		if strings.equal_fold(map_name, asked) || strings.equal_fold(run_map_title(map_name), asked) {
			return map_name, true
		}
	}
	return
}

// !top: the five fastest runners on the map being played, from the active route revision.
run_top_command :: proc(sv: ^Server, slot: game.Soldier_Id) {
	conn := sv.gather.db.conn
	if conn == nil {
		tell(sv, slot, "Run rankings are unavailable.")
		return
	}
	mode := game.run_route_mode_name(sv.game.settings.mode)
	map_name := utils.short_string_text(&sv.map_name)
	stmt, prepared := gdb_prepare(conn, `
		SELECT a.username, b.ticks
		FROM run_bests b
		JOIN run_routes r
		  ON r.mode = b.mode AND r.map_name = b.map_name
		 AND r.revision = b.revision AND r.active = 1
		JOIN accounts a ON a.id = b.account_id
		WHERE b.mode = ? AND b.map_name = ?
		ORDER BY b.ticks ASC, b.achieved_at ASC, b.account_id ASC
		LIMIT 5`)
	if !prepared || stmt == nil {
		tell(sv, slot, "Run rankings are unavailable.")
		return
	}
	defer gdb_finalize(stmt)
	if !gdb_bind_text(stmt, 1, mode) || !gdb_bind_text(stmt, 2, map_name) {
		tell(sv, slot, "Run rankings are unavailable.")
		return
	}
	place := 0
	for {
		row, step_ok := gdb_step(stmt)
		if !step_ok {
			tell(sv, slot, "Run rankings could not be read.")
			break
		}
		if !row do break
		place += 1
		if place == 1 do tell(sv, slot, fmt.tprintf("Top 5 %s times on %s:", run_mode_label(mode), run_map_title(map_name)))
		tell(sv, slot, fmt.tprintf("%d. %s - %s", place, gdb_col_text(stmt, 0), run_time_text(i32(gdb_col_i64(stmt, 1)))))
	}
	if place == 0 do tell(sv, slot, fmt.tprintf("No %s times on %s yet.", run_mode_label(mode), run_map_title(map_name)))
}

// !maps: the maps this run server takes, short names as !vote accepts them. The list is
// split over chat lines when it would not fit the line length.
run_maps_command :: proc(sv: ^Server, slot: game.Soldier_Id) {
	if len(sv.maps) == 0 {
		tell(sv, slot, "No maps are available to vote.")
		return
	}
	prefix := "Maps: "
	b := strings.builder_make(context.temp_allocator)
	line_len := 0
	for map_name, i in sv.maps {
		title := run_map_title(map_name)
		sep := "" if i == 0 || line_len == len(prefix) else ", "
		if line_len > 0 && line_len + len(sep) + len(title) > 126 {
			tell(sv, slot, strings.to_string(b))
			strings.builder_reset(&b)
			strings.write_string(&b, prefix)
			line_len = len(prefix)
			sep = ""
		} else if line_len == 0 {
			strings.write_string(&b, prefix)
			line_len = len(prefix)
		}
		strings.write_string(&b, sep)
		strings.write_string(&b, title)
		line_len += len(sep) + len(title)
	}
	if line_len > 0 do tell(sv, slot, strings.to_string(b))
}

// The run mode's ! commands. True when the line was one of them and was answered.
run_command :: proc(sv: ^Server, slot: game.Soldier_Id, text: string) -> bool {
	word, rest := next_word(text[1:])
	switch strings.to_lower(word, context.temp_allocator) {
	case "top":
		run_top_command(sv, slot)
		return true
	case "maps":
		run_maps_command(sv, slot)
		return true
	case "vote":
		if rest == "" {
			tell(sv, slot, "Usage: !vote <map> (see !maps)")
			return true
		}
		map_name, known := run_map_named(sv, rest)
		if !known {
			tell(sv, slot, fmt.tprintf("No such map: %s (see !maps)", rest))
			return true
		}
		vote_map_from_chat(sv, slot, map_name)
		return true
	}
	return false
}
