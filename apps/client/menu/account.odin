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
account_queue_mode_text :: proc(state: ^network.Msg_Gather_State) -> string {
	switch state.queue_kind {
	case .Open:
		return "Open queue"
	case .Clan:
		clan := utils.short_string_text(&state.queue_clan)
		return fmt.tprintf("Clan queue · %s", clan) if clan != "" else "Clan queue"
	case .Friends:
		host := utils.short_string_text(&state.queue_host)
		return fmt.tprintf("Friend queue · host %s", host) if host != "" else "Friend queue"
	}
	return "Open queue"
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
	account_note(menu, "Queue alone; the first six signed-in players form the gather.", ui.MUTED)
	account_note(menu, "The captain picks, the team votes on the map for one minute.", ui.MUTED)
	account_note(menu, "Three maps at most, 10 minutes and 10 captures each.", ui.MUTED)

	// The queue: its mode, count and whether this player may join, from the live line.
	// Empty, every kind the player qualifies for can be started; with someone waiting, the
	// queue has its own kind. The social commands and where to manage them are named here.
	live := online.line_live(menu.line)
	known := live && menu.line.gather_known
	ui.section(k, "QUEUE")
	q := &menu.line.gather
	opt_count := 0
	opt_captions: [3]string
	opt_actions: [3]network.Gather_Action
	opt_primary: [3]bool
	opt_enabled := false
	if !known {
		switch {
		case !live && menu.line.state != .Off:
			account_note(menu, "Connecting to the gather server...", ui.MUTED)
		case !live:
			account_note(menu, "Connect to the gather server first: use FIND GATHER below.", ui.MUTED)
		case:
			account_note(menu, "Waiting for the gather server's state...", ui.MUTED)
		}
		account_note(menu, "Queue modes: Open (anyone), Clan (your clan) or Friends (your friends).", ui.MUTED)
		opt_captions[0] = "JOIN OPEN QUEUE"
		opt_actions[0] = .Join_Queue
		opt_primary[0] = true
		opt_count = 1
	} else {
		status: string
		switch {
		case q.queued:
			status = fmt.tprintf("You are queued. %d/6 players are waiting.", q.queue_count)
		case q.queue_count == 0:
			status = "Queue is empty. Start one of the queues below."
		case:
			status = fmt.tprintf("%d/6 players are waiting for a gather.", q.queue_count)
		}
		account_note(menu, status, ui.TEXT)
		mode := account_queue_mode_text(q)
		switch {
		case q.queued:
			account_note(menu, fmt.tprintf("Queue mode: %s", mode), ui.ACCENT)
		case q.queue_count == 0:
			if q.queue_eligible {
				account_note(menu, fmt.tprintf("Queue mode: %s · pick a kind to start", mode), ui.MUTED)
			} else {
				account_note(menu, fmt.tprintf("Queue mode: %s · not eligible", mode), ui.WARN)
			}
		case q.queue_eligible:
			account_note(menu, fmt.tprintf("Queue mode: %s · you can join", mode), ui.TEXT)
		case:
			account_note(menu, fmt.tprintf("Queue mode: %s · not eligible", mode), ui.WARN)
		}
		opt_enabled = q.queued || q.queue_eligible
		if q.queued {
			opt_captions[0] = "LEAVE QUEUE"
			opt_actions[0] = .Leave_Queue
			opt_primary[0] = false
			opt_count = 1
		} else if q.queue_count == 0 {
			opt_captions[opt_count] = "JOIN OPEN QUEUE"
			opt_actions[opt_count] = .Join_Queue
			opt_primary[opt_count] = true
			opt_count += 1
			if q.can_clan_queue {
				opt_captions[opt_count] = "JOIN CLAN QUEUE"
				opt_actions[opt_count] = .Join_Clan_Queue
				opt_primary[opt_count] = true
				opt_count += 1
			}
			if q.can_friend_queue {
				opt_captions[opt_count] = "JOIN FRIEND QUEUE"
				opt_actions[opt_count] = .Join_Friend_Queue
				opt_primary[opt_count] = true
				opt_count += 1
			}
		} else {
			if q.queue_eligible {
				switch q.queue_kind {
				case .Open:
					opt_captions[0] = "JOIN OPEN QUEUE"
					opt_actions[0] = .Join_Queue
				case .Clan:
					opt_captions[0] = "JOIN CLAN QUEUE"
					opt_actions[0] = .Join_Clan_Queue
				case .Friends:
					opt_captions[0] = "JOIN FRIEND QUEUE"
					opt_actions[0] = .Join_Friend_Queue
				}
				opt_primary[0] = true
			} else {
				switch q.queue_kind {
				case .Open:    opt_captions[0] = "QUEUE NOT OPEN TO YOU"
				case .Clan:    opt_captions[0] = "CLAN QUEUE ONLY"
				case .Friends: opt_captions[0] = "FRIEND QUEUE ONLY"
				}
				opt_actions[0] = .Join_Queue
			}
			opt_count = 1
		}
	}
	qrow := ui.row(k, ui.CTRL_H + 8, false)
	if qrow.shown {
		if opt_count == 1 {
			bw := max(ui.button_w(k, opt_captions[0]), 180)
			if ui.button_at(k, qrow.x + 10, qrow.y + 4, bw, ui.CTRL_H, opt_captions[0], opt_primary[0], !opt_enabled) {
				online.line_gather_action(menu.line, opt_actions[0])
			}
		} else {
			gap := f32(8)
			bw := (qrow.w - 20 - gap * f32(opt_count - 1)) / f32(opt_count)
			for i in 0 ..< opt_count {
				if ui.button_at(k, qrow.x + 10 + f32(i) * (bw + gap), qrow.y + 4, bw, ui.CTRL_H, opt_captions[i], opt_primary[i], !opt_enabled) {
					online.line_gather_action(menu.line, opt_actions[i])
				}
			}
		}
	}
	account_note(menu, "Friends chat: /f <message>   ·   Clan chat: /c <message>", ui.MUTED)
	account_note(menu, "Profile, clan and friends are managed on the website: soldat.c0ns.gripe/social", ui.MUTED)

	// The waiting-room deathmatch: its toggle, and how it stands, from the live line.
	// It can only be toggled once the gather server is connected and has said its state.
	ui.section(k, "DEATHMATCH")
	dm_state := &menu.line.gather
	dm_open := known && dm_state.phase == .Idle // the waiting room runs while the gather is idle
	dm_joined := dm_open && dm_state.dm_joined
	switch {
	case !live && menu.line.state != .Off:
		account_note(menu, "Connecting to the gather server...", ui.MUTED)
	case !live:
		account_note(menu, "Connect to the gather server first: use FIND GATHER below.", ui.MUTED)
	case !known:
		account_note(menu, "Waiting for the gather server's state...", ui.MUTED)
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
