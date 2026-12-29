package resources

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:strings"

import "../utils"

// The game's own settings, client.config.mjson at the install's root (config.odin): your
// soldier, the window and the effects, the sound, the server to join, Offline Play, the
// radio's calls, your mutes and the keys. Read as the game starts (the file made with
// the defaults if it isn't there), written as it closes. A setting the file doesn't hold
// keeps its default. Each setting's comment in the file is its `jsoncomment`.

CLIENT_CONFIG_HEADER :: `// Soldat Reloaded's settings: your soldier, the window and the effects, the sound and
// voice chat, the server to join, Offline Play, the radio's calls, your mutes and your keys.
//
// The game writes this file whole as it closes, with what the menus changed: each setting
// keeps the comment above it, but a comment of your own doesn't last. A setting left out
// keeps its default. A file that can't be read is left as it is, and the game plays by
// the defaults.
`

Client_Config :: struct {
	player:    Player_Settings `jsoncomment:"your soldier: your name, your look, your loadout"`,
	controls:  Control_Settings,
	graphics:  Graphics_Settings `jsoncomment:"the window, and what is drawn"`,
	interface: Interface_Settings `jsoncomment:"what the HUD shows, and the client hub's and queue widget's size and opacity"`,
	sound:     Sound_Settings,
	voice:     Voice_Settings `jsoncomment:"voice chat: how it is used, its devices and its loudness"`,
	network:   Network_Settings `jsoncomment:"the server to join, the lists to ask, and how the others are shown"`,
	demos:     Demo_Settings,
	offline:   Offline_Settings `jsoncomment:"a game against bots on this machine, alone"`,
	radio:     Radio_Settings `jsoncomment:"the radio menu's calls, and the places each can name"`,
	mutes:     Mute_Settings `jsoncomment:"the chat kept off your screen: kinds of it, and players by name"`,
	account:   Account_Settings `jsoncomment:"your optional Soldat Reloaded account: the session token the Gather and Account page keeps"`,
	binds:     map[string]string `jsoncomment:"your keys: a key to a command; an empty command lets one of the game's own go (client_config_bind)"`,
	ssm_binds: map[string]string `jsoncomment:"the SSM mini-game's own keys: a key to an SSM command (+ssm_left, +ssm_light, ...)"`,

	arena:     virtual.Arena `json:"-"`, // everything the config's strings and binds are allocated in
	broken:    bool `json:"-"`,          // its file couldn't be read, so it is never written over
	problem:   string `json:"-"`,        // what went wrong reading its file, for the menu to say; "" for nothing
}

Player_Settings :: struct {
	name:             string `jsoncomment:"your name"`,
	gostek:           Gostek `jsoncomment:"male, female, waifu, rat, furry or kang"`,
	shirt:            utils.Rgba `jsoncomment:"the shirt's colour, RRGGBB"`,
	pants:            utils.Rgba `jsoncomment:"the pants' colour, RRGGBB"`,
	skin:             utils.Rgba `jsoncomment:"the skin's colour, RRGGBB"`,
	hair:             utils.Rgba `jsoncomment:"the hair's colour, RRGGBB"`,
	jet:              utils.Rgba `jsoncomment:"the jet flame's colour, RRGGBB"`,
	hair_style:       Hair_Style `jsoncomment:"army; the male's dreadlocks, punk, mr_t or normal; the waifu's fringe or bob; mullet, wolfcut, baldcut, afro or emo. The rat and the furry wear only army, dreadlocks, punk, mr_t, mullet or wolfcut. The kang wears only army."`,
	hair_custom:      u8 `jsoncomment:"0 for a built-in hairstyle; otherwise the custom hair number shown in the Gostek page, loaded from gostek-gfx/poa-hair"`,
	head_style:       Head_Style `jsoncomment:"none; the male's helmet or hat; the waifu's own; or backwards_cap. The rat and the furry wear none."`,
	eyewear:          Eyewear `jsoncomment:"none or sunglasses"`,
	chain_style:      Chain_Style `jsoncomment:"none, dog_tags or gold_chain"`,
	secondary_weapon: Weapon `jsoncomment:"the secondary each round begins with: ussocom, knife, chainsaw, law or shuriken. The primary is picked anew each round, in the weapons menu."`,
	gear:            Gear `jsoncomment:"the boots: jets, or a rope where the server allows it"`,
}

Gostek :: enum {
	Male,
	Female,
	Waifu,
	Rat,
	Furry,
	Kang,
}

Hair_Style :: enum {
	Army,
	Dreadlocks,
	Punk,
	Mr_T,
	Normal,
	Fringe,
	Bob,
	Mullet,
	Wolfcut,
	Baldcut,
	Afro,
	Emo,
}

Head_Style :: enum {
	None,
	Helmet,
	Hat,
	Waifu,
	Backwards_Cap,
}

// What is worn over the eyes, by any style.
Eyewear :: enum {
	None,
	Sunglasses,
}

Chain_Style :: enum {
	None,
	Dog_Tags,
	Gold_Chain,
}

Control_Settings :: struct {
	sensitivity:       f32 `jsoncomment:"the mouse's speed"`,
	classic_mouse:     bool `jsoncomment:"the cursor moves once a tick, as Soldat 1.7.1's does: mouse motion gathered between ticks is applied at the tick's start and the cursor is drawn between the last two ticks, a constant speed a tick behind the mouse. Off, the cursor moves every frame and is drawn from the last tick's start toward it, faster through the tick"`,
	legacy_flag_throw: bool `jsoncomment:"jump and crouch held together (w+s) throw the flag too, as older versions did"`,
	prone_press:       bool `jsoncomment:"the prone key counts once each time it is pressed, however long it is held: down, and up only when pressed again. Off, a held key goes down and up over and over, as in Soldat"`,
	glide_roll:        bool `jsoncomment:"the airborne glide roll: in the air, holding Crouch + Left/Right + Jet starts one forward or backward roll per airtime that cuts momentum to a low drift and gentle fall. Off by default, as a legacy move; the server must also allow it (sv_downroll), and gathers always do"`,
}

// The mouse's speed the settings allow, its slider's and the `sensitivity` command's.
SENSITIVITY_LOWEST :: 0.1
SENSITIVITY_HIGHEST :: 5.0

// The map's polygons' saturation and brightness the settings allow, percent.
MAP_SATURATION_HIGHEST :: 200
MAP_BRIGHTNESS_LOWEST :: 25
MAP_BRIGHTNESS_HIGHEST :: 200

// The client hub's and the queue widget's size and opacity the settings allow, percent.
// The hub is a share of the display it is on, keeping the menu's 16:9 shape; the widget
// scales its 440 x 64 bar as a whole.
CLIENT_HUB_SIZE_LOWEST :: 30
CLIENT_HUB_SIZE_HIGHEST :: 100
CLIENT_HUB_OPACITY_LOWEST :: 20
CLIENT_HUB_OPACITY_HIGHEST :: 100
QUEUE_WIDGET_SIZE_LOWEST :: 70
QUEUE_WIDGET_SIZE_HIGHEST :: 150
QUEUE_WIDGET_OPACITY_LOWEST :: 20
QUEUE_WIDGET_OPACITY_HIGHEST :: 100

Graphics_Settings :: struct {
	mods:              []string `jsoncomment:"the mods the game looks and sounds like, over Classic (mods/classic/), the top first: each a .smod or a folder of mods/, by its name. A file is the first of them's that has it, else Classic's. Empty for Classic alone. Chosen on the Mods page, which uses them at once."`,
	screen_width:      i32 `jsoncomment:"the resolution's width: windowed, the window's; fullscreen, the world is drawn at it and scaled to the screen"`,
	screen_height:     i32 `jsoncomment:"the resolution's height"`,
	window_mode:       Window_Mode `jsoncomment:"windowed, or fullscreen: a window without borders over the whole screen"`,
	monitor:           i32 `jsoncomment:"the display the window is on, by its number from 0, the primary; one no longer plugged in reads as the primary"`,
	topmost:           bool `jsoncomment:"the game window stays over every other while it has focus (so a borderless window sits above the taskbar in play); off by default. It still drops behind on Alt+Tab. The queue widget is always on top"`,
	screen_fit:        Screen_Fit `jsoncomment:"how the world fits the screen where their shapes differ (a screen wider than 16:9 or narrower than 5:4, or a fullscreen resolution of another shape than the screen): letterbox, between black bars, as Soldat 1 shows it; or zoom, filling the screen, zoomed in on a wide one to show no more across than 16:9 does, a little less above and below"`,
	vsync:             bool `jsoncomment:"wait for the display's refresh"`,
	fps_limit:         bool `jsoncomment:"draw at most max_fps frames a second; false draws them as fast as they come"`,
	max_fps:           i32 `jsoncomment:"the frames drawn a second at most, while fps_limit is on"`,
	scenery:           bool `jsoncomment:"the scenery behind the map; false leaves it out, the middle and front scenery stay"`,
	trails:            bool `jsoncomment:"the streaks behind the bullets, grenades and rockets"`,
	smooth_polygons:   bool `jsoncomment:"the map's polygons with plain edges, without the edge texture along their outsides"`,
	weather:           bool `jsoncomment:"the map's weather: its rain, sandstorm or snow, and the wind"`,
	force_sky:         bool `jsoncomment:"the sky in forced_sky_top and forced_sky_bottom on every map instead of the map's own"`,
	forced_sky_top:    utils.Rgba `jsoncomment:"the forced sky's colour at the top, RRGGBB"`,
	forced_sky_bottom: utils.Rgba `jsoncomment:"the forced sky's colour at the bottom, RRGGBB"`,
	map_saturation:    i32 `jsoncomment:"the map's polygons' colours, percent: 100 as the map has them, 0 grey, up to 200 twice as vivid"`,
	map_brightness:    i32 `jsoncomment:"the map's polygons' brightness, percent: 100 as the map has them, from 25 to 200"`,
	force_polygon_color: bool `jsoncomment:"every polygon in forced_polygon_color over its texture instead of the map's own colours, each corner's opacity kept"`,
	forced_polygon_color: utils.Rgba `jsoncomment:"the forced polygons' colour, RRGGBB; white shows the texture as it is"`,
	grenade_color:     Maybe(utils.Rgba) `jsoncomment:"the grenades in this colour, RRGGBB, flat and solid; empty for their own art"`,
	hidden_hair:       []string `jsoncomment:"hairstyles not shown on other players, by name: a built-in one (army, dreadlocks, punk, mr_t, normal, fringe, bob, mullet, wolfcut, baldcut, afro, emo) or a custom POA hair's name from gostek-gfx/poa-hair (e.g. \"metal hair\"). A hidden hairstyle is drawn as the bald cut. Empty shows every hairstyle"`,
	air_wind_up:       Air_Style `jsoncomment:"a jump's wind-up drawn as Soldat 1's (classic) or as the new airborne clips (fluid): what is drawn alone, the game's moves and hitboxes are Soldat 1's either way"`,
	air_rising:        Air_Style `jsoncomment:"a soldier rising or hanging in the air after a jump, without jets: classic or fluid"`,
	air_falling:       Fall_Style `jsoncomment:"a soldier falling without jets: ballerina, Soldat 1's fall, or fluid"`,
	air_jetting:       Air_Style `jsoncomment:"a soldier jetting, up, down, forward or back: classic or fluid"`,
	air_recoil:        Air_Style `jsoncomment:"a shot's recoil, in the air and on the ground: classic, Soldat 1's recoil clips, or fluid, a short kick of the hands and elbows over the pose the soldier is in, prone shots too"`,
	hitboxes:          bool `jsoncomment:"each soldier's hit circles drawn over it, the ones that decide whether a shot hits: green the legs', yellow the chest's, red the head's, as the original counts them; the dashed ring a grenade's, a pixel wider"`,
	crosshair_color:   utils.Rgba `jsoncomment:"the aiming crosshair's colour, RRGGBB"`,
	crosshair_size:    i32 `jsoncomment:"the aiming crosshair's size, percent"`,
	cursor_color:      utils.Rgba `jsoncomment:"the menu cursor's colour, RRGGBB"`,
	cursor_size:       i32 `jsoncomment:"the menu cursor's size, percent"`,
	track_shot:        bool `jsoncomment:"the camera follows a Barrett shot fired scoped, until you stand up"`,
	screen_shake:      bool `jsoncomment:"others' shots in view shake the camera too, not only yours (cl_screenshake)"`,
	minigun_shake:     bool `jsoncomment:"others' minigun shots in view shake the camera, though screen_shake is off: the hail of one coming is felt"`,
}

// How a soldier in the air is drawn (air_animation.odin): as Soldat 1 draws it, or with
// the new airborne clips. The game plays Soldat 1's poses either way.
Air_Style :: enum {
	Fluid,
	Classic,
}

// The fall's own: Soldat 1's, its legs crossed as a dancer's, or the new clip.
Fall_Style :: enum {
	Fluid,
	Ballerina,
}

// How the world fits a screen past the original's shapes (draw.view_of).
Screen_Fit :: enum {
	Letterbox,
	Zoom,
}

Window_Mode :: enum {
	Windowed,
	Fullscreen, // borderless, over the whole screen; an older config's "borderless" reads as it
}

Interface_Settings :: struct {
	minimap:            bool `jsoncomment:"the minimap"`,
	time_left_position: Time_Left_Position `jsoncomment:"the time left in the round, and where: none, top_center, top_right (in a row left of the frame rate and the line's numbers), or both"`,
	local_time:         bool `jsoncomment:"your local time, in the top right, in a row left of the frame rate and the line's numbers"`,
	clock_24h:          bool `jsoncomment:"the time of day on a 24-hour clock (17:05:09), wherever it shows: the scoreboard, the top right, a taunt's {time}. Off, 5:05:09 PM"`,
	time_color:         utils.Rgba `jsoncomment:"the time left's colour, and the local time's, RRGGBB"`,
	show_fps:           bool `jsoncomment:"the frame rate, in the top right"`,
	show_ping:          bool `jsoncomment:"your ping, under it"`,
	show_loss:          bool `jsoncomment:"the share of the server's snapshots lost over the last second"`,
	show_jitter:        bool `jsoncomment:"how much the round trip varies"`,
	stats_color:        utils.Rgba `jsoncomment:"the frame rate's and the line's numbers' colour, RRGGBB"`,
	player_names:       bool `jsoncomment:"teammates' names at the screen's edge when out of view (everyone's, spectating)"`,
	team_names:         bool `jsoncomment:"teammates' names by them always, not only at the screen's edge when out of view (with player_names)"`,
	spectator_health:   bool `jsoncomment:"spectating, a bar of each living player's health over their head"`,
	name_color:         utils.Rgba `jsoncomment:"the colour of teammates' names, RRGGBB"`,
	carrier_color:      utils.Rgba `jsoncomment:"the colour of a teammate's name while they carry the flag, RRGGBB"`,
	scoreboard_mute:    bool `jsoncomment:"the mute sign by each name and team on the scoreboard, clicked to mute them"`,
	taunt_var_color:    utils.Rgba `jsoncomment:"the colour a taunt's variables ({time_left} and the rest) show in, in the console, RRGGBB"`,
	kill_color_mine:   Maybe(utils.Rgba) `jsoncomment:"the kill log colour for your own kills and deaths, RRGGBB; empty keeps the team's colour"`,
	kill_color_team:    Maybe(utils.Rgba) `jsoncomment:"the kill log colour for your teammates, RRGGBB; empty keeps the team's colour"`,
	kill_color_enemy:   Maybe(utils.Rgba) `jsoncomment:"the kill log colour for the enemy, RRGGBB; empty keeps the team's colour"`,
	kill_color_self:    Maybe(utils.Rgba) `jsoncomment:"the kill log colour for anyone's self-kill, RRGGBB; empty keeps the current gold"`,
	typing:             Typing_Style `jsoncomment:"over a player typing: off, dots (the original's) or typing, the word"`,
	typing_size:        i32 `jsoncomment:"the typing indicator's size, percent, 50 to 200"`,
	kill_log_length:    i32 `jsoncomment:"the kill log's lines, two a kill, 0 to 50; 0 shows none"`,
	kill_log_position:  Kill_Log_Position `jsoncomment:"where the kill log is: top_right (the original's), lower_right, or top_left, under the chat"`,
	kill_log_hide_mine: bool `jsoncomment:"your own kills and deaths kept out of the kill log while you play; the big words about them still show"`,
	console_lines:      i32 `jsoncomment:"how many console lines the HUD shows"`,
	lobby_bar:          bool `jsoncomment:"the public lobby's gather/deathmatch bar at the top of the screen"`,
	scale_interface:    bool `jsoncomment:"the HUD as big at any window size, as Soldat's Scale_Interface (on, the default); off, each part at the size it has in a 640 by 480 window, kept where it would be"`,
	discord:            bool `jsoncomment:"Playing Soldat Reloaded on your Discord profile, with the map and the server, while the Discord app runs here"`,
	clip_popup:         bool `jsoncomment:"the clip of the week popup as the game starts, when there is one; off never shows it"`,
	dismissed_clip_week: string `jsoncomment:"the week whose clip-of-the-week popup has been dismissed (\"Don't show me this again\"); empty for none. The client sets it itself"`,
	hub_size:           i32 `jsoncomment:"the client hub window's size, percent of the display it is on, keeping the menu's 16:9 shape: 100 fills the display, 60 is 60% (768x432 on a 1280x720 display); the game window still follows Graphics"`,
	hub_opacity:        i32 `jsoncomment:"the client hub window's opacity, percent: 100 is solid and the default, 80 lets the desktop show through; the game window stays opaque"`,
	widget_size:        i32 `jsoncomment:"the queue widget bar's size, percent: 100 is its 440x64 bar, smaller shrinks the whole bar and its text"`,
	widget_opacity:     i32 `jsoncomment:"the queue widget bar's opacity, percent: 100 is solid, 80 lets the desktop show through"`,
}

Typing_Style :: enum {
	Off,
	Dots,   // the original's
	Typing, // Typing...
}

Time_Left_Position :: enum {
	None,
	Top_Center,
	Top_Right, // by the frame rate and the line's numbers
	Both,
}

Kill_Log_Position :: enum {
	Top_Right, // the original's
	Lower_Right,
	Top_Left, // under the chat
}

Sound_Settings :: struct {
	volume:            i32 `jsoncomment:"0 to 100"`,
	battle_effects:    bool `jsoncomment:"a far shot or blast also plays its distant sound"`,
	explosion_effects: bool `jsoncomment:"a blast next to you rings your ears and muffles the rest for a few seconds"`,
	kill_confirm:      bool `jsoncomment:"a short confirmation sound when you kill an enemy, so a kill is known at once in the middle of the action; off by default"`,
	levels:            Sound_Levels `jsoncomment:"each kind of sound's own volume, 0 to 200 percent of the volume above: 100 as the game has it, 0 none"`,
}

// How voice chat is used: off, listen only, while the push-to-talk key is held, or always on.
Voice_Mode :: enum {
	Off,
	Listen_Only,
	Push_To_Talk,
	Open,
}

// Voice chat: whether it is on and how it is used, the microphone and the voice output's
// devices (by their names as the Voice settings list them; "" for the system's default),
// the microphone's gain and the voices' volume. Voice output has a device of its own; the
// game's own sounds stay on the system's default.
Voice_Settings :: struct {
	mode:          Voice_Mode `jsoncomment:"off (microphone and voice output both disabled); listen_only (hear others, microphone disabled); push_to_talk (hold the key bound to +voice, n by default, to speak); or open (your microphone is always on). In the lobby, waiting room and deathmatch everyone hears you; during team games and gathers only your teammates do"`,
	input_device:  string `jsoncomment:"the microphone's name, as the Voice settings list it; empty for the system's default"`,
	output_device: string `jsoncomment:"the voice output device's name, as the Voice settings list it; empty for the system's default. Voice chat alone uses it: the game's sounds play on the system's default output"`,
	input_gain:    i32 `jsoncomment:"the microphone's gain, percent: 0 to 200, 100 as it is"`,
	input_sensitivity: i32 `jsoncomment:"how quiet a sound from the microphone still reaches the others, 0 to 100: 100 transmits everything (the quietest background included), 0 only the loudest speech; the microphone's gain is applied on top"`,
	output_volume: i32 `jsoncomment:"the other players' voices' volume, percent: 0 to 100, 80 as it is"`,
}

// The kinds of sound a player sets the loudness of, each its own (Sound_Levels): each gun's
// shots, reload and draw, and the game's events. In Sound_Levels' order.
Sound_Group :: enum {
	Desert_Eagles,
	MP5,
	AK74,
	Steyr_AUG,
	Spas12,
	Ruger77,
	M79,
	Barrett,
	Minimi,
	Minigun,
	USSOCOM,
	Knife,
	Chainsaw,
	LAW,
	Grenades,
	Explosions,
	Distant_Battle,
	Hits,
	Headshots,
	Deaths,
	Ricochets,
	Shuriken,
	Kill_Confirm,
	Spawns,
	Flags,
	Pickups,
	Gun_Handling,
	Movement,
	Jets,
	World,
	Antics,
	Radio,
	Clock,
	Menus,
}

// A field each, in Sound_Group's order, which sound_levels reads them by.
Sound_Levels :: struct {
	desert_eagles:  i32 `jsoncomment:"the Desert Eagles: their shots and reload"`,
	mp5:            i32 `jsoncomment:"the HK MP5"`,
	ak74:           i32 `jsoncomment:"the AK-74"`,
	steyr_aug:      i32 `jsoncomment:"the Steyr AUG"`,
	spas12:         i32 `jsoncomment:"the Spas-12"`,
	ruger77:        i32 `jsoncomment:"the Ruger 77"`,
	m79:            i32 `jsoncomment:"the M79's shots and reload; its blasts are explosions"`,
	barrett:        i32 `jsoncomment:"the Barrett M82A1"`,
	minimi:         i32 `jsoncomment:"the FN Minimi"`,
	minigun:        i32 `jsoncomment:"the Minigun, its spin up and down too"`,
	ussocom:        i32 `jsoncomment:"the USSOCOM, drawn too"`,
	knife:          i32 `jsoncomment:"the combat knife, drawn and slashing"`,
	chainsaw:       i32 `jsoncomment:"the chainsaw"`,
	law:            i32 `jsoncomment:"the LAW, its charging too"`,
	grenades:       i32 `jsoncomment:"grenades pulled out, thrown and bouncing"`,
	explosions:     i32 `jsoncomment:"grenades' and the M79's and the LAW's blasts"`,
	distant_battle: i32 `jsoncomment:"far shots and blasts, with distant battle sounds on"`,
	hits:           i32 `jsoncomment:"a bullet into a soldier, living or dead"`,
	headshots:      i32 `jsoncomment:"a headshot, a head chopped off"`,
	deaths:         i32 `jsoncomment:"the dying, and the bodies falling"`,
	ricochets:      i32 `jsoncomment:"bullets off the map, whizzing past, a thrown gun striking"`,
	shuriken:       i32 `jsoncomment:"the shuriken's contact and deflection sounds"`,
	kill_confirm:   i32 `jsoncomment:"the kill confirmation sound, when it is on"`,
	spawns:         i32 `jsoncomment:"a soldier placed, and your own spawn's tune"`,
	flags:          i32 `jsoncomment:"the flags grabbed, captured, returned and fluttering"`,
	pickups:        i32 `jsoncomment:"a gun, a medikit or a grenade kit taken, kits landing"`,
	gun_handling:   i32 `jsoncomment:"changing and throwing guns, shells and clips falling, the scope"`,
	movement:       i32 `jsoncomment:"steps, jumps, crouching, going prone, rolls, landings"`,
	jets:           i32 `jsoncomment:"the jets"`,
	world:          i32 `jsoncomment:"the map's: the wind, lava, hurting and healing polygons, fire"`,
	antics:         i32 `jsoncomment:"an idle soldier's smoking, roaring and the rest"`,
	radio:          i32 `jsoncomment:"the radio's calls"`,
	clock:          i32 `jsoncomment:"the round's clock beeping"`,
	menus:          i32 `jsoncomment:"the menus' clicks"`,
}

#assert(size_of(Sound_Levels) == size_of([Sound_Group]i32))

// The levels by group, percent.
sound_levels :: proc(levels: ^Sound_Levels) -> ^[Sound_Group]i32 {
	return (^[Sound_Group]i32)(levels)
}

// Every sound as the game has it.
SOUND_LEVELS_DEFAULT :: Sound_Levels {
	desert_eagles = 100, mp5 = 100, ak74 = 100, steyr_aug = 100, spas12 = 100, ruger77 = 100, m79 = 100, barrett = 100,
	minimi = 100, minigun = 100, ussocom = 100, knife = 100, chainsaw = 100, law = 100, grenades = 100,
	explosions = 100, distant_battle = 100, hits = 100, headshots = 100, deaths = 100, ricochets = 100,
	shuriken = 100, kill_confirm = 100, spawns = 100,
	flags = 100, pickups = 100, gun_handling = 100, movement = 100, jets = 100, world = 100, antics = 100, radio = 100,
	clock = 100, menus = 100,
}

Network_Settings :: struct {
	server:     string `jsoncomment:"the server the main menu joins, host:port"`,
	password:   string `jsoncomment:"the password the main menu joins with; empty for none"`,
	lobby:      string `jsoncomment:"the lobby the server browser asks for its list"`,
	platform:   string `jsoncomment:"the Soldat Reloaded website and account API, https://soldat.c0ns.gripe"`,
	gather:     string `jsoncomment:"the public gather lobby the Gather page joins, host:port"`,
	gather_mach: string `jsoncomment:"the Mach (v0.14.0 wire) gather server the Gather page joins when MACH is chosen, host:port"`,
	gather_protocol_mach: bool `jsoncomment:"join the Mach (v0.14.0 wire) gather server; off joins the current NMS protocol"`,
	gather_backup: string `jsoncomment:"a fallback gather lobby, used when the first is unreachable; empty for none"`,
	gather_last: string `jsoncomment:"the gather server last joined, so a reconnect returns to its match first"`,
	waiting_deathmatch: string `jsoncomment:"the dedicated waiting-room deathmatch server, host:port"`,
	waiting_run: string `jsoncomment:"the dedicated waiting-room Run server, host:port"`,
	waiting_rope: string `jsoncomment:"the dedicated waiting-room Rope Run server, host:port"`,
	waiting_ssm: string `jsoncomment:"the dedicated Super Soldat Mates server, host:port"`,
	mods_index: string `jsoncomment:"the mods' catalogue the Mods page lists, a mods.json"`,
	smooth:     i32 `jsoncomment:"milliseconds a correction of another player is smoothed over; 0 snaps"`,
	interp:     i32 `jsoncomment:"ticks the others are shown behind the newest snapshot, at least, so jitter doesn't show; raised by itself while snapshots come late"`,
}

// Remember the last gather server joined, in the config's own arena.
client_config_set_gather_last :: proc(config: ^Client_Config, address: string) {
	config.network.gather_last = strings.clone(address, virtual.arena_allocator(&config.arena))
}

// Your account: the username and session token the client keeps between starts. The
// token is what the gather server verifies; the password is never kept by the client.
Account_Settings :: struct {
	username: string `jsoncomment:"your account's username, as the website knows it"`,
	token:    string `jsoncomment:"the session token from signing in on the Gather page; empty for signed out or a guest"`,
}

// The clip's video quality, used when its video is rendered on demand from the demo.
// Low, Medium, High, Very high and Ultra render at 480, 720, 960, 1280 or 1920 wide.
// Off is the old live-capture setting, carried to Medium when such a config is read.
Clip_Video_Quality :: enum {
	Off,
	Low,
	Medium,
	High,
	Very_High,
	Ultra,
}

Demo_Settings :: struct {
	record_rounds: bool `jsoncomment:"a demo of every round joined, into demos/"`,
	clip_seconds:  i32 `jsoncomment:"the clip key (clip) saves about this many seconds of the game just played as a demo, into demos/: 10 to 120; 0 keeps none, and no clip is taken"`,
	clip_video_quality: Clip_Video_Quality `jsoncomment:"the video's quality when rendered on demand from a clip's demo (RENDER VIDEO, EDIT, UPLOAD); nothing is captured while playing: low/medium/high/very_high/ultra render at 480/720/960/1280/1920 wide and 15/20/30/30/30 fps; height follows the window's shape; lower settings make smaller files"`,
}

CLIP_SECONDS_MAX :: 120

// Offline Play: capture the flag against bots, on this machine and no other, with no
// server. Its limits, its bots and its maps.
Offline_Settings :: struct {
	time_limit:         i32 `jsoncomment:"minutes a round lasts"`,
	capture_limit:      i32 `jsoncomment:"the captures that win a round"`,
	respawn_time:       i32 `jsoncomment:"seconds a soldier waits at least to be placed again after a death; with more players than seconds, the dead come back together, in waves two seconds apart"`,
	max_grenades:       i32 `jsoncomment:"the grenades a soldier carries at most, and is placed with"`,
	shuriken:           bool `jsoncomment:"the shuriken secondary is available (sv_shuriken): false gives it to nobody and greys it out in the weapons menu"`,
	rope:               bool `jsoncomment:"the rope gear replaces the jets for a soldier that chooses it; off, every soldier's boots are jets"`,
	aimbot_bots:        bool `jsoncomment:"the bots lead every shot as the game will fly it, at the head, the chest or the legs; false for the original's aim, a guess spread by each bot's accuracy"`,
	aimbot_miss_chance: i32 `jsoncomment:"with aimbot_bots, the percent of shots a bot of typical accuracy throws wide on purpose; a sharper bot fewer, a sloppier more, by its profile and the difficulty; 0 none"`,
	bots:               Bot_Settings `jsoncomment:"the bots on each team, how well they play, whether they talk"`,
	maps:               []string `jsoncomment:"the rotation, played in turn; none plays the last map again"`,
}

Radio_Settings :: struct {
	call_1:           Radio_Call `jsoncomment:"the first call: its name in the menu, and the three places it can name"`,
	call_2:           Radio_Call `jsoncomment:"the second"`,
	call_3:           Radio_Call `jsoncomment:"the third"`,
	weapons_first:    bool `jsoncomment:"with the weapons menu and the radio both open, the number keys pick a weapon; off, a radio call"`,
	close_on_weapons: bool `jsoncomment:"opening the weapons menu closes the radio"`,
}

Radio_Call :: struct {
	name:   string,
	places: [3]string,
}

// Your own mutes, on your screen alone: a server's are its admins'. A muted player's taunts
// and radio calls, said by a key and not typed, still come through, but for a
// spectator's while the spectators are muted.
Mute_Settings :: struct {
	everyone:     bool `jsoncomment:"everyone's chat"`,
	team:         bool `jsoncomment:"your team's"`,
	enemies:      bool `jsoncomment:"the other team's"`,
	spectators:   bool `jsoncomment:"the spectators', their taunts too"`,
	allow_taunts: bool `jsoncomment:"a muted player's taunts still reach you (not a muted spectator's); on by default"`,
	allow_radio:  bool `jsoncomment:"a muted player's radio calls still reach you (not a muted spectator's); on by default"`,
	players:      []string `jsoncomment:"these players', by name in any case, until unmuted"`,
}

LOBBY_URL :: "https://soldat.c0ns.gripe"
OLD_LOBBY_URL :: "https://soldatreloaded-lobby.fly.dev" // the lobbies before; a config naming one is moved to LOBBY_URL as it is read
OLD_LOBBY_URL_2 :: "https://sr-lobby.fly.dev"
PLATFORM_URL :: "https://soldat.c0ns.gripe"
GATHER_URL :: "soldat.c0ns.gripe:23076" // the current NMS gather server
GATHER_MACH_URL :: "soldat.c0ns.gripe:23074" // the Mach (v0.14.0 wire) gather server
WAITING_DEATHMATCH_URL :: "soldat.c0ns.gripe:23075" // the dedicated waiting-room deathmatch
WAITING_RUN_URL :: "soldat.c0ns.gripe:23077" // the dedicated waiting-room Run server
WAITING_ROPE_URL :: "soldat.c0ns.gripe:23078" // the dedicated waiting-room Rope Run server
WAITING_SSM_URL :: "soldat.c0ns.gripe:23079" // the dedicated Super Soldat Mates server
OLD_GATHER_URL :: "soldat.c0ns.gripe:23075" // the old public lobby default
OLD_GATHER_URL_2 :: "soldat.c0ns.gripe:23074"
OLD_GATHER_BACKUP_URL :: "soldat.c0ns.gripe:23076"
GATHER_BACKUP_URL :: ""
MODS_INDEX_URL :: "https://github.com/soldatreloaded/soldatreloaded-mods/releases/download/index/mods.json"

@(rodata)
DEFAULT_CLIENT_CONFIG := Client_Config {
	player = {
		name             = "Major",
		gostek           = .Male,
		shirt            = {0x30, 0x42, 0x89, 255},
		pants            = {0xFF, 0x00, 0x00, 255},
		skin             = {0xE6, 0xB4, 0x78, 255},
		hair             = {0x00, 0x00, 0x00, 255},
		jet              = {0x00, 0x00, 0x8B, 255},
		hair_style       = .Dreadlocks,
		head_style       = .None,
		chain_style      = .None,
		secondary_weapon = .Knife,
	},
	controls = {sensitivity = 1.0, classic_mouse = true, legacy_flag_throw = true, glide_roll = false},
	mutes = {allow_taunts = true, allow_radio = true}, // a muted player's taunts and radio still come through

	graphics = {
		screen_width      = 1600,
		screen_height     = 900,
		window_mode       = .Windowed,
		monitor           = 0,
		topmost          = false,
		screen_fit        = .Letterbox,
		fps_limit         = true,
		max_fps           = 500,
		scenery           = true,
		trails            = true,
		weather           = true,
		forced_sky_top    = {0, 0, 0, 255},
		forced_sky_bottom = {0, 0, 0, 255},
		map_saturation    = 100,
		map_brightness    = 100,
		forced_polygon_color = {255, 255, 255, 255},
		crosshair_color  = {255, 255, 255, 255},
		crosshair_size    = 100,
		cursor_color      = {255, 255, 255, 255},
		cursor_size       = 100,
		track_shot        = true,
	},
	interface = {
		time_color      = {170, 160, 200, 255}, // the scoreboard clock's
		stats_color     = {239, 170, 200, 255},
		show_ping       = true,
		player_names    = true,
		spectator_health = true,
		name_color      = {0x99, 0xDF, 0x99, 0xFF}, // as the HUD drew them
		carrier_color   = {0xDC, 0xDC, 0x33, 0xFF},
		scoreboard_mute = true,
		taunt_var_color = {0x8F, 0xE3, 0xFF, 0xFF},
		typing         = .Dots,
		typing_size     = 100,
		kill_log_length = 15,
		console_lines   = 6,
		lobby_bar       = true,
		scale_interface = true,
		discord         = true,
		clip_popup      = true,
		hub_size        = 100,
		hub_opacity     = 100,
		widget_size     = 100,
		widget_opacity  = 100,
	},
	sound = {volume = 50, levels = SOUND_LEVELS_DEFAULT},
	voice = {mode = .Push_To_Talk, input_gain = 100, input_sensitivity = 75, output_volume = 80},
	demos = {clip_seconds = 0, clip_video_quality = .Medium},
	network = {server = "127.0.0.1:23073", lobby = LOBBY_URL, platform = PLATFORM_URL, gather = GATHER_URL, gather_mach = GATHER_MACH_URL, gather_protocol_mach = false, gather_backup = GATHER_BACKUP_URL, waiting_deathmatch = WAITING_DEATHMATCH_URL, waiting_run = WAITING_RUN_URL, waiting_rope = WAITING_ROPE_URL, waiting_ssm = WAITING_SSM_URL, mods_index = MODS_INDEX_URL, smooth = 100},
	offline = {time_limit = 15, capture_limit = 10, respawn_time = 2, max_grenades = 2, shuriken = true, aimbot_miss_chance = 5, bots = {difficulty = 100, chat = true}},
	radio = {
		call_1 = {"Enemy flagger", {"up!", "middle!", "down!"}},
		call_2 = {"Friendly flagger", {"up!", "middle!", "down!"}},
		call_3 = {"Enemy spotted", {"up!", "middle!", "down!"}},
		weapons_first = true,
	},
}

// The game's own keys.
@(rodata)
DEFAULT_BINDS := [?][2]string {
	{"a", "+left"},
	{"d", "+right"},
	{"w", "+jump"},
	{"s", "+crouch"},
	{"x", "+prone"},
	{"mouse2", "+jet"},
	{"mouse1", "+fire"},
	{"space", "+throw"},
	{"e", "+flagthrow"},
	{"r", "+reload"},
	{"q", "+change"},
	{"f", "+drop"},
	{"escape", "escmenu"},
	{"tab", "weaponsmenu"},
	{"m", "teammenu"},
	{"f1", "fragsmenu"},
	{"f2", "statsmenu"},
	{"f3", "toggle ui_minimap"},
	{"f4", "screenshot"},
	{"f9", "togglewindow"},
	{"f7", "toggle lobbybar"},
	{"ctrl+f7", "minimize"},
	{"f10", "togglerecord"},
	{"f5", "clip"},
	{"f6", "demo_pause"},
	{"f8", "demo_fast"},
	{"leftarrow", "demo_tick_r -600"},
	{"rightarrow", "demo_tick_r 600"},
	{"v", "+radio"},
	{"n", "+voice"},
	{"shift+f1", "voice_muteself"},
	{"shift+f2", "voice_mute1"},
	{"shift+f3", "voice_mute2"},
	{"shift+f4", "voice_muteall"},
	{"shift+f5", "voice_deafen"},
	{"mouse3", "+emotes"},
	{"t", "chat"},
	{"y", "teamchat"},
	{"slash", "cmd"},
	{"f12", "say /yes"},
	{"f11", "say /no"},
	{"shift+equals", "volume +5"},
	{"shift+minus", "volume -5"},
	{"alt+shift+equals", "sensitivity +5"},
	{"alt+shift+minus", "sensitivity -5"},
	{"alt+1", "lobby_dm"},
	{"alt+2", "lobby_queue"},
	{"alt+3", "lobby_mates"},
	{"alt+4", "lobby_menu"},
	{"alt+q", "say_team Cover me!"},
	{"alt+w", "say_team Follow me!"},
	{"alt+e", "say_team Enemy at our base!"},
	{"alt+r", "say_team Defend the flag!"},
	{"alt+t", "say_team Attack!"},
	{"alt+z", "say_team Help!"},
	{"alt+x", "say_team Got the flag!"},
	{"alt+c", "say_team Flag carrier down!"},
	{"alt+a", "say Nice one!"},
	{"alt+s", "say Sorry!"},
	{"alt+d", "say Thanks!"},
	{"alt+f", "say Damn!"},
	{"alt+g", "say Hi!"},
	{"alt+h", "say Bye!"},
}

// The SSM mini-game's alternates: its own section on the Keybinds page. Fight Game
// weapons use the normal Soldat bindings above (LMB fire, RMB jet, Q change weapon, R
// reload, F drop/throw); these extra keys also fire (LMB/J/U), jet (RMB/Shift), drop/throw
// (M4/K), block (M5/L) and prone (X). Everything is rebindable like the game's own keys.
@(rodata)
SSM_DEFAULT_BINDS := [?][2]string {
	{"a", "+ssm_left"},
	{"leftarrow", "+ssm_left"},
	{"d", "+ssm_right"},
	{"rightarrow", "+ssm_right"},
	{"w", "+ssm_jump"},
	{"uparrow", "+ssm_jump"},
	{"s", "+ssm_crouch"},
	{"downarrow", "+ssm_crouch"},
	{"mouse1", "+ssm_light"},
	{"j", "+ssm_light"},
	{"mouse2", "+ssm_jet"},
	{"shift", "+ssm_jet"},
	{"mouse3", "+ssm_secondary"},
	{"u", "+ssm_secondary"},
	{"mouse4", "+ssm_heavy"},
	{"k", "+ssm_heavy"},
	{"f", "+ssm_kick"},
	{"c", "+ssm_kick"},
	{"mouse5", "+ssm_block"},
	{"l", "+ssm_block"},
	{"x", "+ssm_prone"},
}


// The defaults, and the file at `path` over them; the file made with the defaults if it
// isn't there. Where it isn't but `old_path` is (the JSON config of before), that is read
// instead, and `path` made from it. Free with client_config_destroy.
client_config_load :: proc(path: string, old_path := "") -> ^Client_Config {
	// The config is allocated inside its own arena, so one free takes all of it.
	config, _ := virtual.arena_growing_bootstrap_new_by_name(Client_Config, "arena")
	client_config_reset(config)
	from := path
	if !utils.file_exists(path) && old_path != "" && utils.file_exists(old_path) {
		log.infof("%s is made from %s, which is left as it is", path, old_path)
		from = old_path
	}
	arena := virtual.arena_allocator(&config.arena)
	switch result, dropped, line := config_read(from, config, arena, backup = true); result {
	case .Read:
		if lobby_moved(&config.network.lobby) do log.infof("%s: the lobby is %s now", path, LOBBY_URL)
		carried := mod_carried(from, config)
		unbound := vsync_unbound(config)
		if unbound do log.infof("%s: vsync is the graphics menu's alone now, its key let go (F4 takes the screenshot)", path)
		dropped_keys := settings_unbound(config)
		if dropped_keys do log.infof("%s: the keys that toggled the frame rate or the player names let go: they are the Settings page's", path)
		backup_carried := gather_backup_carried(from, config)
		lobby_moved := gather_lobby_moved(config)
		if lobby_moved do log.infof("%s: the gather lobby is %s now", path, GATHER_URL)
		bar_bound := lobby_bar_bind_carried(config)
		// Clips are rendered on demand now, so the old live-capture Off no longer means
		// anything: an existing Off becomes the default render quality, Medium.
		clip_quality_carried := config.demos.clip_video_quality == .Off
		if clip_quality_carried {
			config.demos.clip_video_quality = .Medium
			log.infof("%s: clip video is rendered on demand now; its old Off becomes Medium", path)
		}
		if from != path || carried || unbound || dropped_keys || backup_carried || lobby_moved || bar_bound || clip_quality_carried do client_config_save(config, path)
		if dropped > 0 {
			config.problem = fmt.aprintf("%d settings weren't understood and are at their defaults; the file as it was is %s.bak", dropped, from, allocator = arena)
		}
	case .Missing:
		client_config_save(config, path)
	case .Broken:
		config.broken = true
		config.problem = fmt.aprintf("%s has a mistake on line %d: on the defaults until it is fixed or deleted", from, line, allocator = arena)
	}
	return config
}

// The official gather server moved: the public server owns the queue/lobby now and the
// old gather servers are match workers. Move only the old official defaults (a custom
// address is the player's own). gather_last is kept: it may name the worker holding the
// player's reserved seat, and a stale worker is skipped when it refuses the connection.
@(private = "file")
gather_lobby_moved :: proc(config: ^Client_Config) -> bool {
	moved := false
	if config.network.gather == OLD_GATHER_URL || config.network.gather == OLD_GATHER_URL_2 {
		config.network.gather = GATHER_URL
		moved = true
	}
	if config.network.gather_backup == OLD_GATHER_BACKUP_URL {
		config.network.gather_backup = GATHER_BACKUP_URL
		moved = true
	}
	return moved
}

// An old config with its own gather server did not know the official backup server;
// don't silently send its players to soldat.c0ns.gripe when that server is busy.
@(private = "file")
gather_backup_carried :: proc(from: string, config: ^Client_Config) -> bool {
	if config.network.gather == GATHER_URL || config.network.gather_backup == "" do return false
	raw := utils.read_file(from, context.temp_allocator) or_return
	if strings.contains(string(raw), "gather_backup") do return false
	config.network.gather_backup = ""
	return true
}

// The one mod of a config from before the mods were stacked (graphics.mod), the only mod
// on in a config that has none on. True if there was one.
@(private = "file")
mod_carried :: proc(path: string, config: ^Client_Config) -> bool {
	if len(config.graphics.mods) > 0 do return false
	text := utils.read_file(path, context.temp_allocator) or_return
	Before :: struct {
		graphics: struct {
			mod: string,
		},
	}
	before: Before
	json.unmarshal(text, &before, .MJSON, context.temp_allocator)
	name := before.graphics.mod
	if name == "" || mod_builtin(name) || strings.equal_fold(name, "default") do return false
	mods := make([]string, 1, virtual.arena_allocator(&config.arena))
	mods[0] = strings.clone(name, virtual.arena_allocator(&config.arena))
	config.graphics.mods = mods
	log.infof("%s: the mod %s is the first of graphics.mods now", path, name)
	return true
}

// A lobby address of a config read, moved to LOBBY_URL if it is still the old lobby's
// (OLD_LOBBY_URL, with or without its last slash). True if it was. The client's and the
// server's alike.
lobby_moved :: proc(url: ^string) -> bool {
	for old in ([2]string{OLD_LOBBY_URL, OLD_LOBBY_URL_2}) {
		if url^ != old && url^ != strings.concatenate({old, "/"}, context.temp_allocator) do continue
		url^ = LOBBY_URL
		return true
	}
	return false
}

// The keys bound to `toggle r_swapeffect` let go: a stray press turned vsync on, and the
// config kept it. F4, where it was a default, takes the screenshot, as it now does by
// default. True if there were any.
@(private = "file")
vsync_unbound :: proc(config: ^Client_Config) -> (unbound: bool) {
	for {
		key, found := "", false
		for k, command in config.binds {
			if strings.equal_fold(strings.trim_space(command), "toggle r_swapeffect") {
				key, found = k, true
				break
			}
		}
		if !found do return
		if key == "f4" do config.binds[key] = "screenshot"
		else do delete_key(&config.binds, key)
		unbound = true
	}
}

// The keys bound to toggle the frame rate and the line's numbers (`toggle ui_info`, F5
// once a default) or the player names (`toggle ui_playernames`, F7), let go: they are
// the Settings page's, toggled by no key, and a stray press changed one that the
// config then kept. True if any were.
@(private = "file")
settings_unbound :: proc(config: ^Client_Config) -> bool {
	gone := make([dynamic]string, context.temp_allocator)
	for key, command in config.binds {
		word, _, setting := strings.partition(strings.trim_space(command), " ")
		setting = strings.trim_space(setting)
		if strings.equal_fold(word, "toggle") && (strings.equal_fold(setting, "ui_info") || strings.equal_fold(setting, "ui_playernames")) {
			append(&gone, key)
		}
	}
	for key in gone do delete_key(&config.binds, key)
	return len(gone) > 0
}

// F7 is the lobby bar's default key. An old config that still has F7 as minimize moves
// minimize to Ctrl+F7 and gives F7 to the lobby bar; a config missing F7 gets the new
// default. (A temporary local build put the lobby bar on F6 and demo_pause on Ctrl+F6;
// that is undone here too.)
@(private = "file")
lobby_bar_bind_carried :: proc(config: ^Client_Config) -> bool {
	changed := false
	if command, has := config.binds["f6"]; has && strings.equal_fold(strings.trim_space(command), "toggle lobbybar") {
		if ctrl, has_ctrl := config.binds["ctrl+f6"]; has_ctrl && strings.equal_fold(strings.trim_space(ctrl), "demo_pause") {
			config.binds["f6"] = "demo_pause"
			delete_key(&config.binds, "ctrl+f6")
			changed = true
		}
	}
	if command, has := config.binds["f7"]; has && strings.equal_fold(strings.trim_space(command), "minimize") {
		if _, has_ctrl := config.binds["ctrl+f7"]; !has_ctrl do config.binds["ctrl+f7"] = "minimize"
		config.binds["f7"] = "toggle lobbybar"
		changed = true
	}
	if _, has := config.binds["f7"]; !has {
		config.binds["f7"] = "toggle lobbybar"
		changed = true
	}
	return changed
}

// The command a key is bound to; none for a key the player has let go.
client_config_bind :: proc(config: ^Client_Config, key: string) -> (command: string, bound: bool) {
	command = config.binds[key] or_return
	return command, command != ""
}

// The config written to `path`, unless its file was broken. False, with the reason
// logged, if it can't be written.
client_config_save :: proc(config: ^Client_Config, path: string) -> bool {
	if config.broken do return true
	return config_write(path, config, CLIENT_CONFIG_HEADER)
}

client_config_destroy :: proc(config: ^Client_Config) {
	// the config itself is in the arena, so it is destroyed from a copy: destroying it in
	// place would write to the arena after its memory is gone
	arena := config.arena
	virtual.arena_destroy(&arena)
}

// The config at its defaults, in its own arena.
@(private = "file")
client_config_reset :: proc(config: ^Client_Config) {
	arena := config.arena
	config^ = DEFAULT_CLIENT_CONFIG
	config.arena = arena

	config.binds = make(map[string]string, virtual.arena_allocator(&config.arena))
	for bind in DEFAULT_BINDS {
		config.binds[bind[0]] = bind[1]
	}
	config.ssm_binds = make(map[string]string, virtual.arena_allocator(&config.arena))
	for bind in SSM_DEFAULT_BINDS {
		config.ssm_binds[bind[0]] = bind[1]
	}
}
