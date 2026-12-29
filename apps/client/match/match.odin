package match

// Being in a game, a match: the world being played (core/game, imported as `sim`), the
// camera and watching, dying and the weapons menu, the chat, the votes and the radio.
// Each tick it builds my command, steps the world, and hands what happened to the
// drawing, the sound and the HUD. Offline, online and a demo differ only in where the
// other players come from:
//
//   offline  this machine decides, and I play against bots (core/bots) on the limits and
//            the bots of the client config's `offline`; when a round is over the next
//            starts on the next of its maps, or the same one again
//   online   a server decides: the world is stepped from its word (online), each round's
//            world made for the map it names, and my soldier's state goes back to it
//   demo     a game recorded online plays again: its messages go down the same road the
//            line's do, my soldier steps on my commands as recorded, and I watch
//
//   match.odin     the match's life, its frames and ticks
//   offline.odin   Offline Play: the rounds, the bots, the placings
//   online.odin    on a server: the world from its word, what it says taken, the line's quality
//   chat.odin      the prompt, what is said and heard, the radio
//   commands.odin  what a key or the prompt's slash asks: the binds' commands
//   mutes.odin     my own mutes
//   watch.odin     the camera while I watch: whom it follows, the free camera, a tracked shot
//   demos.odin     a demo recorded as I play, and a demo played
//   hud.odin       the HUD: its facts each frame, the keys its menus take and their choices
//                  carried out, and when the weapons menu comes up by itself
//
// Uses: draw, hud, sound, input, online, demo. From the C client: most of main.c (tick,
// the camera, limbo, chat, votes, mutes, radio, demos, the HUD's data).

import sa "core:container/small_array"
import "core:fmt"
import "core:strings"
import "core:time/datetime"
import "core:time/timezone"

import rl "vendor:raylib"
import "vendor:raylib/rlgl"

import ai "../../../core/bots"
import sim "../../../core/game"
import net "../../../core/network"
import res "../../../core/resources"
import "../../../core/utils"
import "../demo"
import "../draw"
import "../hud"
import "../input"
import "../online"
import "../sound"
import "../ui"

Mode :: enum {
	Offline,
	Online,
	Demo,
}

// Which pick the Honour screen is making: one player to honour, or one to dishonour.
Gather_Honour_Mode :: enum {
	Honour,
	Dishonour,
}

Match :: struct {
	mode:       Mode,
	config:     ^res.Client_Config, // the client's, which outlives the match
	sounds:     ^sound.Sound,       // and its sound, for what is heard between ticks: the radio
	game:       ^sim.Game,
	me:         sim.Soldier_Id, // offline the first slot, the bots after me; online the server's
	line:       ^online.Line, // online and in a demo: the line, or the demo's
	maps:       []string, // offline: its own copies, played in turn
	map_index:  int,
	map_name:   string, // the one being played offline, which the menu is given back
	bot_teams:  [sim.MAX_PLAYERS]res.Team, // offline, each slot's bot's team, .None for none: the config's at the start, then /addbot's and /kick's
	map_asked:  string, // offline, /map's, which map_name is while it plays; its own copy
	art_map:    string, // the map whose art is loaded, with its folders of art: art_reload's, which a restart reloads nothing for
	mod:        res.Mod, // the art of each next map is the mod's
	art:        draw.Art,
	camera:     draw.Camera, // as the ticks move it
	seen:       draw.Camera, // as the frame draws it: between the last two ticks'
	sparks:    draw.Sparks,
	minimap:    draw.Minimap,
	canvas:     draw.Canvas, // the world at a resolution not the window's
	before:     draw.Snapshot, // the world a tick ago, which a frame blends from
	frame:      draw.Frame,    // what is drawn: the world between its last two ticks
	input:      input.Input,
	sequence:   u32, // my last command's
	voice_seq:  u16, // my last voice frame's, sent (voice.odin)
	voice_self_muted: bool, // Shift+F1: my microphone is not sent
	voice_deafened: bool, // Shift+F5: neither my microphone nor others' voices are active
	voice_muted: [sim.MAX_PLAYERS]bool, // Shift+F2/F3/F4: companions whose voice is not played
	voice_status_sent: bool, // my current voice state was sent to the live server
	voice_status_mic_muted: bool,
	voice_status_deafened: bool,
	hud:        hud.Hud,
	limbo:      Limbo,
	weapons_up: bool, // the weapons menu was up as the last frame's keys were read
	loadout:    sim.Loadout, // the weapons menu's picks: no primary (the fists) till one is this round; the secondary last picked, the config's till one is
	honour_preview: draw.Preview, // the Honour screen's gosteks, loaded as it is first shown
	honour_previewed: bool,
	ssm_art: draw.Ssm_Art, // SSM's Soldat spark sprites, loaded with the fighting screen
	ssm_art_loaded: bool,
	ssm_offline: Ssm_Offline, // local offline training against the Training Dummy
	ssm_view: SSM_View, // Super Soldat Mates real-map view, render-only
	gather_honour_mode: Gather_Honour_Mode, // which pick the Honour screen is making
	gather_vote_warning_seen: u16, // last map-vote second that played the warning
	map_start_warning_seen: u8, // last map-start second that played the warning
	pause_warning_seen: u8, // last pause-resume second that played the warning
	overlay_phase: net.Gather_Phase, // the gather phase the full-screen overlay fade follows
	overlay_tick: u32, // world tick when the current full-screen gather overlay appeared
	gather_limbo: Gather_Limbo, // the public queue's "what next" popup in the waiting room
	auto_queue: bool, // JOIN PUBLIC GATHER's public-queue join, carried over from the menu while the line comes up
	team_asked: Maybe(res.Team), // offline, chosen in the team menu, for the next tick to place me on
	suicide:    Maybe(bool), // offline, /kill or /brutalkill (true) said: my death, asked of the world at the next tick
	bots:       ai.Bots,
	profiles:   []res.Bot_Profile, // data/bots, the bots are dressed from
	dummies:    [sim.MAX_PLAYERS]Dummy, // offline, /dummies: soldiers flying up and down to try shots on
	chat:       Chat,
	radio:      Radio,
	emote_wheel: Emote_Wheel,
	speech:     [sim.MAX_PLAYERS]Speech, // what each said last, over their head
	killer:     Name_Text, // who killed me last, and whom I killed last: a taunt's {killer} and {victim}
	victim:     Name_Text,
	scoreboard_muted: [sim.MAX_PLAYERS]bool, // muted from the scoreboard, by slot: this session, the player there now (cleared as they leave)
	vote:       Vote_Seen,
	watch:      Watch,
	quality:    Line_Seen,
	playback:   Playback, // a demo playing
	recorder:   demo.Recorder, // online: the game recorded
	clips:      Clips, // online: the last seconds kept in memory, for the clip key
	record:     Record_Asked,
	render:     bool, // a clip is being rendered offline: demo bar hidden, game audio mixed for its MP4
	request:    Request, // what a command asked of the client, handed over at the frame's end
	settings:   bool, // the escape menu's Settings chosen: the settings asked of the client at the frame's end
	in_settings: bool, // the settings are over the match (match_update's held): my typing dots go up, so the others see I am away
	zone:       ^datetime.TZ_Region, // the local time zone, the HUD clock's; nil, and the clock is UTC
}

// What the match asks of the client.
Request :: union {
	Leave,
	Quit,
	Connect,
	Play_Demo,
	Open_Settings,
	Wait_Widget,
	Play_Waiting,
}

// Back to the main menu: the line, if any, closed.
Leave :: struct {}

// The game closed.
Quit :: struct {}

// The settings shown over the match, which plays on under them (the main menu's,
// in_game); my keys are held until they close. `gather` opens on the in-game Gather tab
// instead of Settings.
Open_Settings :: struct {
	gather: bool,
}

// The window turns into the draggable queue widget while the public queue fills.
Wait_Widget :: struct {}

// Join a dedicated waiting-room server from the queued match's in-game popup, keeping
// the gather queue connection alive.
Play_Waiting :: struct {
	game: online.Mini_Game,
}

// Off to the server at `address` (host:port), from here.
Connect :: struct {
	address: string, // the temp allocator's
	protocol: net.Protocol, // the wire to speak to it
}

// The demo `name` played in this match's place.
Play_Demo :: struct {
	name: string, // the temp allocator's
}

// A match on `maps` (names under data/maps) in turn, the first first, as the config's
// `offline` has it: the limits and the bots. False, with the reason logged, if the game
// or the first map can't be loaded.
match_start :: proc(match: ^Match, maps: []string, config: ^res.Client_Config, mod: res.Mod, sounds: ^sound.Sound) -> bool {
	if len(maps) == 0 do return false
	match.mode = .Offline
	match.config = config
	match.sounds = sounds
	match.game = new(sim.Game)
	if !sim.game_init(match.game, settings_from(config.offline), authority = true) {
		free(match.game)
		return false
	}
	match.game.settings.downroll = config.controls.glide_roll // the client's own legacy toggle
	match.maps = make([]string, len(maps))
	for name, i in maps do match.maps[i] = strings.clone(name)
	match.map_name = match.maps[0]
	bots_seat(match, config.offline.bots)
	match.mod = mod
	match_open(match)
	bots_join(match, config.offline)
	if !round_start(match) {
		match_end(match)
		return false
	}
	art_reload(match) // the first map's, and the sprites
	if !match.ssm_art_loaded {
		draw.ssm_art_load(&match.ssm_art)
		match.ssm_art_loaded = true
	}
	view_open(match, sounds)
	return true
}

// Local Run or Rope Run practice: the ordinary offline match machinery on one map with
// no bots. Its normal world carries the run rules and the course; no server or account
// is involved, so the result stays local.
match_start_run :: proc(match: ^Match, mode: sim.Game_Mode, map_name: string, config: ^res.Client_Config, mod: res.Mod, sounds: ^sound.Sound) -> bool {
	if !sim.mode_is_run(mode) do return false
	match.mode = .Offline
	match.config = config
	match.sounds = sounds
	match.game = new(sim.Game)
	settings := settings_from(config.offline)
	settings.mode = mode
	if !sim.game_init(match.game, settings, authority = true) {
		free(match.game)
		match.game = nil
		return false
	}
	match.game.settings.downroll = config.controls.glide_roll
	match.maps = make([]string, 1)
	match.maps[0] = strings.clone(map_name)
	match.map_name = match.maps[0]
	match.mod = mod
	match_open(match)
	if !round_start(match) {
		match_end(match)
		return false
	}
	art_reload(match)
	if !match.ssm_art_loaded {
		draw.ssm_art_load(&match.ssm_art)
		match.ssm_art_loaded = true
	}
	view_open(match, sounds)
	return true
}

// Offline SSM training: an ordinary local match is made so the HUD, input and preview
// resources exist, then the SSM practice simulation takes the screen instead of the
// captured-flag world. No server, account or gather queue is involved.
match_start_ssm :: proc(match: ^Match, map_name: string, config: ^res.Client_Config, mod: res.Mod, sounds: ^sound.Sound, fighter: net.SSM_Fighter, bots := 1) -> bool {
	if !match_start(match, []string{map_name}, config, mod, sounds) do return false
	if !ssm_offline_start(&match.ssm_offline, &match.game.resources, config.player.name, fighter, bots) {
		match_end(match)
		return false
	}
	return true
}

// A match on a server, or a demo's (`player`, which the match then owns), joined on the
// Map `n` has to be taken: the world made for it. False if its map can't be loaded.
match_join :: proc(match: ^Match, n: ^online.Line, config: ^res.Client_Config, mod: res.Mod, sounds: ^sound.Sound, player: ^demo.Player = nil) -> bool {
	match.mode = .Demo if player != nil else .Online
	match.config = config
	match.line = n
	match.mod = mod
	match.playback.player = player
	match.playback.speed = 1
	match.sounds = sounds
	match.game = new(sim.Game)
	if !sim.game_init(match.game, sim.DEFAULT_GAME_SETTINGS, authority = false) {
		free(match.game)
		if player != nil {
			demo.player_close(player)
			free(player)
		}
		match^ = {}
		return false
	}
	match_open(match)
	match.hud.menus.online = match.mode == .Online
	if !online.line_take_map(n) || !world_make(match) {
		match_end(match)
		return false
	}
	if !match.ssm_art_loaded {
		draw.ssm_art_load(&match.ssm_art)
		match.ssm_art_loaded = true
	}
	view_open(match, sounds)
	return true
}

match_end :: proc(match: ^Match) {
	recording_stop(match)
	clips_drop(match)
	clip_audio_unload() // a demo's voice track, if one was playing
	if match.sounds != nil {
		sound.ssm_stop_loops(match.sounds)   // the Super Soldat Mates's chainsaw/jet loops
		sound.voice_talk(match.sounds, false) // nothing more is captured
		sound.voice_clear(match.sounds)       // nor is anything queued still played
	}
	if match.line != nil {
		match.line.tap = nil
		match.line.tap_user = nil
	}
	if player := match.playback.player; player != nil {
		demo.player_close(player)
		free(player)
	}
	delete(match.playback.caps)
	input.input_stop(&match.input)
	ssm_view_destroy(match)
	if match.ssm_offline.active do ssm_offline_destroy(&match.ssm_offline)
	draw.minimap_destroy(&match.minimap)
	draw.canvas_destroy(&match.canvas)
	draw.art_destroy(&match.art)
	if match.honour_previewed {
		draw.preview_destroy(&match.honour_preview)
		match.honour_previewed = false
		match.honour_preview = {}
	}
	if match.ssm_art_loaded {
		draw.ssm_art_destroy(&match.ssm_art)
		match.ssm_art_loaded = false
	}
	match.gather_honour_mode = .Honour
	match.auto_queue = false
	hud.hud_destroy(&match.hud)
	timezone.region_destroy(match.zone)
	delete(match.profiles)
	if match.game != nil {
		sim.game_destroy(match.game)
		free(match.game)
	}
	delete(match.map_asked)
	delete(match.art_map)
	for name in match.maps do delete(name)
	delete(match.maps)
	delete(match.record.name)
	match^ = {}
}

// What the client's clock is to run this match at: a demo at its pace, held while
// paused, under the escape menu or seeking; anything else as it comes.
match_pace :: proc(match: ^Match) -> f64 {
	if match.mode != .Demo do return 1
	p := &match.playback
	if p.paused || p.seeking || .Escape in match.hud.menus.open do return 0
	return f64(clamp(p.speed, 0, 10))
}

// A frame: what the line brought taken, my keys and an open menu's, the ticks owed, the
// world `alpha` of the way into the next tick, and the camera after them. `held` (the
// settings are over the match), my keys are let go and none are read: the match plays
// on, my soldier standing.
match_update :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound, ticks: int, alpha, dt: f32, held := false) -> Request {
	match.request = nil
	match.in_settings = held
	draw.camera_fit(&match.camera, draw.view_of(&config.graphics))
	watch_zoom(match, dt, held) // spectating or a demo: the scroll's zoom over the view's
	if match.mode == .Online {
		if redirect, redirected := online.line_take_redirect(match.line); redirected {
			protocol := net.Protocol.Mach if config.network.gather_protocol_mach else .NMS
			return Connect{strings.clone(utils.short_string_text(&redirect.address), context.temp_allocator), protocol}
		}
		gather_warning_tick(match, sounds)
	}
	if match.mode != .Offline {
		if !online.line_joined(match.line) do return Leave{} // the line is lost, or the demo over
		if !take(match) do return Leave{} // a map that couldn't be loaded
		if match.auto_queue do match.auto_queue = online.gather_auto_queue_step(match.line)
		recording_follow(match)
	}
	gather_limbo_tick(match) // the queued player's popup: opens on entering limbo, closes out of it
	if held {
		input.input_release_all(&match.input)
	} else {
		keys(match, config, sounds)
	}
	if match.mode == .Online && !held do gather_panel_input(match)
	if match.mode == .Offline && !held && ssm_offline_active(match) do ssm_panel_input(match)
	if match.request != nil do return match.request

	if match.mode == .Demo && match.playback.seeking do demo_seek_run(match, sounds)
	for _ in 0 ..< ticks {
		if match.mode == .Demo && !demo_tick_ready(match) do return Leave{} // the demo is over
		tick(match, config, sounds)
	}
	if match.mode == .Demo && !match.render do clip_audio_follow(match) // its voice, in step after its ticks
	if match.mode != .Offline do line_second(match, dt)

	offsets: ^[sim.MAX_PLAYERS][2]f32
	if match.mode == .Online {
		stream := &match.line.stream
		online.line_smooth(match.line, dt, f32(config.network.smooth) / 1000)
		offsets = &stream.blend
	}
	match.art.air_styles = res.air_styles_of(&config.graphics) // as the menu has them now
	draw.frame_build(&match.frame, &match.before, match.game, alpha, offsets, &match.art)
	match.seen = draw.camera_between(match.camera, alpha)
	if match.request == nil && match.settings { // after the ticks, which the settings don't stop
		match.settings = false
		return Open_Settings{}
	}
	return match.request
}

// The world and the HUD in the view's area of the window, bars beside it if its shape is
// past the original's limits. The world is drawn at the view's resolution, through the
// canvas where that isn't the window's; the HUD always at the window's, to stay sharp.
match_draw :: proc(match: ^Match, u: ^ui.Ui, config: ^res.Client_Config) {
	view := draw.view_of(&config.graphics)
	area := view.area
	ui.ui_fit(u, area)
	overlay := ssm_overlay_active(match)
	if !overlay && match.sounds != nil do sound.ssm_stop_loops(match.sounds)
	view_world := false
	if overlay {
		if state := ssm_state_ptr(match); state != nil {
			sframe, _ := ssm_frame_view(match)
			view_world = ssm_view_update(match, state, &sframe, view)
		}
	}
	// Super Soldat Mates always draws the map's own sky and polygon colours: the client's
	// forced sky/polygon-colour settings are for the ordinary game, not the fight maps.
	draw_graphics := config.graphics
	if view_world {
		draw_graphics.force_sky = false
		draw_graphics.force_polygon_color = false
	}
	sky := draw.sky_of(&match.game.polymap, &config.graphics)
	if view_world do sky = draw.sky_of(&match.ssm_view.polymap, &draw_graphics)
	if !view_world do draw.minimap_fit(&match.minimap, &match.art, &match.game.polymap, u.scale, sky, draw.map_look_of(&config.graphics)) // into its own texture: before the scissor
	art, game, frame, sparks := &match.art, match.game, &match.frame, &match.sparks
	camera := match.seen
	if view_world {
		art, game, frame, sparks = &match.ssm_view.art, &match.ssm_view.game, &match.ssm_view.frame, &match.ssm_view.sparks
		camera = match.ssm_view.camera
	}
	direct := draw.view_direct(view)
	if !direct { // into the canvas too, before the scissor
		draw.canvas_fit(&match.canvas, view.size)
		draw.canvas_begin(&match.canvas)
		draw.draw_world(art, game, frame, sparks, camera, {0, 0, f32(view.size.x), f32(view.size.y)}, &draw_graphics, match.me)
		draw.canvas_end(&match.canvas)
	}
	rl.ClearBackground(rl.BLACK)
	rl.BeginScissorMode(i32(area.x), i32(area.y), i32(area.width), i32(area.height))
	defer rl.EndScissorMode()
	if direct {
		draw.draw_world(art, game, frame, sparks, camera, area, &draw_graphics, match.me)
	} else {
		draw.canvas_show(&match.canvas, area)
	}
	data := hud_data(match, config)
	rlgl.PushMatrix() // the HUD's units are from the view's top-left
	rlgl.Translatef(area.x, area.y, 0)
	if overlay {
		// SSM owns this player's screen: its fighting screen replaces the HUD and gather
		// panel; the Escape menu (leave, settings) still draws over it. A player staying
		// on the deathmatch keeps the normal HUD while SSM runs for others.
		ssm_draw(match, u, config, &data)
		hud.hud_draw_overlay_menus(u, &match.hud, &data)
	} else {
		hud.hud_draw(u, &match.hud, &data, &match.minimap)
		gather_panel_draw(match, u)
		if match.line != nil && match.line.gather_known && match.line.gather.phase == .Vote && data.prompt.mode != .None {
			hud.prompt_draw_over(u, &data)
		}
	}
	gather_limbo_draw(match, u) // the queued player's "what next" popup, over the HUD or the SSM screen
	rlgl.DrawRenderBatchActive()
	rlgl.PopMatrix()
	// The fighting screen's shapes are wound either way: culling comes back only once the
	// batch that drew them has gone out.
	if overlay do rlgl.EnableBackfaceCulling()
}

// What every match has, whatever plays it: the sparks, the HUD.
@(private = "file")
match_open :: proc(match: ^Match) {
	match.art.air_tuning = res.AIR_TUNING
	draw.sparks_init(&match.sparks)
	hud.hud_init(&match.hud, match.mod)
	match.zone, _ = timezone.region_load("local")
	match.chat.big_scroll = 0
	match.loadout = {.Punch, match.config.player.secondary_weapon, match.config.player.gear} // the settings' secondary and boots, as I join; my picks after
	match.voice_seq = 0
}

// The view on the world as it begins: the camera on me, the mouse the game's, and the
// first placings seen and heard.
@(private = "file")
view_open :: proc(match: ^Match, sounds: ^sound.Sound) {
	draw.camera_fit(&match.camera, draw.view_of(&match.config.graphics))
	draw.camera_place(&match.camera, match.game.world.soldiers[match.me].body.pos)
	match.seen = match.camera
	input.input_start(&match.input, match.camera.view)
	shown(match, match.config, sounds)
}

// The keys this frame: the prompt's while a line is typed, an open menu's or the radio's
// numbers, and the binds' commands.
@(private = "file")
keys :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	scoreboard_mute_take(match) // a mute a scoreboard click asked for last frame
	demo_bar_take(match) // and what the demo bar asked
	// While SSM runs, the Escape menu keeps to leaving, changing team and the settings:
	// the map and kick windows open votes and the prompt under the fight.
	match.hud.menus.online = match.mode == .Online && !ssm_overlay_active(match)
	if ssm_overlay_active(match) {
		ssm_keys(match, config, sounds)
		return
	}
	typing := prompt_up(match)
	if typing do typing = chat_keys(match, config) // false once a click closed it, which the game takes
	menu := hud.menus_any_open(&match.hud.menus)
	controls := match.hud.menus.open & {.Weapons, .Team} == {} // either holds my soldier still (Control.pas)
	// an open menu has the number keys; but without `weapons_first`, the weapons menu
	// alone leaves the radio its calls' plain digits
	weapons_only := match.hud.menus.open == {.Weapons}
	radio := match.radio.open && !typing && (!menu || (weapons_only && !config.radio.weapons_first))
	before := match.input.cursor // the aim, held while the emote wheel is up
	actions := input.input_poll(&match.input, config, match.camera.view, menu, RADIO_CALLS if radio else 0, typing, controls)
	// the open scoreboard owns the left button, for muting a player or a team: no firing
	// and a demo's bar, under the pointer or dragged: its clicks go round no players
	if match.hud.scoreboard || match.hud.demo_bar.hot || match.hud.demo_bar.dragging {
		match.input.held -= {.Fire}
		match.input.pressed -= {.Fire}
	}
	emote_wheel_keys(match, config, before)
	menus_follow(match)
	radio_took := false
	if radio {
		if digit, chosen := input.input_radio_digit(config, RADIO_CALLS); chosen {
			radio_choose(match, digit)
			radio_took = true
		}
	}
	// the weapons menu come up with a number key already held (a round begun, a first
	// spawn): the key is its pick, as pressed now. Held through the menu's coming, it never
	// went down while the menu was up, and the soldier spawned with no gun.
	weapons_up := .Weapons in match.hud.menus.open
	just_up := weapons_up && !match.weapons_up
	match.weapons_up = weapons_up
	if !typing && menu {
		taken := input.input_menu_keys(&match.input)
		if radio_took do taken.digit = nil // the press was the radio's, not a weapon too
		if just_up && taken.digit == nil && !radio_took {
			if digit, held := input.input_held_digit(&match.input); held do taken.digit = digit
		}
		if menu_keys(match, config, sounds, taken) {
			match.request = Leave{}
			return
		}
	}
	// a bind may hold several commands, divided by ';' (a taunt that emotes and says a line)
	for action in sa.slice(&actions) {
		rest := action
		for rest != "" {
			part, _, after := strings.partition(rest, ";")
			command_run(match, strings.trim_space(part))
			rest = after
		}
	}
}

// One tick: the world stepped (by its own lights offline, by the server's word online, by
// the demo's), then what that made seen and heard.
@(private = "package")
tick :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	match.camera.prev = match.camera.pos
	input.input_tick_begin(&match.input, config.controls.classic_mouse)
	if match.mode == .Offline && match.ssm_offline.active {
		ssm_offline_tick(match)
		return
	}
	mine: sim.Command
	switch match.mode {
	case .Offline:
		if sim.round_over(&match.game.round) {
			next_round(match)
		} else {
			mine = offline_step(match, config)
		}
	case .Online, .Demo:
		mine = online_step(match, config)
	}
	shown(match, config, sounds)
	if match.mode != .Demo do limbo_tick(match)
	watch_tick(match, mine)
	camera_tick(match)
	chat_tick(match)
	voice_tick(match, config, sounds)
	ssm_tick(match) // the fighting input, every tick while a match is fought
}

// What the tick decided and did, seen and heard: the sparks, the sounds and the HUD's
// feed, from its events and rulings; and a round's end. Nothing while a demo seeks:
// its ticks run unseen and unheard.
@(private = "package")
shown :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	game := match.game
	for &soldier, id in game.world.soldiers do draw.air_transition_step(&match.art.air_transitions[id], &soldier, match.art.air_tuning, 1.0/60, &match.before.soldiers[id], game.resources.animations)
	for &soldier, id in game.world.soldiers do if !soldier.active {
		match.scoreboard_muted[id] = false // a slot's scoreboard mute goes when its player leaves, not onto the next in it
		match.voice_muted[id] = false
	}
	match.art.air_styles = res.air_styles_of(&config.graphics)
	// after the airborne poses' blend, whose head the hair hangs from; online, where the
	// head is drawn, the corrections eased (frame_build's offsets)
	offsets := &match.line.stream.blend if match.mode == .Online else nil
	draw.poa_hair_tick(&match.art, game, false, match.me, offsets, config.graphics.hidden_hair)
	names := soldier_names(match)
	match.hud.feed.console_length = int(config.interface.console_lines)
	match.hud.feed.kill_length = int(config.interface.kill_log_length)
	// the kill log's own colours are the viewer's own relation to the players, so only while
	// playing: watching a demo or spectating keeps the team colours
	me_now := &game.world.soldiers[match.me]
	match.hud.feed.kill_recolor = match.mode != .Demo && me_now.active && me_now.team != .None && me_now.team != .Spectator
	match.hud.feed.kill_hide_mine = config.interface.kill_log_hide_mine && match.hud.feed.kill_recolor // "mine" only while playing, as the colours
	match.hud.feed.kill_mine = maybe_color(config.interface.kill_color_mine)
	match.hud.feed.kill_team = maybe_color(config.interface.kill_color_team)
	match.hud.feed.kill_enemy = maybe_color(config.interface.kill_color_enemy)
	match.hud.feed.kill_self = maybe_color(config.interface.kill_color_self)
	if !match.playback.seeking {
		draw.sparks_tick(&match.sparks, game, &match.art, offsets, &match.before) // the round standing, the sparks hang too
		_, playing := game.round.phase.(sim.Playing)
		if config.graphics.weather && playing {
			draw.sparks_weather(&match.sparks, &game.polymap, match.camera, game.world.tick)
		}
		// heard from whom the camera follows: me, the player I watch, or the free camera.
		// my own sounds are the point of view's, so a demo hears the watched player's
		// while rendering a clip, its game audio is mixed up to this tick's start, before
		// this tick's sounds; live play no longer mixes a rolling clip soundtrack
		if match.render && sounds != nil do sound.clip_audio_advance(sounds, match.clips.ticks)
		sound.sound_tick(sounds, game, point_of_view(match), watched(match), match.camera.pos, &match.sparks)
	}
	match.hud.feed.var_color = rl.Color(config.interface.taunt_var_color)
	hud.feed_tick(&match.hud.feed, game, &names, point_of_view(match))
	taunt_kills_seen(match, &names)
	if ended, is_ended := game.round.phase.(sim.Ended); is_ended && ended.countdown == sim.ROUND_END_TICKS && match.mode == .Offline {
		hud_round_ended(match) // online the server says so (Map_Change)
	}
}

// A configured colour, if the player set one, as the HUD's own type.
@(private = "file")
maybe_color :: proc(c: Maybe(utils.Rgba)) -> Maybe(rl.Color) {
	if v, ok := c.?; ok do return rl.Color(v)
	return nil
}

// The art of the map now played, its minimap with it: the map's own loaded anew, the
// sprites kept, which are the mods' whatever the map (loading those again, heavy mods
// took seconds a map change). Nothing anew for the map already loaded, restarted; the
// sprites too if there are none yet, the first map of a join.
@(private = "package")
art_reload :: proc(match: ^Match) {
	dirs := map_art_dirs(match)
	name := match.map_name if match.mode == .Offline else utils.short_string_text(&match.line.map_name)
	key := strings.join({name, dirs[0], dirs[1]}, "\x00", context.temp_allocator)
	loaded := match.art.sprite_atlas.side != 0
	if loaded && key == match.art_map do return
	delete(match.art_map)
	match.art_map = strings.clone(key)
	if loaded {
		draw.art_map_destroy(&match.art)
		draw.art_map_load(&match.art, match.mod, &match.game.polymap, dirs[:])
	} else {
		draw.art_load(&match.art, match.mod, &match.game.polymap, dirs[:])
	}
	draw.minimap_destroy(&match.minimap) // drawn again for the new map
}

// The folders of the map now played's own art: offline the map's name is the match's,
// else the line's.
@(private = "file")
map_art_dirs :: proc(match: ^Match) -> [2]string {
	name := match.map_name if match.mode == .Offline else utils.short_string_text(&match.line.map_name)
	return online.map_art_dirs(name)
}

// Everyone's name, which the bots go by to know their friends and tell their kills, and
// the HUD shows: mine as I go by, the bots' by their profiles offline, the server's
// roster online, a demo's recorder by its header.
soldier_names :: proc(match: ^Match) -> (names: [sim.MAX_PLAYERS]string) {
	switch match.mode {
	case .Offline:
		for &brain, id in match.bots.brains {
			if brain.active do names[id] = utils.short_string_text(&brain.profile.name)
		}
		dummies_name(match, &names)
	case .Online, .Demo:
		stream := &match.line.stream
		for id in 0 ..< sim.MAX_PLAYERS {
			heard := utils.short_string_text(&stream.names[id])
			names[id] = heard if heard != "" else fmt.tprintf("Player %d", id + 1)
		}
	}
	names[match.me] = match.config.player.name
	if match.mode == .Demo do names[match.me] = utils.short_string_text(&match.playback.player.header.name)
	return
}
