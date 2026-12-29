package menu

// The client hub: the first screen, a window (100% of the display by default, see
// hub_window_size) between games.
// A rail down the left picks the page (Gather first, the game's name written at its top,
// in the menu's own faces), and the page beside it has its header (the title and a line
// under it), its body, and its footer (what the page says of where it stands, and its one
// button), all on one ground over the menu's own background. The mouse, the keys (arrows,
// Enter, Escape, Tab, Q and E) and a controller's pad all work it.
//
// While the public gather queue fills, the hub stays connected and the limbo popup
// (queue/limbo.odin, drawn from account.odin) sits modally over the page: wait in the
// queue widget, play a waiting-room mini-game, or stay. The hub opens the match itself
// when the gather starts (ACCEPT) or a mini-game is picked; account.odin's account_take_match
// and account_limbo_* own that state.
//
// It edits the client's config in place (the player, the keys, the options, Offline
// Play's match and rotation); it asks the client to start a game, to connect to a
// server, to play a demo or to ask the lobby for its servers again, and plays nothing
// itself. It reads the line (how the joining goes) and the browser's list, to show them.
//
// Over a game (`in_game`, from the escape menu's Settings) it is the settings alone that
// take effect while the game plays (IN_GAME_PAGES): no background but the game's, and
// Back to game where Quit is, which Escape does too.
//
// The menu is immediate, as the C client's: each frame its update gathers the keys and
// the mouse, and its draw lays the page out anew in one pass of the ui's Kit, every
// widget drawing itself and acting on what was gathered. What a pass asks of the client
// is handed over by the next update.
//
//   menu.odin      the menu, the rail, the header and footer, the background, the pages
//   account.odin   Gather: account, the public queue's limbo popup and its requests
//   servers.odin   Online play: the server browser    join.odin      its address row
//   offline.odin   Offline Play: the match, the bots, the rotation
//   demos.odin     the demos recorded here            player.odin    Gostek: name, look, loadout
//   controls.odin  Keybinds: the keys                 taunts.odin    the taunt editor
//   binds.odin     the keys and the taunts as the config's binds
//   settings.odin  Settings, its tabs: mouse, interface
//   graphics.odin  its Graphics tab                   sounds.odin    its Sound tab
//   loading.odin   the loading screen, before there is a menu
//
// Uses: ui, draw (the player's preview), hud (the pointer), demo (the listing), online (the
// line and the browser). From
// the C client: ui/mainmenu.c, ui/taunts.c.

import sa "core:container/small_array"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

import sim "../../../core/game"
import network "../../../core/network"
import res "../../../core/resources"
import "../draw"
import "../hud"
import "../online"
import "../ui"

VERSION :: #config(SOLDATRELOADED_VERSION, "dev") // the release build sets it
VERSION_LABEL :: "dev build" when VERSION == "dev" else "v" + VERSION // as the rail shows it

Page :: enum {
	Gather,   // the client hub's first page: account, public queue and the gather
	News,     // the news of the game and the clip of the week
	Servers,
	Offline,
	Mini_Games, // Run and Rope Run local practice on the ten default maps
	Clips,    // local clips and the community's clips
	Demos,
	Ladder,   // the website's leaderboards and player records
	Social,   // faction, clan and friends
	Player,   // Gostek
	Controls, // Keybinds
	Settings,
	Taunts,
	Mods,
	Ssm, // offline Super Soldat Mates practice against bots
}

Menu :: struct {
	config:       ^res.Client_Config,
	line:         ^online.Line,     // the client's line, as it joins
	browser:      ^online.Browser, // and its server list
	catalog:      ^online.Catalog, // the mods' catalogue
	mod:          res.Mod,          // the client's mods, worn; not the menu's to free
	kit:          ui.Kit,
	page:         Page,
	side:         int, // the rail's item with the keys: the pages, then Quit
	request:      Request, // what the last pass asked of the client
	art:          hud.Art, // the pointer
	preview:      draw.Preview, // the Gostek page's, loaded as it is first shown
	previewed:    bool,
	bar_x:        Maybe(f32), // where this pass's page wants its scrollbar; nil for the right of its column
	weapon_names: [res.Weapon]string,
	ssm_bots:    int, // 1..3 bots for the next offline Super Soldat Mates practice
	run_rope:    bool, // the Run mini-game page's chosen mode
	run_map:     i32, // and its chosen course, an index into its ten maps
	servers:      Servers,
	join:         Join,
	offline:      Offline,
	demos:        Demos,
	mods:         Mods,
	social:       Social,        // the Social page: faction, clan, friends and chat
	account:      Account_UI,     // the Gather page: account, profile and the gather server
	taunts:       Taunt_Editor,
	custom_size:  Custom_Size, // the Graphics tab's resolution typed
	in_game:      bool, // over a game: its settings alone (IN_GAME_PAGES), and Back to game
}

// The pages the menu shows over a game: the settings that take effect while it plays, and
// the Gather tab (the public queue, its friend/clan invites and the mini-games). The
// player's name and look are said to a server as it is joined, and a mod is loaded with
// the game, so neither is among them.
IN_GAME_PAGES :: bit_set[Page]{.Gather, .Ladder, .Controls, .Settings, .Taunts}

// What the menu asks of the client.
Request :: union {
	Play,
	Connect,
	Disconnect,
	Play_Demo,
	Render_Clip,
	Play_Ssm,
	Play_Run,
	Refresh,
	Use_Mod,
	Quit,
	Back,
	Enter_Match, // the gather queue is starting (or a mini-game was picked): open the match on the line
	Wait_Widget, // wait for the public gather in the draggable queue widget
	Open_Limbo,  // over a game: close the Gather tab and show the queued player's limbo popup
}

// An offline game against bots, as the config's `offline` has it: `maps` in turn, the
// first first; a single map repeats.
Play :: struct {
	maps: []string,
}

// The line to the server at `address` (host:port), saying the config's name and password.
Connect :: struct {
	address:    string,
	queue_only: bool, // JOIN PUBLIC GATHER: queue without entering the lobby deathmatch
	redirected: bool, // the gather's redirect: the game window stays while the worker is joined
	protocol:   network.Protocol, // the wire to speak to it
}

// The line closed, or the joining given up.
Disconnect :: struct {}

// The demo `name`, from demos/, played.
Play_Demo :: struct {
	name: string,
}

// What follows a local clip's offline video render: nothing (the explicit RENDER VIDEO
// button), opening the editor on the freshly rendered AVI, or uploading the clip.
Clip_Render_Then :: enum {
	None,
	Edit,
	Upload,
}

// The local clip `name` rendered offline: its demo replayed and captured as the AVI, the
// game's own sounds mixed, and both turned into the website's MP4. `then` is carried out
// when it succeeds (EDIT and UPLOAD ask for the render themselves when their video is
// missing). `force` recaptures an unedited clip from its demo even when its AVI and MP4
// already exist (RE-RENDER). The client owns the render; the Clips page waits for
// clips_render_finished.
Render_Clip :: struct {
	name: string,
	then: Clip_Render_Then,
	force: bool,
}

// The match opened on the live line, whose map is in hand: the limbo popup's mini-game
// (`mini_game`), or the hub's switch for ACCEPT (`None`). main sends the mini-game's join
// action once the match is up.
Enter_Match :: struct {
	mini_game: online.Mini_Game,
}

// The client turns into the queue widget while the public gather queue fills.
Wait_Widget :: struct {}

// The in-game Gather tab's QUEUE OPTIONS: the settings close and the match shows the
// limbo popup again.
Open_Limbo :: struct {}

// Offline Super Soldat Mates practice, with the currently picked fighter and its bots.
Play_Ssm :: struct {
	bots: int,
}

// Local Run or Rope Run practice on one of the ten default maps. Its result stays local.
Play_Run :: struct {
	mode:     sim.Game_Mode,
	map_name: string,
}

// The lobby asked for its servers again.
Refresh :: struct {}

// The mods `mods`, of mods/, the top first, worn from now on over Classic: what the game
// looks and sounds like loaded again from them, and the Mods page opened again as it was
// (menu_mods_changed). The list is the request's, allocated with the context's
// allocator: the client takes it.
Use_Mod :: struct {
	mods: []string,
}

Quit :: struct {}

// Over a game: the menu closed, and the game played on.
Back :: struct {}

// What the menu offers first, before anything has been played.
FIRST_MAP :: "ctf_Ash"

// The client hub's design size: 16:9 and half the 1600x900 default, so the menu's layout
// (853 units across at a view 480 tall) is exactly what it was. The hub window is a share
// of the display it is on (interface.hub_size, 100% by default) at this 16:9 shape, so the
// layout scales as a whole and is never squeezed; games use the Graphics settings instead
// (main.odin's window).
HUB_WINDOW :: [2]i32{960, 540}

// The hub window's pixel size on a display `width` by `height`: `percent` percent of that
// display's width and height, fitted at the menu's 16:9 design shape (so the menu's layout
// is never squeezed on a screen that isn't 16:9). 100 on 1280x720 is 1280x720; 60 on
// 1280x720 is 768x432; 60 on 1920x1080 is 1152x648; 60 on 1920x1200 is 1152x648 (60% wide,
// 54% tall; 100 on 1920x1200 is 1920x1080, 100% wide and 90% tall).
hub_window_size :: proc(width, height: i32, percent: i32) -> [2]i32 {
	pct := clamp(percent, res.CLIENT_HUB_SIZE_LOWEST, res.CLIENT_HUB_SIZE_HIGHEST)
	if width <= 0 || height <= 0 do return HUB_WINDOW
	share := f32(pct) / 100
	scale := min(share * f32(width) / f32(HUB_WINDOW.x), share * f32(height) / f32(HUB_WINDOW.y))
	return {
		max(i32(f32(HUB_WINDOW.x) * scale + 0.5), 1),
		max(i32(f32(HUB_WINDOW.y) * scale + 0.5), 1),
	}
}

// The menu over `config`, its Offline Play on `last_map`: the map played last, or
// FIRST_MAP. It shows how the client's line `n` joins, and the `browser`'s list, which
// it asks for anew as it opens, as the C client's does. The Mods page lists, and
// installs from, the mods' `catalog`. `in_game`, it is the settings over a game, on its
// Settings page.
menu_init :: proc(menu: ^Menu, config: ^res.Client_Config, mod: res.Mod, last_map: string, n: ^online.Line, browser: ^online.Browser, catalog: ^online.Catalog, in_game := false, page := Page.Settings) {
	menu.config = config
	menu.line = n
	menu.browser = browser
	menu.catalog = catalog
	menu.mod = mod
	menu.in_game = in_game
	if !in_game && browser.state != .Fetching && browser.state != .Querying do menu.request = Refresh{}
	ui.kit_init(&menu.kit)
	hud.art_load(&menu.art, mod)
	for info, weapon in sim.weapons_default() do menu.weapon_names[weapon] = info.name
	offline_init(&menu.offline, last_map)
	account_init(&menu.account, config)
	social_init(&menu.social)
	menu.taunts.slot = -1
	menu.taunts.modifier = taunts_modifier(menu.config) // the one the taunts are already on
	menu.ssm_bots = 1
	news_init(menu)
	clips_init(menu)
	ladder_init(menu)
	run_ui_init(menu)
	go_page(menu, page)
}

// The page a `-page:<name>` argument asks the client to open on. Gather, the client hub's
// first page, opens when none is given.
page_from_args :: proc(args: []string) -> Page {
	for arg in args {
		if !strings.has_prefix(arg, "-page:") do continue
		name := arg[len("-page:"):]
		for page in Page {
			if strings.equal_fold(PAGE_NAMES[page], name) do return page
		}
		switch {
		case strings.equal_fold(name, "home"): return .Gather
		case strings.equal_fold(name, "news"): return .News
		case strings.equal_fold(name, "gather"):  return .Gather
		case strings.equal_fold(name, "servers"), strings.equal_fold(name, "online"): return .Servers
		case strings.equal_fold(name, "offline"): return .Offline
		case strings.equal_fold(name, "clips"), strings.equal_fold(name, "clip"): return .Clips
		case strings.equal_fold(name, "ladder"), strings.equal_fold(name, "leaderboard"), strings.equal_fold(name, "leaderboards"): return .Ladder
		case strings.equal_fold(name, "player"), strings.equal_fold(name, "gostek"): return .Player
		case strings.equal_fold(name, "ssm"), strings.equal_fold(name, "fightgame"), strings.equal_fold(name, "fight-game"), strings.equal_fold(name, "super soldat mates"), strings.equal_fold(name, "supersoldatmates"), strings.equal_fold(name, "super-soldat-mates"): return .Ssm
		}
	}
	return .Gather
}

menu_destroy :: proc(menu: ^Menu) {
	offline_destroy(&menu.offline)
	account_destroy(&menu.account)
	social_destroy(&menu.social)
	demos_destroy(&menu.demos)
	mods_destroy(&menu.mods)
	delete(menu.servers.search)
	delete(menu.taunts.text)
	delete(menu.custom_size.width)
	delete(menu.custom_size.height)
	delete(menu.custom_size.problem)
	if menu.previewed do draw.preview_destroy(&menu.preview)
	hud.art_destroy(&menu.art)
	news_destroy(menu)
	clips_destroy(menu)
	clip_playback_destroy(menu) // the shared Player stopped and its finished downloads let go
	ladder_destroy(menu)
	run_ui_destroy(menu)
	voice_page_leave()
	menu^ = {}
}

// The mods worn changed (Use_Mod): what the menu draws of them loaded again, as it
// stands; the Gostek page's soldier as that page is next shown.
menu_mods_changed :: proc(menu: ^Menu, mod: res.Mod) {
	menu.mod = mod
	hud.art_destroy(&menu.art)
	hud.art_load(&menu.art, mod)
	if menu.previewed do draw.preview_destroy(&menu.preview)
	menu.previewed = false
	menu.mods.listed = false // mods/ as it is now
}

// The keys and the mouse since the last pass; and what that pass asked, once.
menu_update :: proc(menu: ^Menu) -> Request {
	social_update(menu)
	ui.kit_input(&menu.kit)
	news_update(menu)
	clips_update(menu)
	ladder_update(menu)
	run_ui_update(menu)
	clip_playback_update(menu) // the windowed player advances once per menu frame (audio included)
	clip_media_end_frame()     // finished downloads nobody is waiting for are let go
	request := menu.request
	menu.request = nil
	if redirect, redirected := account_take_redirect(menu); redirected {
		menu.request = nil
		account_request_take(menu, redirect)
		account_limbo_tick(menu)
		return redirect
	}
	// The gather pool may move the connection to the other server (or disconnect when
	// both are busy); its request is handled this same frame.
	if request == nil {
		account_auto_queue_tick(menu)
		request = menu.request
		menu.request = nil
	}
	account_request_take(menu, request)
	account_line_tick(menu)
	account_limbo_tick(menu)
	return request
}

menu_draw :: proc(menu: ^Menu, u: ^ui.Ui) {
	k := &menu.kit
	ui.kit_begin(k, u, rl.GetTime())
	rlgl.DisableBackfaceCulling() // the shapes are wound either way
	rl.EndBlendMode()

	// The limbo popup (the public queue's choices) is modal over the hub: the rail, the
	// page and any dropdown under it take neither the click nor the keys while it is up,
	// and Escape closes it.
	limbo := account_limbo_visible(menu)
	if limbo && k.back {
		menu.account.limbo_open = false
		limbo = false
		k.back = false
	}
	if limbo {
		k.blocked = true
		k.block = {0, 0, u.width, VIEW_H}
		k.in_page = false
		k.move, k.side, k.page = 0, 0, 0
		k.enter, k.back, k.erase, k.wheel = false, false, false, 0
		ui.popup_close(k)
		ui.edit_stop(k)
	}

	if menu.in_game {
		ui.rect(u, 0, 0, u.width, VIEW_H, {0, 0, 0, 90}) // the game, darkened
	} else {
		background(u, rl.GetTime())
	}
	ui.rect(u, 0, 0, u.width, VIEW_H, ui.SURFACE) // one ground for the rail and the page, the embers (or the game) faint through it
	// The clip popup and the Clips player overlay are modal: nothing under them is hovered
	// or clicked this pass (their own input was taken in the update).
	if clip_modal_active() {
		k.blocked = true
		k.block = {0, 0, u.width, VIEW_H}
	}

	// the page beside the rail: as wide as the window allows, up to a width the rows
	// read well at
	panel_w := min(u.width - EDGE - PANEL_X, 740)
	x, w := f32(PANEL_X + PAD), panel_w - 2 * PAD

	ui.popup_input(k) // the popup first: it has the keys and the clicks while open
	rail_keys(menu)
	rail(menu)
	header(menu, x, w)
	ui.rule(u, x, x + w, PANEL_BOTTOM - FOOTER_H, ui.LINE) // the footer's

	ui.kit_column(k, x, w, BODY_TOP, BODY_BOTTOM)
	menu.bar_x = nil
	switch menu.page {
	case .News:     page_news(menu)
	case .Gather:   page_gather(menu)
	case .Servers:  page_servers(menu)
	case .Offline:  page_offline(menu)
	case .Mini_Games: page_mini_games(menu)
	case .Clips:    page_clips(menu)
	case .Demos:    page_demos(menu)
	case .Ladder:   page_ladder(menu)
	case .Social:   page_social(menu)
	case .Player:   page_player(menu)
	case .Controls: page_controls(menu)
	case .Settings: k.w = min(w, 520); page_settings(menu)
	case .Taunts:   page_taunts(menu)
	case .Mods:     k.w = min(w, 520); page_mods(menu)
	case .Ssm:     page_ssm(menu)
	}
	k.x, k.w = x, w
	notes := &IN_GAME_NOTES if menu.in_game else &PAGE_NOTES
	if note := notes[menu.page]; note != "" do footer_text(menu, x, w, note, ui.MUTED) // a settings page: where its changes go

	if ui.kit_page_keys(k) do menu.side = rail_index(menu, menu.page) // up from the page's first widget: back out to the rail
	ui.kit_page_scroll(k, {PANEL_X, BODY_TOP, panel_w, BODY_BOTTOM - BODY_TOP}, menu.bar_x.? or_else x + w + 8)
	ui.popup_draw(k)
	news_popup_draw(menu, u)
	clips_overlay_draw(menu, u)
	clips_editor_draw(menu, u)
	if limbo do account_limbo_draw(menu, u)
	ui.kit_end(k)

	// The windowed player's video, after the UI pass: it joins the menu's render batch
	// (flushed just below, before the pointer switches the blend mode) and draws over its
	// modal's placeholder well.
	clip_modal_draw_video(menu, u)
	rlgl.DrawRenderBatchActive()
	rlgl.EnableBackfaceCulling()
	graphics := &menu.config.graphics
	hud.pointer_draw(u, &menu.art, u.mouse, rl.Color(graphics.cursor_color), f32(clamp(graphics.cursor_size, 50, 200)) / 100)
	rl.EndBlendMode()
}

// ---------------------------------------------------------------------------------
// Layout, in the view's units (480 tall): the rail down the left, and the page beside
// it with its header, its body and its footer.

VIEW_H :: ui.VIEW_HEIGHT
RAIL_W :: 148
EDGE :: 14 // the panel's distance from the rail and the window's edges
PAD :: 18  // inside the panel
PANEL_X :: RAIL_W + EDGE
PANEL_TOP :: EDGE
PANEL_BOTTOM :: VIEW_H - EDGE
HEADER_H :: 58
FOOTER_H :: 50
BODY_TOP :: PANEL_TOP + HEADER_H + 10
BODY_BOTTOM :: PANEL_BOTTOM - FOOTER_H - 8
ACTION_CY :: PANEL_BOTTOM - FOOTER_H / 2
BIG_H :: 30 // the footer's button
RAIL_ITEM_H :: 15 // fifteen pages in five groups fit above Quit at 480
RAIL_PAD :: 10

@(rodata)
PAGE_NAMES := [Page]string {
	.Gather   = "Gather",
	.News     = "News",
	.Servers  = "Online play",
	.Offline  = "Offline play",
	.Mini_Games = "Mini-games",
	.Clips    = "Clips",
	.Demos    = "Demos",
	.Ladder   = "Leaderboards",
	.Social   = "Social",
	.Player   = "Gostek",
	.Controls = "Keybinds",
	.Settings = "Settings",
	.Taunts   = "Taunts",
	.Mods     = "Mods",
	.Ssm     = "Super Soldat Mates",
}

@(rodata)
PAGE_LINES := [Page]string {
	.Gather   = "Sign in, join the public gather queue and wait it out your way.",
	.News     = "What is new in Soldat Reloaded, and the clip of the week.",
	.Servers  = "The games being played now, from the lobby; or a server by its address.",
	.Offline  = "Capture the flag against bots, on this machine alone.",
	.Mini_Games = "Run and Rope Run: race a CTF map's route against the clock, with no weapons.",
	.Clips    = "Your saved clips and the community's. Save one in game, upload it here.",
	.Demos    = "Games recorded here, to watch again.",
	.Ladder   = "The website's leaderboards and player records, without leaving the game.",
	.Social   = "Your faction, clan and friends, and the chat that goes with them.",
	.Player   = "Your name, and how your soldier looks and what it carries.",
	.Controls = "The keys. Click a binding, then press the new key; Escape cancels.",
	.Settings = "What is drawn, the sound and voice chat, the mouse and the interface.",
	.Taunts   = "What a key says: a message to everyone or the team, or your own words as a radio call.",
	.Mods     = "How the game looks and sounds: mods over its own, stacked, the top one first.",
	.Ssm     = "Super Soldat Mates: a fast stock FFA on four real maps, practice against 1-3 bots here.",
}

// What the footer says on the pages with nothing of their own to say there.
@(rodata)
PAGE_NOTES := #partial [Page]string {
	.Taunts   = "Saved in client.config.mjson as the game closes.",
	.Controls = "Changes take effect at once, and are saved in client.config.mjson when the game closes.",
	.Player   = "Changes take effect at once, and are saved in client.config.mjson when the game closes.",
	.Settings = "Changes take effect at once, and are saved in client.config.mjson when the game closes.",
	.Social   = "In game: /f friends · /c clan · /faction faction · /w <user> <message> direct.",
}

// The rail's groups, top to bottom. Every Page must be in exactly one group, or it can
// never be chosen again once the menu leaves it; the test in tests/client checks that.
Rail_Group :: struct {
	name:        string,
	first, last: Page,
}

@(rodata)
RAIL_GROUPS := [?]Rail_Group{
	{"HOME", .Gather, .News},
	{"PLAY", .Servers, .Demos},
	{"COMMUNITY", .Ladder, .Social},
	{"CUSTOMIZE", .Player, .Mods},
	{"MINI-GAME", .Ssm, .Ssm},
}

// And over a game, which saves the config as it is gone back to.
@(rodata)
IN_GAME_NOTES := #partial [Page]string {
	.Gather   = "The widget, deathmatch and Super Soldat Mates wait out the public queue; at 6 ACCEPT starts.",
	.Ladder   = "The website's leaderboards and player records, as they stand now.",
	.Taunts   = "Saved in client.config.mjson as you go back to the game.",
	.Controls = "Changes take effect at once, and are saved in client.config.mjson as you go back to the game.",
	.Settings = "Changes take effect at once, and are saved in client.config.mjson as you go back to the game.",
}

// The footer's line: what the page says of where it stands.
footer_text :: proc(menu: ^Menu, x, w: f32, text: string, color: rl.Color) {
	ui.text_fit(&menu.kit, ui.BODY, text, x, ACTION_CY, w, color)
}

// The footer's button, its right edge at `right`: the page's one thing to do (Join,
// Connect, Play), in the accent when `primary`; `left` is where it begins, for what goes
// beside it.
big_button :: proc(menu: ^Menu, right: f32, caption: string, primary, disabled: bool) -> (pressed: bool, left: f32) {
	k := &menu.kit
	w := max(ui.width_of(k.ui, ui.BIG, caption) + 52, 130)
	left = right - w
	pressed = ui.button_styled(k, left, ACTION_CY - BIG_H / 2, w, BIG_H, caption, primary, disabled, ui.BIG, ACTION_CY)
	return
}

// The allocator the config's strings are kept in.
config_allocator :: proc(menu: ^Menu) -> mem.Allocator {
	return virtual.arena_allocator(&menu.config.arena)
}

// `text` into a string of the menu's own.
set_text :: proc(s: ^string, text: string) {
	delete(s^)
	s^ = strings.clone(text)
}

// ---------------------------------------------------------------------------------
// The pages and the rail

go_page :: proc(menu: ^Menu, page: Page) {
	if menu.page == .Social && page != .Social do social_leave(&menu.social)
	if page != .Gather do menu.account.subview = .None
	if page == .Demos && menu.page != .Demos do menu.demos.listed = false // demos/ as it is now
	if page == .Mods && menu.page != .Mods do menu.mods.listed = false // mods/ as it is now
	// The clip-of-the-week popup and the Clips player overlay belong to their pages: the
	// player is stopped and its audio silenced when the menu leaves either page.
	if page != .News do news_page_leave(menu)
	if page != .Clips do clips_page_leave(menu)
	menu.page = page
	menu.side = rail_index(menu, page)
	ui.kit_reset_page(&menu.kit)
	if page == .Social do social_enter(menu)
}

// The rail's pages, in its order: every one, or over a game its settings alone.
Rail_Pages :: sa.Small_Array(len(Page), Page)

rail_pages :: proc(menu: ^Menu) -> (pages: Rail_Pages) {
	for page in Page {
		if !menu.in_game || page in IN_GAME_PAGES do sa.append(&pages, page)
	}
	return
}

// Where `page` is on the rail, which its keys go by: its pages, then Quit (or Back to
// game) after them.
rail_index :: proc(menu: ^Menu, page: Page) -> int {
	pages := rail_pages(menu)
	for p, i in sa.slice(&pages) {
		if p == page do return i
	}
	return 0
}

@(private = "file")
rail_activate :: proc(menu: ^Menu, item: int) {
	pages := rail_pages(menu)
	if item < sa.len(pages) {
		if page := sa.get(pages, item); menu.page != page do go_page(menu, page)
		menu.kit.in_page = true
		menu.kit.nav = 0
	} else {
		rail_leave(menu)
	}
}

// The rail's last item: the game closed, or over a game, the game gone back to.
@(private = "file")
rail_leave :: proc(menu: ^Menu) {
	menu.request = Back{} if menu.in_game else Quit{}
}

// The keys while the rail has them: up and down go along it (a page is shown as its
// item is reached), right or Enter goes into the page. In the page, Escape (or up from
// its first widget) comes back out here; Q and E, or a controller's shoulders, turn the
// pages from anywhere. Over a game, Escape goes back to it from anywhere.
@(private = "file")
rail_keys :: proc(menu: ^Menu) {
	k := &menu.kit
	pages := rail_pages(menu)
	count := sa.len(pages)
	if k.page != 0 {
		to := (rail_index(menu, menu.page) + k.page + count) %% count
		in_page := k.in_page
		go_page(menu, sa.get(pages, to))
		k.in_page = in_page
		k.page = 0
	}
	if menu.in_game && k.back {
		rail_leave(menu)
		k.back = false
		return
	}
	if k.in_page {
		if k.back {
			k.in_page = false
			menu.side = rail_index(menu, menu.page)
			k.back = false
		}
		return
	}
	menu.side = clamp(menu.side, 0, count) // the pages, then the last item
	if k.move != 0 {
		menu.side = clamp(menu.side + k.move, 0, count)
		if menu.side < count && menu.page != sa.get(pages, menu.side) do go_page(menu, sa.get(pages, menu.side))
	}
	if k.enter || (k.side > 0 && menu.side < count) do rail_activate(menu, menu.side)
	k.enter, k.back = false, false
	k.side, k.move = 0, 0
}

// The rail down the left, on the same ground as the page, a divider between: the name,
// the pages under their groups, and at the bottom Quit and the version.
@(private = "file")
rail :: proc(menu: ^Menu) {
	k := &menu.kit
	u := k.ui
	ui.rect(u, RAIL_W - ui.hairline(u), 0, RAIL_W, VIEW_H, ui.DIVIDER)

	x, y := f32(RAIL_PAD + 8), f32(24)
	y += logo(k, x, y, RAIL_W - 2 * x) + 20

	focus_rail := !k.in_page
	pages := rail_pages(menu)
	for group in RAIL_GROUPS {
		shown := false
		for page in sa.slice(&pages) do shown ||= page >= group.first && page <= group.last
		if !shown do continue
		// the group's label: small, faint and set apart, so it reads as a heading and not
		// as one more item
		ui.text_at(k, ui.GROUP, group.name, x, y, ui.with_alpha(ui.FAINT, 200))
		y += ui.height_of(u, ui.GROUP) + 4
		for page, index in sa.slice(&pages) {
			if page < group.first || page > group.last do continue
			chosen, focused := menu.page == page, focus_rail && menu.side == index
			ix, iw := f32(RAIL_PAD), f32(RAIL_W - 2 * RAIL_PAD)
			hot := ui.over(k, ix, y, iw, RAIL_ITEM_H)
			if chosen {
				ui.rrect(u, ix, y, iw, RAIL_ITEM_H, ui.RADIUS, ui.ACCENT_SOFT)
				ui.rrect(u, ix, y + 5, 2, RAIL_ITEM_H - 10, 1, ui.ACCENT)
			} else if hot {
				ui.rrect(u, ix, y, iw, RAIL_ITEM_H, ui.RADIUS, ui.HOVER)
			}
			ui.focus_ring(k, focused, ix, y, iw, RAIL_ITEM_H, ui.RADIUS)
			ui.text_fit(k, ui.NAV, PAGE_NAMES[page], x, y + RAIL_ITEM_H / 2, iw - 16, ui.TEXT if chosen || hot else ui.MUTED)
			if ui.take(k, -1, ix, y, iw, RAIL_ITEM_H) {
				go_page(menu, page)
				k.in_page = false
			}
			y += RAIL_ITEM_H + 1
		}
		y += 6
	}

	// the bottom, from the bottom up: the version, and Quit
	vy := VIEW_H - 14 - ui.height_of(u, ui.TINY)
	ui.text_at(k, ui.TINY, VERSION_LABEL, x, vy, ui.FAINT)
	bw, by := f32(RAIL_W - 2 * RAIL_PAD), vy - 10 - ui.CTRL_H
	caption := "Back to game" if menu.in_game else "Quit"
	if rail_button(k, RAIL_PAD, by, bw, ui.CTRL_H, caption, focus_rail && menu.side == sa.len(pages)) do rail_leave(menu)
}

// A button of the rail, outside the page's order (the rail's keys reach it).
@(private = "file")
rail_button :: proc(k: ^ui.Kit, x, y, w, h: f32, caption: string, focused: bool) -> bool {
	hot := ui.over(k, x, y, w, h)
	ui.focus_ring(k, focused, x, y, w, h, ui.RADIUS)
	ui.button_ground(k, x, y, w, h, false, false, hot)
	tw := ui.width_of(k.ui, ui.BUTTON, caption)
	ui.text_mid(k, ui.BUTTON, caption, x + (w - tw) / 2, y + h / 2, ui.TEXT)
	return ui.take(k, -1, x, y, w, h)
}

// The name, written: SOLDAT in the stencil face, and RELOADED under it in the accent,
// its letters spaced out to the same width. The height it took.
@(private = "package")
logo :: proc(k: ^ui.Kit, x, y, width: f32) -> f32 {
	u := k.ui
	name := ui.LOGO // as large as the rail allows
	w := ui.width_of(u, name, "SOLDAT")
	if w > width {
		name.size *= width / w
		w = ui.width_of(u, name, "SOLDAT")
	}
	ui.text_at(k, name, "SOLDAT", x, y, ui.TEXT)
	h := ui.height_of(u, name)
	sub := ui.LOGO_SUB
	w0 := ui.width_of(u, sub, "RELOADED")
	sub.tracking = 0.1
	w1 := ui.width_of(u, sub, "RELOADED") // the width grows evenly with the tracking
	sub.tracking = 0.1 * (w - w0) / (w1 - w0) if w1 > w0 else 0
	sy := y + h - 5
	ui.text_at(k, sub, "RELOADED", x, sy, ui.ACCENT)
	return sy + ui.height_of(u, sub) - y
}

// The panel's header: the page's title, and a line on what it is for; or, while the
// config's file has a problem, what it is.
@(private = "file")
header :: proc(menu: ^Menu, x, w: f32) {
	k := &menu.kit
	y := f32(PANEL_TOP + 13)
	ui.text_at(k, ui.TITLE, PAGE_NAMES[menu.page], x, y, ui.TEXT)
	y += ui.height_of(k.ui, ui.TITLE) + 4
	line, color := PAGE_LINES[menu.page], ui.MUTED
	if menu.in_game && menu.page == .Gather do line = "The public gather queue, invites and the mini-games while it fills."
	if problem := menu.config.problem; problem != "" do line, color = problem, ui.WARN
	ui.text_fit(k, ui.SUBTITLE, line, x, y + ui.height_of(k.ui, ui.SUBTITLE) / 2, w, color)
	ui.rule(k.ui, x, x + w, PANEL_TOP + HEADER_H, ui.LINE)
}

// ---------------------------------------------------------------------------------
// The background

EMBERS :: 70

// What is behind the menu: night falling to steel, a warm glow low on the left and a
// cool one high on the right, the edges darkened, and embers rising slowly through it,
// each flickering and fading as it goes. All of it from the clock alone: nothing kept.
@(private = "package")
background :: proc(u: ^ui.Ui, time: f64) {
	W, t := u.width, f32(time)
	ui.shade(u, 0, 0, W, VIEW_H, {18, 24, 38, 255}, {10, 12, 18, 255}, false)
	breathe := 0.85 + 0.15 * math.sin(t * 0.4)
	ui.glow(u, W * 0.12, VIEW_H * 1.02, VIEW_H * 0.85, {255, 104, 24, u8(72 * breathe)})
	ui.glow(u, W * 0.9, -VIEW_H * 0.05, VIEW_H * 0.75, {79, 163, 255, 20})
	for i in 0 ..< EMBERS {
		n := u32(i) * 7
		speed, size := 6 + 16 * hash01(n + 1), 0.8 + 1.7 * hash01(n + 2)
		span := f32(VIEW_H + 60)
		rise := math.mod(t * speed + hash01(n + 3) * span, span)
		y, life := VIEW_H + 20 - rise, rise / span // 0 as it starts, 1 as it goes
		x := hash01(n + 4) * W + math.sin(t * (0.3 + 0.5 * hash01(n + 5)) + f32(i)) * 14 + life * 30
		flicker := 0.7 + 0.3 * math.sin(t * (3 + 4 * hash01(n + 6)) + f32(i))
		fade := (1 - life) * min(life * 8, 1) * flicker
		g := u8(110 + 80 * hash01(n + 7))
		ui.glow(u, x, y, size * 6, {255, g, 40, u8(70 * fade)})
		ui.circle(u, x, y, size * 0.6, {255, u8(min(int(g) + 60, 255)), 120, u8(255 * fade)})
	}
	// the vignette
	dark, none := rl.Color{0, 0, 0, 120}, rl.Color{0, 0, 0, 0}
	ui.shade(u, 0, 0, W * 0.18, VIEW_H, dark, none, true)
	ui.shade(u, W * 0.82, 0, W, VIEW_H, none, dark, true)
	ui.shade(u, 0, VIEW_H * 0.75, W, VIEW_H, none, dark, false)
}

// A number from 0 to 1 that `seed` always gives.
@(private = "file")
hash01 :: proc(seed: u32) -> f32 {
	n := (seed ~ 61) ~ (seed >> 16)
	n *= 9
	n ~= n >> 4
	n *= 0x27d4eb2d
	n ~= n >> 15
	return f32(n & 0xffffff) / f32(0x1000000)
}
