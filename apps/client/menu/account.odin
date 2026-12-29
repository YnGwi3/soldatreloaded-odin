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
import "../queue"
import "../ui"

// The Gather page: the optional account (sign in, create one, see your record), the
// website it signs in through, and the gather server the client joins. Passwords go
// straight to the platform over HTTPS and are never kept; the session token and username
// are kept in the client config so a restart is already signed in.
//
//   menu/account.odin   this: the page, the API requests, the profile kept for display,
//                       the hub's public-queue connection and limbo popup state

AGENT :: "soldat-reloaded-client"

// The Gather page's invite subviews: the friend and clan party menus, opened by the
// queue buttons and closed by BACK.
Gather_Sub :: enum {
	None,
	Friends,
	Clan,
}

Account_UI :: struct {
	arena:          virtual.Arena,
	username:       string, // the field, before signing in; then the signed-in name
	password:       string, // the field; emptied after a successful sign in
	status:         utils.Short_String(160),
	status_error:   bool,
	checked:        bool, // the stored token has been asked about once
	profile_loaded: bool,
	auto_queue:     bool, // JOIN PUBLIC GATHER asked to join the public queue as soon as the line is live
	stay_in_hub:    bool, // the live line is the hub's gather queue: wait here, not in the match, until a mini-game or ACCEPT
	limbo_open:     bool, // the limbo popup (what to do while queued) is up in the hub
	limbo_was_active:    bool, // last pass was in limbo: the popup opens on entering it
	limbo_was_accepting: bool, // last pass was in the accept window
	line_note:      utils.Short_String(200), // the last warning or server line the gather server sent, for the Gather page
	line_note_bad:  bool,
	pool:           [3]utils.Short_String(64), // the gather servers to try, last used first
	pool_count:     int,
	pool_at:        int,
	protocol_mach:  bool, // the public queue's protocol choice: false NMS, true Mach (v0.14.0)
	subview:        Gather_Sub, // the friend/clan invite subview open on the Gather page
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
	account.protocol_mach = config.network.gather_protocol_mach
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
	menu.account.auto_queue = false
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

// The gather server address normalized to host:port, in the temp allocator.
@(private = "file")
account_gather_key :: proc(target: string) -> (key: string, ok: bool) {
	address, _, _ := online.target_split(target)
	if strings.trim_space(address) == "" do return "", false
	host, port := online.address_parse(address)
	if port == 0 do return "", false
	return fmt.tprintf("%s:%d", strings.to_lower(host, context.temp_allocator), port), true
}

// The server for the selected protocol, and for NMS an optional backup. The standalone
// gather servers own their queues; a reconnect returns to the same server by account.
@(private = "file")
account_pool_build :: proc(menu: ^Menu) {
	a := &menu.account
	a.pool_count, a.pool_at = 0, 0
	primary, primary_ok := account_gather_key(menu.config.network.gather_mach if a.protocol_mach else menu.config.network.gather)
	backup, backup_ok := account_gather_key(menu.config.network.gather_backup)
	candidates := [2]string{primary, backup}
	for target, i in candidates {
		if i == 0 && !primary_ok do continue
		if i == 1 && (a.protocol_mach || !backup_ok) do continue
		key := target
		if key == "" do continue
		duplicate := false
		for j in 0 ..< a.pool_count {
			if strings.equal_fold(utils.short_string_text(&a.pool[j]), key) do duplicate = true
		}
		if duplicate || a.pool_count >= len(a.pool) do continue
		utils.short_string_set(&a.pool[a.pool_count], key)
		a.pool_count += 1
	}
}

@(private = "file")
account_pool_connect :: proc(menu: ^Menu) {
	a := &menu.account
	if a.pool_count == 0 || a.pool_at < 0 || a.pool_at >= a.pool_count do return
	menu.request = Connect{
		address = strings.clone(utils.short_string_text(&a.pool[a.pool_at]), account_allocator(menu)),
		queue_only = true,
		protocol = network.Protocol.Mach if a.protocol_mach else .NMS,
	}
}

@(private = "file")
account_gather_last_set :: proc(menu: ^Menu, address: string) {
	key, ok := account_gather_key(address)
	if !ok do return
	if menu.config.network.gather_last == key do return
	res.client_config_set_gather_last(menu.config, key)
}

// JOIN PUBLIC GATHER's auto-queue: connect to a configured gather server, join its public queue
// when idle, and move to the other configured server when the first has a gather under
// way. A reconnected participant is left in that gather. Returns true while the menu
// should hold the player out of a match until the gather state decides.
account_auto_queue_tick :: proc(menu: ^Menu) {
	a := &menu.account
	if !a.auto_queue do return
	n := menu.line
	if a.pool_count == 0 do account_pool_build(menu)
	if a.pool_count == 0 {
		a.auto_queue = false
		account_status(menu, "Set a gather server address first.", true)
		return
	}
	if !online.line_live(n) {
		if n.state == .Off {
			if a.pool_at + 1 < a.pool_count {
				a.pool_at += 1
				account_pool_connect(menu)
			} else {
				a.auto_queue = false
				account_status(menu, "Could not connect to a gather server.", true)
			}
		}
		return
	}
	if !n.gather_known do return
	if n.gather.my_team != .None { // reconnected into the running gather
		a.auto_queue = false
		account_gather_last_set(menu, utils.short_string_text(&n.address))
		return
	}
	if n.gather.phase != .Idle {
		if a.pool_at + 1 < a.pool_count {
			a.pool_at += 1
			account_pool_connect(menu)
			return
		}
		// The protocol's server is playing a gather: wait for its queue to open.
		a.auto_queue = online.gather_auto_queue_step(n)
		return
	}
	account_gather_last_set(menu, utils.short_string_text(&n.address))
	a.auto_queue = online.gather_auto_queue_step(n)
}

// The lobby sent us to a gather match server: connect there instead of whatever else
// the menu was doing.
account_take_redirect :: proc(menu: ^Menu) -> (request: Request, redirected: bool) {
	if m, ok := online.line_take_redirect(menu.line); ok {
		// The redirect is the gather starting: reconnect and enter the match on the
		// worker, not the hub's idle queue.
		menu.account.stay_in_hub = false
		menu.account.auto_queue = false
		menu.account.limbo_open = false
		protocol := network.Protocol.Mach if menu.account.protocol_mach else .NMS
		return Connect{address = strings.clone(utils.short_string_text(&m.address), account_allocator(menu)), redirected = true, protocol = protocol}, true
	}
	return
}

// A request the menu asked of the client, as the hub's connection state sees it: a
// gather-queue Connect keeps the hub (the popup and the widget take it from there), while
// any other Connect or a Disconnect leaves the hub's queue behind.
account_request_take :: proc(menu: ^Menu, request: Request) {
	a := &menu.account
	switch r in request {
	case Connect:
		if !r.queue_only {
			a.stay_in_hub = false
			a.limbo_open = false
		}
	case Disconnect:
		a.stay_in_hub = false
		a.limbo_open = false
	case Play, Play_Demo, Render_Clip, Play_Ssm, Play_Run, Refresh, Use_Mod, Quit, Back, Enter_Match, Wait_Widget, Open_Limbo:
	}
}

// What the gather server last told the player while the hub is up: the server's warnings
// and its chat lines (the cooldown after a missed acceptance, "Gather ready!", a refusal
// of a queue action). The match's console drains the same line, so the hub drains it here;
// the Gather page shows the last one. In game the match keeps them.
account_line_tick :: proc(menu: ^Menu) {
	if menu.in_game do return
	a := &menu.account
	for {
		said, ok := online.line_take_said(menu.line)
		if !ok do break
		if said.kind != .Warning do continue
		utils.short_string_set(&a.line_note, utils.short_string_text(&said.text))
		a.line_note_bad = true
	}
	for {
		chat, ok := online.line_take_chat(menu.line)
		if !ok do break
		text := utils.short_string_text(&chat.text)
		if text == "" do continue
		utils.short_string_set(&a.line_note, text)
		a.line_note_bad = false
	}
}

// The limbo popup's own state, once a frame: it opens on entering the queue (or the accept
// window), closes when neither is on, and stays as the player left it (dismissed, or
// reopened from QUEUE OPTIONS) while the queue keeps filling.
account_limbo_tick :: proc(menu: ^Menu) {
	a := &menu.account
	active := online.line_gather_limbo(menu.line)
	accepting := online.line_gather_accepting(menu.line)
	if active && !a.limbo_was_active do a.limbo_open = true
	if accepting && !a.limbo_was_accepting do a.limbo_open = true
	if !active && !accepting {
		a.limbo_open = false
		a.limbo_was_active, a.limbo_was_accepting = false, false
	} else {
		a.limbo_was_active, a.limbo_was_accepting = active, accepting
	}
}

// Whether the hub should show the limbo popup now: it is open, a queue is in limbo or in
// its accept window, and the in-game settings aren't covering it.
account_limbo_visible :: proc(menu: ^Menu) -> bool {
	if menu.in_game do return false
	if !menu.account.limbo_open do return false
	return online.line_gather_limbo(menu.line) || online.line_gather_accepting(menu.line)
}

// The hub's limbo popup: its choices, drawn over the page. The menu blocks the page and
// the rail under it while it is up (menu_draw).
account_limbo_draw :: proc(menu: ^Menu, u: ^ui.Ui) {
	m := queue.limbo_model(menu.line, false, online.line_has_map(menu.line))
	l := queue.limbo_layout(&m, u.width)
	if u.clicked {
		c := queue.limbo_click(&m, &l, u.mouse)
		switch c.action {
		case .Wait_Widget:        menu.request = Wait_Widget{}
		case .Play_Mini_Game:     menu.request = Enter_Match{mini_game = c.game}
		case .Accept:             online.line_gather_action(menu.line, .Accept_Gather)
		case .Decline:            online.line_gather_action(menu.line, .Decline_Gather)
		case .Dismiss:            menu.account.limbo_open = false
		case .None:
		}
	}
	queue.limbo_draw(u, &m, &l, u.mouse)
}

// Whether the hub opens the match on its live line now: a direct join once its map is in
// hand, or the gather queue once the gather is starting (ACCEPT or a running gather). An
// ordinary idle queue waits in the hub for the limbo popup's choices.
account_take_match :: proc(menu: ^Menu) -> bool {
	n := menu.line
	if !online.line_live(n) || !online.line_has_map(n) do return false
	if menu.account.stay_in_hub do return online.line_gather_enter_now(n)
	return !account_pool_wait(menu)
}

// Whether the menu should wait before entering a match: a pool connect is deciding which
// gather server to use, or the server has a gather we are not part of.
account_pool_wait :: proc(menu: ^Menu) -> bool {
	if !menu.account.auto_queue do return false
	n := menu.line
	if !online.line_live(n) || !n.gather_known do return true
	if n.gather.my_team != .None do return false
	return n.gather.phase != .Idle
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

// ---------------------------------------------------------------------------------
// The Gather page: account, queue, friend/clan invite subviews and (in game) mini-games

Gather_Public_Kind :: enum {
	None,
	Connect, // JOIN PUBLIC GATHER on the main page, not connected: connect and auto-queue
	Cancel,  // connecting: give the connection up
	Join,    // connected: join the public queue
	Leave,   // connected and queued: leave the queue
}

Gather_Public_Button :: struct {
	caption: string,
	enabled: bool,
	primary: bool,
	kind:    Gather_Public_Kind,
	note:    string,
}

// The connection and queue state both Gather pages read.
account_gather_live :: proc(menu: ^Menu) -> (live, known, signed_in: bool, pui: online.Gather_Party_UI) {
	live = online.line_live(menu.line)
	known = live && menu.line.gather_known
	signed_in = account_signed_in(menu)
	if known do pui = online.gather_party_ui(&menu.line.gather, &menu.line.gather_party, menu.line.gather_party_known, u8(menu.line.slot), signed_in)
	return
}

// What the public-queue button says and does now: connect+auto-queue when off the server,
// CANCEL while connecting, LEAVE QUEUE when this player may unqueue, otherwise JOIN
// PUBLIC GATHER when the queue is open.
account_public_button :: proc(menu: ^Menu, in_game, live, known, signed_in: bool, pui: online.Gather_Party_UI) -> (b: Gather_Public_Button) {
	b.caption = "JOIN PUBLIC GATHER"
	if !live {
		if menu.line.state != .Off {
			b.caption, b.enabled, b.kind = "CANCEL", true, .Cancel
			return
		}
		if in_game {
			b.note = "Not connected to a gather server."
			return
		}
		if !signed_in {
			b.note = "Sign in or create an account to queue."
			return
		}
		b.enabled, b.primary, b.kind = true, true, .Connect
		return
	}
	if !known {
		b.note = "Waiting for the gather server's state..."
		return
	}
	if pui.queue_leave {
		b.caption, b.enabled, b.kind = "LEAVE QUEUE", true, .Leave
		return
	}
	if pui.queued {
		b.caption = "IN QUEUE"
		b.note = pui.queue_note if pui.queue_note != "" else "Only the party leader can unqueue."
		return
	}
	if pui.queue_enabled {
		b.enabled, b.primary, b.kind = true, true, .Join
		return
	}
	b.note = pui.queue_note if pui.queue_note != "" else pui.actions_note
	return
}

@(private = "file")
account_click_public :: proc(menu: ^Menu, b: Gather_Public_Button) {
	switch b.kind {
	case .Connect:
		account_pool_build(menu)
		if menu.account.pool_count == 0 {
			account_status(menu, "Set a gather server address first.", true)
			return
		}
		menu.account.auto_queue = true
		// The hub waits for the queue: the limbo popup (and the widget) are where the
		// player chooses a mini-game, not the match.
		menu.account.stay_in_hub = true
		menu.account.limbo_open = false
		menu.account.limbo_was_active = false
		menu.account.limbo_was_accepting = false
		utils.short_string_set(&menu.account.line_note, "")
		menu.account.line_note_bad = false
		menu.account.pool_at = 0
		account_pool_connect(menu)
	case .Cancel:
		menu.account.auto_queue = false
		menu.request = Disconnect{}
	case .Join:
		online.line_gather_action(menu.line, .Join_Queue)
	case .Leave:
		online.line_gather_action(menu.line, .Leave_Queue)
	case .None:
	}
}

// The two party buttons (JOIN FRIEND QUEUE and JOIN CLAN QUEUE), centred together when
// they fit and stacked otherwise; the public gather's button sits above them on its own.
@(private = "file")
account_party_buttons :: proc(menu: ^Menu, captions: [2]string, enabled, primary: [2]bool) -> (clicked: [2]bool) {
	k := &menu.kit
	gap := f32(6)
	widths: [2]f32
	total: f32
	for i in 0 ..< 2 {
		widths[i] = max(ui.button_w(k, captions[i]), 80)
		total += widths[i]
	}
	total += gap
	if k.w - 16 < total {
		for i in 0 ..< 2 {
			r := ui.row(k, ui.CTRL_H + 6, false)
			if !r.shown do continue
			if ui.button_at(k, r.x + 8, r.y + 3, r.w - 16, ui.CTRL_H, captions[i], primary[i], !enabled[i]) && enabled[i] {
				clicked[i] = true
			}
		}
		return
	}
	r := ui.row(k, ui.CTRL_H + 10, false)
	if !r.shown do return
	x := r.x + (r.w - total) / 2
	if x < r.x + 8 do x = r.x + 8
	for i in 0 ..< 2 {
		if ui.button_at(k, x, r.y + 5, widths[i], ui.CTRL_H, captions[i], primary[i], !enabled[i]) && enabled[i] {
			clicked[i] = true
		}
		x += widths[i] + gap
	}
	return
}

// An invitation to this player, wherever the Gather page or a subview shows it: the
// title, any reason it cannot be accepted yet, and ACCEPT / DECLINE.
@(private = "file")
account_invite_block :: proc(menu: ^Menu, pui: online.Gather_Party_UI) {
	k := &menu.kit
	if !pui.has_invite do return
	account_note(menu, pui.invite_title, ui.ACCENT)
	if pui.accept_note != "" do account_small_note(menu, pui.accept_note, ui.WARN)
	ir := ui.row(k, ui.CTRL_H + 8, false)
	if !ir.shown do return
	aw := max(ui.button_w(k, "ACCEPT"), 104)
	dw := max(ui.button_w(k, "DECLINE"), 104)
	if ui.button_at(k, ir.x + 10, ir.y + 4, aw, ui.CTRL_H, "ACCEPT", true, !pui.accept_enabled) && pui.accept_enabled {
		online.line_gather_action(menu.line, .Party_Accept, target = pui.invite.leader_slot)
	}
	if ui.button_at(k, ir.x + 10 + aw + 8, ir.y + 4, dw, ui.CTRL_H, "DECLINE", false, false) {
		online.line_gather_action(menu.line, .Party_Decline)
	}
}

// Opening a friend/clan invite subview; starting the party when this player is solo,
// connected and able (the subview shows why not otherwise).
@(private = "file")
account_open_sub :: proc(menu: ^Menu, sub: Gather_Sub, live, known: bool, pui: online.Gather_Party_UI) {
	menu.account.subview = sub
	if !live || !known || pui.in_party || pui.queued || !pui.actions_open do return
	if sub == .Friends {
		if pui.friends_enabled do online.line_gather_action(menu.line, .Start_Friend_Party)
	} else if sub == .Clan {
		if pui.clan_enabled do online.line_gather_action(menu.line, .Join_Clan_Queue)
	}
}

// The public gather block: one prominent action first (JOIN PUBLIC GATHER / LEAVE QUEUE
// / CANCEL / IN QUEUE), then the queue's state and the notes that explain it. Both
// Gather pages put this above the party controls.
@(private = "file")
account_public_block :: proc(menu: ^Menu, in_game, live, known, signed_in: bool, pui: online.Gather_Party_UI) {
	k := &menu.kit
	account_protocol_row(menu, live)
	public := account_public_button(menu, in_game, live, known, signed_in, pui)
	r := ui.row(k, ui.CTRL_H + 12, false)
	if r.shown {
		bw := max(ui.button_w(k, public.caption), 230)
		if bw > r.w - 16 do bw = r.w - 16
		if ui.button_at(k, r.x + (r.w - bw) / 2, r.y + 6, bw, ui.CTRL_H, public.caption, public.primary, !public.enabled) && public.enabled {
			account_click_public(menu, public)
		}
	}
	if public.note != "" do account_small_note(menu, public.note, ui.WARN)
	if live && known {
		party_view := pui
		line, kind := online.gather_public_queue_line(&menu.line.gather, &party_view)
		account_note(menu, line, ui.ACCENT if kind == .In else ui.TEXT if kind == .Waiting else ui.MUTED)
		if pui.actions_note != "" do account_small_note(menu, pui.actions_note, ui.WARN)
	} else if live {
		account_note(menu, "Waiting for the gather server's state...", ui.MUTED)
	} else if menu.line.state != .Off {
		account_note(menu, "Connecting to the gather server...", ui.MUTED)
	} else if in_game {
		if public.note == "" do account_note(menu, "Not connected to a gather server.", ui.MUTED)
	} else {
		account_note(menu, "JOIN PUBLIC GATHER connects and queues you. While it fills: a mini-game, the queue widget, or keep using the client.", ui.MUTED)
	}
	if menu.account.auto_queue do account_small_note(menu, "Joining the public gather queue...", ui.ACCENT)
	if known && pui.queued && !pui.in_party do account_small_note(menu, "You are in the public queue; choose a mini-game, wait in the widget, or stay here.", ui.ACCENT)
	if note := utils.short_string_text(&menu.account.line_note); note != "" && !in_game {
		account_small_note(menu, note, ui.WARN if menu.account.line_note_bad else ui.MUTED)
	}
	// While queued and in limbo (not in a mini-game), the widget and the limbo popup are
	// one click away here too, after NOT NOW has put the popup away.
	if live && known && online.line_gather_limbo(menu.line) {
		lr := ui.row(k, ui.CTRL_H + 12, false)
		if lr.shown {
			w1 := max(ui.button_w(k, "WAIT IN WIDGET"), 140)
			w2 := max(ui.button_w(k, "QUEUE OPTIONS"), 140)
			x := lr.x + 10
			if ui.button_at(k, x, lr.y + 6, w1, ui.CTRL_H, "WAIT IN WIDGET", false, false) {
				menu.request = Wait_Widget{}
			}
			x += w1 + 8
			if ui.button_at(k, x, lr.y + 6, w2, ui.CTRL_H, "QUEUE OPTIONS", false, false) {
				if in_game {
					menu.request = Open_Limbo{} // the settings close and the match shows the popup
				} else {
					menu.account.limbo_open = true
				}
			}
		}
		if in_game {
			account_small_note(menu, "QUEUE OPTIONS closes this page and shows the limbo popup (widget / deathmatch / Super Soldat Mates) again.", ui.MUTED)
		}
	}
	// A hub that stayed connected after leaving the queue can leave the server here.
	if live && !in_game && !pui.queued && !menu.account.auto_queue {
		dr := ui.row(k, ui.CTRL_H + 8, false)
		if dr.shown {
			bw := max(ui.button_w(k, "DISCONNECT"), 116)
			if ui.button_at(k, dr.x + 10, dr.y + 4, bw, ui.CTRL_H, "DISCONNECT", false, false) {
				menu.request = Disconnect{}
			}
		}
	}
}

// The protocol choice for the public gather queue: NMS (the current wire, the default)
// or Mach (v0.14.0's). Switching while connected leaves for the other protocol's server
// and joins its queue again.
@(private = "file")
account_protocol_row :: proc(menu: ^Menu, live: bool) {
	k := &menu.kit
	r := ui.row(k, ui.CTRL_H + 8, false)
	if !r.shown do return
	label_w: f32 = 92
	ui.text_fit(k, ui.TINY, "PROTOCOL", r.x + 10, r.y + r.h / 2, label_w, ui.MUTED)
	bw := max((r.w - label_w - 26) / 2, 60)
	x := r.x + 10 + label_w
	nms := !menu.account.protocol_mach
	if ui.button_at(k, x, r.y + 4, bw, ui.CTRL_H, "NMS", nms, false) {
		account_protocol_click(menu, false, live)
	}
	if ui.button_at(k, x + bw + 6, r.y + 4, bw, ui.CTRL_H, "MACH", !nms, false) {
		account_protocol_click(menu, true, live)
	}
	account_small_note(menu, "NMS is the current protocol; MACH is v0.14.0's.", ui.MUTED)
}

@(private = "file")
account_protocol_click :: proc(menu: ^Menu, mach: bool, live: bool) {
	a := &menu.account
	if a.protocol_mach == mach do return
	a.protocol_mach = mach
	menu.config.network.gather_protocol_mach = mach
	if !live && !a.auto_queue do return
	// Leave the old protocol's server and join the newly chosen one's queue.
	a.auto_queue = true
	a.stay_in_hub = true
	a.limbo_open = false
	a.limbo_was_active = false
	a.limbo_was_accepting = false
	a.pool_count, a.pool_at = 0, 0
	utils.short_string_set(&a.line_note, "")
	a.line_note_bad = false
	account_pool_build(menu)
	if a.pool_count == 0 {
		a.auto_queue = false
		account_status(menu, "Set a gather server address first.", true)
		return
	}
	account_pool_connect(menu)
}

// The friend and clan party block: any invitation, the two party buttons (which open
// their invite subviews) and the notes about the player's party/queue state.
@(private = "file")
account_party_block :: proc(menu: ^Menu, in_game, live, known: bool, pui: online.Gather_Party_UI) {
	_ = in_game
	if known && pui.has_invite do account_invite_block(menu, pui)

	captions := [2]string{"JOIN FRIEND QUEUE", "JOIN CLAN QUEUE"}
	enabled := [2]bool{true, true}
	primary := [2]bool{false, false}
	clicked := account_party_buttons(menu, captions, enabled, primary)
	if clicked[0] do account_open_sub(menu, .Friends, live, known, pui)
	if clicked[1] do account_open_sub(menu, .Clan, live, known, pui)

	if known {
		if pui.in_party && pui.queued_note != "" do account_small_note(menu, pui.queued_note, ui.ACCENT if pui.queued else ui.MUTED)
		if pui.in_party && pui.kind == .Friends && !pui.queued do account_small_note(menu, "Friends party open: JOIN FRIEND QUEUE invites friends and starts the queue.", ui.MUTED)
		if pui.in_party && pui.kind == .Clan && !pui.queued do account_small_note(menu, "Clan party open: JOIN CLAN QUEUE invites clanmates and enters the clan queue.", ui.MUTED)
	}
}

// The friend or clan invite subview: BACK, the invitation, the party's members and
// leader, the leader's queue action, INVITE candidates and LEAVE PARTY. Both Gather pages
// show the same subview.
@(private = "file")
account_invite_subview :: proc(menu: ^Menu, in_game: bool) {
	k := &menu.kit
	a := &menu.account
	friends := a.subview == .Friends
	live, known, _, pui := account_gather_live(menu)
	back := ui.row(k, ui.CTRL_H + 8, false)
	if back.shown {
		bw := max(ui.button_w(k, "BACK"), 78)
		if ui.button_at(k, back.x + 10, back.y + 4, bw, ui.CTRL_H, "BACK", false, false) {
			a.subview = .None
			return
		}
	}
	ui.section(k, "FRIEND QUEUE" if friends else "CLAN QUEUE")
	if friends {
		account_note(menu, "Friends party: up to 3 players (you + 2 friends).", ui.TEXT)
		account_note(menu, "The leader starts the public gather; the whole party joins on one team.", ui.MUTED)
	} else {
		account_note(menu, "Clan party: 3 clan members (you + 2 clanmates).", ui.TEXT)
		account_note(menu, "With 3 in the party, the leader enters the clan queue to fight another clan's 3.", ui.MUTED)
	}
	if !live {
		switch {
		case menu.line.state != .Off: account_note(menu, "Connecting to the gather server...", ui.MUTED)
		case in_game: account_note(menu, "Not connected to a gather server.", ui.MUTED)
		case: account_note(menu, "Connect first: JOIN PUBLIC GATHER on the Gather page.", ui.MUTED)
		}
		return
	}
	if !known {
		account_note(menu, "Waiting for the gather server's state...", ui.MUTED)
		return
	}
	if pui.has_invite do account_invite_block(menu, pui)
	if pui.clan_note != "" do account_small_note(menu, pui.clan_note, ui.MUTED)
	if pui.in_party && (pui.kind == .Friends if friends else pui.kind == .Clan) {
		kind_name := "FRIENDS PARTY" if friends else "CLAN PARTY"
		ui.section(k, fmt.tprintf("%s · %d/%d", kind_name, pui.member_count, network.GATHER_PARTY_MAX))
		account_small_note(menu, fmt.tprintf("Leader: %s", pui.leader_name), ui.MUTED)
		my_slot := u8(menu.line.slot)
		for i in 0 ..< pui.member_count {
			member := &menu.line.gather_party.members[i]
			row := ui.row(k, 22, false)
			if !row.shown do continue
			name := utils.short_string_text(&member.name)
			is_me := member.slot == my_slot
			label := fmt.tprintf("%s (you)", name) if is_me else name
			ui.text_fit(k, ui.BODY, label, row.x + 12, row.y + row.h / 2, row.w - 120, ui.ACCENT if is_me else ui.TEXT)
			role := "LEADER" if member.slot == pui.leader_slot || member.leader else "MEMBER"
			rw := ui.width_of(k.ui, ui.TINY, role)
			ui.text_mid(k, ui.TINY, role, row.x + row.w - 10 - rw, row.y + row.h / 2, ui.ACCENT if role == "LEADER" else ui.MUTED)
		}
		if pui.queued_note != "" do account_small_note(menu, pui.queued_note, ui.ACCENT if pui.queued else ui.MUTED)

		// The leader's queue action: the public queue for a Friends party, CLAN GATHER
		// for a clan party; LEAVE QUEUE once queued.
		if pui.is_leader || pui.queue_leave {
			caption, note: string
			enabled_bool, is_leave := false, pui.queue_leave
			if friends {
				caption = "LEAVE QUEUE" if pui.queue_leave else "JOIN PUBLIC GATHER"
				enabled_bool = pui.queue_enabled
				note = pui.queue_note
			} else {
				caption = "LEAVE QUEUE" if pui.queue_leave else "CLAN GATHER"
				enabled_bool = pui.queue_enabled if pui.queue_leave else pui.clan_enabled
				note = pui.queue_note if pui.queue_leave else pui.clan_action_note
			}
			qr := ui.row(k, ui.CTRL_H + 8, false)
			if qr.shown {
				bw := max(ui.button_w(k, caption), 140)
				if ui.button_at(k, qr.x + 10, qr.y + 4, bw, ui.CTRL_H, caption, enabled_bool && !is_leave, !enabled_bool) && enabled_bool {
					if is_leave {
						online.line_gather_action(menu.line, .Leave_Queue)
					} else if friends {
						online.line_gather_action(menu.line, .Join_Queue)
					} else {
						online.line_gather_action(menu.line, .Join_Clan_Queue)
					}
				}
			}
			if !enabled_bool && note != "" do account_small_note(menu, note, ui.WARN)
		}

		// Candidates: only the leader, while the party is not queued.
		if pui.show_candidates {
			account_small_note(menu, pui.candidates_title, ui.MUTED)
			for i in 0 ..< int(menu.line.gather_party.candidate_count) {
				candidate := &menu.line.gather_party.candidates[i]
				row := ui.row(k, 26, false)
				if !row.shown do continue
				bw := max(ui.button_w(k, "INVITE"), 76)
				ui.text_fit(k, ui.BODY, utils.short_string_text(&candidate.name), row.x + 12, row.y + row.h / 2, row.w - bw - 32, ui.TEXT)
				if ui.button_at(k, row.x + row.w - 10 - bw, row.y + 2, bw, ui.CTRL_H, "INVITE", false, false) {
					online.line_gather_action(menu.line, .Party_Invite, target = candidate.slot)
				}
			}
		} else if pui.candidate_note != "" {
			account_small_note(menu, pui.candidate_note, ui.MUTED)
		} else if !pui.is_leader && !pui.queued && pui.actions_open {
			account_small_note(menu, "Only the party leader can invite.", ui.MUTED)
		}

		lr := ui.row(k, ui.CTRL_H + 8, false)
		if lr.shown {
			bw := max(ui.button_w(k, "LEAVE PARTY"), 124)
			if ui.button_at(k, lr.x + 10, lr.y + 4, bw, ui.CTRL_H, "LEAVE PARTY", false, !pui.leave_party_enabled) && pui.leave_party_enabled {
				online.line_gather_action(menu.line, .Party_Leave)
			}
			if pui.leave_party_note != "" {
				ui.text_fit(k, ui.TINY, pui.leave_party_note, lr.x + 10 + bw + 10, lr.y + lr.h / 2, lr.w - bw - 32, ui.MUTED)
			}
		}
	} else if pui.in_party {
		if pui.kind == .Clan {
			account_note(menu, "You are in a Clan party. Leave it before starting a Friends party.", ui.WARN)
		} else {
			account_note(menu, "You are in a Friends party. Leave it before starting a clan party.", ui.WARN)
		}
		lr := ui.row(k, ui.CTRL_H + 8, false)
		if lr.shown {
			bw := max(ui.button_w(k, "LEAVE PARTY"), 124)
			if ui.button_at(k, lr.x + 10, lr.y + 4, bw, ui.CTRL_H, "LEAVE PARTY", false, !pui.leave_party_enabled) && pui.leave_party_enabled {
				online.line_gather_action(menu.line, .Party_Leave)
			}
			if pui.leave_party_note != "" {
				ui.text_fit(k, ui.TINY, pui.leave_party_note, lr.x + 10 + bw + 10, lr.y + lr.h / 2, lr.w - bw - 32, ui.MUTED)
			}
		}
	} else {
		if !pui.actions_open {
			if pui.actions_note != "" do account_small_note(menu, pui.actions_note, ui.WARN)
			return
		}
		caption := "START FRIEND PARTY" if friends else "CLAN GATHER"
		enabled_bool := pui.friends_enabled if friends else pui.clan_enabled
		note := pui.friends_note if friends else pui.clan_action_note
		r := ui.row(k, ui.CTRL_H + 8, false)
		if r.shown {
			bw := max(ui.button_w(k, caption), 140)
			if ui.button_at(k, r.x + 10, r.y + 4, bw, ui.CTRL_H, caption, enabled_bool, !enabled_bool) && enabled_bool {
				online.line_gather_action(menu.line, .Start_Friend_Party if friends else .Join_Clan_Queue)
			}
		}
		if !enabled_bool && note != "" do account_small_note(menu, note, ui.WARN)
		if pui.queued && pui.queued_note != "" do account_small_note(menu, pui.queued_note, ui.MUTED)
	}
}

// The in-game Gather tab's mini-game controls: JOIN/LEAVE DEATHMATCH, JOIN/LEAVE SSM
// and the custom SSM power loadout, always available while connected and the gather is
// idle. The same two power rows live in the SSM overlay during a match/waiting room.
@(private = "file")
account_minigame_block :: proc(menu: ^Menu) {
	k := &menu.kit
	ui.section(k, "MINI-GAMES")
	account_note(menu, "Deathmatch (2+ players) and the Super Soldat Mates (up to 6 players) are mini-games while the queue fills; they can run together.", ui.MUTED)
	account_note(menu, "A gather at 6 starts and ends them. Joining one leaves the other for you. The Super Soldat Mates is a free-for-all on six real Soldat maps, with weapon drops and kits.", ui.MUTED)
	live, known, signed_in, pui := account_gather_live(menu)
	_ = pui
	if !live || !known {
		if !live && menu.line.state != .Off {
			account_small_note(menu, "Connecting to the gather server...", ui.MUTED)
		} else if !live {
			account_small_note(menu, "Not connected to a gather server.", ui.MUTED)
		} else {
			account_small_note(menu, "Waiting for the gather server's state...", ui.MUTED)
		}
		return
	}
	state := &menu.line.gather
	ssm := &menu.line.ssm
	ssm_known := menu.line.ssm_known
	my_slot := u8(menu.line.slot)
	role: online.SSM_Role = .None
	if ssm_known do role, _ = online.ssm_role_of(ssm, my_slot)
	can_join, join_note := online.ssm_can_join(ssm, ssm_known, my_slot, signed_in)
	ssm_on := ssm_known && ssm.active
	gather_idle := state.phase == .Idle
	dm_open := gather_idle && role == .None
	dm_joined := state.dm_joined
	row := ui.row(k, ui.CTRL_H + 8, false)
	if row.shown {
		bw := (row.w - 28) / 2
		dm_caption := "LEAVE DEATHMATCH" if dm_joined else "JOIN DEATHMATCH"
		dm_enabled := dm_joined || dm_open
		if ui.button_at(k, row.x + 10, row.y + 4, bw, ui.CTRL_H, dm_caption, !dm_joined, !dm_enabled) && dm_enabled {
			online.line_gather_action(menu.line, .Leave_Deathmatch if dm_joined else .Join_Deathmatch)
		}
		if role != .None {
			if ui.button_at(k, row.x + 10 + bw + 8, row.y + 4, bw, ui.CTRL_H, "LEAVE SUPER SOLDAT MATES", false, false) {
				online.line_ssm_action(menu.line, .Leave)
			}
		} else {
			ssm_enabled := gather_idle && can_join
			if ui.button_at(k, row.x + 10 + bw + 8, row.y + 4, bw, ui.CTRL_H, "JOIN SUPER SOLDAT MATES", ssm_enabled, !ssm_enabled) && ssm_enabled {
				online.line_ssm_action(menu.line, .Join)
			}
		}
	}
	switch {
	case !gather_idle:
		account_small_note(menu, "A gather is under way; the mini-games open when it ends.", ui.MUTED)
	case dm_joined:
		if ssm_on {
			account_small_note(menu, "You are in the deathmatch; Super Soldat Mates is running too. Leave either mini-game independently.", ui.ACCENT)
		} else {
			account_small_note(menu, "You are in the deathmatch; leave it here or with Esc > Leave deathmatch.", ui.ACCENT)
		}
	case ssm_on && role == .None:
		account_small_note(menu, "Super Soldat Mates is running; the deathmatch opens independently while the gather is idle.", ui.MUTED)
	}
	if role != .None {
		account_small_note(menu, "You are in Super Soldat Mates; leave it here or with Esc > Leave Super Soldat Mates.", ui.ACCENT)
	} else if !ssm_known {
		account_small_note(menu, "Waiting for the Super Soldat Mates state...", ui.MUTED)
	} else if !can_join && join_note != "" && gather_idle {
		account_small_note(menu, join_note, ui.WARN)
	}
}

@(private = "file")
page_gather_ingame :: proc(menu: ^Menu) {
	k := &menu.kit
	a := &menu.account
	if a.subview != .None {
		account_invite_subview(menu, true)
		return
	}
	account_ensure_profile(menu)
	live, known, signed_in, pui := account_gather_live(menu)
	ui.section(k, "PUBLIC GATHER")
	account_public_block(menu, true, live, known, signed_in, pui)
	account_note(menu, "The public gather starts at 6 signed-in players; the queue is open while idle.", ui.MUTED)
	ui.section(k, "FRIEND & CLAN QUEUES")
	account_party_block(menu, true, live, known, pui)
	account_note(menu, "Friends: up to 3 (you + 2). Clan: your 3 vs another clan's 3.", ui.MUTED)
	account_minigame_block(menu)
	r := ui.row(k, ui.CTRL_H + 12, false)
	if r.shown {
		bw := max(ui.button_w(k, "RETURN TO GAME"), 150)
		if ui.button_at(k, r.x + 10, r.y + 6, bw, ui.CTRL_H, "RETURN TO GAME", false, false) {
			menu.request = Back{}
		}
	}
}

page_gather :: proc(menu: ^Menu) {
	k := &menu.kit
	a := &menu.account
	if menu.in_game {
		page_gather_ingame(menu)
		return
	}
	if a.subview != .None {
		account_invite_subview(menu, false)
		return
	}
	account_ensure_profile(menu)
	live, known, signed_in, pui := account_gather_live(menu)
	ui.section(k, "PUBLIC GATHER")
	account_public_block(menu, false, live, known, signed_in, pui)
	account_note(menu, "Six signed-in players form a public gather; parties stay on one team.", ui.MUTED)

	ui.section(k, "FRIEND & CLAN QUEUES")
	account_party_block(menu, false, live, known, pui)
	account_note(menu, "Friends: up to 3 players (you + 2). Clan: your clan's 3 vs another clan's 3.", ui.MUTED)
	account_note(menu, "While queued, choose the queue widget, the deathmatch (2+) or Super Soldat Mates (up to 6); at six, ACCEPT starts.", ui.MUTED)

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
			account_note(menu, "Deathmatch: no rounds yet · the mini-game is played in-game.", ui.MUTED)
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
	ui.text_row(k, "NMS address", &menu.config.network.gather, 63, "soldat.c0ns.gripe:23076", config_allocator(menu))
	ui.text_row(k, "Mach address", &menu.config.network.gather_mach, 63, "soldat.c0ns.gripe:23074", config_allocator(menu))
	ui.text_row(k, "NMS backup", &menu.config.network.gather_backup, 63, "empty for none", config_allocator(menu))
	ui.text_row(k, "Account website", &menu.config.network.platform, 95, "https://soldat.c0ns.gripe", config_allocator(menu))
	ui.section(k, "WAITING-ROOM SERVERS")
	ui.text_row(k, "Deathmatch", &menu.config.network.waiting_deathmatch, 63, "host:port", config_allocator(menu))
	ui.text_row(k, "Run", &menu.config.network.waiting_run, 63, "host:port", config_allocator(menu))
	ui.text_row(k, "Rope Run", &menu.config.network.waiting_rope, 63, "host:port", config_allocator(menu))
	account_note(menu, "Each team votes on its opening map for one minute; a tied series goes to an all-six map-3 vote.", ui.MUTED)
	account_note(menu, "Three maps at most, 10 minutes and 10 captures each.", ui.MUTED)
	account_note(menu, "At 6 the gather starts. In-game, Esc > Settings > Gather manages the queue.", ui.MUTED)

	// The footer: where the connection stands.
	footer := ""
	if menu.line.state != .Off && !online.line_live(menu.line) {
		footer = line_status(menu)
	} else if menu.line.state == .Off && !signed_in {
		footer = "Sign in or create an account to queue. Guests can still join public servers."
	} else if menu.line.state == .Off {
		footer = "Signed in. JOIN PUBLIC GATHER connects and queues you; at 6 the gather starts."
	}
	if footer != "" do footer_text(menu, k.x, k.w, footer, ui.MUTED)
}
