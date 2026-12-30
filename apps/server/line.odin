package server

import "../../core/game"
import net "../../core/network"

// The line each tick: everything that came in, the command each player's soldier steps
// on, and after the tick a snapshot to every player.

// Everything the line has for the server right now: joins, leaves, states, chat.
line_poll :: proc(sv: ^Server) {
	// everyone's round trip, for the HUDs, in the served half
	for &player, i in sv.players {
		if player.joined do sv.game.world.soldiers[i].player.ping = net.peer_ping(player.peer)
	}
	e: net.Event
	for net.net_poll(&sv.link, &e, 0) != .None {
		use := &e
		inner: net.Event
		translated: [net.MTU]u8
		if e.kind == .Message && sv.options.protocol == .Mach {
			if e.msg == .Mach_Extension {
				bytes := net.mach_unwrap_extension(e.data[:e.size])
				if bytes == nil do continue
				inner = {kind = .Message, peer = e.peer, size = len(bytes)}
				copy(inner.data[:inner.size], bytes)
				b := net.buffer_reader(inner.data[:inner.size])
				kind: net.Msg_Kind
				net.msg_kind(&b, &kind)
				inner.msg = kind if net.buffer_ok(&b) else .Invalid
				use = &inner
			} else if e.msg != .Hello && e.msg != .Client_State {
				bytes := net.mach_to_nms_message(e.msg, e.data[:e.size], translated[:])
				if bytes == nil do continue
				inner = {kind = .Message, peer = e.peer, msg = e.msg, size = len(bytes)}
				copy(inner.data[:inner.size], bytes)
				use = &inner
			}
		}
		switch use.kind {
		case .None:
		case .Connect: // nobody until its Hello
		case .Disconnect:
			leave(sv, use.peer)
		case .Message:
			slot, known := slot_of(sv, use.peer)
			// The per-tick streams are not flooding: a client's state (60/s), voice
			// frames (up to 50/s) and SSM input (60/s while fighting) are expected
			// traffic. Counting them pushed an ordinary voice call or SSM fight past
			// the 120/s flood limit and got the player kicked for flooding.
			if known && use.msg != .Client_State && use.msg != .Voice && use.msg != .SSM_Input {
				sv.players[slot].messages += 1
			}
			switch {
			case use.msg == .Hello:        hello(sv, use.peer, use)
			case !known:                   deny(sv, use.peer, "no Hello first") // the rest is for players
			case use.msg == .Chat:         chat(sv, slot, use)
			case use.msg == .Voice:        voice_receive(sv, slot, use)
			case use.msg == .Voice_Status: voice_status_receive(sv, slot, use)
			case use.msg == .Client_State: net.server_stream_receive(&sv.streams[slot], sv.game, slot, use.data[:use.size], &sv.words)
			case use.msg == .Map_Query:    map_query(sv, use.peer, use)
			case use.msg == .Map_Fetch:    map_fetch(sv, use.peer, use)
			case use.msg == .Gather_Action: gather_action(sv, slot, use)
			case use.msg == .SSM_Action:   ssm_action(sv, slot, use)
			case use.msg == .SSM_Input:    ssm_input(sv, slot, use)
			}
		}
	}
}

// The command each player's soldier steps on this tick: its last keys, or none once
// quiet. (The suicides asked for are pressed after the bots', in server_pump.)
line_commands :: proc(sv: ^Server, commands: ^[game.MAX_PLAYERS]game.Command) {
	run := game.mode_is_run(sv.game.settings.mode)
	for &player, i in sv.players {
		if !player.joined do continue
		soldier := &sv.game.world.soldiers[i]
		// The run client turns a reload press into the self-kill button in the owned
		// controls. Soldier commands clear one-shot buttons below, so take this one out
		// here and let the server's own suicide queue hand it to the world this tick.
		if run && soldier.active && !soldier.vitals.dead && .Suicide in soldier.controls.buttons {
			sv.suicides[i] = Suicide_Ask{}
			soldier.controls.buttons -= {.Suicide}
		}
		commands[i] = game.soldier_last_command(soldier, net.server_stream_quiet(&sv.streams[i], sv.game.world.tick))
	}
}

// After the tick: what it left that travels (the server's decisions, and the shots
// heard this tick, for the others) into the queue, then a snapshot to every player.
line_snapshots :: proc(sv: ^Server) {
	sv.ticks += 1
	vote_tick(sv)
	flood_tick(sv)
	net.wire_collect(&sv.words, &sv.game.output, sv.game.world.tick - 1, nil) // the tick just run
	net.server_stream_gifts(sv.streams, sv.game) // its guns given, held for their owners' word
	names: [game.MAX_PLAYERS]net.Name
	for &player, i in sv.players {
		if player_present(&player) do names[i] = player.name
	}
	buf: [net.MTU]u8
	for &player, i in sv.players {
		if !player.joined do continue
		bytes := net.server_stream_snapshot(&sv.streams[i], sv.game, game.Soldier_Id(i), &sv.words, &names, buf[:])
		if bytes != nil do server_send_raw(sv, player.peer, .Snapshot, bytes)
	}
}

// The weapons the game plays by to one peer, or to everyone with nil.
tell_weapons :: proc(sv: ^Server, peer: net.Peer) {
	m := net.Msg_Weapons{weapons = sv.settings.weapons}
	if peer != nil {
		server_send_message(sv, peer, .Weapons, net.msg_weapons, &m)
	} else {
		broadcast(sv, .Weapons, net.msg_weapons, &m)
	}
}
