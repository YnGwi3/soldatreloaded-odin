package match

import rl "vendor:raylib"

import net "../../../core/network"
import sim "../../../core/game"
import "../hud"
import "../online"
import "../ui"

// Voice channel notices: a gather's voice relay is all-chat while its waiting room is
// idle, and team-only once the gather is active. Nothing on screen said so, so a player
// who was talking to the whole lobby suddenly only reached their teammates (and back at
// the end). This shows a short banner over the gather panel and says the change in the
// console whenever the channel changes.
//
// The rule is the server's (apps/server/voice.odin voice_team_only): an active gather
// (Vote, Playing, Between, Honour, Results) and a public CTF round while it plays are
// team-only; the gather's Idle and Accept waiting room, a deathmatch and a lobby are
// all-chat. The notice is only for online play: gather_panel_draw calls it, which a
// demo or offline match never reaches. Its state lives on the HUD (Hud.voice_notice),
// so leaving the match resets it with the rest of the HUD.

VOICE_NOTICE_SECONDS :: 5.0 // how long the banner stays up
VOICE_NOTICE_FADE_IN :: 0.15
VOICE_NOTICE_FADE_OUT :: 0.6
VOICE_NOTICE_H :: f32(32)
VOICE_NOTICE_TOP :: f32(4) // above a full-screen overlay's own header, clear of the bar
VOICE_NOTICE_PLAY_TOP :: f32(48) // below the HUD's top-centre clock and respawn box while a map plays

// Whether a gather's voice is team-only, the same rule the server relays by: the gather
// is active (Vote and on; Accept runs in the lobby before the gather starts).
voice_channel_team_only :: proc(state: ^net.Msg_Gather_State) -> bool {
	switch state.phase {
	case .Idle, .Accept: return false
	case .Vote, .Playing, .Between, .Honour, .Results: return true
	}
	return false
}

voice_channel_of_gather :: proc(state: ^net.Msg_Gather_State) -> hud.Voice_Channel {
	return .Team if voice_channel_team_only(state) else .Waiting
}

// Whether a channel change (or the first channel seen: `known` false) should show the
// banner. A gather server says which channel a joiner lands in; a public CTF server only
// announces the round's start and end, where the channel changes during the session.
voice_channel_should_notify :: proc(previous, current: hud.Voice_Channel, known, gather_server: bool) -> bool {
	if known do return previous != current
	return gather_server
}

// Each frame of an online match, before the gather panel is drawn: the voice channel now
// and the channel last seen. A change (or a joiner's first gather channel) shows the
// banner and writes a console line.
voice_notice_update :: proc(match: ^Match) {
	if match.line == nil || match.game == nil do return
	n := &match.hud.voice_notice
	gather_server := match.line.gather_known
	current := hud.Voice_Channel.Waiting
	source := false
	if gather_server {
		current = voice_channel_of_gather(&match.line.gather)
		source = true
	} else if match.game.settings.mode == .CTF {
		// A public CTF round is team-only while it plays. A public deathmatch (or a
		// lobby) is always all-chat and has no notice.
		if _, playing := match.game.round.phase.(sim.Playing); playing do current = .Team
		source = true
	}
	if !source do return
	if voice_channel_should_notify(n.channel, current, n.known, gather_server) do voice_notice_show(match, current)
	n.known = true
	n.channel = current
}

// The banner's heading and the sentence beneath it.
@(private = "file")
voice_notice_captions :: proc(channel: hud.Voice_Channel) -> (title, subtitle: string) {
	switch channel {
	case .Team:    return "TEAM VOICE CHANNEL", "Only your teammates can hear you now."
	case .Waiting: return "WAITING ROOM VOICE", "Everyone in the lobby can hear you again."
	}
	return "", ""
}

// The channel's colour: the speaker's team in a gather (Alpha's ember or Bravo's blue),
// a warning otherwise; the waiting room's a calm green.
@(private = "file")
voice_notice_color :: proc(match: ^Match, channel: hud.Voice_Channel) -> rl.Color {
	if channel != .Team do return ui.GOOD
	if match.line != nil && match.line.gather_known {
		switch match.line.gather.my_team {
		case .Alpha: return gather_side_color(.Alpha)
		case .Bravo: return gather_side_color(.Bravo)
		case .None, .Draw:
		}
	}
	return ui.WARN
}

@(private = "file")
voice_notice_show :: proc(match: ^Match, channel: hud.Voice_Channel) {
	n := &match.hud.voice_notice
	color := voice_notice_color(match, channel)
	line := "Voice: team channel — only your teammates can hear you now."
	if channel == .Waiting do line = "Voice: waiting-room channel — everyone in the lobby can hear you now."
	now := rl.GetTime()
	n.active = true
	n.kind = channel
	n.color = color
	n.shown_at = now
	n.until = now + VOICE_NOTICE_SECONDS
	hud.console_add(&match.hud.feed, color, line)
}

// Where the banner sits, top-centre: under the mini-game bar (and a party invitation
// under it) while the waiting room is up, so neither the queue bar nor the invitation is
// covered; over a full-screen gather overlay it clears the vote/accept/honour header;
// while a map plays (or in a public CTF round) it sits below the HUD's clock.
@(private = "file")
voice_notice_top :: proc(match: ^Match) -> f32 {
	if match.line == nil || !match.line.gather_known do return VOICE_NOTICE_PLAY_TOP
	state := &match.line.gather
	if state.phase == .Idle && gather_bar_shown(match) {
		top := GATHER_DM_BAR_Y + GATHER_DM_BAR_H + 8
		if match.line.gather_party_known && match.line.gather_party.invite_count > 0 {
			pui := online.gather_party_ui(state, &match.line.gather_party, true, u8(match.me), match.line.hello.token.length > 0)
			il := gather_dm_invite_layout(match.camera.view.x, pui, gather_invite_top(match))
			if il.w > 0 do top = il.y + il.h + 8
		}
		return top
	}
	if state.phase == .Playing || state.phase == .Between do return VOICE_NOTICE_PLAY_TOP
	return VOICE_NOTICE_TOP
}

@(private = "file")
voice_notice_text_mid :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y: f32, color: rl.Color) {
	ui.write(u, style, text, {cx - ui.width_of(u, style, text) / 2, y}, color)
}

// The transient notice over the HUD and gather panel: a dark plate at the top-centre, in
// the channel's colour (Alpha's, Bravo's or a warning), fading in and out. It never
// takes a click or a key.
voice_notice_draw :: proc(match: ^Match, u: ^ui.Ui) {
	n := &match.hud.voice_notice
	if !n.active do return
	now := rl.GetTime()
	if now >= n.until {
		n.active = false
		return
	}
	title, subtitle := voice_notice_captions(n.kind)
	fade := min(clamp((now - n.shown_at) / VOICE_NOTICE_FADE_IN, 0, 1), clamp((n.until - now) / VOICE_NOTICE_FADE_OUT, 0, 1))
	a := u8(255 * fade)
	color := ui.with_alpha(n.color, a)
	y := voice_notice_top(match)
	title_w := ui.width_of(u, ui.SECTION, title)
	subtitle_w := ui.width_of(u, ui.TINY, subtitle)
	w := min(max(title_w, subtitle_w) + 40, u.width - 40)
	x := (u.width - w) / 2
	ui.box(u, x, y, w, VOICE_NOTICE_H, {8, 10, 17, u8(238 * fade)}, color)
	ui.rect(u, x, y, x + 3, y + VOICE_NOTICE_H, color) // the channel's colour down its left edge
	voice_notice_text_mid(u, ui.SECTION, title, u.width / 2, y + 3, color)
	voice_notice_text_mid(u, ui.TINY, subtitle, u.width / 2, y + 17, ui.with_alpha(ui.TEXT, a))
}
