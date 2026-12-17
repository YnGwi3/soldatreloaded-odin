package menu

import "core:fmt"
import "core:strings"

import rl "vendor:raylib"

import "../../../core/utils"
import "../ui"

// The Social page: your faction, clan and friends, and the three chats that go with
// them. Faction and clan chat read and send their channel; the Friends tab selects a
// friend and reads and sends the direct messages between you. The data comes from
// menu/social.odin, fetched and polled away from the frame.

SOCIAL_CHAT_HEIGHT :: f32(140)

@(private = "file")
SOCIAL_TAB_NAMES := [3]string{"Faction", "Clan", "Friends"}

@(private = "file")
social_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	r := ui.row(&menu.kit, 22, false)
	if r.shown do ui.text_fit(&menu.kit, ui.BODY, text, r.x + 10, r.y + 11, r.w - 20, color)
}

@(private = "file")
social_small_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	r := ui.row(&menu.kit, 18, false)
	if r.shown do ui.text_fit(&menu.kit, ui.TINY, text, r.x + 10, r.y + 9, r.w - 20, color)
}

page_social :: proc(menu: ^Menu) {
	k := &menu.kit
	s := &menu.social
	switch s.status {
	case .Idle, .Loading:
		social_note(menu, "Loading your social profile...", ui.MUTED)
		social_note(menu, "Reading your faction, clan and friends from the website.", ui.MUTED)
	case .SignedOut:
		social_note(menu, utils.short_string_text(&s.error), ui.WARN)
		social_note(menu, "Sign in with your account on the Gather page, then come back to Social.", ui.MUTED)
		social_note(menu, "Profile, faction, clan and friends: soldat.c0ns.gripe/social", ui.MUTED)
		r := ui.row(k, ui.CTRL_H + 8, false)
		if r.shown {
			bw := max(ui.button_w(k, "GO TO GATHER"), 160)
			if ui.button_at(k, r.x + 10, r.y + 4, bw, ui.CTRL_H, "GO TO GATHER", true, false) {
				go_page(menu, .Gather)
				return
			}
		}
	case .Failed:
		social_note(menu, utils.short_string_text(&s.error), ui.WARN)
		social_note(menu, "Check the account website on the Gather page, then refresh.", ui.MUTED)
		r := ui.row(k, ui.CTRL_H + 8, false)
		if r.shown {
			bw := max(ui.button_w(k, "REFRESH"), 96)
			if ui.button_at(k, r.x + 10, r.y + 4, bw, ui.CTRL_H, "REFRESH", true, false) {
				social_refresh(menu)
				return
			}
			gw := max(ui.button_w(k, "GO TO GATHER"), 150)
			if ui.button_at(k, r.x + 10 + bw + 8, r.y + 4, gw, ui.CTRL_H, "GO TO GATHER", false, false) {
				go_page(menu, .Gather)
				return
			}
		}
	case .Ready:
		social_page_ready(menu)
	}
}

@(private = "file")
social_page_ready :: proc(menu: ^Menu) {
	k := &menu.kit
	s := &menu.social
	tab_y := k.y
	tabs_w: f32
	for name in SOCIAL_TAB_NAMES do tabs_w += ui.width_of(k.ui, ui.TAB, name) + 28
	tabs_w += f32(len(SOCIAL_TAB_NAMES) - 1) * 2
	if picked := Social_Tab(ui.tabs(k, SOCIAL_TAB_NAMES[:], int(s.tab))); picked != s.tab {
		s.tab = picked
		s.notice = {}
		s.notice_error = false
		utils.short_string_set(&s.input, "") // a draft belongs to the chat it was typed in
		ui.kit_reset_page(k)
		return
	}

	// who is signed in, and a refresh of the lists and the recent chat
	bw := max(ui.button_w(k, "REFRESH"), 88)
	name_x := k.x + tabs_w + 10
	name_w := k.x + k.w - bw - 10 - name_x
	if name_w > 24 {
		label := fmt.tprintf("Signed in as %s", utils.short_string_text(&s.username))
		ui.text_fit(k, ui.TINY, label, name_x, tab_y + ui.TAB_H / 2, name_w, ui.MUTED)
	}
	if ui.button_at(k, k.x + k.w - bw, tab_y + (ui.TAB_H - ui.CTRL_H) / 2, bw, ui.CTRL_H, "REFRESH", false, false) {
		social_refresh(menu)
		return
	}

	switch s.tab {
	case .Faction: social_tab_faction(menu)
	case .Clan:    social_tab_clan(menu)
	case .Friends: social_tab_friends(menu)
	}
}

// ---------------------------------------------------------------------------------
// Faction

@(private = "file")
social_tab_faction :: proc(menu: ^Menu) {
	k, s := &menu.kit, &menu.social
	ui.section(k, "YOUR FACTION")
	if s.faction == .None {
		social_note(menu, "Your faction: none", ui.WARN)
		social_note(menu, "Choose a faction on the website: soldat.c0ns.gripe/settings/profile", ui.MUTED)
	} else {
		social_note(menu, fmt.tprintf("Your faction: %s", social_faction_name(s.faction)), ui.TEXT)
	}
	social_small_note(menu, "Faction war, stats and rankings: soldat.c0ns.gripe/factions", ui.MUTED)
	ui.section(k, "FACTION CHAT")
	if s.faction == .None {
		social_note(menu, "Choose a faction on the website to read and send faction chat.", ui.MUTED)
		return
	}
	social_chat_panel(menu, .Faction, "Message the faction...")
}

// ---------------------------------------------------------------------------------
// Clan

@(private = "file")
social_tab_clan :: proc(menu: ^Menu) {
	k, s := &menu.kit, &menu.social
	ui.section(k, "YOUR CLAN")
	if !s.has_clan {
		social_note(menu, "You are not in a clan yet.", ui.WARN)
		social_note(menu, "Join or create a clan on the website: soldat.c0ns.gripe/social", ui.MUTED)
		social_small_note(menu, "Clan stats and rankings: soldat.c0ns.gripe/clans", ui.MUTED)
		ui.section(k, "CLAN CHAT")
		social_note(menu, "Clan chat opens when you are in a clan.", ui.MUTED)
		return
	}

	name := utils.short_string_text(&s.clan_name)
	tag := utils.short_string_text(&s.clan_tag)
	faction := social_faction_name(s.clan_faction)
	summary := fmt.tprintf("%s [%s] · %s", name, tag, faction) if tag != "" else fmt.tprintf("%s · %s", name, faction)
	social_note(menu, summary, ui.TEXT)
	if role := utils.short_string_text(&s.clan_role); role != "" {
		social_note(menu, fmt.tprintf("Your role: %s · %d member%s", role, s.clan_members, "" if s.clan_members == 1 else "s"), ui.MUTED)
	}
	social_small_note(menu, "Clan stats and rankings: soldat.c0ns.gripe/clans", ui.MUTED)

	ui.section(k, "CLAN CHAT")
	social_chat_panel(menu, .Clan, "Message the clan...")

	count := len(s.clan_roster)
	if count == 0 do count = s.clan_members
	ui.section(k, fmt.tprintf("ROSTER · %d", count))
	if len(s.clan_roster) == 0 {
		social_note(menu, "The roster isn't available yet.", ui.MUTED)
	} else {
		for &member in s.clan_roster {
			r := ui.row(k, 20, false)
			if !r.shown do continue
			role := strings.to_upper(utils.short_string_text(&member.role), context.temp_allocator)
			ui.text_fit(k, ui.TINY, role, r.x + 12, r.y + r.h / 2, 66, ui.FAINT)
			ui.text_fit(k, ui.BODY, utils.short_string_text(&member.username), r.x + 82, r.y + r.h / 2, r.w - 94, ui.TEXT)
		}
	}
}

// ---------------------------------------------------------------------------------
// Friends and direct messages

@(private = "file")
social_tab_friends :: proc(menu: ^Menu) {
	k, s := &menu.kit, &menu.social
	ui.section(k, "FRIENDS")
	if len(s.friends) == 0 {
		social_note(menu, "You have no friends yet.", ui.WARN)
		social_note(menu, "Find and add friends on the website: soldat.c0ns.gripe/social", ui.MUTED)
	} else {
		for &friend in s.friends {
			name := utils.short_string_text(&friend.username)
			selected := strings.equal_fold(utils.short_string_text(&s.selected_friend), name)
			r := ui.row(k, 24, true)
			picked := ui.take_enter(k, r.focused)
			if r.shown {
				if selected {
					ui.rrect(k.ui, r.x, r.y + 1, r.w, r.h - 2, ui.RADIUS, ui.ACCENT_SOFT)
					ui.rrect(k.ui, r.x, r.y + 5, 2, r.h - 10, 1, ui.ACCENT)
				}
				ui.text_fit(k, ui.BODY, name, r.x + 12, r.y + r.h / 2, r.w - 120, ui.TEXT)
				faction := social_faction_short(friend.faction)
				fw := ui.width_of(k.ui, ui.TINY, faction)
				ui.text_mid(k, ui.TINY, faction, r.x + r.w - 10 - fw, r.y + r.h / 2, ui.MUTED)
				if ui.take(k, r.id, r.x, r.y, r.w, r.h) do picked = true
			}
			if picked && !selected {
				utils.short_string_set(&s.selected_friend, name)
				utils.short_string_set(&s.input, "") // a draft belongs to the friend it was typed to
				s.last_poll = 0 // read this conversation's latest now
				s.notice = {}
				s.notice_error = false
			}
		}
	}
	if s.incoming > 0 || s.outgoing > 0 {
		social_small_note(menu, fmt.tprintf("Friend requests: %d incoming · %d outgoing — manage on soldat.c0ns.gripe/social", s.incoming, s.outgoing), ui.WARN)
	} else if len(s.friends) > 0 {
		social_small_note(menu, "Add or manage friends on the website: soldat.c0ns.gripe/social", ui.MUTED)
	}

	friend_name := utils.short_string_text(&s.selected_friend)
	found := false
	for &friend in s.friends {
		if strings.equal_fold(utils.short_string_text(&friend.username), friend_name) do found = true
	}
	if friend_name == "" || !found {
		ui.section(k, "DIRECT MESSAGE")
		social_note(menu, "Pick a friend above to open a direct message.", ui.MUTED)
		return
	}
	ui.section(k, fmt.tprintf("DIRECT MESSAGE · %s", friend_name))
	social_chat_panel(menu, .Friends, fmt.tprintf("Message %s...", friend_name))
}

// ---------------------------------------------------------------------------------
// The chat box and its input, shared by the three tabs

@(private = "file")
social_is_mine :: proc(s: ^Social, msg: ^Social_Message) -> bool {
	if s.account_id != 0 && msg.sender_id == s.account_id do return true
	return strings.equal_fold(utils.short_string_text(&msg.sender), utils.short_string_text(&s.username))
}

@(private = "file")
social_message_visible :: proc(s: ^Social, msg: ^Social_Message, tab: Social_Tab) -> bool {
	switch tab {
	case .Faction:
		return msg.channel == .Faction
	case .Clan:
		return msg.channel == .Clan
	case .Friends:
		if msg.channel != .DM do return false
		friend := utils.short_string_text(&s.selected_friend)
		if friend == "" do return false
		other := utils.short_string_text(&msg.target) if social_is_mine(s, msg) else utils.short_string_text(&msg.sender)
		return strings.equal_fold(other, friend)
	}
	return false
}

// The latest messages that fit in the box, newest at the bottom; older ones are left
// for a later look or the website. Own lines are in the accent and say "You".
@(private = "file")
social_draw_messages :: proc(menu: ^Menu, tab: Social_Tab, x, y, w, h: f32) {
	k, s := &menu.kit, &menu.social
	matches: [SOCIAL_CHAT_MAX]int
	count := 0
	for i in 0 ..< s.message_count {
		if social_message_visible(s, &s.messages[i], tab) {
			matches[count] = i
			count += 1
		}
	}
	if count == 0 {
		text := "No messages yet."
		color := ui.MUTED
		if !s.chat_started {
			if s.chat_error.length > 0 {
				text = utils.short_string_text(&s.chat_error)
				color = ui.WARN
			} else {
				text = "Loading chat..."
			}
		}
		ui.text_fit(k, ui.BODY, text, x + 4, y + h / 2, w - 8, color)
		return
	}
	ROW :: f32(16)
	visible := max(int(h / ROW), 1)
	shown := min(count, visible)
	for j in 0 ..< shown {
		msg := &s.messages[matches[count - 1 - j]]
		mine := social_is_mine(s, msg)
		label := "You" if mine else utils.short_string_text(&msg.sender)
		if label == "" do label = "?"
		line := fmt.tprintf("%s: %s", label, utils.short_string_text(&msg.text))
		cy := y + h - ROW / 2 - f32(j) * ROW
		ui.text_fit(k, ui.BODY, line, x + 4, cy, w - 8, ui.ACCENT if mine else ui.TEXT)
	}
}

@(private = "file")
social_chat_panel :: proc(menu: ^Menu, tab: Social_Tab, placeholder: string) {
	k, s := &menu.kit, &menu.social
	box_row := ui.row(k, SOCIAL_CHAT_HEIGHT, false)
	if box_row.shown {
		ui.box(k.ui, box_row.x, box_row.y, box_row.w, box_row.h, ui.WELL, ui.LINE)
		social_draw_messages(menu, tab, box_row.x + 8, box_row.y + 4, box_row.w - 16, box_row.h - 8)
	}

	input_row := ui.row(k, ui.CTRL_H + 8, false)
	if input_row.shown {
		send_w := max(ui.button_w(k, "SEND"), 84)
		field_w := input_row.w - 28 - send_w
		field_x := input_row.x + 10
		id := ui.nav_next(k)
		focused := ui.nav_focused(k, id, input_row.y + 4, ui.CTRL_H)
		typed, changed := ui.field_box(k, id, focused, field_x, input_row.y + 4, field_w, &s.input, utils.short_string_text(&s.input), SOCIAL_INPUT_MAX, placeholder, false)
		if changed do utils.short_string_set(&s.input, typed)
		entered := ui.edit_entered(k, &s.input)
		busy := s.sending || s.send_wanted
		empty := strings.trim_space(utils.short_string_text(&s.input)) == ""
		if ui.button_at(k, input_row.x + input_row.w - 10 - send_w, input_row.y + 4, send_w, ui.CTRL_H, "SENDING..." if busy else "SEND", true, busy || empty) {
			social_send(menu)
		}
		if entered && !busy && !empty do social_send(menu)
	}

	msg := ""
	color := ui.MUTED
	if s.notice.length > 0 {
		msg = utils.short_string_text(&s.notice)
		color = ui.WARN if s.notice_error else ui.MUTED
	} else if s.chat_error.length > 0 && s.chat_started {
		msg = utils.short_string_text(&s.chat_error)
		color = ui.WARN
	}
	if msg != "" {
		r := ui.row(k, 18, false)
		if r.shown do ui.text_fit(k, ui.TINY, msg, r.x + 10, r.y + 9, r.w - 20, color)
	}
}
