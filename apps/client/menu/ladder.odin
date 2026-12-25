package menu

// The Leaderboards page: the website's gather, deathmatch and Super Soldat Mates
// ladders, and a player's full record, without leaving the game. It is one of the pages
// the menu shows over a game too (IN_GAME_PAGES).
//
// The data is read from the platform's API (GET /api/leaderboard, /api/deathmatch,
// /api/ssm and /api/players/{username}) on a thread of its own (menu/web_client.odin)
// when the page opens and when the tab, the sort, the search or REFRESH asks for
// something else; never every frame. A player row opens that player's profile.
//
//   menu/ladder.odin  this: the page, its fetches and what came back

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import rl "vendor:raylib"

import "../../../core/utils"
import "../ui"

LADDER_LIMIT :: 50
LADDER_USERNAME_MAX :: 20

Ladder_Tab :: enum {
	Gather,
	Deathmatch,
	Ssm,
	Player,
}

Ladder_Sort :: enum {
	MMR,
	Score,
	Honour,
}

@(rodata)
LADDER_TAB_NAMES := [4]string{"Gather", "Deathmatch", "Super Soldat Mates", "Player"}

@(rodata)
LADDER_SORT_NAMES := [3]string{"MMR", "Score", "Honour"}

// The sort's query value, and the end of its request key.
@(rodata)
LADDER_SORT_VALUES := [3]string{"mmr", "score", "honour"}

@(rodata)
LADDER_SORT_NOTES := [3]string{
	"Ordered by MMR: the highest gather rating first. Click a player to open their profile.",
	"Ordered by score: the 1-10 gather rating; players without a counted round last. Click a player to open their profile.",
	"Ordered by honour: honours received minus dishonours, highest first. Click a player to open their profile.",
}

// One row of the gather, deathmatch or Super Soldat Mates ladder.
Ladder_Entry :: struct {
	username:       string,
	is_private:     bool,
	mmr:            int,
	// Gather: the account's full record, and its rating.
	matches:        int,
	wins:           int, // gather wins
	draws:          int,
	losses:         int,
	score:          f64,
	rating_rounds:  int,
	rating_profile: string,
	honour:         int,
	// Deathmatch and Super Soldat Mates: the free-for-all career.
	round_wins:     int,
	rounds:         int,
	kills:          int,
	deaths:         int,
	kd_ratio:       f64,
	win_rate:       f64,
}

// A player's full record, as /api/players/{username} gives it.
Ladder_Profile :: struct {
	is_private:         bool,
	username:           string,
	mmr:                int,
	mmr_games:          int,
	honour:             int,
	dishonour:          int,
	honour_score:       int,
	// Gather career.
	matches:            int,
	match_wins:         int,
	match_draws:        int,
	match_losses:       int,
	maps_played:        int,
	map_wins:           int,
	map_draws:          int,
	map_losses:         int,
	kills:              int,
	deaths:             int,
	assists:            int,
	kd_ratio:           f64,
	win_rate:           f64,
	damage_ratio:       f64,
	caps_per_map:       f64,
	accuracy:           f64,
	rating_score:       f64,
	rating_damage:      f64,
	rating_objective:   f64,
	rating_rounds:      int,
	rating_profile:     string,
	rating_mvps:        int,
	rating_provisional: bool,
	// Waiting-room deathmatch.
	dm_rounds:          int,
	dm_kills:           int,
	dm_deaths:          int,
	dm_wins:            int,
	dm_kd:              f64,
	dm_win_rate:        f64,
	dm_mmr:             int,
	// Super Soldat Mates.
	ssm_rounds:         int,
	ssm_kills:          int,
	ssm_deaths:         int,
	ssm_wins:           int,
	ssm_kd:             f64,
	ssm_win_rate:       f64,
	ssm_mmr:            int,
}

Ladder_UI :: struct {
	arena:         virtual.Arena,
	tab:           Ladder_Tab,
	sort:          Ladder_Sort,
	entries:       []Ladder_Entry, // the current tab's ladder
	profile:       Ladder_Profile, // the Player tab's record
	entries_key:   utils.Short_String(64), // what `entries` (or `profile`) belongs to
	attempt_key:   utils.Short_String(64), // what the last finished fetch was for
	attempt_ok:    bool, // and whether it succeeded
	loading:       bool,
	error:         utils.Short_String(240),
	fetch:         Site_Fetch,
	fetch_key:     utils.Short_String(64),
	seq:           u64, // bumped when what is wanted changes: older replies are dropped
	fetch_seq:     u64,
	was_open:      bool, // the page was open last frame
	player_query:  utils.Short_String(32), // what is typed in the Player tab's field
	player_target: utils.Short_String(32), // the username whose record is asked for
}

// The menu's state: one ladder at a time, from the main menu or the in-game settings.
@(private = "file")
ladder_ui: Ladder_UI

// ---------------------------------------------------------------------------------
// Life

ladder_init :: proc(menu: ^Menu) {
	l := &ladder_ui
	l^ = {}
	_ = virtual.arena_init_growing(&l.arena)
	l.tab = .Gather
	l.sort = .MMR
	// The Player tab starts on the signed-in name, when there is one.
	ladder_prefill_player(menu)
}

ladder_destroy :: proc(menu: ^Menu) {
	l := &ladder_ui
	site_fetch_cancel(&l.fetch)
	virtual.arena_destroy(&l.arena)
	l^ = {}
}

// The Player tab's field and target, filled with the signed-in username when they are
// empty and there is one.
@(private = "file")
ladder_prefill_player :: proc(menu: ^Menu) {
	l := &ladder_ui
	name := menu.config.account.username
	if name == "" do return
	if utils.short_string_text(&l.player_query) == "" do utils.short_string_set(&l.player_query, name)
	if utils.short_string_text(&l.player_target) == "" do utils.short_string_set(&l.player_target, name)
}

// What the page wants now: the request key (in the temp allocator) for the current tab,
// sort and search. False for the Player tab before a search has a name.
@(private = "file")
ladder_want :: proc(menu: ^Menu) -> (key: string, wanted: bool) {
	l := &ladder_ui
	switch l.tab {
	case .Gather:
		return fmt.tprintf("gather:%s", LADDER_SORT_VALUES[int(l.sort)]), true
	case .Deathmatch:
		return "deathmatch", true
	case .Ssm:
		return "ssm", true
	case .Player:
		target := strings.trim_space(utils.short_string_text(&l.player_target))
		if target == "" do return "", false
		return strings.concatenate({"player:", target}, context.temp_allocator), true
	}
	return "", false
}

// What the page wants changed: the next frame asks for it (the old reply, if one is on
// its way, is dropped when it arrives).
@(private = "file")
ladder_invalidate :: proc(menu: ^Menu) {
	l := &ladder_ui
	l.attempt_key = {}
	l.attempt_ok = false
	l.error = {}
	l.seq += 1
}

// Asks for the current tab's data again, from REFRESH or an error's button.
@(private = "file")
ladder_refresh :: proc(menu: ^Menu) {
	l := &ladder_ui
	if l.tab == .Player && strings.trim_space(utils.short_string_text(&l.player_target)) == "" {
		// No search yet: REFRESH takes what is typed in the field, if anything.
		if typed := strings.trim_space(utils.short_string_text(&l.player_query)); typed != "" {
			utils.short_string_set(&l.player_target, typed)
		}
	}
	ladder_invalidate(menu)
}

// Starts the request for `key`. The URL and the kind follow the key.
@(private = "file")
ladder_begin_fetch :: proc(menu: ^Menu, key: string) {
	l := &ladder_ui
	l.error = {}
	utils.short_string_set(&l.fetch_key, key)
	base := site_platform_url(menu)
	if base == "" {
		utils.short_string_set(&l.attempt_key, key)
		l.attempt_ok = false
		utils.short_string_set(&l.error, "Set the account website first, on the Gather page.")
		return
	}
	url: string
	switch {
	case strings.has_prefix(key, "player:"):
		name := key[len("player:"):]
		url = strings.concatenate({base, "/api/players/", site_path_escape(name)}, context.temp_allocator)
	case key == "deathmatch":
		url = strings.concatenate({base, "/api/deathmatch"}, context.temp_allocator)
	case key == "ssm":
		url = strings.concatenate({base, "/api/ssm"}, context.temp_allocator)
	case:
		sort := key[len("gather:"):]
		url = fmt.tprintf("%s/api/leaderboard?sort=%s&limit=%d", base, sort, LADDER_LIMIT)
	}
	if !site_fetch_start(&l.fetch, "GET", url, menu.config.account.token) {
		utils.short_string_set(&l.attempt_key, key)
		l.attempt_ok = false
		utils.short_string_set(&l.error, "The Soldat Reloaded website can't be reached right now.")
		return
	}
	l.fetch_seq = l.seq
	l.loading = true
}

// A failed fetch, with its key and the message the page shows.
@(private = "file")
ladder_fail :: proc(menu: ^Menu, key, message: string) -> bool {
	l := &ladder_ui
	utils.short_string_set(&l.attempt_key, key)
	l.attempt_ok = false
	utils.short_string_set(&l.error, message)
	return false
}

// Takes a reply into the arena. False, with `error` set, when it can't be read.
@(private = "file")
ladder_apply_reply :: proc(menu: ^Menu, key: string, reply: []u8) -> bool {
	l := &ladder_ui
	switch {
	case strings.has_prefix(key, "player:"):
		wire: Site_Profile_Reply
		if json.unmarshal(reply, &wire, allocator = context.temp_allocator) != nil || wire.account.username == "" {
			return ladder_fail(menu, key, "The website sent a profile the client couldn't read.")
		}
		virtual.arena_free_all(&l.arena)
		alloc := virtual.arena_allocator(&l.arena)
		l.profile = Ladder_Profile {
			is_private         = wire.is_private,
			username           = strings.clone(wire.account.username, alloc),
			mmr                = wire.account.mmr,
			mmr_games          = wire.account.mmr_games,
			honour             = wire.account.honour,
			dishonour          = wire.account.dishonour,
			honour_score       = wire.account.honour_score,
			matches            = wire.stats.matches,
			match_wins         = wire.stats.match_wins,
			match_draws        = wire.stats.match_draws,
			match_losses       = wire.stats.match_losses,
			maps_played        = wire.stats.maps_played,
			map_wins           = wire.stats.map_wins,
			map_draws          = wire.stats.map_draws,
			map_losses         = wire.stats.map_losses,
			kills              = wire.stats.kills,
			deaths             = wire.stats.deaths,
			assists            = wire.stats.assists,
			kd_ratio           = wire.stats.kd_ratio,
			win_rate           = wire.stats.win_rate,
			damage_ratio       = wire.stats.damage_ratio,
			caps_per_map       = wire.stats.caps_per_map,
			accuracy           = wire.stats.accuracy,
			rating_score       = wire.stats.rating.score,
			rating_damage      = wire.stats.rating.damage_lane,
			rating_objective   = wire.stats.rating.objective_lane,
			rating_rounds      = wire.stats.rating.rounds,
			rating_profile     = strings.clone(wire.stats.rating.profile, alloc),
			rating_mvps        = wire.stats.rating.mvps,
			rating_provisional = wire.stats.rating.provisional,
			dm_rounds          = wire.deathmatch.rounds,
			dm_kills           = wire.deathmatch.kills,
			dm_deaths          = wire.deathmatch.deaths,
			dm_wins            = wire.deathmatch.wins,
			dm_kd              = wire.deathmatch.kd_ratio,
			dm_win_rate        = wire.deathmatch.win_rate,
			dm_mmr             = wire.deathmatch.mmr,
			ssm_rounds         = wire.ssm.rounds,
			ssm_kills          = wire.ssm.kills,
			ssm_deaths         = wire.ssm.deaths,
			ssm_wins           = wire.ssm.wins,
			ssm_kd             = wire.ssm.kd_ratio,
			ssm_win_rate       = wire.ssm.win_rate,
			ssm_mmr            = wire.ssm.mmr,
		}
		l.entries = nil

	case strings.has_prefix(key, "gather:"):
		wire: Site_Ladder_Reply
		if json.unmarshal(reply, &wire, allocator = context.temp_allocator) != nil {
			return ladder_fail(menu, key, "The website sent a leaderboard the client couldn't read.")
		}
		virtual.arena_free_all(&l.arena)
		alloc := virtual.arena_allocator(&l.arena)
		entries := make([]Ladder_Entry, len(wire.players), alloc)
		for e, i in wire.players {
			entries[i] = Ladder_Entry {
				username       = strings.clone(e.account.username, alloc),
				is_private     = e.is_private,
				mmr            = e.account.mmr,
				matches        = e.stats.matches,
				wins           = e.stats.match_wins,
				draws          = e.stats.match_draws,
				losses         = e.stats.match_losses,
				score          = e.stats.rating.score,
				rating_rounds  = e.stats.rating.rounds,
				rating_profile = strings.clone(e.stats.rating.profile, alloc),
				honour         = e.account.honour_score,
			}
		}
		l.entries = entries
		l.profile = {}

	case:
		// "deathmatch" or "ssm": the same shape, ranked like the website ranks them.
		wire: Site_List_Reply
		if json.unmarshal(reply, &wire, allocator = context.temp_allocator) != nil {
			return ladder_fail(menu, key, "The website sent a leaderboard the client couldn't read.")
		}
		virtual.arena_free_all(&l.arena)
		alloc := virtual.arena_allocator(&l.arena)
		entries := make([]Ladder_Entry, len(wire.entries), alloc)
		for e, i in wire.entries {
			entries[i] = Ladder_Entry {
				username   = strings.clone(e.account.username, alloc),
				is_private = e.is_private,
				mmr        = e.mmr,
				round_wins = e.wins,
				rounds     = e.rounds,
				kills      = e.kills,
				deaths     = e.deaths,
				kd_ratio   = e.kd_ratio,
				win_rate   = e.win_rate,
			}
		}
		l.entries = entries
		l.profile = {}
	}

	utils.short_string_set(&l.entries_key, key)
	utils.short_string_set(&l.attempt_key, key)
	l.attempt_ok = true
	l.error = {}
	return true
}

// Each frame, before the menu draws: the answer when it has come, and the next request
// when what the page wants has no answer yet. Fetching is only started for a want that
// has none: not per frame.
ladder_update :: proc(menu: ^Menu) {
	l := &ladder_ui
	on_page := menu.page == .Ladder

	if on_page && !l.was_open {
		// Opening the page: the tab it opens on is read afresh.
		l.attempt_key = {}
		l.attempt_ok = false
		l.entries_key = {}
		l.error = {}
		l.seq += 1
		if l.tab == .Player do ladder_prefill_player(menu)
	}
	l.was_open = on_page

	if reply, status, ok, done := site_fetch_poll(&l.fetch); done {
		l.loading = false
		if l.fetch_seq == l.seq {
			// The key was copied in the temp allocator when the request began; the fetch
			// kept its own copy, so this one is still good until the frame ends.
			key := strings.clone(utils.short_string_text(&l.fetch_key), context.temp_allocator)
			if ok {
				ladder_apply_reply(menu, key, reply)
			} else {
				utils.short_string_set(&l.attempt_key, key)
				l.attempt_ok = false
				if status == 404 && strings.has_prefix(key, "player:") {
					utils.short_string_set(&l.error, fmt.tprintf("No player named %s.", key[len("player:"):]))
				} else {
					utils.short_string_set(&l.error, site_error_text(reply, status))
				}
			}
		}
		if reply != nil do delete(reply)
	}

	if !on_page do return
	key, wanted := ladder_want(menu)
	if !wanted || l.loading do return
	if !strings.equal_fold(utils.short_string_text(&l.attempt_key), key) do ladder_begin_fetch(menu, key)
}

// ---------------------------------------------------------------------------------
// The page

Ladder_State :: enum {
	Ready, // `entries` (or `profile`) is for what is wanted
	Loading,
	Failed,
	Prompt, // the Player tab has no name to search for yet
}

@(private = "file")
ladder_view_state :: proc(menu: ^Menu, key: string, wanted, have: bool) -> Ladder_State {
	l := &ladder_ui
	if !wanted do return .Prompt
	if have do return .Ready
	if !l.loading && strings.equal_fold(utils.short_string_text(&l.attempt_key), key) && !l.attempt_ok do return .Failed
	return .Loading
}

// A note of its own, wrapped: an error, a loading line, an empty state.
@(private = "file")
ladder_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	k := &menu.kit
	width := k.w - 8
	h := site_text_height(k, ui.BODY, text, width)
	if h <= 0 do return
	r := ui.row(k, h + 4, false)
	if r.shown do site_draw_text(k, ui.BODY, text, r.x + 4, r.y + 2, r.w - 8, color)
}

@(private = "file")
ladder_tiny_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	k := &menu.kit
	width := k.w - 8
	h := site_text_height(k, ui.TINY, text, width)
	if h <= 0 do return
	r := ui.row(k, h + 2, false)
	if r.shown do site_draw_text(k, ui.TINY, text, r.x + 4, r.y + 1, r.w - 8, color)
}

// What a ladder tab shows when it has no data yet: the error and a retry, or loading.
// True when the data is there to draw (a failed refresh keeps the old data, and says so).
@(private = "file")
ladder_ready :: proc(menu: ^Menu, key: string, wanted, have: bool) -> bool {
	l := &ladder_ui
	switch ladder_view_state(menu, key, wanted, have) {
	case .Ready:
		if l.error.length > 0 do ladder_note(menu, utils.short_string_text(&l.error), ui.WARN)
		return true
	case .Loading:
		ladder_note(menu, "Loading from the Soldat Reloaded website...", ui.MUTED)
	case .Failed:
		msg := utils.short_string_text(&l.error)
		if msg == "" do msg = "The Soldat Reloaded website can't be reached right now."
		ladder_note(menu, msg, ui.WARN)
		if !strings.has_prefix(key, "player:") {
			ladder_tiny_note(menu, "Check the account website on the Gather page, then refresh.", ui.MUTED)
		}
		r := ui.row(&menu.kit, ui.CTRL_H + 10, false)
		if r.shown {
			bw := max(ui.button_w(&menu.kit, "REFRESH"), 96)
			if ui.button_at(&menu.kit, r.x + 8, r.y + 5, bw, ui.CTRL_H, "REFRESH", true, false) {
				ladder_refresh(menu)
				return false
			}
			gw := max(ui.button_w(&menu.kit, "GO TO GATHER"), 140)
			if ui.button_at(&menu.kit, r.x + 8 + bw + 8, r.y + 5, gw, ui.CTRL_H, "GO TO GATHER", false, false) {
				go_page(menu, .Gather)
				return false
			}
		}
	case .Prompt:
		ladder_note(menu, "Type a username and press SEARCH to see that player's record.", ui.MUTED)
	}
	return false
}

// A right-aligned cell of a table, its right edge at `right_x`, centred on `cy`.
@(private = "file")
ladder_cell :: proc(k: ^ui.Kit, style: ui.Style, text: string, right_x, cy: f32, color: rl.Color) {
	w := ui.width_of(k.ui, style, text)
	ui.text_mid(k, style, text, right_x - w, cy, color)
}

@(private = "file")
ladder_lock_cell :: proc(k: ^ui.Kit, right_x, cy: f32) {
	ui.padlock(k.ui, right_x - 7, cy - 4.5, ui.FAINT)
}

// ---------------------------------------------------------------------------------
// Gather: the sort buttons, the table, and a row opening the player's profile

// Where the columns of a gather row sit: rank and player at the left, the numbers
// right-aligned from the row's right edge.
Gather_Cols :: struct {
	rank_x, player_x, player_w: f32,
	mmr_r, score_r, honour_r, wdl_r: f32,
}

@(private = "file")
gather_cols :: proc(r: ui.Row) -> Gather_Cols {
	c: Gather_Cols
	c.wdl_r = r.x + r.w - 10
	c.honour_r = c.wdl_r - 66
	c.score_r = c.honour_r - 56
	c.mmr_r = c.score_r - 48
	c.rank_x = r.x + 10
	c.player_x = c.rank_x + 26
	c.player_w = (c.mmr_r - 46) - c.player_x
	return c
}

@(private = "file")
ladder_page_gather :: proc(menu: ^Menu, key: string, wanted, have: bool) {
	k, l := &menu.kit, &ladder_ui

	// The sort buttons, left; REFRESH, right.
	ctrl := ui.row(k, ui.CTRL_H + 12, false)
	if ctrl.shown {
		x := ctrl.x + 4
		for name, i in LADDER_SORT_NAMES {
			w := max(ui.width_of(k.ui, ui.BUTTON, name) + 30, 68)
			if ui.button_at(k, x, ctrl.y + 6, w, ui.CTRL_H, name, int(l.sort) == i, false) {
				if l.sort != Ladder_Sort(i) {
					l.sort = Ladder_Sort(i)
					ladder_invalidate(menu)
					ui.kit_reset_page(k)
					return
				}
			}
			x += w + 6
		}
		bw := max(ui.button_w(k, "REFRESH"), 88)
		if ui.button_at(k, ctrl.x + ctrl.w - bw, ctrl.y + 6, bw, ui.CTRL_H, "REFRESH", false, false) {
			ladder_refresh(menu)
			return
		}
	}
	ladder_tiny_note(menu, LADDER_SORT_NOTES[int(l.sort)], ui.MUTED)

	if !ladder_ready(menu, key, wanted, have) do return

	if len(l.entries) == 0 {
		ladder_note(menu, "No rated gathers yet. Once six players finish a gather, the ladder fills in automatically.", ui.MUTED)
		return
	}

	head := ui.row(k, 22, false)
	if head.shown {
		c := gather_cols(head)
		cy := head.y + head.h / 2
		ui.text_mid(k, ui.TINY, "#", c.rank_x, cy, ui.MUTED)
		ui.text_mid(k, ui.TINY, "PLAYER", c.player_x, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "MMR", c.mmr_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "SCORE", c.score_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "HONOUR", c.honour_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "W-D-L", c.wdl_r, cy, ui.MUTED)
	}

	for &e, i in l.entries {
		r := ui.row(k, 24, true)
		open := ui.take_enter(k, r.focused)
		if !r.shown do continue
		c := gather_cols(r)
		cy := r.y + r.h / 2
		ui.text_mid(k, ui.TINY, fmt.tprintf("%d", i + 1), c.rank_x, cy, ui.MUTED)
		ui.text_fit(k, ui.BODY, e.username, c.player_x, cy, c.player_w, ui.TEXT)
		ladder_cell(k, ui.BODY, fmt.tprintf("%d", e.mmr), c.mmr_r, cy, ui.TEXT)
		if e.is_private {
			ladder_lock_cell(k, c.score_r, cy)
			ladder_lock_cell(k, c.wdl_r, cy)
		} else if e.rating_rounds > 0 {
			ladder_cell(k, ui.BODY, fmt.tprintf("%.1f", e.score), c.score_r, cy, ui.TEXT)
		} else {
			ladder_cell(k, ui.BODY, "-", c.score_r, cy, ui.FAINT)
		}
		ladder_cell(k, ui.BODY, fmt.tprintf("%d", e.honour), c.honour_r, cy, ui.TEXT)
		if !e.is_private do ladder_cell(k, ui.BODY, fmt.tprintf("%d-%d-%d", e.wins, e.draws, e.losses), c.wdl_r, cy, ui.MUTED)
		if ui.take(k, r.id, r.x, r.y, r.w, r.h) do open = true
		if open {
			ladder_open_player(menu, e.username)
			return
		}
	}
}

// ---------------------------------------------------------------------------------
// Deathmatch and Super Soldat Mates: the same shape, ranked like the website

List_Cols :: struct {
	rank_x, player_x, player_w: f32,
	mmr_r, wins_r, rounds_r, kills_r, kd_r: f32,
}

@(private = "file")
list_cols :: proc(r: ui.Row) -> List_Cols {
	c: List_Cols
	c.kd_r = r.x + r.w - 10
	c.kills_r = c.kd_r - 44
	c.rounds_r = c.kills_r - 46
	c.wins_r = c.rounds_r - 48
	c.mmr_r = c.wins_r - 42
	c.rank_x = r.x + 10
	c.player_x = c.rank_x + 26
	c.player_w = (c.mmr_r - 44) - c.player_x
	return c
}

@(private = "file")
ladder_page_list :: proc(menu: ^Menu, key: string, wanted, have: bool, tab: Ladder_Tab) {
	k, l := &menu.kit, &ladder_ui

	ctrl := ui.row(k, ui.CTRL_H + 12, false)
	if ctrl.shown {
		bw := max(ui.button_w(k, "REFRESH"), 88)
		if ui.button_at(k, ctrl.x + ctrl.w - bw, ctrl.y + 6, bw, ui.CTRL_H, "REFRESH", false, false) {
			ladder_refresh(menu)
			return
		}
	}
	if tab == .Deathmatch {
		ladder_tiny_note(menu, "Top 50 deathmatch players, ranked by rounds won. Click a player to open their profile.", ui.MUTED)
	} else {
		ladder_tiny_note(menu, "Top 50 Super Soldat Mates players, ranked by rounds won. Click a player to open their profile.", ui.MUTED)
	}

	if !ladder_ready(menu, key, wanted, have) do return

	if len(l.entries) == 0 {
		if tab == .Deathmatch {
			ladder_note(menu, "No deathmatch rounds yet. When the waiting room runs a deathmatch before a gather, its scores appear here.", ui.MUTED)
		} else {
			ladder_note(menu, "No Super Soldat Mates matches yet. When the waiting room runs a Super Soldat Mates match, its scores appear here.", ui.MUTED)
		}
		return
	}

	head := ui.row(k, 22, false)
	if head.shown {
		c := list_cols(head)
		cy := head.y + head.h / 2
		ui.text_mid(k, ui.TINY, "#", c.rank_x, cy, ui.MUTED)
		ui.text_mid(k, ui.TINY, "PLAYER", c.player_x, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "MMR", c.mmr_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "WINS", c.wins_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "ROUNDS", c.rounds_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "KILLS", c.kills_r, cy, ui.MUTED)
		ladder_cell(k, ui.TINY, "K/D", c.kd_r, cy, ui.MUTED)
	}

	for &e, i in l.entries {
		r := ui.row(k, 24, true)
		open := ui.take_enter(k, r.focused)
		if !r.shown do continue
		c := list_cols(r)
		cy := r.y + r.h / 2
		ui.text_mid(k, ui.TINY, fmt.tprintf("%d", i + 1), c.rank_x, cy, ui.MUTED)
		ui.text_fit(k, ui.BODY, e.username, c.player_x, cy, c.player_w, ui.TEXT)
		ladder_cell(k, ui.BODY, fmt.tprintf("%d", e.mmr), c.mmr_r, cy, ui.TEXT)
		if e.is_private {
			ladder_lock_cell(k, c.wins_r, cy)
			ladder_lock_cell(k, c.rounds_r, cy)
			ladder_lock_cell(k, c.kills_r, cy)
			ladder_lock_cell(k, c.kd_r, cy)
		} else {
			ladder_cell(k, ui.BODY, fmt.tprintf("%d", e.round_wins), c.wins_r, cy, ui.TEXT)
			ladder_cell(k, ui.BODY, fmt.tprintf("%d", e.rounds), c.rounds_r, cy, ui.MUTED)
			ladder_cell(k, ui.BODY, fmt.tprintf("%d", e.kills), c.kills_r, cy, ui.TEXT)
			ladder_cell(k, ui.BODY, site_ratio_text(e.kd_ratio), c.kd_r, cy, ui.MUTED)
		}
		if ui.take(k, r.id, r.x, r.y, r.w, r.h) do open = true
		if open {
			ladder_open_player(menu, e.username)
			return
		}
	}
}

// Opens `username`'s record on the Player tab: the field and the search say the name.
@(private = "file")
ladder_open_player :: proc(menu: ^Menu, username: string) {
	l := &ladder_ui
	utils.short_string_set(&l.player_query, username)
	utils.short_string_set(&l.player_target, username)
	l.tab = .Player
	ladder_invalidate(menu)
	ui.kit_reset_page(&menu.kit)
}

// ---------------------------------------------------------------------------------
// Player: the search, and the record

@(private = "file")
ladder_search :: proc(menu: ^Menu) {
	l := &ladder_ui
	name := strings.trim_space(utils.short_string_text(&l.player_query))
	if name == "" {
		utils.short_string_set(&l.player_target, "")
		utils.short_string_set(&l.entries_key, "")
		ladder_invalidate(menu)
		return
	}
	utils.short_string_set(&l.player_query, name)
	utils.short_string_set(&l.player_target, name)
	ladder_invalidate(menu)
}

// One line of the record: the label on the left, the value beside it.
@(private = "file")
ladder_info :: proc(menu: ^Menu, label, value: string, value_color := ui.TEXT) {
	k := &menu.kit
	r := ui.row(k, 22, false)
	if !r.shown do return
	ui.text_fit(k, ui.TINY, label, r.x + 12, r.y + r.h / 2, 168, ui.MUTED)
	ui.text_fit(k, ui.BODY, value, r.x + 186, r.y + r.h / 2, r.w - 198, value_color)
}

@(private = "file")
ladder_profile_draw :: proc(menu: ^Menu) {
	k, p := &menu.kit, &ladder_ui.profile

	// The name, and the MMR.
	head := ui.row(k, 32, false)
	if head.shown {
		ui.text_mid(k, ui.BOLD, p.username, head.x + 4, head.y + head.h / 2, ui.TEXT)
		mmr := fmt.tprintf("MMR %d", p.mmr)
		mw := ui.width_of(k.ui, ui.BOLD, mmr)
		ui.text_mid(k, ui.BOLD, mmr, head.x + head.w - 4 - mw, head.y + head.h / 2, ui.ACCENT)
	}

	if p.is_private {
		ladder_note(menu, "This profile is private.", ui.MUTED)
		ui.gap(k, 6)
		return
	}

	ui.section(k, "GATHER")
	ladder_info(menu, "MMR", fmt.tprintf("%d", p.mmr))
	ladder_info(menu, "Rated MMR games", fmt.tprintf("%d", p.mmr_games))
	ladder_info(menu, "Gathers played", fmt.tprintf("%d", p.matches))
	ladder_info(menu, "Gather record (W-D-L)", fmt.tprintf("%d-%d-%d", p.match_wins, p.match_draws, p.match_losses))
	ladder_info(menu, "Maps played", fmt.tprintf("%d", p.maps_played))
	ladder_info(menu, "Map record (W-D-L)", fmt.tprintf("%d-%d-%d", p.map_wins, p.map_draws, p.map_losses))
	ladder_info(menu, "Kills / deaths / assists", fmt.tprintf("%d / %d / %d", p.kills, p.deaths, p.assists))
	ladder_info(menu, "K/D ratio", site_ratio_text(p.kd_ratio))
	ladder_info(menu, "Win rate", site_percent_text(p.win_rate))
	ladder_info(menu, "Damage ratio", site_ratio_text(p.damage_ratio))
	ladder_info(menu, "Caps per map", site_ratio_text(p.caps_per_map))
	ladder_info(menu, "Accuracy", site_percent_text(p.accuracy))
	if p.rating_rounds > 0 {
		score := fmt.tprintf("%.1f (%d round%s, %s)", p.rating_score, p.rating_rounds, "" if p.rating_rounds == 1 else "s", p.rating_profile) if p.rating_profile != "" else fmt.tprintf("%.1f (%d round%s)", p.rating_score, p.rating_rounds, "" if p.rating_rounds == 1 else "s")
		ladder_info(menu, "Score", score)
		ladder_info(menu, "Rating lanes (dmg/obj)", fmt.tprintf("%.1f / %.1f", p.rating_damage, p.rating_objective))
		if p.rating_mvps > 0 do ladder_info(menu, "Gather MVPs", fmt.tprintf("%d", p.rating_mvps))
	} else {
		ladder_info(menu, "Score", "No counted rounds yet", ui.MUTED)
	}

	ui.section(k, "HONOUR")
	ladder_info(menu, "Honour score", fmt.tprintf("%d", p.honour_score))
	ladder_info(menu, "Honours / dishonours", fmt.tprintf("%d / %d", p.honour, p.dishonour))

	ui.section(k, "DEATHMATCH")
	if p.dm_rounds > 0 {
		ladder_info(menu, "MMR", fmt.tprintf("%d", p.dm_mmr))
		ladder_info(menu, "Rounds played", fmt.tprintf("%d", p.dm_rounds))
		ladder_info(menu, "Rounds won", fmt.tprintf("%d", p.dm_wins))
		ladder_info(menu, "Kills / deaths", fmt.tprintf("%d / %d", p.dm_kills, p.dm_deaths))
		ladder_info(menu, "K/D ratio", site_ratio_text(p.dm_kd))
		ladder_info(menu, "Win rate", site_percent_text(p.dm_win_rate))
	} else {
		ladder_note(menu, "No deathmatch rounds yet.", ui.MUTED)
	}

	ui.section(k, "SUPER SOLDAT MATES")
	if p.ssm_rounds > 0 {
		ladder_info(menu, "MMR", fmt.tprintf("%d", p.ssm_mmr))
		ladder_info(menu, "Rounds played", fmt.tprintf("%d", p.ssm_rounds))
		ladder_info(menu, "Rounds won", fmt.tprintf("%d", p.ssm_wins))
		ladder_info(menu, "Kills / deaths", fmt.tprintf("%d / %d", p.ssm_kills, p.ssm_deaths))
		ladder_info(menu, "K/D ratio", site_ratio_text(p.ssm_kd))
		ladder_info(menu, "Win rate", site_percent_text(p.ssm_win_rate))
	} else {
		ladder_note(menu, "No Super Soldat Mates matches yet.", ui.MUTED)
	}
	ui.gap(k, 6)
}

@(private = "file")
ladder_page_player :: proc(menu: ^Menu, key: string, wanted, have: bool) {
	k, l := &menu.kit, &ladder_ui

	// The search row: the username, SEARCH and REFRESH.
	row := ui.row(k, ui.CTRL_H + 12, false)
	if row.shown {
		search_w := max(ui.button_w(k, "SEARCH"), 84)
		refresh_w := max(ui.button_w(k, "REFRESH"), 88)
		x, y := row.x + 10, row.y + 6
		field_w := row.w - 20 - search_w - 8 - refresh_w - 8
		id := ui.nav_next(k)
		focused := ui.nav_focused(k, id, y, ui.CTRL_H)
		typed, changed := ui.field_box(k, id, focused, x, y, field_w, &l.player_query, utils.short_string_text(&l.player_query), LADDER_USERNAME_MAX, "Username", false)
		if changed do utils.short_string_set(&l.player_query, typed)
		entered := ui.edit_entered(k, &l.player_query)
		searched := ui.button_at(k, x + field_w + 8, y, search_w, ui.CTRL_H, "SEARCH", true, false) || entered
		if ui.button_at(k, x + field_w + 8 + search_w + 8, y, refresh_w, ui.CTRL_H, "REFRESH", false, false) {
			ladder_refresh(menu)
			return
		}
		if searched {
			ladder_search(menu)
			return
		}
	}

	switch ladder_view_state(menu, key, wanted, have) {
	case .Ready:
		if l.error.length > 0 do ladder_note(menu, utils.short_string_text(&l.error), ui.WARN)
		ladder_profile_draw(menu)
	case .Prompt:
		ladder_note(menu, "Type a username and press SEARCH to see that player's record.", ui.MUTED)
	case .Loading:
		ladder_note(menu, fmt.tprintf("Loading %s's profile...", utils.short_string_text(&l.player_target)), ui.MUTED)
	case .Failed:
		msg := utils.short_string_text(&l.error)
		if msg == "" do msg = "The Soldat Reloaded website can't be reached right now."
		ladder_note(menu, msg, ui.WARN)
		ladder_tiny_note(menu, "Check the username and the account website on the Gather page, then search again.", ui.MUTED)
	}
}

page_ladder :: proc(menu: ^Menu) {
	k, l := &menu.kit, &ladder_ui
	if picked := Ladder_Tab(ui.tabs(k, LADDER_TAB_NAMES[:], int(l.tab))); picked != l.tab {
		l.tab = picked
		if l.tab == .Player do ladder_prefill_player(menu)
		ladder_invalidate(menu)
		ui.kit_reset_page(k)
		return
	}
	key, wanted := ladder_want(menu)
	have := wanted && strings.equal_fold(utils.short_string_text(&l.entries_key), key)
	switch l.tab {
	case .Gather:     ladder_page_gather(menu, key, wanted, have)
	case .Deathmatch: ladder_page_list(menu, key, wanted, have, .Deathmatch)
	case .Ssm:        ladder_page_list(menu, key, wanted, have, .Ssm)
	case .Player:     ladder_page_player(menu, key, wanted, have)
	}
}
