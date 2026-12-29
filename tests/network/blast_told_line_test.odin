package network_test

// Blasts the server tells of, over a line: a server, and a client playing soldier 0 over
// a line of a given delay each way, its snapshots and states one a tick (as eats_test.odin
// has it). Soldier 0 runs at soldier 1, on its right, on the ground or hopping; soldier 1
// lobs a frag at it from a client of its own, which saw it `view` ticks behind the
// server: the server hears the throw that late, runs it forward against soldier 0 where
// the thrower saw it (bullet_hear), and tells the client where it went off.
//
// Of the throws the server wounded soldier 0 with, and did not kill it, counted are those
// whose grenade went off on the client where the server's word put it, its own flight of
// it having met nothing: a lob that the soldier, further on there, had run under. Each
// must throw the soldier as the server threw it. Measured against the soldier as it was
// on the client, it was thrown on, at the thrower: the blast had gone off behind it. The
// rest went off on the client's own flight first, measured there as before.
//
//   odin test tests/network -define:ODIN_TEST_NAMES=network_test.told_blasts_over_a_line

import "core:fmt"
import "core:testing"

import sa "core:container/small_array"

import "../../core/game"
import net "../../core/network"

@(private = "file")
Line :: struct {
	name:   string,
	delay:  u32, // ticks each way
	jitter: u32, // ticks a packet may come later still, at random
}

@(private = "file", rodata)
LINES := [?]Line{{"100 ms each way", 6, 0}, {"50 ms each way, jitter of 2 ticks", 3, 2}}

@(private = "file", rodata)
DISTANCES := [?]f32{60, 100, 150, 200}

@(private = "file", rodata)
SPEEDS := [?]f32{5, 8}

@(private = "file")
LIFT :: -3 // the throw's upward speed: a lob

@(private = "file")
HEIGHT :: -12 // where it is thrown from, above soldier 0 as the thrower saw it: its hips (at the legs, it kills)

@(private = "file", rodata)
VIEWS := [?]u32{6, 12} // how far behind the server the thrower saw soldier 0, in ticks

@(private = "file", rodata)
HOPPING := [?]bool{false, true}

@(private = "file")
Throw_Result :: struct {
	server:    [2]f32, // the server's push of soldier 0
	client:    [2]f32, // the client's of its own
	server_at: [2]f32, // where the grenade went off on each
	client_at: [2]f32,
	wounded:   bool,   // the server wounded soldier 0 with it
	killed:    bool,   // and killed it
}

@(private = "file")
Tally :: struct {
	wounded: int, // the throws the server wounded with, and didn't kill
	told:    int, // of those, the ones that went off on the client where the server's word put it
	on:      int, // of those, the ones that threw the soldier at the thrower
	off:     f32, // the most a told one's push was off the server's
}

@(private = "file")
Packet :: struct {
	due:  u32,
	size: int,
	data: [net.MTU]u8,
}

@(test)
told_blasts_over_a_line :: proc(t: ^testing.T) {
	for line in LINES {
		tally: Tally
		for view in VIEWS do for hopping in HOPPING do for distance in DISTANCES do for speed in SPEEDS {
			r := line_throw(line, view, hopping, distance, speed)
			free_all(context.temp_allocator)
			if !r.wounded || r.killed do continue
			tally.wounded += 1
			if r.client_at != r.server_at do continue
			tally.told += 1
			if r.client.x * r.server.x < 0 do tally.on += 1
			d := r.client - r.server
			tally.off = max(tally.off, abs(d.x), abs(d.y))
		}
		fmt.printfln("%s: of %d throws the server wounded with, %d went off on the client where the server's word put it; %d threw the soldier at the thrower; their pushes at most %.4f off the server's",
			line.name, tally.wounded, tally.told, tally.on, tally.off)
		testing.expectf(t, tally.told > 0, "%s: some blast went off where the server's word put it", line.name)
		testing.expectf(t, tally.on == 0, "%s: no soldier is thrown at the thrower by a blast that struck it in front (%d)", line.name, tally.on)
		testing.expectf(t, tally.off < 0.001, "%s: each is thrown as the server threw it (%.4f off)", line.name, tally.off)
	}
}

@(private = "file")
line_throw :: proc(line: Line, view: u32, hopping: bool, distance, speed: f32) -> (r: Throw_Result) {
	server := line_game(true)
	client := line_game(false)
	defer {
		game.game_destroy(server)
		game.game_destroy(client)
		free(server)
		free(client)
	}
	game.soldier_place(server, 0, .Alpha, remote = true)
	game.soldier_place(server, 1, .Bravo, remote = false)

	words: net.Wire_Queue
	net.wire_queue_init(&words)
	streams := new([game.MAX_PLAYERS]net.Server_Stream)
	defer free(streams)
	net.server_stream_init(&streams[0], 1)
	names: [game.MAX_PLAYERS]net.Name
	cs: net.Client_Stream
	net.client_stream_init(&cs)
	defer net.client_stream_destroy(&cs)
	net.client_stream_reset(&cs, 1)

	down := make([dynamic]Packet)
	up := make([dynamic]Packet)
	defer delete(down)
	defer delete(up)
	rng := game.Rng{0x9E3779B97F4A7C15 ~ u64(distance * 131 + speed * 17 + f32(view) * 3)}
	buf: [net.MTU]u8
	seen: map[u32][2]f32 // soldier 0 on the server, by frame
	defer delete(seen)

	WARM_UP :: 240 // placed, and past the spawn's protection
	throw_at := WARM_UP + 2 * line.delay + 30 // the server has seen soldier 0 run a while
	for now in u32(0) ..< throw_at + 90 + 4 * line.delay {
		// the server's tick: soldier 0 on its last word, soldier 1 standing. The throw comes
		// `view` ticks late, from the thrower's machine: thrown at soldier 0 as it was then,
		// and passed on to the client as heard (wire_read)
		target := &server.world.soldiers[0]
		seen[server.world.tick] = target.body.pos
		commands: [game.MAX_PLAYERS]game.Command
		commands[0] = game.soldier_last_command(target, false)
		commands[1] = {sequence = server.world.tick + 1, aim = target.body.pos}
		if now == throw_at {
			thrown := server.world.tick - view
			shot := game.Shot{owner = 1, weapon = .Frag_Grenade, pos = seen[thrown] + {distance, HEIGHT}, velocity = {-speed, LIFT}, number = 1}
			game.world_hear(&server.world, game.Word(shot), thrown)
			net.wire_push(&words, shot, thrown, 1)
		}
		game.game_tick(server, &commands)
		for event in sa.slice(&server.output.events) {
			if hit, is_hit := event.(game.Hit); is_hit && hit.target == 0 && hit.weapon == .Frag_Grenade do r.server += hit.push
			if blast, is_blast := event.(game.Explosion); is_blast && blast.owner == 1 do r.server_at = blast.pos
		}
		for ruling in sa.slice(&server.output.rulings) {
			if damage, is_damage := ruling.(game.Damage); is_damage && damage.target == 0 && damage.weapon == .Frag_Grenade do r.wounded = true
			if kill, is_kill := ruling.(game.Kill); is_kill && kill.target == 0 do r.killed = true
		}
		net.wire_collect(&words, &server.output, server.world.tick - 1, nil)
		if snapshot := net.server_stream_snapshot(&streams[0], server, 0, &words, &names, buf[:]); snapshot != nil {
			line_send(&down, &rng, line, now, snapshot)
		}

		// the client's: what has come, the view set; my soldier running right from the
		// warm-up on, hopping or not, the others on their last words
		for &p in line_delivered(&down, now) do net.client_stream_hear(&cs, client, 0, p.data[:p.size])
		net.client_stream_begin_tick(&cs, client, 0, 0)
		me := &client.world.soldiers[0]
		mine: [game.MAX_PLAYERS]game.Command
		for &s, i in client.world.soldiers do if s.remote do mine[i] = game.soldier_last_command(&s, false)
		buttons: game.Buttons
		if now >= WARM_UP do buttons = {.Right, .Jump} if hopping else {.Right}
		mine[0] = {sequence = client.world.tick + 1, buttons = buttons, aim = me.body.pos + {60, -12}}
		game.game_tick(client, &mine)
		r.client += me.body.next_push
		for event in sa.slice(&client.output.events) {
			if blast, is_blast := event.(game.Explosion); is_blast && blast.owner == 1 do r.client_at = blast.pos
		}
		net.client_stream_collect(&cs, client, 0)
		if state := net.client_stream_state(&cs, me, buf[:]); state != nil {
			line_send(&up, &rng, line, now, state)
		}

		// the server hears what has come up
		for &p in line_delivered(&up, now) do net.server_stream_receive(&streams[0], server, 0, p.data[:p.size], &words)
	}
	return
}

// `data` onto the line, due `delay` ticks from `now` and up to `jitter` more.
@(private = "file")
line_send :: proc(queue: ^[dynamic]Packet, rng: ^game.Rng, line: Line, now: u32, data: []u8) {
	p := Packet{due = now + line.delay, size = len(data)}
	if line.jitter > 0 do p.due += u32(game.rng_next(rng) % u64(line.jitter + 1))
	copy(p.data[:], data)
	append(queue, p)
}

// The packets due by `now`, in the order they come, taken off the line.
@(private = "file")
line_delivered :: proc(queue: ^[dynamic]Packet, now: u32) -> []Packet {
	due := make([dynamic]Packet, context.temp_allocator)
	for i := 0; i < len(queue); {
		if queue[i].due <= now {
			append(&due, queue[i])
			ordered_remove(queue, i)
		} else {
			i += 1
		}
	}
	return due[:]
}

@(private = "file")
line_game :: proc(authority: bool) -> ^game.Game {
	g := new(game.Game)
	assert(game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority))
	assert(game.game_start_round(g, "ctf_Ash", seed = 7))
	return g
}
