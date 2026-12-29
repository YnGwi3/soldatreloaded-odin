package menu

// The Run mini-game page's account leaderboard: the platform's global Run or Rope Run
// table, fetched on a thread of its own when the page opens, when the mode changes or
// when REFRESH asks, never every frame.

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import rl "vendor:raylib"

import "../../../core/utils"
import "../ui"

Run_Entry :: struct {
	username: string,
	private:  bool,
	points:   int,
	gold:     int,
	silver:   int,
	bronze:   int,
}

Run_UI :: struct {
	arena:       virtual.Arena,
	entries:     []Run_Entry,
	maps:        int, // active routes in this mode
	mode:        utils.Short_String(8), // the mode the panel is on
	entries_key: utils.Short_String(8),
	attempt_key: utils.Short_String(8),
	attempt_ok:  bool,
	loading:     bool,
	error:       utils.Short_String(240),
	fetch:       Site_Fetch,
	fetch_key:   utils.Short_String(8),
	seq:         u64,
	fetch_seq:   u64,
	was_open:    bool,
}

@(private = "file")
run_ui: Run_UI

run_ui_init :: proc(menu: ^Menu) {
	_ = virtual.arena_init_growing(&run_ui.arena)
}

run_ui_destroy :: proc(menu: ^Menu) {
	site_fetch_cancel(&run_ui.fetch)
	virtual.arena_destroy(&run_ui.arena)
	run_ui = {}
}

@(private = "file")
run_ui_mode_key :: proc(menu: ^Menu) -> string {
	return "rope" if menu.run_rope else "run"
}

@(private = "file")
run_ui_invalidate :: proc() {
	l := &run_ui
	l.attempt_key = {}
	l.attempt_ok = false
	l.entries_key = {}
	l.error = {}
	l.loading = l.fetch.thread != nil
	l.seq += 1
	virtual.arena_free_all(&l.arena)
	l.entries = nil
	l.maps = 0
}

@(private = "file")
run_ui_begin_fetch :: proc(menu: ^Menu, key: string) {
	l := &run_ui
	base := site_platform_url(menu)
	if base == "" {
		utils.short_string_set(&l.attempt_key, key)
		l.attempt_ok = false
		utils.short_string_set(&l.error, "Set the account website first, on the Gather page.")
		return
	}
	url := fmt.tprintf("%s/api/run?mode=%s", base, key)
	utils.short_string_set(&l.fetch_key, key)
	if !site_fetch_start(&l.fetch, "GET", url, menu.config.account.token) {
		utils.short_string_set(&l.attempt_key, key)
		l.attempt_ok = false
		utils.short_string_set(&l.error, "The Soldat Reloaded website can't be reached right now.")
		return
	}
	l.fetch_seq = l.seq
	l.loading = true
	l.error = {}
}

@(private = "file")
run_ui_apply_reply :: proc(key: string, reply: []u8) -> bool {
	l := &run_ui
	wire: Site_Run_Reply
	if json.unmarshal(reply, &wire, allocator = context.temp_allocator) != nil {
		utils.short_string_set(&l.error, "The website sent a run leaderboard the client couldn't read.")
		return false
	}
	virtual.arena_free_all(&l.arena)
	alloc := virtual.arena_allocator(&l.arena)
	entries := make([]Run_Entry, min(len(wire.leaderboard), 10), alloc)
	for e, i in wire.leaderboard[:len(entries)] {
		entries[i] = {
			username = strings.clone(e.account.username, alloc),
			private  = e.is_private,
			points   = e.points,
			gold     = e.gold,
			silver   = e.silver,
			bronze   = e.bronze,
		}
	}
	l.entries = entries
	l.maps = len(wire.maps)
	utils.short_string_set(&l.entries_key, key)
	utils.short_string_set(&l.attempt_key, key)
	l.attempt_ok = true
	l.error = {}
	return true
}

// Each frame before drawing: finish the request, and start the one this page wants. A
// mode toggle empties the old mode's table before the new one is asked for.
run_ui_update :: proc(menu: ^Menu) {
	l := &run_ui
	on_page := menu.page == .Mini_Games
	if on_page && !l.was_open do run_ui_invalidate()
	l.was_open = on_page

	if reply, status, ok, done := site_fetch_poll(&l.fetch); done {
		l.loading = false
		if l.fetch_seq == l.seq {
			key := strings.clone(utils.short_string_text(&l.fetch_key), context.temp_allocator)
			if ok {
				if !run_ui_apply_reply(key, reply) do l.attempt_ok = false
			} else {
				utils.short_string_set(&l.attempt_key, key)
				l.attempt_ok = false
				utils.short_string_set(&l.error, site_error_text(reply, status))
			}
		}
		if reply != nil do delete(reply)
	}
	if !on_page do return

	want := run_ui_mode_key(menu)
	if utils.short_string_text(&l.mode) != want {
		utils.short_string_set(&l.mode, want)
		run_ui_invalidate()
	}
	if l.loading do return
	if !l.attempt_ok && !strings.equal_fold(utils.short_string_text(&l.attempt_key), want) {
		run_ui_begin_fetch(menu, want)
	}
}

// The page's leaderboard section: the current mode's top ten, with REFRESH and its
// loading and error states.
run_board_panel :: proc(menu: ^Menu) {
	k := &menu.kit
	l := &run_ui
	ui.gap(k, 8)
	ui.section(k, "GLOBAL LEADERBOARD · CURRENT PODIUM POINTS")
	if l.loading {
		run_board_note(menu, "Loading the Run leaderboard from the Soldat Reloaded website...", ui.MUTED)
		return
	}
	if l.error.length > 0 {
		run_board_note(menu, utils.short_string_text(&l.error), ui.WARN)
	}
	if l.error.length > 0 && len(l.entries) == 0 {
		r := ui.row(k, 30, false)
		if r.shown {
			bw := max(ui.button_w(k, "REFRESH"), 96)
			if ui.button_at(k, r.x + 4, r.y + 4, bw, ui.CTRL_H, "REFRESH", true, false) {
				run_ui_invalidate()
			}
		}
		return
	}
	if len(l.entries) == 0 {
		run_board_note(menu, "No ranked times yet. Join an official run server while signed in; the first three runners on each map take the medals.", ui.MUTED)
		return
	}
	run_board_row(menu, "#", "PLAYER", "G", "S", "B", "PTS", ui.MUTED)
	for entry, i in l.entries {
		run_board_entry(menu, entry, i + 1)
	}
	note := fmt.tprintf("%d active map%s · up to 10 players shown. Full per-map boards are on the website's Run page.",
		l.maps, "" if l.maps == 1 else "s")
	run_board_note(menu, note, ui.MUTED)
	r := ui.row(k, 30, false)
	if r.shown {
		bw := max(ui.button_w(k, "REFRESH"), 96)
		if ui.button_at(k, r.x + 4, r.y + 4, bw, ui.CTRL_H, "REFRESH", false, false) do run_ui_invalidate()
	}
}

@(private = "file")
run_board_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	k := &menu.kit
	h := site_text_height(k, ui.TINY, text, k.w - 8)
	if h <= 0 do return
	r := ui.row(k, h + 3, false)
	if r.shown do site_draw_text(k, ui.TINY, text, r.x + 4, r.y + 1, r.w - 8, color)
}

@(private = "file")
run_board_row :: proc(menu: ^Menu, rank, player, gold, silver, bronze, points: string, color: rl.Color) {
	k := &menu.kit
	r := ui.row(k, 18, false)
	if !r.shown do return
	cy := r.y + r.h / 2
	ui.text_mid(k, ui.TINY, rank, r.x + 12, cy, color)
	ui.text_fit(k, ui.TINY, player, r.x + 30, cy, r.w * 0.46, color)
	ui.text_mid(k, ui.TINY, gold, r.x + r.w * 0.70, cy, color)
	ui.text_mid(k, ui.TINY, silver, r.x + r.w * 0.79, cy, color)
	ui.text_mid(k, ui.TINY, bronze, r.x + r.w * 0.88, cy, color)
	ui.text_mid(k, ui.TINY, points, r.x + r.w - 16, cy, color)
}

@(private = "file")
run_board_entry :: proc(menu: ^Menu, entry: Run_Entry, place: int) {
	k := &menu.kit
	r := ui.row(k, 20, false)
	if !r.shown do return
	cy := r.y + r.h / 2
	color := ui.ACCENT if place == 1 else ui.TEXT
	ui.text_mid(k, ui.TINY, fmt.tprintf("%d", place), r.x + 12, cy, color)
	ui.text_fit(k, ui.TINY, entry.username, r.x + 30, cy, r.w * 0.46, color)
	if entry.private {
		ui.text_mid(k, ui.TINY, "-", r.x + r.w * 0.70, cy, ui.MUTED)
		ui.text_mid(k, ui.TINY, "-", r.x + r.w * 0.79, cy, ui.MUTED)
		ui.text_mid(k, ui.TINY, "-", r.x + r.w * 0.88, cy, ui.MUTED)
		ui.padlock(k.ui, r.x + r.w - 22, cy - 4.5, ui.FAINT)
		return
	}
	ui.text_mid(k, ui.TINY, fmt.tprintf("%d", entry.gold), r.x + r.w * 0.70, cy, rl.Color{255, 215, 0, 255})
	ui.text_mid(k, ui.TINY, fmt.tprintf("%d", entry.silver), r.x + r.w * 0.79, cy, rl.Color{192, 192, 192, 255})
	ui.text_mid(k, ui.TINY, fmt.tprintf("%d", entry.bronze), r.x + r.w * 0.88, cy, rl.Color{205, 127, 50, 255})
	ui.text_mid(k, ui.TINY, fmt.tprintf("%d", entry.points), r.x + r.w - 16, cy, ui.ACCENT)
}
