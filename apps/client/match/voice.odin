package match

import "core:fmt"

import network "../../../core/network"
import res "../../../core/resources"
import sim "../../../core/game"
import "../input"
import "../online"
import "../sound"

// Voice chat in a match: what the microphone captures goes out as .Voice frames (20 ms,
// 16 kHz mono s16le) when the line is joined and the player is talking, and the frames
// the line heard for the others go into the sound engine's voice output. The sound engine
// owns the devices and the rings; this moves frames between it and the line.
//
//   Push to talk  sends while the key bound to +voice is held (n by default)
//   Open          sends while joined
//   Off           sends nothing and plays nothing; heard frames are dropped
//
// The push-to-talk key is read from the key itself, so pause, an open menu and the chat
// prompt don't hold voice, and the key is never taken from chat. Nothing is sent offline
// or in a demo, nor before the server's Welcome (line_voice_send checks the line); the
// server decides who hears it: everyone in the lobby, waiting room and deathmatch, the
// team in a team game or gather.

// At most two 20 ms frames a tick: a slow frame's backlog catches up without a burst.
VOICE_SEND_PER_TICK :: 2
// The line's voice inbox: drain up to all of it a tick.
VOICE_HEAR_PER_TICK :: online.VOICE_INBOX

// Whether voice is team-only in this match, the same rule the server relays by: an
// active gather, or a public CTF round while it plays. Everything else (lobby, waiting
// room, deathmatch) is all-chat.
@(private = "file")
voice_team_only_now :: proc(match: ^Match) -> bool {
	if match.mode == .Online && match.line != nil && match.line.gather_known {
		return match.line.gather.phase != .Idle
	}
	if match.game.settings.mode != .CTF do return false
	_, playing := match.game.round.phase.(sim.Playing)
	return playing
}

// The other players whose voice this player can hear, in slot order: the two (or more)
// teammates in a team game or gather, everyone else in the lobby, waiting room and
// deathmatch. Shift+F2/F3 mute the first and second of these; Shift+F4 toggles them all.
voice_companions :: proc(match: ^Match) -> (slots: [sim.MAX_PLAYERS]sim.Soldier_Id, count: int) {
	world := &match.game.world
	if int(match.me) >= len(world.soldiers) do return
	me := &world.soldiers[match.me]
	team_only := voice_team_only_now(match)
	for &soldier, i in world.soldiers {
		id := sim.Soldier_Id(i)
		if id == match.me || !soldier.active do continue
		if team_only {
			if me.team != .Alpha && me.team != .Bravo do continue
			if soldier.team != me.team do continue
		}
		slots[count] = id
		count += 1
	}
	return
}

// Shift+F1: stop sending the microphone until pressed again. Hearing others is not
// affected.
voice_toggle_self :: proc(match: ^Match) {
	match.voice_self_muted = !match.voice_self_muted
	if match.voice_self_muted {
		client_say(match, "Voice: your microphone is muted")
	} else {
		client_say(match, "Voice: your microphone is unmuted")
	}
}

// Shift+F2/F3: mute or unmute the first or second companion's voice on this screen.
voice_toggle_companion :: proc(match: ^Match, index: int) {
	slots, count := voice_companions(match)
	if index < 0 || index >= count {
		if count == 0 {
			client_say(match, "Voice: no companion to mute")
		} else {
			client_say(match, "Voice: no %s companion in voice", "first" if index == 0 else "second")
		}
		return
	}
	slot := slots[index]
	match.voice_muted[slot] = !match.voice_muted[slot]
	names := soldier_names(match)
	name := names[slot]
	if name == "" do name = fmt.tprintf("companion %d", index + 1)
	if match.voice_muted[slot] {
		client_say(match, "Voice: %s is muted", name)
	} else {
		client_say(match, "Voice: %s is unmuted", name)
	}
}

// Shift+F4: mute every companion when any is still audible; pressed again, unmute all.
voice_toggle_all_companions :: proc(match: ^Match) {
	slots, count := voice_companions(match)
	if count == 0 {
		client_say(match, "Voice: no companions to mute")
		return
	}
	any_on := false
	for i in 0 ..< count do if !match.voice_muted[slots[i]] do any_on = true
	mute := any_on
	for i in 0 ..< count do match.voice_muted[slots[i]] = mute
	if mute {
		client_say(match, "Voice: all companions muted")
	} else {
		client_say(match, "Voice: all companions unmuted")
	}
}

// One tick of voice chat for the match: talking, sending captured frames, hearing others.
voice_tick :: proc(match: ^Match, config: ^res.Client_Config, sounds: ^sound.Sound) {
	if sounds == nil do return
	// Voice goes only over a live line: offline has none, and a demo only replays what it
	// recorded (its voice frames are drained and dropped, never played or sent).
	if match.mode != .Online || match.line == nil || !online.line_live(match.line) {
		sound.voice_talk(sounds, false)
		if match.line != nil {
			for {
				_, ok := online.line_take_voice(match.line)
				if !ok do break
			}
		}
		return
	}
	n := match.line
	mode := config.voice.mode
	talking := !match.voice_self_muted && (mode == .Open || (mode == .Push_To_Talk && input.input_command_held(config, "+voice")))
	sound.voice_talk(sounds, talking)
	// The clip's voice timeline: the same real time as the demo being kept, tick by tick.
	// A tick with nothing said is silence, so the timeline always reaches the present.
	clip_voice := clips_voice_on(match)
	if clip_voice do clips_voice_advance(&match.clips, match.clips.ticks)
	if talking {
		for _ in 0 ..< VOICE_SEND_PER_TICK {
			frame: [network.VOICE_FRAME_BYTES]u8
			if !sound.voice_capture(sounds, &frame) do break
			match.voice_seq += 1
			online.line_voice_send(n, match.voice_seq, frame[:])
			if clip_voice do clips_voice_mix(&match.clips, match.clips.ticks, 0, frame[:])
		}
	}
	// What the others said, into the voice output. With voice chat off the frames are
	// still taken and dropped, so none waits to play when it is turned back on.
	for _ in 0 ..< VOICE_HEAR_PER_TICK {
		voice, ok := online.line_take_voice(n)
		if !ok do break
		if mode == .Off do continue
		if match.voice_muted[int(voice.slot)] do continue
		sound.voice_hear(sounds, int(voice.slot), voice.data[:])
		if clip_voice do clips_voice_mix(&match.clips, match.clips.ticks, int(voice.slot) + 1, voice.data[:])
	}
}
