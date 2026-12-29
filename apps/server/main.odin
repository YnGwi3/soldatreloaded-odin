package server

// The server, headless: a console around a hosted game (server.odin), and a loop that pumps
// it until it is told to stop. It reads its config, loads the map, listens on its port,
// gives everyone who says Hello a soldier, plays the bots asked for, ticks the world
// with authority, and stops on `quit` or Ctrl-C.
//
// It runs from the install's root (assets/ in this repository), as the client does, and
// keeps its files there:
//
//   server.config.mjson  how it hosts, the rotation, the bots, the admins, bans and
//                        mutes (core/resources/server_config.odin),
//                        written whole as it starts, so it shows every setting, and as
//                        the bans and mutes change
//   weapons.ini          the weapons' numbers, as Soldat's weapons.ini has them
//                        (core/resources/weapons.odin); made as it starts if it isn't
//                        there, each number commented out
//   scripts/             the Lua scripts, every .lua in the folder the config names
//                        (app_script.odin); none ship, and the folder may be missing
//
//   server [-map:<name>] [-port:<port>]
//
// What is typed at it, a line at a time, is a console command (console.odin).

import "base:runtime"
import "core:c/libc"
import "core:flags"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

import "../../core/game"
import net "../../core/network"
import res "../../core/resources"
import "lobby"

// The files, at the install's root, where the server runs: assets/ in this repository.
SERVER_CONFIG :: "server.config.mjson"
OLD_SERVER_CONFIG :: "server.config.json" // the JSON config of before, read once if the MJSON isn't there
WEAPONS_INI :: "weapons.ini"

SLEEP :: time.Millisecond // between passes of the loop, so it never spins flat out

Arguments :: struct {
	map_name: string `args:"name=map" usage:"the first round's map; else the rotation's first"`,
	port:     u16 `usage:"the UDP port to listen on, over server.config.mjson's"`,
	ip:       string `usage:"the address to listen on, over server.config.mjson's (on fly.io, fly-global-services')"`,
	hostname: string `usage:"the game's name, over server.config.mjson's"`,
	lobby_ip: string `usage:"the IPv4 address the lobby lists, over server.config.mjson's (on fly.io, the app's dedicated one)"`,
	lobby_port: u16 `args:"name=lobby-port" usage:"the port the lobby lists this server at, when a container publishes it on another port"`,
	public:   bool `usage:"list this server publicly with its lobby, over the config's lobby.public"`,
	deathmatch: bool `usage:"host a free-for-all deathmatch server instead of capture the flag"`,
	run:      bool `usage:"host Run mode: race each map's run route with no weapons, rope or damage"`,
	rope_run: bool `args:"name=rope" usage:"host Rope Run mode: the run with the rope gear forced and no weapons"`,
	max_players: i32 `args:"name=maxplayers" usage:"how many players may be in the server at once, over the config's, 1 to 32"`,
	time:     i32 `args:"name=time" usage:"minutes a round lasts, over the config's time_limit"`,
	maps:     string `usage:"a comma-separated map rotation, over the config's maps"`,
	rcon_ip:  string `usage:"the address rcon listens on over TCP; else the game's (on fly.io 0.0.0.0, as TCP comes to the machine's own address, not fly-global-services)"`,
	gather:   bool `usage:"host gathers only: accounts required, one 3v3 best-of-three at a time, with the map votes and stats in a shared SQLite database"`,
	stats:    bool `usage:"a public deathmatch server: sign-in tokens identify registered players and their deathmatch rounds are saved to the shared SQLite database"`,
	lobby:    bool `usage:"with -stats, also own the public gather queue and redirect six queued players to a gather match server"`,
	ssm:      bool `usage:"host Super Soldat Mates as its own server: signed-in players join its free-for-all"`,
	gather_worker: string `args:"name=gather-worker" usage:"on a gather server: its public host:port, so the public lobby can assign it matches"`,
	gather_lobby: string `args:"name=gather-lobby" usage:"on a gather worker: the public lobby to return players to when a match ends"`,
	gather_db: string `args:"name=gather-db" usage:"the shared SQLite database gather, stats or run mode reads and writes (default gather.db, in the install's root)"`,
	protocol: string `args:"name=protocol" usage:"the wire to speak: nms (the current one, default) or mach (v0.14.0's)"`,
}

App :: struct {
	sv:      Server,
	config:  ^res.Server_Config,
	weapons: res.Weapon_Table, // the weapons as they stand: weapons.ini's, and the `weapon` lines since
	lobby:   lobby.Lobby,
	args:    Arguments, // the command line, over the config
	rcon:    Rcon,   // remote admins (rcon.odin); held by its address, as the log reaches it
	script:  Script, // held by its address while open
	quit:    bool,
}

@(private = "file")
interrupted: bool // Ctrl-C, or a kill

main :: proc() {
	context.logger = log.create_console_logger(.Info, {.Level, .Time})
	args: Arguments
	flags.parse_or_exit(&args, os.args)

	app := new(App)
	defer free(app)
	// what the server logs goes to its console, and to the admins on rcon
	context.logger = log.create_multi_logger(context.logger, rcon_logger(&app.rcon))
	defer log.destroy_multi_logger(context.logger)
	if !start(app, args) do os.exit(1)
	libc.signal(libc.SIGINT, on_interrupt)
	libc.signal(libc.SIGTERM, on_interrupt)
	stdin_start()

	// The line is heard before the ticks; each tick the players' soldiers step on their
	// last keys and the bots on their own minds, and a snapshot goes to everyone; the
	// line is flushed after (server_pump).
	last := time.tick_now()
	for !app.quit && !sync.atomic_load(&interrupted) {
		dt := time.duration_seconds(time.tick_lap_time(&last))
		for line in stdin_take() do console_execute(app, line)
		if !server_pump(&app.sv, dt) do app.quit = true
		app_pump(app)
		now := time.duration_seconds(time.tick_since({}))
		rcon_pump(&app.rcon, &app.sv, app.config.server.admin_password, now)
		lobby.lobby_pump(&app.lobby, lobby_settings(app), now)
		free_all(context.temp_allocator)
		time.sleep(SLEEP)
	}

	log.info("stopping")
	stop(app)
}

@(private = "file")
on_interrupt :: proc "c" (_: i32) {
	sync.atomic_store(&interrupted, true)
}

// The config and the files beside it, the network, the game hosted on them, and rcon.
@(private = "file")
start :: proc(app: ^App, args: Arguments) -> bool {
	app.args = args
	app.config = res.server_config_load(SERVER_CONFIG, OLD_SERVER_CONFIG)
	// its file whole, as it stands; the command line is the server's (Options), not the file's
	if !res.server_config_save(app.config, SERVER_CONFIG) do log.errorf("could not write %s", SERVER_CONFIG)
	if args.public do app.config.lobby.public = true
	app.weapons = weapons_load(WEAPONS_INI)

	if !net.net_init() {
		log.error("ENet wouldn't start")
		return false
	}
	options := Options {
		config      = app.config,
		config_path = SERVER_CONFIG,
		data_dir    = game.DATA_DIR,
		first_map   = args.map_name,
		port        = args.port,
		ip          = args.ip,
		hostname    = args.hostname,
		weapons     = app.weapons,
		gather      = args.gather,
		stats       = args.stats,
		lobby       = args.lobby,
		ssm         = args.ssm,
		gather_worker = args.gather_worker,
		gather_lobby = args.gather_lobby,
		deathmatch  = args.deathmatch,
		run         = args.run,
		rope_run    = args.rope_run,
		max_players = args.max_players,
		time_limit_minutes = args.time,
		maps        = strings.split(args.maps, ",", context.allocator) if args.maps != "" else nil,
		gather_db   = args.gather_db if args.gather_db != "" else "gather.db",
		protocol    = parse_protocol(args.protocol),
	}
	if !server_init(&app.sv, options) {
		net.net_shutdown()
		return false
	}
	app_start(app)
	lobby.lobby_init(&app.lobby)
	if app.config.server.rcon {
		if app.config.server.admin_password == "" do log.info("rcon: off, as there is no admin password")
		else do rcon_open(&app.rcon, app.args.rcon_ip if app.args.rcon_ip != "" else server_ip(&app.sv), server_port(&app.sv))
	}
	return true
}

// The -protocol flag: NMS unless Mach is asked for; an unknown name is refused.
@(private = "file")
parse_protocol :: proc(name: string) -> net.Protocol {
	switch strings.to_lower(strings.trim_space(name), context.temp_allocator) {
	case "", "nms", "current", "v55": return .NMS
	case "mach", "v0.14", "v0.14.0", "v9": return .Mach
	case:
		log.errorf("unknown protocol %q (use nms or mach)", name)
		return .NMS
	}
}

@(private = "file")
stop :: proc(app: ^App) {
	lobby.lobby_close(&app.lobby)
	rcon_close(&app.rcon)
	app_stop(app) // before the server it listens to
	server_destroy(&app.sv)
	net.net_shutdown()
	res.server_config_destroy(app.config)
}


// The weapons the server plays by: WM-v4's, and `path` over them. The file made, each
// number commented out, if it isn't there.
@(private = "package")
weapons_load :: proc(path: string) -> res.Weapon_Table {
	weapons := res.GATHER_WEAPONS
	if !os.exists(path) {
		if err := os.write_entire_file(path, transmute([]byte)res.weapons_ini_template()); err != nil do log.errorf("could not write %s: %v", path, err)
		return weapons
	}
	name, read := res.weapons_ini_read(path, &weapons)
	if !read {
		log.errorf("could not read %s: the weapons are WM-v4's", path)
	} else if weapons != res.GATHER_WEAPONS {
		log.infof("weapons mod %s", name if name != "" else path)
	}
	return weapons
}

@(private = "file")
lobby_settings :: proc(app: ^App) -> lobby.Settings {
	l := &app.config.lobby
	address := app.args.lobby_ip if app.args.lobby_ip != "" else l.ip
	port := app.args.lobby_port if app.args.lobby_port != 0 else server_port(&app.sv)
	return {public = l.public, url = l.url if l.url != "" else lobby.DEFAULT_URL, address = address, port = port}
}

// ---------------------------------------------------------------------------------
// The console's input: a thread blocks on the standard input line by line, and the loop
// takes what has come. A thread rather than polling, because a console and a pipe are
// polled differently on each platform and a blocking read is the same everywhere.

STDIN_LINES :: 8

@(private = "file")
Stdin :: struct {
	lock:  sync.Mutex,
	lines: [dynamic]string, // read and not yet taken; a line that arrives while it is full is lost
}

@(private = "file")
stdin: Stdin

@(private = "file")
stdin_start :: proc() {
	stdin.lines = make([dynamic]string, runtime.default_allocator())
	thread_start(proc() {
		buf: [256]u8
		line := strings.builder_make(runtime.default_allocator())
		for {
			n, err := os.read(os.stdin, buf[:])
			if err != nil || n <= 0 do return
			for c in buf[:n] {
				switch c {
				case '\r':
				case '\n':
					sync.guard(&stdin.lock)
					if len(stdin.lines) < STDIN_LINES do append(&stdin.lines, strings.clone(strings.to_string(line), runtime.default_allocator()))
					strings.builder_reset(&line)
				case:
					strings.write_byte(&line, c)
				}
			}
		}
	})
}

// The lines waiting, oldest first, in the temp allocator.
@(private = "file")
stdin_take :: proc() -> []string {
	sync.guard(&stdin.lock)
	taken := make([]string, len(stdin.lines), context.temp_allocator)
	for line, i in stdin.lines {
		taken[i] = strings.clone(line, context.temp_allocator)
		delete(line, runtime.default_allocator())
	}
	clear(&stdin.lines)
	return taken
}
