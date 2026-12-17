package match

import network "../../../core/network"
import res "../../../core/resources"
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
	talking := mode == .Open || (mode == .Push_To_Talk && input.input_command_held(config, "+voice"))
	sound.voice_talk(sounds, talking)
	if talking {
		for _ in 0 ..< VOICE_SEND_PER_TICK {
			frame: [network.VOICE_FRAME_BYTES]u8
			if !sound.voice_capture(sounds, &frame) do break
			match.voice_seq += 1
			online.line_voice_send(n, match.voice_seq, frame[:])
		}
	}
	// What the others said, into the voice output. With voice chat off the frames are
	// still taken and dropped, so none waits to play when it is turned back on.
	for _ in 0 ..< VOICE_HEAR_PER_TICK {
		voice, ok := online.line_take_voice(n)
		if !ok do break
		if mode == .Off do continue
		sound.voice_hear(sounds, int(voice.slot), voice.data[:])
	}
}
