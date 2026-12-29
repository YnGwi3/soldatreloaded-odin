package menu

import "core:fmt"

import rl "vendor:raylib"

import sim "../../../core/game"
import "../ui"

// The Run and Rope Run mini-games: pick one of the ten default CTF maps, then run its
// course locally against the clock. The same two modes are hosted online by run servers;
// only those ranked servers record times for the website's account leaderboards.

@(private = "file", rodata)
RUN_MAPS := [10]string{
	"ctf_Guardian", "ctf_Rotten", "ctf_IceBeam", "ctf_Wretch", "ctf_newLava",
	"ctf_Mint", "ctf_Pod", "ctf_Spark", "ctf_Campeche", "ctf_Blade",
}

@(private = "file", rodata)
RUN_MAP_NAMES := [10]string{
	"Guardian", "Rotten", "IceBeam", "Wretch", "newLava",
	"Mint", "Pod", "Spark", "Campeche", "Blade",
}

page_mini_games :: proc(menu: ^Menu) {
	k := &menu.kit
	x, w := k.x, k.w
	line_row :: proc(k: ^ui.Kit, text: string, color: rl.Color) {
		r := ui.row(k, 20, false)
		if r.shown do ui.text_fit(k, ui.BODY, text, r.x + 2, r.y + r.h / 2, r.w - 4, color)
	}

	ui.section(k, "RUN · ROPE RUN · THE SAME TEN CTF MAPS, UNCHANGED")
	line_row(k, "Run is normal Soldat movement with no weapons, no grenades and no damage. Rope Run is the same race with the rope gear forced instead of the jets.", ui.TEXT)
	line_row(k, "Race the map's route from its start through the checkpoints to the finish. Finishing, dying, /kill or the reload key (R) starts you again at the start with a fresh timer.", ui.MUTED)
	line_row(k, "The map files are the normal CTF maps; only the course and the rules change. The ten launch maps are Guardian, Rotten, IceBeam, Wretch, newLava, Mint, Pod, Spark, Campeche and Blade.", ui.MUTED)

	ui.gap(k, 8)
	ui.section(k, "MODE")
	r := ui.row(k, 30, false)
	if r.shown {
		bw := f32(124)
		if ui.button_at(k, r.x, r.y + 3, bw, 24, "RUN", !menu.run_rope, false) do menu.run_rope = false
		if ui.button_at(k, r.x + bw + 8, r.y + 3, bw, 24, "ROPE RUN", menu.run_rope, false) do menu.run_rope = true
	}
	line_row(k, "Run uses the jets; Rope Run uses the rope, with no other gear.", ui.MUTED)

	ui.gap(k, 8)
	ui.section(k, "MAP")
	values := [10]i32{0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
	menu.run_map = clamp(menu.run_map, 0, 9)
	ui.value_select(k, "Course", &menu.run_map, values[:], RUN_MAP_NAMES[:])

	run_board_panel(menu)

	ui.gap(k, 8)
	ui.section(k, "RANKED PLAY")
	line_row(k, "Online play lists the run servers. Sign in with your account there: a finished route on an official run server enters its map's board, with gold, silver and bronze worth 3, 2 and 1 points.", ui.MUTED)
	line_row(k, "This page's PLAY starts local practice only; it is not sent to the leaderboards.", ui.MUTED)

	mode := sim.Game_Mode.Rope_Run if menu.run_rope else sim.Game_Mode.Run
	label := "ROPE RUN" if menu.run_rope else "RUN"
	pressed, bx := big_button(menu, x + w, fmt.tprintf("PLAY %s", label), true, false)
	if pressed do menu.request = Play_Run{mode = mode, map_name = RUN_MAPS[menu.run_map]}
	footer_text(menu, x, bx - x - 12, fmt.tprintf("%s · %s · local practice", label, RUN_MAP_NAMES[menu.run_map]), ui.MUTED)
}
