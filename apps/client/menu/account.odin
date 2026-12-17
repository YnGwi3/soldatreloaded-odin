package menu

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

import rl "vendor:raylib"

import "../../../core/http"
import network "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../online"
import "../ui"

// The Gather page: the optional account (sign in, create one, see your record), the
// website it signs in through, and the gather server the client joins. Passwords go
// straight to the platform over HTTPS and are never kept; the session token and username
// are kept in the client config so a restart is already signed in.
//
//   menu/account.odin   this: the page, the API requests, the profile kept for display

AGENT :: "soldat-reloaded-client"

Account_UI :: struct {
	arena:          virtual.Arena,
	username:       string, // the field, before signing in; then the signed-in name
	password:       string, // the field; emptied after a successful sign in
	status:         utils.Short_String(160),
	status_error:   bool,
	checked:        bool, // the stored token has been asked about once
	profile_loaded: bool,
	mmr:            i32,
	mmr_games:      i32,
	matches:        i32,
	wins:           i32,
	draws:          i32,
	losses:         i32,
	kd_ratio:       f64,
	win_rate:       f64,
	damage_ratio:   f64,
	caps_per_map:   f64,
	dm_rounds:      i32,
	dm_kills:       i32,
	dm_deaths:      i32,
	dm_kd:          f64,
}

Auth_Request :: struct {
	username: string `json:"username"`,
	password: string `json:"password"`,
}

Api_Account :: struct {
	id:        i64    `json:"id"`,
	username:  string `json:"username"`,
	mmr:       i32    `json:"mmr"`,
	mmr_games: i32    `json:"mmr_games"`,
}

Api_Stats :: struct {
	played:       i32 `json:"matches"`,
	match_wins:   i32 `json:"match_wins"`,
	match_draws:  i32 `json:"match_draws"`,
	match_losses: i32 `json:"match_losses"`,
	kd_ratio:     f64 `json:"kd_ratio"`,
	win_rate:     f64 `json:"win_rate"`,
	damage_ratio: f64 `json:"damage_ratio"`,
	caps_per_map: f64 `json:"caps_per_map"`,
}

Api_Deathmatch_Stats :: struct {
	rounds:   i32 `json:"rounds"`,
	kills:    i32 `json:"kills"`,
	deaths:   i32 `json:"deaths"`,
	kd_ratio: f64 `json:"kd_ratio"`,
}

Api_Error :: struct {
	error: string `json:"error"`,
}

Api_Auth :: struct {
	token:   string      `json:"token"`,
	account: Api_Account `json:"account"`,
}

Api_Profile :: struct {
	account:    Api_Account           `json:"account"`,
	stats:      Api_Stats             `json:"stats"`,
	deathmatch: Api_Deathmatch_Stats  `json:"deathmatch"`,
}

account_allocator :: proc(menu: ^Menu) -> mem.Allocator {
	return virtual.arena_allocator(&menu.account.arena)
}

account_init :: proc(account: ^Account_UI, config: ^res.Client_Config) {
	account^ = {}
	_ = virtual.arena_init_growing(&account.arena)
	if config.account.username != "" do account.username = strings.clone(config.account.username, account_allocator_from(account))
	// The stored token is asked about the first time the Gather page is shown.
	account.checked = config.account.token == ""
}

account_allocator_from :: proc(account: ^Account_UI) -> mem.Allocator {
	return virtual.arena_allocator(&account.arena)
}

account_destroy :: proc(account: ^Account_UI) {
	virtual.arena_destroy(&account.arena)
	account^ = {}
}

account_status :: proc(menu: ^Menu, text: string, is_error: bool) {
	utils.short_string_set(&menu.account.status, text)
	menu.account.status_error = is_error
}

account_signed_in :: proc(menu: ^Menu) -> bool {
	return menu.config.account.token != ""
}

@(private = "file")
account_platform_url :: proc(menu: ^Menu) -> string {
	return strings.trim_right(strings.trim_space(menu.config.network.platform), "/")
}

@(private = "file")
account_clear_session :: proc(menu: ^Menu) {
	menu.config.account.token = ""
	menu.account.profile_loaded = false
	menu.account.mmr, menu.account.mmr_games = 0, 0
	menu.account.matches, menu.account.wins, menu.account.draws, menu.account.losses = 0, 0, 0, 0
	menu.account.kd_ratio, menu.account.win_rate, menu.account.damage_ratio, menu.account.caps_per_map = 0, 0, 0, 0
	menu.account.dm_rounds, menu.account.dm_kills, menu.account.dm_deaths, menu.account.dm_kd = 0, 0, 0, 0
}

// The stored token, asked about once per menu: /api/me fills the record the page shows,
// and a 401 removes a token the server no longer accepts.
account_ensure_profile :: proc(menu: ^Menu) {
	a := &menu.account
	if a.checked do return
	a.checked = true
	if !account_signed_in(menu) do return
	account_fetch_profile(menu)
}

@(private = "file")
account_fetch_profile :: proc(menu: ^Menu) -> bool {
	if !account_signed_in(menu) do return false
	base := account_platform_url(menu)
	if base == "" {
		account_status(menu, "Set the account website first, on the Gather page.", true)
		return false
	}
	url := strings.concatenate({base, "/api/me"}, context.temp_allocator)
	body, status, ok := http.request_json("GET", url, "", menu.config.account.token, AGENT, context.temp_allocator)
	if !ok {
		if status == 401 {
			account_clear_session(menu)
			account_status(menu, "That session expired. Sign in again.", true)
		} else {
			account_status(menu, "The Soldat Reloaded website can't be reached right now.", true)
		}
		return false
	}
	profile: Api_Profile
	if err := json.unmarshal(body, &profile, allocator = context.temp_allocator); err != nil || profile.account.username == "" {
		account_status(menu, "The website sent a profile the client couldn't read.", true)
		return false
	}
	menu.account.mmr = profile.account.mmr
	menu.account.mmr_games = profile.account.mmr_games
	menu.account.matches = profile.stats.played
	menu.account.wins = profile.stats.match_wins
	menu.account.draws = profile.stats.match_draws
	menu.account.losses = profile.stats.match_losses
	menu.account.kd_ratio = profile.stats.kd_ratio
	menu.account.win_rate = profile.stats.win_rate
	menu.account.damage_ratio = profile.stats.damage_ratio
	menu.account.caps_per_map = profile.stats.caps_per_map
	menu.account.dm_rounds = profile.deathmatch.rounds
	menu.account.dm_kills = profile.deathmatch.kills
	menu.account.dm_deaths = profile.deathmatch.deaths
	menu.account.dm_kd = profile.deathmatch.kd_ratio
	menu.account.profile_loaded = true
	menu.config.account.username = strings.clone(profile.account.username, config_allocator(menu))
	menu.account.username = strings.clone(profile.account.username, account_allocator(menu))
	return true
}

@(private = "file")
account_auth :: proc(menu: ^Menu, register: bool) {
	a := &menu.account
	username := strings.trim_space(a.username)
	if username == "" || a.password == "" {
		account_status(menu, "Type your username and password first.", true)
		return
	}
	base := account_platform_url(menu)
	if base == "" {
		account_status(menu, "Set the account website first, on the Gather page.", true)
		return
	}
	request := Auth_Request{username = username, password = a.password}
	body, err := json.marshal(request, allocator = context.temp_allocator)
	if err != nil {
		account_status(menu, "The client couldn't build the sign-in request.", true)
		return
	}
	path := "/api/auth/register" if register else "/api/auth/login"
	url := strings.concatenate({base, path}, context.temp_allocator)
	reply, status, ok := http.request_json("POST", url, string(body), "", AGENT, context.temp_allocator)
	if ok {
		auth: Api_Auth
		if json.unmarshal(reply, &auth, allocator = context.temp_allocator) == nil && auth.token != "" {
			menu.config.account.token = strings.clone(auth.token, config_allocator(menu))
			menu.config.account.username = strings.clone(auth.account.username, config_allocator(menu))
			a.username = strings.clone(auth.account.username, account_allocator(menu))
			a.mmr = auth.account.mmr
			a.mmr_games = auth.account.mmr_games
			a.password = ""
			a.checked = true
			a.profile_loaded = false
			if account_fetch_profile(menu) {
				account_status(menu, "Signed in. Queue from the gather server when you are ready.", false)
			} else if account_signed_in(menu) {
				account_status(menu, "Signed in. Your record couldn't be loaded yet.", true)
			}
			return
		}
	}
	if status == 0 {
		account_status(menu, "The Soldat Reloaded website can't be reached. Check the website address below.", true)
		return
	}
	api_error: Api_Error
	if json.unmarshal(reply, &api_error, allocator = context.temp_allocator) == nil && api_error.error != "" {
		account_status(menu, api_error.error, true)
	} else if register && status == 409 {
		account_status(menu, "That username is taken.", true)
	} else if !register && status == 401 {
		account_status(menu, "Wrong username or password.", true)
	} else {
		account_status(menu, fmt.tprintf("The website answered %d. Try again.", status), true)
	}
}

account_sign_in :: proc(menu: ^Menu) {
	account_auth(menu, register = false)
}

account_register :: proc(menu: ^Menu) {
	account_auth(menu, register = true)
}

account_sign_out :: proc(menu: ^Menu) {
	if token := menu.config.account.token; token != "" {
		base := account_platform_url(menu)
		if base != "" {
			url := strings.concatenate({base, "/api/auth/logout"}, context.temp_allocator)
			http.request_json("POST", url, "", token, AGENT, context.temp_allocator)
		}
	}
	account_clear_session(menu)
	account_status(menu, "Signed out. You can still play public servers as a guest.", false)
}

account_refresh :: proc(menu: ^Menu) {
	menu.account.checked = true
	if account_fetch_profile(menu) do account_status(menu, "Profile refreshed.", false)
}

@(private = "file")
account_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	r := ui.row(&menu.kit, 22, false)
	if r.shown do ui.text_fit(&menu.kit, ui.BODY, text, r.x + 10, r.y + 11, r.w - 20, color)
}

@(private = "file")
account_small_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	r := ui.row(&menu.kit, 18, false)
	if r.shown do ui.text_fit(&menu.kit, ui.TINY, text, r.x + 10, r.y + 9, r.w - 20, color)
}

// The three gather buttons: FIND PUBLIC GATHER (or LEAVE QUEUE), PLAY WITH FRIENDS and
// CLAN GATHER, centred together. They keep their natural widths so no caption is cut or
// cramped at the narrowest page.
@(private = "file")
account_queue_buttons :: proc(menu: ^Menu, captions: [3]string, enabled, primary: [3]bool, actions: [3]network.Gather_Action) {
	k := &menu.kit
	gap := f32(6)
	widths: [3]f32
	total: f32
	for i in 0 ..< 3 {
		widths[i] = max(ui.button_w(k, captions[i]), 80)
		total += widths[i]
	}
	total += gap * 2
	if k.w - 16 < total {
		// Too narrow for all three side by side: stack them at full width instead of
		// letting a caption run out of the panel.
		for i in 0 ..< 3 {
			r := ui.row(k, ui.CTRL_H + 6, false)
			if !r.shown do continue
			if ui.button_at(k, r.x + 8, r.y + 3, r.w - 16, ui.CTRL_H, captions[i], primary[i], !enabled[i]) {
				if enabled[i] do online.line_gather_action(menu.line, actions[i])
			}
		}
		return
	}
	r := ui.row(k, ui.CTRL_H + 10, false)
	if !r.shown do return
	x := r.x + (r.w - total) / 2
	if x < r.x + 8 do x = r.x + 8
	for i in 0 ..< 3 {
		if ui.button_at(k, x, r.y + 5, widths[i], ui.CTRL_H, captions[i], primary[i], !enabled[i]) {
			if enabled[i] do online.line_gather_action(menu.line, actions[i])
		}
		x += widths[i] + gap
	}
}

// One fighter of the SSF3 picker on the Gather page: a card with the name, the special
// and its keys, its fighter colour at the left. True when clicked (or Enter on it).
@(private = "file")
account_ssf3_card :: proc(menu: ^Menu, x, y, w, h: f32, fighter: network.SSF3_Fighter, chosen, enabled: bool) -> (clicked: bool) {
	k := &menu.kit
	u := k.ui
	id := ui.nav_next(k)
	focused := ui.nav_focused(k, id, y, h)
	hot := enabled && ui.over(k, x, y, w, h)
	ui.focus_ring(k, focused, x, y, w, h, ui.RADIUS)
	fill, border := ui.CONTROL, ui.BORDER_HOT
	if chosen {
		fill, border = ui.ACCENT_SOFT, ui.ACCENT
	} else if hot {
		fill, border = ui.CONTROL_HOT, ui.BORDER_HOT
	}
	if !enabled do fill, border = ui.DISABLED, ui.DISABLED_EDGE
	ui.box(u, x, y, w, h, fill, border)
	info := online.ssf3_fighter_info(fighter)
	col := rl.Color(info.color)
	if !enabled && !chosen do col = {col.r, col.g, col.b, 120}
	ui.rrect(u, x + 7, y + 8, 3, h - 16, 1.5, col)
	tx, tw := x + 15, w - 23
	ui.write(u, ui.BOLD, ui.fit(k, ui.BOLD, info.name, tw), {tx, y + 5}, ui.TEXT if enabled || chosen else ui.FAINT)
	ui.write(u, ui.TINY, ui.fit(k, ui.TINY, info.special, tw), {tx, y + 20}, col)
	ui.write(u, ui.TINY, ui.fit(k, ui.TINY, online.ssf3_fighter_card_hint(fighter), tw), {tx, y + 32}, ui.MUTED if enabled || chosen else ui.FAINT)
	clicked = ui.take(k, id, x, y, w, h) || ui.take_enter(k, focused)
	return clicked && enabled
}

// SSF3 on the Gather page, above the waiting-room deathmatch: its live status, the four
// fighters with their specials, and JOIN SSF3 / JOIN CHALLENGER QUEUE / LEAVE SSF3.
@(private = "file")
account_ssf3_section :: proc(menu: ^Menu) {
	k := &menu.kit
	ui.section(k, "SSF3")
	live := online.line_live(menu.line)
	ssf3_known := live && menu.line.ssf3_known
	gather_known := live && menu.line.gather_known
	gather_idle := gather_known && menu.line.gather.phase == .Idle
	my_slot := u8(menu.line.slot)
	account_signed := account_signed_in(menu)
	server_signed := live && menu.line.hello.token.length > 0
	state := &menu.line.ssf3

	role: online.SSF3_Role = .None
	qidx := -1
	if ssf3_known do role, qidx = online.ssf3_role_of(state, my_slot)

	// What SSF3 is doing: the menu's readable status of the waiting room and the match.
	if !ssf3_known {
		switch {
		case !live && menu.line.state != .Off: account_note(menu, "Connecting to the gather server...", ui.MUTED)
		case !live: account_note(menu, "Connect to the gather server first: use FIND GATHER below.", ui.MUTED)
		case: account_note(menu, "Waiting for the SSF3 state...", ui.MUTED)
		}
	} else if state.active {
		account_note(menu, "SSF3 ACTIVE", ui.ACCENT)
		status := online.ssf3_status(state, menu.line.ssf3_frame_known, &menu.line.ssf3_frame)
		account_note(menu, status, ui.TEXT)
		account_note(menu, online.ssf3_queue_text(state), ui.ACCENT if state.queue_count > 0 else ui.MUTED)
		switch role {
		case .Champion:   account_note(menu, "You are the champion.", ui.ACCENT)
		case .Challenger: account_note(menu, "You are the challenger.", ui.ACCENT)
		case .Queued:     account_note(menu, fmt.tprintf("You are in the challenger queue (#%d).", qidx + 1), ui.ACCENT)
		case .None:
		}
	} else {
		account_note(menu, "1v1 in the waiting room: first in is champion; winner stays.", ui.TEXT)
		account_note(menu, "Joining leaves the deathmatch. Deathmatch closes while SSF3 runs.", ui.MUTED)
	}

	// The four fighters, with their specials and keys; the chosen one is highlighted.
	picker_enabled := !ssf3_known || online.ssf3_can_select(state, ssf3_known, my_slot)
	selected := online.ssf3_selected_fighter(state, ssf3_known, my_slot)
	cr := ui.row(k, 54, false)
	if cr.shown {
		gap := f32(8)
		cw := (cr.w - 20 - gap * 3) / 4
		for fighter in network.SSF3_Fighter {
			cx := cr.x + 10 + f32(int(fighter)) * (cw + gap)
			if account_ssf3_card(menu, cx, cr.y + 3, cw, 48, fighter, selected == fighter, picker_enabled) {
				online.ssf3_fighter_set(fighter)
				if role != .None && online.ssf3_can_select(state, ssf3_known, my_slot) {
					online.line_ssf3_action(menu.line, .Select_Fighter, fighter)
				}
			}
		}
	}
	sel_info := online.ssf3_fighter_info(selected)
	account_small_note(menu, fmt.tprintf("%s — %s: %s. Forward = toward the opponent.", sel_info.name, sel_info.special, sel_info.hint), ui.MUTED)
	account_small_note(menu, "Fight keys: A/D move · W jump · S crouch · J light · K heavy · L block.", ui.MUTED)
	if role != .None && !picker_enabled do account_small_note(menu, "Fighter locked during the fight.", ui.WARN)

	// JOIN SSF3 (or JOIN CHALLENGER QUEUE while a match runs) and LEAVE SSF3.
	join_caption := "JOIN CHALLENGER QUEUE" if ssf3_known && state.active else "JOIN SSF3"
	join_ok, join_note := online.ssf3_can_join(state, ssf3_known, my_slot, server_signed)
	join_enabled := live && ssf3_known && gather_known && gather_idle && join_ok
	leave_ok, _ := online.ssf3_can_leave(state, ssf3_known, my_slot)
	leave_enabled := live && ssf3_known && gather_known && gather_idle && leave_ok
	br := ui.row(k, ui.CTRL_H + 8, false)
	if br.shown {
		x := br.x + 10
		jw := max(ui.button_w(k, join_caption), 120)
		lw := max(ui.button_w(k, "LEAVE SSF3"), 104)
		if ui.button_at(k, x, br.y + 4, jw, ui.CTRL_H, join_caption, join_enabled && role == .None, !join_enabled) {
			if join_enabled && role == .None {
				online.ssf3_fighter_set(selected)
				online.line_ssf3_action(menu.line, .Join, selected)
			}
		}
		if ssf3_known && state.active {
			if ui.button_at(k, x + jw + 8, br.y + 4, lw, ui.CTRL_H, "LEAVE SSF3", leave_enabled && role != .None, !leave_enabled) {
				if leave_enabled && role != .None {
					online.line_ssf3_action(menu.line, .Leave, selected)
				}
			}
		}
	}
	note := ""
	switch {
	case !ssf3_known:
	case !live:
		note = "Connect to the gather server first: use FIND GATHER below."
	case !gather_known:
		note = "Waiting for the gather server's state..."
	case !gather_idle:
		note = "SSF3 opens while the gather is idle."
	case !account_signed:
		note = "Sign in on the Gather page to join SSF3."
	case !server_signed:
		note = "Reconnect to the gather server so it knows your account."
	case role == .None && !join_ok:
		note = join_note
	}
	if note != "" do account_small_note(menu, note, ui.WARN)
}

page_gather :: proc(menu: ^Menu) {
	k := &menu.kit
	a := &menu.account
	account_ensure_profile(menu)
	ui.section(k, "ACCOUNT")
	if !account_signed_in(menu) {
		ui.text_row(k, "Username", &a.username, 20, "Your gather name", account_allocator(menu))
		ui.text_row(k, "Password", &a.password, 72, "At least 8 characters", account_allocator(menu), secret = true)
		r := ui.row(k, ui.CTRL_H + 8, false)
		if r.shown {
			bw := (r.w - 28) / 2
			if ui.button_at(k, r.x, r.y + 4, bw, ui.CTRL_H, "SIGN IN", true, false) do account_sign_in(menu)
			if ui.button_at(k, r.x + bw + 8, r.y + 4, bw, ui.CTRL_H, "CREATE ACCOUNT", false, false) do account_register(menu)
		}
	} else {
		r := ui.row(k, 28, false)
		if r.shown do ui.text_fit(k, ui.BOLD, a.username, r.x + 10, r.y + 14, r.w - 20, ui.ACCENT)
		record := fmt.tprintf("%d MMR  ·  %d gathers  ·  %.1f%% win rate", a.mmr, a.matches, a.win_rate * 100)
		account_note(menu, record, ui.TEXT)
		ratios := fmt.tprintf("K/D %.2f  ·  damage ratio %.2f  ·  caps / map %.2f", a.kd_ratio, a.damage_ratio, a.caps_per_map)
		account_note(menu, ratios, ui.MUTED)
		record2 := fmt.tprintf("%dW · %dD · %dL in completed gathers", a.wins, a.draws, a.losses)
		account_note(menu, record2, ui.MUTED)
		if a.dm_rounds > 0 {
			dm_record := fmt.tprintf("Deathmatch: %d rounds · %d kills · K/D %.2f", a.dm_rounds, a.dm_kills, a.dm_kd)
			account_note(menu, dm_record, ui.MUTED)
		} else {
			account_note(menu, "Deathmatch: no rounds yet — join the waiting room below.", ui.MUTED)
		}
		r2 := ui.row(k, ui.CTRL_H + 8, false)
		if r2.shown {
			bw := (r2.w - 28) / 2
			if ui.button_at(k, r2.x, r2.y + 4, bw, ui.CTRL_H, "SIGN OUT", false, false) do account_sign_out(menu)
			if ui.button_at(k, r2.x + bw + 8, r2.y + 4, bw, ui.CTRL_H, "REFRESH", false, false) do account_refresh(menu)
		}
	}
	if status := utils.short_string_text(&a.status); status != "" {
		account_note(menu, status, ui.WARN if a.status_error else ui.MUTED)
	}

	ui.section(k, "GATHER SERVER")
	ui.text_row(k, "Address", &menu.config.network.gather, 63, "soldat.c0ns.gripe:23074", config_allocator(menu))
	ui.text_row(k, "Account website", &menu.config.network.platform, 95, "https://soldat.c0ns.gripe", config_allocator(menu))
	account_note(menu, "Six signed-in players form a gather; Friends parties stay on one team.", ui.MUTED)
	account_note(menu, "The captain picks, the team votes on the map for one minute.", ui.MUTED)
	account_note(menu, "Three maps at most, 10 minutes and 10 captures each.", ui.MUTED)

	// The queue and parties, from the live line: the server's Gather_State says how the
	// queues stand, and Gather_Party says who is in this player's party, who may be
	// invited and whether an invitation has come. The three buttons are always here; the
	// notes under them say why one is unavailable.
	live := online.line_live(menu.line)
	known := live && menu.line.gather_known
	ui.section(k, "QUEUE")
	party_known := known && menu.line.gather_party_known
	pui: online.Gather_Party_UI
	captions: [3]string
	enabled: [3]bool
	primary: [3]bool
	actions: [3]network.Gather_Action
	if !known {
		switch {
		case !live && menu.line.state != .Off:
			account_note(menu, "Connecting to the gather server...", ui.MUTED)
		case !live:
			account_note(menu, "Connect to the gather server first: use FIND GATHER below.", ui.MUTED)
		case:
			account_note(menu, "Waiting for the gather server's state...", ui.MUTED)
		}
		captions = {"FIND PUBLIC GATHER", "PLAY WITH FRIENDS", "CLAN GATHER"}
	} else {
		pui = online.gather_party_ui(&menu.line.gather, &menu.line.gather_party, party_known, u8(menu.line.slot), account_signed_in(menu))
		account_note(menu, pui.public_status, ui.ACCENT if pui.public_queued || pui.clan_queued else ui.TEXT)
		if pui.clan_note != "" {
			account_note(menu, pui.clan_note, ui.ACCENT if pui.clan_queued else ui.WARN)
		}
		if pui.actions_note != "" do account_note(menu, pui.actions_note, ui.WARN)

		// An invitation, before the three buttons: it is this player's to accept or
		// decline while it lasts.
		if pui.has_invite {
			account_note(menu, pui.invite_title, ui.ACCENT)
			if pui.accept_note != "" do account_small_note(menu, pui.accept_note, ui.WARN)
			ir := ui.row(k, ui.CTRL_H + 8, false)
			if ir.shown {
				aw := max(ui.button_w(k, "ACCEPT"), 104)
				dw := max(ui.button_w(k, "DECLINE"), 104)
				if ui.button_at(k, ir.x + 10, ir.y + 4, aw, ui.CTRL_H, "ACCEPT", true, !pui.accept_enabled) {
					if pui.accept_enabled do online.line_gather_action(menu.line, .Party_Accept, target = pui.invite.leader_slot)
				}
				if ui.button_at(k, ir.x + 10 + aw + 8, ir.y + 4, dw, ui.CTRL_H, "DECLINE", false, false) {
					online.line_gather_action(menu.line, .Party_Decline)
				}
			}
		}

		captions[0] = "LEAVE QUEUE" if pui.queue_leave else "FIND PUBLIC GATHER"
		captions[1] = "PLAY WITH FRIENDS"
		captions[2] = "CLAN GATHER"
		enabled = {pui.queue_enabled, pui.friends_enabled, pui.clan_enabled}
		primary = {pui.queue_enabled && !pui.queue_leave, pui.friends_enabled, pui.clan_enabled}
		actions = {.Leave_Queue if pui.queue_leave else .Join_Queue, .Start_Friend_Party, .Join_Clan_Queue}
	}
	account_queue_buttons(menu, captions, enabled, primary, actions)
	if known && pui.actions_open {
		if pui.queue_note != "" do account_small_note(menu, pui.queue_note, ui.WARN)
		if pui.friends_note != "" do account_small_note(menu, pui.friends_note, ui.WARN)
		if pui.clan_action_note != "" do account_small_note(menu, pui.clan_action_note, ui.WARN)
	}

	if known && pui.in_party {
		kind_name := "FRIENDS PARTY" if pui.kind == .Friends else "CLAN PARTY"
		ui.section(k, fmt.tprintf("%s · %d/%d", kind_name, pui.member_count, network.GATHER_PARTY_MAX))
		account_small_note(menu, fmt.tprintf("Leader: %s", pui.leader_name), ui.MUTED)
		my_slot := u8(menu.line.slot)
		for i in 0 ..< pui.member_count {
			member := &menu.line.gather_party.members[i]
			r := ui.row(k, 22, false)
			if !r.shown do continue
			name := utils.short_string_text(&member.name)
			is_me := member.slot == my_slot
			label := fmt.tprintf("%s (you)", name) if is_me else name
			ui.text_fit(k, ui.BODY, label, r.x + 12, r.y + r.h / 2, r.w - 120, ui.ACCENT if is_me else ui.TEXT)
			role := "LEADER" if member.slot == pui.leader_slot || member.leader else "MEMBER"
			rw := ui.width_of(k.ui, ui.TINY, role)
			ui.text_mid(k, ui.TINY, role, r.x + r.w - 10 - rw, r.y + r.h / 2, ui.ACCENT if role == "LEADER" else ui.MUTED)
		}
		account_note(menu, pui.queued_note, ui.ACCENT if pui.queued else ui.MUTED)

		if pui.show_candidates {
			account_small_note(menu, pui.candidates_title, ui.MUTED)
			for i in 0 ..< int(menu.line.gather_party.candidate_count) {
				candidate := &menu.line.gather_party.candidates[i]
				r := ui.row(k, 26, false)
				if !r.shown do continue
				bw := max(ui.button_w(k, "INVITE"), 76)
				ui.text_fit(k, ui.BODY, utils.short_string_text(&candidate.name), r.x + 12, r.y + r.h / 2, r.w - bw - 32, ui.TEXT)
				if ui.button_at(k, r.x + r.w - 10 - bw, r.y + 2, bw, ui.CTRL_H, "INVITE", false, false) {
					online.line_gather_action(menu.line, .Party_Invite, target = candidate.slot)
				}
			}
		} else if pui.candidate_note != "" {
			account_small_note(menu, pui.candidate_note, ui.MUTED)
		}

		lr := ui.row(k, ui.CTRL_H + 8, false)
		if lr.shown {
			bw := max(ui.button_w(k, "LEAVE PARTY"), 124)
			if ui.button_at(k, lr.x + 10, lr.y + 4, bw, ui.CTRL_H, "LEAVE PARTY", false, !pui.leave_party_enabled) {
				if pui.leave_party_enabled do online.line_gather_action(menu.line, .Party_Leave)
			}
			if pui.leave_party_note != "" {
				ui.text_fit(k, ui.TINY, pui.leave_party_note, lr.x + 10 + bw + 10, lr.y + lr.h / 2, lr.w - bw - 32, ui.MUTED)
			}
		}
	}

	account_note(menu, "PLAY WITH FRIENDS: max 3 players; your party stays on one team.", ui.MUTED)
	account_note(menu, "CLAN GATHER: 3 clan members vs another clan's 3.", ui.MUTED)
	account_note(menu, "Friends chat: /f <message>   ·   Clan chat: /c <message>", ui.MUTED)
	account_note(menu, "Profile, clan and friends are managed on the website: soldat.c0ns.gripe/social", ui.MUTED)

	// The waiting-room deathmatch: its toggle, and how it stands, from the live line.
	// It can only be toggled once the gather server is connected and has said its state.
	account_ssf3_section(menu)

	ui.section(k, "DEATHMATCH")
	dm_state := &menu.line.gather
	ssf3_running := known && menu.line.ssf3_known && menu.line.ssf3.active
	dm_open := known && dm_state.phase == .Idle && !ssf3_running // the waiting room runs while the gather is idle, not while SSF3 does
	dm_joined := dm_open && dm_state.dm_joined
	switch {
	case !live && menu.line.state != .Off:
		account_note(menu, "Connecting to the gather server...", ui.MUTED)
	case !live:
		account_note(menu, "Connect to the gather server first: use FIND GATHER below.", ui.MUTED)
	case !known:
		account_note(menu, "Waiting for the gather server's state...", ui.MUTED)
	case ssf3_running:
		account_note(menu, "SSF3 ACTIVE — the deathmatch is closed while the fight is on.", ui.WARN)
	case !dm_open:
		account_note(menu, "A gather is under way. The deathmatch opens while the gather is idle.", ui.MUTED)
	case:
		map_name := utils.short_string_text(&dm_state.dm_map)
		if strings.has_prefix(map_name, "ctf_") do map_name = map_name[4:]
		count := int(dm_state.dm_count)
		status: string
		if map_name != "" {
			status = fmt.tprintf("Deathmatch: %d player%s · %s", count, "" if count == 1 else "s", map_name)
		} else {
			status = fmt.tprintf("Deathmatch: %d player%s", count, "" if count == 1 else "s")
		}
		account_note(menu, status, ui.ACCENT if dm_joined else ui.TEXT)
		if dm_joined {
			account_note(menu, "You are in. Close this menu to play; your gather queue place is kept.", ui.MUTED)
		} else {
			account_note(menu, "Five minutes, free-for-all. Your gather queue place is kept; a gather forming ends it.", ui.MUTED)
		}
	}
	dm_row := ui.row(k, ui.CTRL_H + 8, false)
	if dm_row.shown {
		caption := "LEAVE DEATHMATCH" if dm_joined else "JOIN DEATHMATCH"
		bw := max(ui.button_w(k, caption), 160)
		if ui.button_at(k, dm_row.x + 10, dm_row.y + 4, bw, ui.CTRL_H, caption, !dm_joined, !dm_open) {
			if dm_joined {
				online.line_gather_action(menu.line, .Leave_Deathmatch)
			} else {
				online.line_gather_action(menu.line, .Join_Deathmatch)
			}
		}
	}

	signed_in := account_signed_in(menu)
	joining := menu.line.state != .Off
	pressed, bx := big_button(menu, k.x + k.w, "CANCEL" if joining else "FIND GATHER", true, !signed_in && !joining)
	if pressed {
		if joining {
			menu.request = Disconnect{}
		} else if signed_in {
			menu.request = Connect{strings.clone(strings.trim_space(menu.config.network.gather), account_allocator(menu))}
		}
	}
	tw := bx - k.x - 16
	switch {
	case joining:
		footer_text(menu, k.x, tw, line_status(menu), ui.MUTED)
	case !signed_in:
		footer_text(menu, k.x, tw, "Sign in or create an account to queue. Guests can still join public servers.", ui.MUTED)
	case:
		footer_text(menu, k.x, tw, "Signed in. The queue opens as soon as the previous gather finishes.", ui.MUTED)
	}
}
