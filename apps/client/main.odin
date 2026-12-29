package main

// The client: one screen at a time, the main menu or a game, each its own package.
// The loop reads input, updates the screen, draws it, and switches screens when the
// screen asks. Before the first, while the client starts, it shows the loading screen
// (menu/loading.odin). It also loads the configs at the start and saves them at the
// end, keeps the window as the config has it as that changes, and keeps what outlives
// the screens:
// the sound, which a match plays into; the line to a server, which the menu opens and a
// match plays on, polled here each frame; the server browser's list; and what Discord
// shows I'm playing (online/discord.odin), pumped each frame. Over a match, the escape
// menu's Settings brings up the main menu's settings pages (settings_open), the match
// playing on under them.
//
// The window has three purposes (window_follow): the client hub, a window for the
// menus sized as a share of its display (interface.hub_size, 100% by default) with
// interface.hub_opacity; a game, which follows the Graphics settings' mode, display and
// resolution (opaque); and the queue widget, a compact always-on-top bar a queued player
// may wait in (queue/widget.odin, interface.widget_size and widget_opacity). The queue
// itself lives on the line while the hub is up: joining the public gather shows the limbo
// popup (queue/limbo.odin) where the player picks the widget, the deathmatch, Super Soldat
// Mates or the client, and ACCEPT brings the game window back. A gather redirect keeps the
// game window while the worker is joined.
//
//   menu    the main menu                        match   being in a game
//   queue   the limbo popup and queue widget      online/limbo.odin  who is in limbo
//   draw    the world, drawn                     hud     what is drawn over it
//   ui      fonts and widgets                    sound   the game's sounds
//   input   keys and mouse into commands         online  the line to a server, the browser
//   demo    recording and playing back games
//
// It runs from the install's root, where data/ and mods/ are: assets/ in this
// repository, the unpacked folder in a release. It keeps its settings there in
// client.config.mjson (core/resources/client_config.odin), Offline Play's among them.
//
//   cd assets && odin run ../apps/client

import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

import rl "vendor:raylib"

import sim "../../core/game"
import network "../../core/network"
import res "../../core/resources"
import "../../core/utils"
import "hud"
import "match"
import "menu"
import "input"
import "online"
import "queue"
import "sound"
import "ui"

CONFIG_PATH :: "client.config.mjson"
OLD_CONFIG_PATH :: "client.config.json" // the JSON config of before, read once if the MJSON isn't there

TICK_SECONDS :: 1.0 / sim.TICK_RATE
MAX_FRAME :: 0.25 // seconds: a stall never turns into a burst of ticks
REDIRECT_HOLD_SECONDS :: 12 // a gather redirect keeps the game window while the worker is joined
ACCEPT_ATTENTION_SECONDS :: 10 // ACCEPT brings the window back to the front for this long
OPEN_ATTENTION_SECONDS :: 2 // a widget's OPEN does too, for a moment
MINIMIZED_FPS :: 30 // while minimized (always running, to see ACCEPT): poll at this pace, not at 500

Client :: struct {
	config:        ^res.Client_Config,
	mod:           res.Mod,
	ui:            ui.Ui,
	sound:         sound.Sound,
	window:        Window, // as it was last made: the hub, a game, or the queue widget
	screen:        Screen,
	accumulator:   f64, // seconds not yet ticked
	line:          online.Line, // the line to a server, or a demo's
	waiting_line:  online.Line, // a queued player's waiting-room server (deathmatch, Run or Rope Run)
	waiting_join:  online.Mini_Game, // the waiting-room server being joined, None otherwise
	browser:       online.Browser, // the server browser's list
	catalog:       online.Catalog, // the mods' catalogue, and the mod being installed from it
	settings:      ^menu.Menu, // the settings over a match, while they are up (the escape menu's Settings)
	last_map:      string, // Offline Play's last, which the menu offers again
	start_page:    menu.Page, // the menu page a start opens on: -page:<name>, or Gather by default
	widget:        Widget, // the queue widget, while the public gather queue fills on the desktop
	discord:       online.Discord, // the pipe to the Discord app here
	showing:       Maybe(Showing), // what Discord was last shown (discord_update), none before the first
	showing_since: i64, // and since when, Unix seconds
	window_hold_until: f64, // a gather redirect keeps the game window while the worker is joined
	accept_seen:       bool, // the accept window was on screen last frame (to raise for its start)
	clip_render:       Clip_Render, // a local clip's video being rendered from the Clips page
}

// The queue widget: the client turned into the compact always-on-top bar while a public
// gather queue fills (queue/widget.odin draws it; widget_update drags it).
Widget :: struct {
	active:      bool,
	dragging:    bool,
	drag_offset: [2]f32, // the pointer's offset from the window's top left, in pixels
}

// What Discord shows I'm doing.
Showing :: enum {
	Menu,
	Offline,
	Online,
	Demo,
}

// What the window shows; none once the client is closing. Each screen is large (a match
// holds the world, its art and its bots), so it lives on the heap and is switched by
// pointer.
Screen :: union {
	^menu.Menu,
	^match.Match,
}

// `-widgettest`: the queue widget without a gather line, with the drag's numbers on
// stderr. For reproducing the drag on a real desktop; nothing else reads it.
@(private = "file")
widget_test: bool

main :: proc() {
	context.logger = log.create_console_logger(.Info, {.Level, .Time})

	// started by a join link clicked (online/link.odin): wherever the system started it,
	// the game runs from its install, where data/ and its config are
	link, linked := link_arg()
	if linked {
		if dir, err := os.get_executable_directory(context.temp_allocator); err == nil do os.set_working_directory(dir)
	}

	client: Client
	client.config = res.client_config_load(CONFIG_PATH, OLD_CONFIG_PATH)
	client.mod = res.mod_make(res.MODS_DIR, client.config.graphics.mods)
	client.last_map = strings.clone(menu.FIRST_MAP)
	client.start_page = menu.page_from_args(os.args[1:])
	for a in os.args[1:] do if a == "-widgettest" do widget_test = true
	if !online.line_init(&client.line) do log.error("ENet wouldn't start: there is no playing online")
	online.line_init_extra(&client.waiting_line)
	window_open(&client.window, client.config)
	ui.ui_init(&client.ui, client.mod) // first: the loading screen is written in its faces
	for step, i in START_STEPS {
		loading_show(&client, step.doing, f32(i) / len(START_STEPS))
		step.run(&client)
	}
	screenshots_collect() // any left where the game runs, from before
	// a release's game is the system's for join links, from wherever it is installed now;
	// a build from the source leaves them to the release
	if menu.VERSION != "dev" && !online.link_register() do log.warn("join links won't open the game: it couldn't be made their handler")
	if linked {
		if target, ok := online.link_target(link); ok {
			connect(&client, target)
		} else {
			log.warnf("not a join link the game takes: %s", link)
		}
	}
	// `-playdemo:<name>` opens a demo from demos/ at once, as the Demos page's Play does:
	// a scripted way to replay or capture a clip without clicking through the menu.
	if name, asked := demo_arg(os.args[1:]); asked {
		demo_play(&client, name)
	}
	if widget_test do widget_enter(&client)

	for client.screen != nil && !rl.WindowShouldClose() {
		now := rl.GetTime()
		window_follow(&client.window, client.config, window_purpose(&client, now), now)
		window_desktop_tick(&client.window, client.window.purpose, client.widget.dragging, now)
		ui.ui_begin(&client.ui)
		sound.sound_configure(&client.sound, client.config)
		update(&client, rl.GetFrameTime())
		// The minimize key: the queue widget while the public gather queue fills, else the
		// taskbar (as before).
		if !client.widget.active && !client.clip_render.active && input.bound_pressed(client.config, "minimize") {
			if online.line_gather_limbo(&client.line) {
				widget_enter(&client)
			} else {
				rl.MinimizeWindow()
			}
		}
		now = rl.GetTime()
		if window_follow(&client.window, client.config, window_purpose(&client, now), now) {
			ui.ui_begin(&client.ui) // the screen (or the widget) changed the window under this frame
		}
		window_desktop_tick(&client.window, client.window.purpose, client.widget.dragging, now)
		sound.sound_update(&client.sound)
		discord_update(&client)
		// raylib took one of its own on F12 as the last frame ended, which isn't wanted
		if rl.IsKeyPressed(.F12) do screenshot_discard()
		shot := input.bound_pressed(client.config, "screenshot")
		rl.BeginDrawing()
		draw(&client)
		rl.EndDrawing()
		clip_render_after_draw(&client)
		if shot do screenshot_take()
		free_all(context.temp_allocator)
	}

	clip_render_abort(&client)
	screen_switch(&client, nil)
	online.discord_close(&client.discord)
	online.browser_close(&client.browser)
	online.catalog_close(&client.catalog)
	online.line_shutdown_extra(&client.waiting_line)
	online.line_shutdown(&client.line)
	ui.ui_destroy(&client.ui)
	sound.sound_destroy(&client.sound)
	rl.CloseAudioDevice()
	rl.CloseWindow()
	config_save(client.config)
	delete(client.last_map)
	res.mod_destroy(&client.mod)
	res.client_config_destroy(client.config)
}

// The demo name a `-playdemo:<name>` argument asks the client to open at once, if any.
@(private = "file")
demo_arg :: proc(args: []string) -> (name: string, asked: bool) {
	for arg in args {
		if strings.has_prefix(arg, "-playdemo:") do return arg[len("-playdemo:"):], true
	}
	return "", false
}

// ---------------------------------------------------------------------------------
// Starting

// The join link the game was started with, as its argument, or made of a -joinurl and
// the server after it; none for a start of any other kind.
link_arg :: proc() -> (link: string, ok: bool) {
	for arg in os.args[1:] do if online.link_is(arg) do return arg, true
	if joined, asked := online.link_of_joinurl(os.args[1:]); asked do return strings.clone(joined), true // -joinurl host:port/password
	return
}

// What starting takes once the window is open, in order: the steps slow enough to be
// waited on, each shown on the loading screen as it runs.
Start_Step :: struct {
	doing: string, // what the loading screen says while it runs
	run:   proc(client: ^Client),
}

@(rodata)
START_STEPS := [?]Start_Step {
	{"Starting the sound", start_sound}, // the audio device alone takes a second
	{"Loading the menu", start_menu},
}

start_sound :: proc(client: ^Client) {
	rl.InitAudioDevice()
	sound.sound_init(&client.sound, client.mod)
}

start_menu :: proc(client: ^Client) {
	screen_switch(client, menu_open(client))
}

// One frame of the loading screen, saying what is being done, `share` of the way there.
// The window holds it while the step that follows runs.
loading_show :: proc(client: ^Client, doing: string, share: f32) {
	ui.ui_begin(&client.ui)
	rl.BeginDrawing()
	menu.loading_draw(&client.ui, doing, share)
	rl.EndDrawing()
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------------
// The screens

// The line first, with what it brings going into the game on screen; then the screen's
// frame, and the screen it asks for in its place. The menu doesn't tick; a match is
// given the ticks the frame owes, at its pace.
update :: proc(client: ^Client, dt: f32) {
	now := rl.GetTime()
	if client.widget.active {
		widget_update(client, now)
		accept_tick(client, now)
		online.line_flush(&client.line)
		online.line_flush(&client.waiting_line)
		return
	}
	online.line_poll(&client.line, line_game(client, &client.line))
	online.line_poll(&client.waiting_line, line_game(client, &client.waiting_line))
	if client.window_hold_until > 0 && client.window_hold_until <= now do client.window_hold_until = 0
	// Keep the gather server a reconnect returns to on disk, not just until this run ends.
	if online.line_live(&client.line) && client.line.gather_known {
		address := utils.short_string_text(&client.line.address)
		if client.config.network.gather_last != address {
			res.client_config_set_gather_last(client.config, address)
			config_save(client.config)
		}
	}
	if client.clip_render.active {
		clip_render_update(client, dt)
		online.line_flush(&client.line)
		online.line_flush(&client.waiting_line)
		return
	}
	// A waiting-room join opens its match when the server's map is in hand, and a gather
	// starting on the queue line takes a waiting-room player back to the gather.
	if waiting_match_tick(client) {
		accept_tick(client, now)
		online.line_flush(&client.line)
		online.line_flush(&client.waiting_line)
		return
	}
	switch screen in client.screen {
	case ^menu.Menu:
		online.browser_pump(&client.browser)
		online.catalog_pump(&client.catalog)
		switch request in menu.menu_update(screen) {
		case menu.Play:
			// An offline match takes the client from the gather queue: the line closes, so
			// the server drops the queue place.
			online.line_disconnect(&client.line)
			waiting_drop(client)
			client.window_hold_until = 0
			playing := new(match.Match)
			if match.match_start(playing, request.maps, client.config, client.mod, &client.sound) {
				screen_switch(client, playing)
			} else {
				free(playing)
			}
		case menu.Connect:
			waiting_drop(client)
			if request.redirected do client.window_hold_until = now + REDIRECT_HOLD_SECONDS
			connect(client, request.address, request.queue_only, request.protocol)
		case menu.Disconnect:
			online.line_disconnect(&client.line)
			waiting_drop(client)
			client.window_hold_until = 0
		case menu.Play_Demo:
			waiting_drop(client)
			demo_play(client, request.name)
		case menu.Render_Clip:
			waiting_drop(client)
			clip_render_start(client, request.name, request.then, request.force)
		case menu.Play_Ssm:
			online.line_disconnect(&client.line)
			waiting_drop(client)
			client.window_hold_until = 0
			playing := new(match.Match)
			if match.match_start_ssm(playing, client.last_map, client.config, client.mod, &client.sound, .Ryu, request.bots) {
				screen_switch(client, playing)
			} else {
				free(playing)
			}
		case menu.Play_Run:
			online.line_disconnect(&client.line)
			waiting_drop(client)
			client.window_hold_until = 0
			playing := new(match.Match)
			if match.match_start_run(playing, request.mode, request.map_name, client.config, client.mod, &client.sound) {
				screen_switch(client, playing)
			} else {
				free(playing)
			}
		case menu.Enter_Match:
			switch request.mini_game {
			case .Deathmatch, .Run, .Rope, .Ssm:
				waiting_join_begin(client, request.mini_game, screen)
			case .None:
				waiting_drop(client)
				enter_match_on_line(client, request.mini_game, screen)
			}
		case menu.Wait_Widget:
			widget_enter(client)
		case menu.Open_Limbo: // the in-game Gather tab's; the hub's popup is already open
		case menu.Refresh:
			online.browser_refresh(&client.browser, client.config.network.lobby)
		case menu.Use_Mod:
			mod_use(client, request.mods)
		case menu.Back: // the settings over a game's alone
		case menu.Quit:
			screen_switch(client, nil)
		}
		// A direct server join (or the gather's redirect) opens the match once its map is
		// in hand; the public queue's idle limbo waits in the hub for its popup's choice,
		// while the accept window opens the match (account_take_match).
		if _, still := client.screen.(^menu.Menu); still && !client.widget.active && menu.account_take_match(screen) {
			waiting_drop(client)
			enter_match_on_line(client, .None, screen)
		}
		// A redirect that couldn't connect lets the game window go back to the hub.
		if _, still := client.screen.(^menu.Menu); still && client.line.state == .Off && !screen.account.auto_queue {
			client.window_hold_until = 0
		}
	case ^match.Match:
		// the settings over it, if they are up, have the keys and the mouse; the match
		// plays on under them
		held := client.settings != nil
		handled := false
		if held {
			handled = settings_update(client)
			held = client.settings != nil
		}
		if !handled && !client.widget.active {
			ticks := ticks_owed(client, dt * f32(match.match_pace(screen)))
			switch request in match.match_update(screen, client.config, &client.sound, ticks, tick_fraction(client), dt, held) {
			case match.Open_Settings:
				settings_open(client, .Gather if request.gather else .Settings)
			case match.Leave:
				leave(client)
			case match.Quit:
				leave(client)
				screen_switch(client, nil)
			case match.Connect:
				leave(client)
				client.window_hold_until = rl.GetTime() + REDIRECT_HOLD_SECONDS
				connect(client, request.address, false, request.protocol)
			case match.Play_Demo:
				leave(client)
				demo_play(client, request.name)
			case match.Wait_Widget:
				widget_enter(client)
			case match.Play_Waiting:
				// The queue stays connected while the dedicated waiting server plays.
				leave_to_menu(client, true)
				if hub, is_menu := client.screen.(^menu.Menu); is_menu {
					waiting_join_begin(client, request.game, hub)
				}
			}
		}
	}
	accept_tick(client, now)
	online.line_flush(&client.line) // what the ticks said goes out now, not a tick late
	online.line_flush(&client.waiting_line)
}

draw :: proc(client: ^Client) {
	if client.widget.active {
		rl.ClearBackground(rl.Color{10, 13, 21, 255})
		widget_draw_client(client)
		return
	}
	if client.clip_render.active {
		clip_render_draw(client)
		return
	}
	switch screen in client.screen {
	case ^menu.Menu:   menu.menu_draw(screen, &client.ui)
	case ^match.Match:
		match.match_draw(screen, &client.ui, client.config)
		if client.settings != nil {
			ui.ui_fit(&client.ui, {0, 0, f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())}) // the whole window, not the match's view
			menu.menu_draw(client.settings, &client.ui)
		}
	}
}

// The match opened on the live line, whose map is in hand: a mini-game picked in the
// limbo popup, ACCEPT, or a direct join/redirect. `menu` (when it is the hub's) gives up
// its pending auto-queue; a mini-game's join action is sent once the match is up.
enter_match_on_line :: proc(client: ^Client, mini_game: online.Mini_Game, menu: ^menu.Menu) -> bool {
	online.line_hub_clear(&client.line) // the hub's chatter and a past round change don't flash in the new match
	playing := new(match.Match)
	if !match.match_join(playing, &client.line, client.config, client.mod, &client.sound) {
		free(playing)
		online.line_disconnect(&client.line)
		client.window_hold_until = 0
		return false
	}
	// JOIN PUBLIC GATHER's auto-queue may still be waiting for the gather state: carry it into
	// the match so a Map that arrived first doesn't lose it.
	if menu != nil {
		playing.auto_queue = menu.account.auto_queue
		menu.account.auto_queue = false
	}
	client.window_hold_until = 0
	screen_switch(client, playing)
	switch mini_game {
	case .Ssm, .Deathmatch, .Run, .Rope, .None:
	}
	return true
}

// ACCEPT: the six are queued and the accept window is open. The game window comes back
// (the widget has already left, the hub has opened the match, or the match is on screen),
// focused and on top for the window's run, and any in-game settings covering the popup
// close. A player not in the queue sees nothing.
accept_tick :: proc(client: ^Client, now: f64) {
	accepting := online.line_gather_accepting(&client.line)
	if accepting && !client.accept_seen {
		if client.settings != nil do settings_close(client)
		if playing, is_match := client.screen.(^match.Match); is_match {
			hud.menus_close_all(&playing.hud.menus) // ACCEPT is modal: the escape menu (or any) never covers it
		}
		window_raise(&client.window, now, ACCEPT_ATTENTION_SECONDS)
	}
	client.accept_seen = accepting
}

// The settings over the match (the main menu's own pages, in_game), from its escape
// menu: the mouse let go for them, as the main menu has it.
settings_open :: proc(client: ^Client, page := menu.Page.Settings) {
	if client.settings != nil do return
	client.settings = new(menu.Menu)
	menu.menu_init(client.settings, client.config, client.mod, client.last_map, &client.line, &client.browser, &client.catalog, in_game = true, page = page)
	cursor_follow(client.settings)
}

// The settings' frame: the keys and the mouse, and Back to game (or Escape) taken.
// Returns true when it handled something that changed the screen or the window (the
// Gather tab's WAIT IN WIDGET or QUEUE OPTIONS, or a gather redirect arriving over the
// settings): the match must not be updated on the screen that just went.
settings_update :: proc(client: ^Client) -> bool {
	#partial switch request in menu.menu_update(client.settings) {
	case menu.Back:
		settings_close(client)
	case menu.Wait_Widget:
		settings_close(client)
		widget_enter(client)
		return true
	case menu.Open_Limbo:
		settings_close(client)
		if playing, is_match := client.screen.(^match.Match); is_match {
			if playing.line == &client.waiting_line {
				// Over a dedicated waiting server: back to the hub's queue popup, with the
				// queue place kept, to pick another waiting game.
				leave(client)
			} else {
				playing.gather_limbo.open = true
			}
		}
		return true
	case menu.Connect:
		// A gather redirect (or a reconnect) arrived while the settings were over the
		// match: it leaves for the other server just as match_update's redirect does.
		settings_close(client)
		leave(client)
		client.window_hold_until = rl.GetTime() + REDIRECT_HOLD_SECONDS
		connect(client, request.address, request.queue_only, request.protocol)
		return true
	case menu.Enter_Match:
		// A dedicated waiting server picked from the in-game Gather tab: leave the current
		// match while keeping the gather queue, then open the waiting server's line.
		leave_to_menu(client, true)
		if hub, is_menu := client.screen.(^menu.Menu); is_menu {
			waiting_join_begin(client, request.mini_game, hub)
		}
		return true
	}
	return false
}

// The settings closed, and saved now rather than as the game closes; the mouse the
// match's again.
settings_close :: proc(client: ^Client) {
	if client.settings == nil do return
	menu.menu_destroy(client.settings)
	free(client.settings)
	client.settings = nil
	config_save(client.config)
	cursor_follow(client.screen)
}

// The main menu, its Offline Play on the map played last.
menu_open :: proc(client: ^Client) -> Screen {
	m := new(menu.Menu)
	menu.menu_init(m, client.config, client.mod, client.last_map, &client.line, &client.browser, &client.catalog, page = client.start_page)
	return m
}

// The mods `mods`, the top first, worn from now on over Classic, and kept in the config
// (it takes the list): the faces, the sounds and the menu's art loaded again from them,
// and the menu's art, the menu standing as it is. A match loads its own art as it
// starts.
mod_use :: proc(client: ^Client, mods: []string) {
	graphics := &client.config.graphics
	kept := make([]string, len(mods), virtual.arena_allocator(&client.config.arena))
	for name, i in mods {
		kept[i] = strings.clone(name, virtual.arena_allocator(&client.config.arena))
		delete(name)
	}
	delete(mods)
	graphics.mods = kept
	config_save(client.config)
	res.mod_destroy(&client.mod)
	client.mod = res.mod_make(res.MODS_DIR, graphics.mods)
	ui.ui_destroy(&client.ui)
	ui.ui_init(&client.ui, client.mod)
	sound.sound_destroy(&client.sound)
	sound.sound_init(&client.sound, client.mod)
	if m, is_menu := client.screen.(^menu.Menu); is_menu do menu.menu_mods_changed(m, client.mod)
	if client.settings != nil do menu.menu_mods_changed(client.settings, client.mod)
}

// The match over, whatever played it: its line closed, and the main menu back, on the
// map Offline Play last played.
leave :: proc(client: ^Client) {
	keep_queue := false
	if playing, is_match := client.screen.(^match.Match); is_match && playing.line == &client.waiting_line {
		keep_queue = true
	}
	leave_to_menu(client, keep_queue)
}

// The match over and the main menu back. `keep_queue` leaves the gather queue's own line
// alone: a waiting-room server match was played beside it and the queue place stays.
leave_to_menu :: proc(client: ^Client, keep_queue: bool) {
	if playing, is_match := client.screen.(^match.Match); is_match && playing.mode == .Offline && !playing.ssm_offline.active {
		delete(client.last_map)
		client.last_map = strings.clone(playing.map_name)
	}
	if keep_queue {
		waiting_drop(client)
	} else {
		online.line_disconnect(&client.line)
		waiting_drop(client)
	}
	client.window_hold_until = 0
	// Close the in-game settings before the new menu is made: its destroy releases the
	// package-level page state (news, clips, leaderboards) the new menu has just begun.
	settings_close(client)
	next := menu_open(client)
	if keep_queue && online.line_live(&client.line) {
		if m, is_menu := next.(^menu.Menu); is_menu do m.account.stay_in_hub = true
	}
	screen_switch(client, next)
}

// Who I am in the Hello: my name, the password to join with, my look, my secondary; no
// primary, which the weapons menu picks.
@(private = "file")
client_hello :: proc(client: ^Client, password: string, queue_only: bool) -> network.Msg_Hello {
	config := client.config
	hello := network.Msg_Hello {
		look      = match.look_of(config),
		primary   = .Punch,
		secondary = config.player.secondary_weapon,
		gear      = config.player.gear,
		queue_only = queue_only,
	}
	utils.short_string_set(&hello.name, config.player.name)
	utils.short_string_set(&hello.password, password)
	utils.short_string_set(&hello.token, config.account.token) // public servers ignore it; the gather server checks it
	return hello
}

// The line to `target` (host:port, with /password after it if the server asks one: else
// the config's), saying who I am in the Hello.
connect :: proc(client: ^Client, target: string, queue_only := false, protocol := network.Protocol.NMS) {
	if !queue_only {
		// A direct join is not the hub's queue wait: the map as it arrives opens the
		// match, including after leaving a waiting-room server (which kept the queue).
		if m, is_menu := client.screen.(^menu.Menu); is_menu {
			m.account.stay_in_hub = false
			m.account.limbo_open = false
			m.account.limbo_was_active = false
			m.account.limbo_was_accepting = false
		}
	}
	address, password, has_password := online.target_split(target)
	if !has_password do password = client.config.network.password
	online.line_connect(&client.line, address, client_hello(client, password, queue_only), protocol)
}

// The dedicated waiting-room server for `game`, as configured.
waiting_server_address :: proc(client: ^Client, game: online.Mini_Game) -> string {
	switch game {
	case .Deathmatch: return client.config.network.waiting_deathmatch
	case .Run:        return client.config.network.waiting_run
	case .Rope:       return client.config.network.waiting_rope
	case .Ssm:        return client.config.network.waiting_ssm
	case .None:
	}
	return ""
}

waiting_mode_name :: proc(game: online.Mini_Game) -> string {
	switch game {
	case .Deathmatch: return "deathmatch"
	case .Run:        return "Run"
	case .Rope:       return "Rope Run"
	case .Ssm:        return "Super Soldat Mates"
	case .None:
	}
	return "waiting-room"
}

// Drop the waiting-room server connection and any join to it still pending. The gather
// queue's line is untouched.
waiting_drop :: proc(client: ^Client) {
	online.line_disconnect(&client.waiting_line)
	client.waiting_join = .None
}

// A waiting-room join failed: show what the server said (or a fallback) on the hub and
// put the queue's limbo popup back so another game can be picked.
waiting_report_failure :: proc(client: ^Client, hub: ^menu.Menu) {
	reported := false
	for {
		said, ok := online.line_take_said(&client.waiting_line)
		if !ok do break
		if said.kind != .Warning do continue
		menu.account_status(hub, utils.short_string_text(&said.text), true)
		reported = true
	}
	if !reported do menu.account_status(hub, "Could not join the waiting-room server.", true)
	if online.line_gather_limbo(&client.line) || online.line_gather_accepting(&client.line) {
		hub.account.limbo_open = true
		hub.account.limbo_was_active = online.line_gather_limbo(&client.line)
		hub.account.limbo_was_accepting = online.line_gather_accepting(&client.line)
	}
}

// Connect the second line to one of the dedicated waiting-room servers. The gather queue
// line stays connected; the waiting match opens when that line's map is in hand.
join_waiting_server :: proc(client: ^Client, game: online.Mini_Game) -> bool {
	online.line_disconnect(&client.waiting_line)
	client.waiting_join = .None
	target := waiting_server_address(client, game)
	if target == "" {
		log.warnf("no %s waiting-room server is configured", waiting_mode_name(game))
		return false
	}
	address, password, has_password := online.target_split(target)
	if !has_password do password = client.config.network.password
	hello := client_hello(client, password, queue_only = false)
	client.waiting_join = game
	online.line_connect(&client.waiting_line, address, hello, .NMS)
	if client.waiting_line.state == .Off {
		client.waiting_join = .None
		return false
	}
	return true
}

// Pick a waiting-room server from the hub's limbo popup. On a refused connect, report
// it and restore the popup; on success, keep the hub open until the map arrives.
waiting_join_begin :: proc(client: ^Client, game: online.Mini_Game, hub: ^menu.Menu) -> bool {
	if online.line_gather_enter_now(&client.line) {
		// The gather started before the waiting server was picked: keep the queue's
		// ACCEPT path instead of joining a second server.
		waiting_drop(client)
		return false
	}
	if waiting_server_address(client, game) == "" {
		menu.account_status(hub, fmt.tprintf("Set the %s waiting-room server address first.", waiting_mode_name(game)), true)
		return false
	}
	if !join_waiting_server(client, game) {
		waiting_report_failure(client, hub)
		return false
	}
	hub.account.limbo_open = false
	hub.account.limbo_was_active = true
	hub.account.limbo_was_accepting = online.line_gather_accepting(&client.line)
	menu.account_status(hub, fmt.tprintf("Joining %s...", waiting_mode_name(game)), false)
	return true
}

// Open the match on one of the client's lines, once its map is in hand. Does not close
// the line on failure: callers decide whether the line is the queue's, to keep.
@(private = "file")
open_match_on :: proc(client: ^Client, n: ^online.Line) -> bool {
	online.line_hub_clear(n)
	playing := new(match.Match)
	if !match.match_join(playing, n, client.config, client.mod, &client.sound) {
		free(playing)
		return false
	}
	client.window_hold_until = 0
	screen_switch(client, playing)
	return true
}

// The gather queue's ACCEPT while a dedicated waiting-room match is on screen: drop the
// waiting server and open the gather match on the queue line, keeping its ACCEPT UI.
// Without the queue's map yet, fall back to the hub where the ACCEPT panel waits for it.
waiting_accept_switch :: proc(client: ^Client) -> bool {
	waiting_drop(client)
	if online.line_live(&client.line) && online.line_has_map(&client.line) {
		if open_match_on(client, &client.line) do return true
	}
	leave(client) // the current match is on the waiting line; the queue line stays
	return true
}

// A frame's transition for the dedicated waiting-room connection. Returns true when it
// opened or closed a match, so the frame's screen switch is skipped.
waiting_match_tick :: proc(client: ^Client) -> bool {
	#partial switch screen in client.screen {
	case ^menu.Menu:
		if client.waiting_join == .None do return false
		if online.line_gather_enter_now(&client.line) {
			waiting_drop(client) // the gather wins; the hub's ACCEPT path takes over
			return false
		}
		if client.waiting_line.state == .Off {
			waiting_drop(client)
			waiting_report_failure(client, screen)
			return true
		}
		if online.line_live(&client.waiting_line) && online.line_has_map(&client.waiting_line) {
			if open_match_on(client, &client.waiting_line) {
				client.waiting_join = .None
			} else {
				waiting_drop(client)
				waiting_report_failure(client, screen)
			}
			return true
		}
	case ^match.Match:
		if screen.mode != .Online || screen.line != &client.waiting_line do return false
		if online.line_gather_enter_now(&client.line) do return waiting_accept_switch(client)
	}
	return false
}

// The demo `name` played, from the menu; why not, on the menu's demos page, if it can't be.
demo_play :: proc(client: ^Client, name: string) {
	playing := new(match.Match)
	if error, ok := match.match_play_demo(playing, &client.line, name, client.config, client.mod, &client.sound); ok {
		log.infof("demo: playing %s", name)
		screen_switch(client, playing)
		return
	} else if m, is_menu := client.screen.(^menu.Menu); is_menu {
		menu.menu_demo_failed(m, error)
	}
	free(playing)
}

// The world the line's snapshots go into: the match's, while one plays on the line.
line_game :: proc(client: ^Client, n: ^online.Line) -> ^sim.Game {
	playing, is_match := client.screen.(^match.Match)
	return playing.game if is_match && playing.mode != .Offline && playing.line == n else nil
}

// The screen closed and `next` shown in its place, its time starting now, with the
// system cursor as it wants it.
screen_switch :: proc(client: ^Client, next: Screen) {
	settings_close(client) // the settings over a match go with it
	switch screen in client.screen {
	case ^menu.Menu:
		menu.menu_destroy(screen)
		free(screen)
	case ^match.Match:
		match.match_end(screen)
		free(screen)
		sound.sound_silence(&client.sound) // its jets and reloads end with it
	}
	client.screen = next
	client.accumulator = 0
	cursor_follow(next)
}

// How many ticks this frame owes: a whole tick comes out per tick, and the rest waits
// for the next frame.
ticks_owed :: proc(client: ^Client, dt: f32) -> int {
	client.accumulator = min(client.accumulator + f64(dt), MAX_FRAME)
	ticks := int(client.accumulator / TICK_SECONDS)
	client.accumulator -= f64(ticks) * TICK_SECONDS
	return ticks
}

// How far into the next tick the frame is, 0 to 1: how far the world is drawn from the
// last tick toward it.
tick_fraction :: proc(client: ^Client) -> f32 {
	return f32(client.accumulator / TICK_SECONDS)
}

// ---------------------------------------------------------------------------------
// The queue widget

// The client turned into the compact always-on-top queue bar while the public gather queue
// fills. The screen under it (the hub or the match) is frozen, not closed; the bar polls
// the line's gather state, the player drags the window, and the screen comes back when six
// are ready (ACCEPT), on OPEN, when the queue ends or when the line is lost.

// Into the widget: the match's keys are let go, any in-game settings close, and the
// system cursor comes back (the menu and the match hide it; the widget is dragged by it).
widget_enter :: proc(client: ^Client) {
	if client.widget.active do return
	if client.settings != nil do settings_close(client)
	if playing, is_match := client.screen.(^match.Match); is_match {
		input.input_release_all(&playing.input)
		hud.menus_close_all(&playing.hud.menus) // nothing under the widget comes back over ACCEPT
	}
	client.widget = {active = true}
	rl.EnableCursor()
	rl.ShowCursor()
}

// Out of the widget: the screen under it takes the cursor again; `raise_seconds` brings
// the window to the front (OPEN) or keeps it there (ACCEPT).
widget_leave :: proc(client: ^Client, now, raise_seconds: f64) {
	if !client.widget.active do return
	client.widget.active = false
	client.widget.dragging = false
	if raise_seconds > 0 do window_raise(&client.window, now, raise_seconds)
	cursor_follow(client.screen)
}

// Six are queued: the accept window opened while the widget was up. The window comes
// back as the game (the hub opens the match on the line if its map is in hand; while the
// map is still coming the hub's accept panel waits for it).
widget_restore_for_accept :: proc(client: ^Client, now: f64) {
	widget_leave(client, now, ACCEPT_ATTENTION_SECONDS)
	if m, is_menu := client.screen.(^menu.Menu); is_menu {
		if online.line_has_map(&client.line) {
			waiting_drop(client)
			enter_match_on_line(client, .None, m)
		} else {
			m.account.limbo_open = true // the hub's ACCEPT panel shows until the map is in hand
			window_raise(&client.window, now, ACCEPT_ATTENTION_SECONDS)
		}
	} else if _, is_match := client.screen.(^match.Match); is_match {
		window_raise(&client.window, now, ACCEPT_ATTENTION_SECONDS)
	}
}

// One widget frame for `-widgettest`: the drag and its numbers on stderr, no gather line.
widget_drag_frame :: proc(client: ^Client) {
	size := queue.widget_window_size(client.config.interface.widget_size)
	scale := queue.widget_scale(client.config.interface.widget_size)
	areas := client.window.widget_areas[:client.window.widget_area_count]
	if client.widget.dragging {
		pointer, down := window_pointer(client.window.widget_pos)
		if !down {
			client.widget.dragging = false
			fmt.eprintf("wtest: RELEASE pointer=%.0f,%.0f\n", pointer.x, pointer.y)
			actual := window_position_now(client.window.widget_pos)
			clamped := queue.widget_position_clamp(actual, size, areas)
			client.window.widget_pos = clamped
			if clamped != actual do window_drag_move(clamped)
			return
		}
		target := [2]i32{i32(pointer.x - client.widget.drag_offset.x), i32(pointer.y - client.widget.drag_offset.y)}
		target = queue.widget_position_clamp(target, size, areas)
		if target != client.window.widget_pos {
			window_drag_move(target)
			client.window.widget_pos = target
		}
		truth, ok := window_origin_probe()
		shown := truth
		if !ok do shown = {-1, -1}
		fmt.eprintf("wtest: drag pointer=%.0f,%.0f target=%d,%d x_truth=%d,%d\n", pointer.x, pointer.y, target.x, target.y, shown.x, shown.y)
		return
	}
	win := window_position_now(client.window.widget_pos)
	if client.window.purpose == .Widget do client.window.widget_pos = win
	pointer, _ := window_pointer(win)
	l := queue.widget_layout()
	mouse := [2]f32{pointer.x - f32(win.x), pointer.y - f32(win.y)} / scale
	fmt.eprintf("wtest: idle win=%d,%d pointer=%.0f,%.0f mouse=%.0f,%.0f | raylib %dx%d at %.0f,%.0f\n", win.x, win.y, pointer.x, pointer.y, mouse.x, mouse.y, i32(rl.GetScreenWidth()), i32(rl.GetScreenHeight()), rl.GetWindowPosition().x, rl.GetWindowPosition().y)
	if !rl.IsMouseButtonPressed(.LEFT) do return
	if !queue.widget_on_button(&l, mouse) {
		widget_monitors_refresh(&client.window)
		client.widget.dragging = true
		client.widget.drag_offset = {pointer.x - f32(win.x), pointer.y - f32(win.y)}
		fmt.eprintf("wtest: DRAG START win=%d,%d pointer=%.0f,%.0f drag_offset=%.0f,%.0f\n", win.x, win.y, pointer.x, pointer.y, client.widget.drag_offset.x, client.widget.drag_offset.y)
	}
}

// A frame of the widget: the line's gather state, the drag and the two buttons. The client
// moves the window itself everywhere - SetWindowPosition on Windows and plain X11,
// movewindowpixel under Hyprland, move absolute position over sway's IPC - so the window
// follows the pointer and its position is kept in window.widget_pos. Either way the bar
// stays on the desktop's monitors: every placement and drag is clamped to
// window.widget_areas, their usable rectangles, while a place covered by the monitors
// (including across a seam) is kept so the drag follows the pointer.
widget_update :: proc(client: ^Client, now: f64) {
	if widget_test {
		widget_drag_frame(client)
		return
	}
	online.line_poll(&client.line, nil) // only the queue's state: the frozen world is left as it was
	online.line_poll(&client.waiting_line, nil)
	if !online.line_live(&client.line) {
		widget_leave(client, now, 0) // the line is gone; the screen under it takes over
		return
	}
	if online.line_redirect_pending(&client.line) {
		widget_leave(client, now, 0) // the screen under it handles the gather redirect
		return
	}
	if online.line_gather_enter_now(&client.line) {
		widget_restore_for_accept(client, now)
		return
	}
	if !online.line_gather_limbo(&client.line) {
		widget_leave(client, now, 0) // unqueued, or in a mini-game no longer: back to the screen
		return
	}
	size := queue.widget_window_size(client.config.interface.widget_size)
	scale := queue.widget_scale(client.config.interface.widget_size)
	areas := client.window.widget_areas[:client.window.widget_area_count]
	if client.widget.dragging {
		// One pointer query gives both where the pointer is and whether the button is still
		// held; the window's own position is not needed while it follows the pointer.
		pointer, down := window_pointer(client.window.widget_pos)
		if !down { // the X mask too: a release that lands on another window never reaches the client
			client.widget.dragging = false
			// Where the window actually ended (the compositor moved it itself under Hyprland):
			// keep it on the monitors, and remember that place for the next visit.
			actual := window_position_now(client.window.widget_pos)
			clamped := queue.widget_position_clamp(actual, size, areas)
			client.window.widget_pos = clamped
			if clamped != actual do window_drag_move(clamped)
			return
		}
		target := [2]i32{i32(pointer.x - client.widget.drag_offset.x), i32(pointer.y - client.widget.drag_offset.y)}
		target = queue.widget_position_clamp(target, size, areas)
		if target != client.window.widget_pos {
			window_drag_move(target)
			client.window.widget_pos = target
		}
		return
	}
	// One window position read a frame: where the bar is remembered, and where the hit test
	// below measures from. The window's real origin rather than raylib's window position,
	// which lags behind a move the window manager made itself.
	win := window_position_now(client.window.widget_pos)
	if client.window.purpose == .Widget do client.window.widget_pos = win
	pointer, _ := window_pointer(win)
	m := queue.widget_model(&client.line)
	l := queue.widget_layout()
	mouse := [2]f32{pointer.x - f32(win.x), pointer.y - f32(win.y)} / scale // in the bar's design units
	if !rl.IsMouseButtonPressed(.LEFT) do return
	switch queue.widget_action_at(&m, &l, mouse) {
	case .Open:
		widget_leave(client, now, OPEN_ATTENTION_SECONDS)
	case .Leave_Queue:
		online.line_gather_action(&client.line, .Leave_Queue)
		widget_leave(client, now, OPEN_ATTENTION_SECONDS)
	case .None:
		if !queue.widget_on_button(&l, mouse) {
			// Read the monitors again as the drag starts: displays may have been plugged in,
			// unplugged or rearranged since the widget opened.
			widget_monitors_refresh(&client.window)
			client.widget.dragging = true
			client.widget.drag_offset = {pointer.x - f32(win.x), pointer.y - f32(win.y)}
		}
	}
}

widget_draw_client :: proc(client: ^Client) {
	m := queue.widget_model(&client.line)
	l := queue.widget_layout()
	scale := queue.widget_scale(client.config.interface.widget_size)
	mouse := rl.GetMousePosition() / scale
	queue.widget_draw(&client.ui, &m, &l, mouse, scale)
}

// ---------------------------------------------------------------------------------
// Discord

// What Discord shows: the menus, or a match as match.discord_activity tells it; the time
// counted from when that began, not from each map, but in a round the time it has left.
discord_update :: proc(client: ^Client) {
	showing := Showing.Menu
	playing, is_match := client.screen.(^match.Match)
	if is_match {
		switch playing.mode {
		case .Offline: showing = .Offline
		case .Online:  showing = .Online
		case .Demo:    showing = .Demo
		}
	}
	if client.showing != showing {
		client.showing = showing
		client.showing_since = time.time_to_unix(time.now())
	}
	now := time.time_to_unix(time.now())
	a: online.Discord_Activity
	if is_match {
		a = match.discord_activity(playing, now, client.showing_since, menu.VERSION_LABEL)
		// a server on the lobby's list that asks no password: a Join game button to it
		if playing.mode == .Online {
			address := utils.short_string_text(&client.line.address)
			if online.browser_open_to_all(&client.browser, address) do utils.short_string_set(&a.join, address)
		}
		// the round's end as it was said, while it is where it was give or take the second
		// the clock is between: not said again for that
		if was := client.discord.want.ends; a.ends != 0 && was != 0 && abs(a.ends - was) <= 2 do a.ends = was
	} else {
		a = {since = client.showing_since}
		utils.short_string_set(&a.details, "In the menus")
		utils.short_string_set(&a.icon_text, fmt.tprintf("Soldat Reloaded %s", menu.VERSION_LABEL))
	}
	online.discord_set(&client.discord, a)
	online.discord_pump(&client.discord, rl.GetTime(), client.config.interface.discord)
}

// ---------------------------------------------------------------------------------
// The window

// What the window is showing: the client hub (a share of its display, interface.hub_size),
// a game (the Graphics settings), or the queue widget (a compact bar, always on top,
// dragged anywhere).
Window_Purpose :: enum {
	Hub,
	Game,
	Widget,
}

// The most monitors whose usable areas the queue widget keeps while it is up. More
// monitors than this are ignored for clamping (the widget still runs on any of them).
WIDGET_MONITORS_MAX :: 16

// The window's settings as they were last applied.
Window :: struct {
	purpose:          Window_Purpose,
	mode:             res.Window_Mode,
	monitor:          i32, // the display it is on
	pos:              [2]i32, // where it was last placed (the hub's or a windowed game's top left)
	size:             [2]i32, // the hub's, a windowed game's, or the widget's pixel size
	widget_pos:       [2]i32, // the queue widget's place on the desktop, kept between visits
	widget_pos_known: bool,
	widget_areas:      [WIDGET_MONITORS_MAX][4]i32, // every monitor's usable area while the widget is up
	widget_area_count: int,
	vsync:            bool,
	fps:              i32, // the frames a second at most; 0 for no limit
	topmost:          bool, // over everything else, as the purpose and the settings ask
	opacity:          f32, // last applied: hub_opacity for the hub, 1 for a game, widget_opacity for the widget
	attention_until:  f64, // kept on top until then, for ACCEPT and a widget's OPEN
}

// What purpose the window has now: the queue widget while it is up, a game while a match
// is on screen (or a gather's redirect is connecting the worker), the hub otherwise.
window_purpose :: proc(client: ^Client, now: f64) -> Window_Purpose {
	if client.widget.active do return .Widget
	if client.clip_render.active do return .Game
	if client.window_hold_until > now do return .Game
	#partial switch _ in client.screen {
	case ^match.Match: return .Game
	case ^menu.Menu:   return .Hub
	}
	return .Hub
}

// The window at first: the client hub's size for the Graphics display and interface.hub_size.
// A game window is made from the Graphics settings as the first match opens; the queue
// widget is made from the hub or the game when the queue waits on the desktop.
window_open :: proc(window: ^Window, config: ^res.Client_Config) {
	graphics := &config.graphics
	// Always-run: while minimized the loop must keep polling the line, or the accept window
	// (which brings the game back) would never be seen. Undecorated from the first map:
	// some window managers (sway) ignore a decoration change after the window is mapped.
	flags := rl.ConfigFlags{.MSAA_4X_HINT, .WINDOW_UNDECORATED, .WINDOW_ALWAYS_RUN}
	if graphics.vsync do flags += {.VSYNC_HINT}
	rl.SetConfigFlags(flags)
	rl.InitWindow(menu.HUB_WINDOW.x, menu.HUB_WINDOW.y, "Soldat Reloaded")
	lock_keys_plain() // Caps Lock down while held, not while its lock is on
	when ODIN_OS != .Windows { // the badge as the window's icon; on Windows it is the executable's own
		icon := rl.LoadImage("data/icon.png")
		if icon.data != nil {
			rl.SetWindowIcon(icon)
			rl.UnloadImage(icon)
		}
	}
	rl.SetExitKey(.KEY_NULL) // Escape is the screens'
	window_native_setup() // Windows: a borderless window needs WS_EX_APPWINDOW to sit in the taskbar
	window^ = {purpose = .Hub, mode = .Windowed, monitor = -1, size = {-1, -1}, opacity = -1, vsync = graphics.vsync, fps = -1}
	window_follow(window, config, .Hub, rl.GetTime())
}

// The window as `purpose` asks it, and as the config has it: the hub a share of its display
// (interface.hub_size, 16:9, centred on the current display) with interface.hub_opacity; a
// game the Graphics settings' mode, display and resolution (opaque); the widget its bar
// (interface.widget_size) at its dragged place, always on top, with interface.widget_opacity.
// Vsync and the frame rate's limit follow too. True when its geometry changed, so the caller
// re-fits the UI to the new size.
window_follow :: proc(window: ^Window, config: ^res.Client_Config, purpose: Window_Purpose, now: f64) -> bool {
	graphics := &config.graphics
	iface := &config.interface
	changed := purpose != window.purpose
	count := rl.GetMonitorCount()
	monitor := menu.display_of(graphics)
	if monitor < 0 || monitor >= count do monitor = 0
	switch purpose {
	case .Hub:
		// The display the Graphics settings pick (0, the primary, by default): the one a
		// game opens on too, so returning from a game puts the hub back on that screen and
		// changing Monitor moves the hub there at once.
		size := hub_window_size(monitor, iface.hub_size)
		// A resize moves and rescales everything under the pointer, including the Hub size
		// slider that asked for it: wait for the mouse button to come up, or dragging the
		// slider would chase the pointer across the shrinking window. (Other purpose changes
		// apply at once.)
		holding_hub := purpose == .Hub && window.purpose == .Hub && rl.IsMouseButtonDown(.LEFT)
		if (purpose != window.purpose || monitor != window.monitor || size != window.size) && !holding_hub {
			window.pos = window_windowed(size, monitor)
			window.mode, window.monitor, window.size = .Windowed, monitor, size
			changed = true
		}
	case .Game:
		size := [2]i32{graphics.screen_width, graphics.screen_height}
		if purpose != window.purpose || graphics.window_mode != window.mode || monitor != window.monitor || (graphics.window_mode == .Windowed && size != window.size) {
			switch graphics.window_mode {
			case .Windowed:
				window.pos = window_windowed(size, monitor)
			case .Fullscreen:
				window_fullscreen(monitor)
				at := rl.GetMonitorPosition(monitor)
				window.pos = {i32(at.x), i32(at.y)}
			}
			window.mode, window.monitor, window.size = graphics.window_mode, monitor, size
			changed = true
		}
	case .Widget:
		// Entering it: at its last place, or the active display's top right the first time;
		// then widget_update moves it with the mouse, keeping window.widget_pos in step. The
		// bar may move between displays, but every placement stays on a monitor's usable
		// area, so monitors of different shapes can't strand it in a dead zone.
		size := queue.widget_window_size(iface.widget_size)
		if purpose != window.purpose {
			widget_monitors_refresh(window)
			areas := window.widget_areas[:window.widget_area_count]
			if !window.widget_pos_known {
				ax, ay, aw, ah := monitor_area(monitor)
				window.widget_pos = widget_default_position({ax, ay, aw, ah}, size)
				window.widget_pos_known = true
			}
			window.widget_pos = queue.widget_position_clamp(window.widget_pos, size, areas)
			window_widget_apply(window.widget_pos, size)
			window.pos = window.widget_pos
			window.mode, window.monitor, window.size = .Windowed, monitor, size
			changed = true
		}
	}
	window.purpose = purpose // the geometry above is the window's now; the rest may not be applied yet
	if graphics.vsync != window.vsync {
		if graphics.vsync do rl.SetWindowState({.VSYNC_HINT})
		else do rl.ClearWindowState({.VSYNC_HINT})
		window.vsync = graphics.vsync
	}
	fps := clamp(graphics.max_fps, menu.MAX_FPS_LOWEST, menu.MAX_FPS_HIGHEST) if graphics.fps_limit else 0
	// Always running keeps the line polled while minimized so ACCEPT can bring the window
	// back; the loop then draws at a quiet pace instead of the game's frame rate.
	if purpose != .Widget && rl.IsWindowMinimized() && (fps == 0 || fps > MINIMIZED_FPS) do fps = MINIMIZED_FPS
	if fps != window.fps {
		rl.SetTargetFPS(fps)
		window.fps = fps
	}
	// Kept on top: the queue widget always; a game while Keep window on top is on and it
	// has focus, or while ACCEPT or a widget's OPEN is bringing it back; the hub never
	// (except for that moment). Let go the moment it loses focus, so Alt+Tab brings the
	// window switched to in front of it rather than trapping it behind.
	want := purpose == .Widget || now < window.attention_until || (purpose == .Game && graphics.topmost && rl.IsWindowFocused())
	if want != window.topmost {
		if want do rl.SetWindowState({.WINDOW_TOPMOST})
		else do rl.ClearWindowState({.WINDOW_TOPMOST})
		window.topmost = want
	}
	// Opacity: the hub's and the widget's own percentages; a game window is opaque. (On a
	// native Wayland backend GLFW cannot set window opacity; X11/XWayland and Windows can.)
	want_opacity := f32(1)
	switch purpose {
	case .Hub:
		want_opacity = f32(clamp(iface.hub_opacity, res.CLIENT_HUB_OPACITY_LOWEST, res.CLIENT_HUB_OPACITY_HIGHEST)) / 100
	case .Widget:
		want_opacity = f32(clamp(iface.widget_opacity, res.QUEUE_WIDGET_OPACITY_LOWEST, res.QUEUE_WIDGET_OPACITY_HIGHEST)) / 100
	case .Game:
	}
	if want_opacity != window.opacity {
		window_apply_opacity(want_opacity)
		window.opacity = want_opacity
	}
	if changed do window_native_setup() // Windows: keep the taskbar entry after a style/geometry change
	return changed
}

// Hub size on `monitor`: interface.hub_size percent of that display, at the menu's 16:9
// design shape (menu.hub_window_size).
hub_window_size :: proc(monitor: i32, percent: i32) -> [2]i32 {
	return menu.hub_window_size(rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor), percent)
}

// The usable rectangle of `monitor` (x, y, width, height): the display without its panels
// and bars when the platform knows them (sway's workspace rect, Hyprland's reserved area),
// the whole display otherwise.
monitor_area :: proc(monitor: i32) -> (x, y, width, height: i32) {
	if area, ok := window_work_area(monitor); ok {
		if area[2] > 0 && area[3] > 0 do return area[0], area[1], area[2], area[3]
	}
	at := rl.GetMonitorPosition(monitor)
	return i32(at.x), i32(at.y), rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor)
}

// Every monitor's usable rectangle, in raylib's monitor order: the widget may move between
// displays, and clamping against all of them keeps it out of the dead space around
// mismatched monitors. Read once as the widget opens (not per frame: on sway and Hyprland
// a work area is a compositor query).
widget_monitors_refresh :: proc(window: ^Window) {
	window.widget_area_count = 0
	count := rl.GetMonitorCount()
	for i in 0 ..< min(count, WIDGET_MONITORS_MAX) {
		ax, ay, aw, ah := monitor_area(i32(i))
		if aw > 0 && ah > 0 {
			window.widget_areas[window.widget_area_count] = {ax, ay, aw, ah}
			window.widget_area_count += 1
		}
	}
	if window.widget_area_count == 0 {
		window.widget_areas[0] = {0, 0, max(rl.GetScreenWidth(), 1), max(rl.GetScreenHeight(), 1)}
		window.widget_area_count = 1
	}
}

// The queue widget's first place: the top right of the active display's usable area, a
// margin in, so a top bar doesn't cover its title line. window_follow clamps it too when
// the area is smaller than the bar.
widget_default_position :: proc(area: [4]i32, size: [2]i32) -> [2]i32 {
	return {area[0] + area[2] - size.x - queue.WIDGET_MARGIN, area[1] + queue.WIDGET_MARGIN}
}

// Bring the window back to the front for `seconds` (ACCEPT, a widget's OPEN): restored if
// minimized, focused, and kept above the other windows for the while even when Keep
// window on top is off (window_follow).
window_raise :: proc(window: ^Window, now, seconds: f64) {
	window.attention_until = max(window.attention_until, now + seconds)
	window_restore_raise()
}

// Windowed at `wanted`, borderless and centred in `monitor`'s usable area (below bars):
// the hub (sized from interface.hub_size) or a game's windowed resolution. No title bar or
// border, as the original's windowed window has none; the view is the window's own, whatever
// its size (draw/view.odin). Returns where it was put.
window_windowed :: proc(wanted: [2]i32, monitor: i32) -> (pos: [2]i32) {
	size := [2]i32{max(wanted.x, 1), max(wanted.y, 1)}
	area_x, area_y, area_w, area_h := monitor_area(monitor)
	if rl.IsWindowMinimized() do rl.RestoreWindow()
	when ODIN_OS == .Linux {
		window_leave_fullscreen() // out of a fullscreen game, as an ordinary borderless window
	}
	rl.SetWindowState({.WINDOW_UNDECORATED}) // borderless, as the fullscreen window is
	rl.SetWindowSize(size.x, size.y)
	// centred in the display's usable area; a window larger than it keeps its top left on it
	x := max((area_w - size.x) / 2, 0)
	y := max((area_h - size.y) / 2, 0)
	pos = {area_x + x, area_y + y}
	rl.SetWindowPosition(pos.x, pos.y)
	window_move_os(pos) // a window manager that ignores the client's position: ask it
	return
}

// Fullscreen. On Windows an ordinary window, undecorated and over the whole of its
// display, so it goes behind another as any window does: raylib's own fullscreen is
// GLFW's, which holds the window over every other there, even after Alt+Tab. On Linux
// such a window is still an ordinary one to the desktop, which keeps its panels and bars
// over it; only the window manager's fullscreen covers them, which raylib's borderless
// mode asks for, at the display's own mode, so nothing flickers. It covers the display
// the window is on, so the window is moved onto `monitor` first, out of the fullscreen
// if it was over another.
window_fullscreen :: proc(monitor: i32) {
	window_before_fullscreen() // Hyprland/sway: float, unpin/unstick before asking for fullscreen
	when ODIN_OS == .Linux {
		if rl.IsWindowMinimized() do rl.RestoreWindow()
		window_enter_fullscreen(monitor)
	} else {
		at := rl.GetMonitorPosition(monitor)
		rl.SetWindowState({.WINDOW_UNDECORATED})
		rl.SetWindowPosition(i32(at.x), i32(at.y))
		rl.SetWindowSize(rl.GetMonitorWidth(monitor), rl.GetMonitorHeight(monitor))
	}
}

// The queue widget's window: borderless, at `pos` and pixel `size`; window_follow keeps it
// on top. Out of a Linux borderless fullscreen first, as a windowed game window is.
window_widget_apply :: proc(pos: [2]i32, size: [2]i32) {
	if rl.IsWindowMinimized() do rl.RestoreWindow()
	when ODIN_OS == .Linux {
		window_leave_fullscreen()
	}
	rl.SetWindowState({.WINDOW_UNDECORATED})
	rl.SetWindowSize(size.x, size.y)
	rl.SetWindowPosition(pos.x, pos.y)
	window_move_os(pos) // a window manager that ignores the client's position: ask it
}

// The system cursor as `screen` wants it. The menu draws its own pointer where the
// system's is, so the system's is free but hidden. A match keeps its own cursor, moved
// by the mouse's motion (input.odin), so the system's is hidden and held in the window:
// it can't wander onto another display or click outside the game.
//
// It is set here, once the screen before is gone, and not by the screens themselves: the
// next screen is made before the last is closed, so a screen's closing undid what the
// next had set.
cursor_follow :: proc(screen: Screen) {
	switch _ in screen {
	case ^menu.Menu:
		rl.EnableCursor() // let go, if a match held it
		rl.HideCursor()
	case ^match.Match:
		rl.DisableCursor()
	}
}

config_save :: proc(config: ^res.Client_Config) {
	if !res.client_config_save(config, CONFIG_PATH) do log.errorf("could not write %s", CONFIG_PATH)
}
