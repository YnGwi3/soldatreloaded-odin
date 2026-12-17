package menu

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"

import rl "vendor:raylib"

import "../../../core/http"
import "../../../core/utils"
import "../ui"

// The Social page's data and its requests: the platform's /api/social (faction, clan,
// friends and requests) and /api/social/chat (faction, clan and direct messages). All of
// it goes over HTTPS on a thread of its own, like the server list and the mods' index,
// so a frame never waits on the web; the page reads what came back and draws it.
//
//   menu/social.odin       this: the state, the requests, the chat history
//   menu/social_page.odin  the page: Faction, Clan and Friends

SOCIAL_CHAT_MAX :: 200 // messages kept
SOCIAL_CHAT_LIMIT :: 100 // the most asked for at once
SOCIAL_POLL_SECONDS :: 1.75 // between polls while the page is open
SOCIAL_INPUT_MAX :: 200 // bytes of a message being typed
SOCIAL_TEXT_MAX :: 255 // bytes of a message kept (the API allows 200 characters)

Social_Tab :: enum {
	Faction,
	Clan,
	Friends,
}

Social_Status :: enum {
	Idle,     // not asked yet
	Loading,  // the overview is on its way
	Ready,    // the overview is in
	SignedOut, // no token, or the token isn't accepted
	Failed,   // the website couldn't be reached or its answer couldn't be read
}

Social_Faction :: enum {
	None,
	Communists,
	Fascists,
}

Social_Channel :: enum {
	Faction,
	Clan,
	DM,
}

Social_Member :: struct {
	username: utils.Short_String(32),
	role:     utils.Short_String(16),
}

Social_Friend :: struct {
	username: utils.Short_String(32),
	faction:  Social_Faction,
}

Social_Message :: struct {
	id:         i64,
	channel:    Social_Channel,
	sender_id:  i64,
	sender:     utils.Short_String(32),
	target_id:  i64,
	target:     utils.Short_String(32),
	text:       utils.Short_String(SOCIAL_TEXT_MAX),
	created_at: i64,
}

Social :: struct {
	arena:         virtual.Arena, // the overview's friends and roster slices
	status:        Social_Status,
	error:         utils.Short_String(200),
	notice:        utils.Short_String(200), // a send's error, or a status word
	notice_error:  bool,
	chat_error:    utils.Short_String(200),
	active:        bool, // the page is open: poll while it is
	account_id:    i64,
	username:      utils.Short_String(32),
	faction:       Social_Faction,
	has_clan:      bool,
	clan_name:     utils.Short_String(32),
	clan_tag:      utils.Short_String(8),
	clan_faction:  Social_Faction,
	clan_role:     utils.Short_String(16),
	clan_members:  int,
	clan_roster:   []Social_Member,
	friends:       []Social_Friend,
	incoming:      int,
	outgoing:      int,
	tab:           Social_Tab,
	selected_friend: utils.Short_String(32),
	messages:      [SOCIAL_CHAT_MAX]Social_Message,
	message_count: int,
	latest_id:     i64,
	chat_started:  bool, // the after=0 fetch has succeeded
	last_poll:     f64,
	input:         utils.Short_String(SOCIAL_INPUT_MAX),
	pending_raw:   utils.Short_String(SOCIAL_INPUT_MAX),
	pending_text:  utils.Short_String(SOCIAL_INPUT_MAX),
	pending_to:    utils.Short_String(32),
	pending_channel: Social_Channel,
	sending:       bool,
	send_wanted:   bool,
	refresh_wanted: bool,
	fetch:         ^Social_Fetch,
}

// ---------------------------------------------------------------------------------
// The platform's shapes

@(private = "file")
Social_Account_Wire :: struct {
	id:       i64    `json:"id"`,
	username: string `json:"username"`,
}

@(private = "file")
Social_Profile_Wire :: struct {
	faction:    string `json:"faction"`,
	gender:     string `json:"gender"`,
	hobbies:    string `json:"hobbies"`,
	avatar_url: string `json:"avatar_url"`,
	updated_at: i64    `json:"updated_at"`,
}

@(private = "file")
Social_Member_Wire :: struct {
	account_id: i64    `json:"account_id"`,
	username:   string `json:"username"`,
	role:       string `json:"role"`,
	joined_at:  i64    `json:"joined_at"`,
}

@(private = "file")
Social_Clan_Wire :: struct {
	id:               i64                   `json:"id"`,
	name:             string                `json:"name"`,
	tag:              string                `json:"tag"`,
	faction:          string                `json:"faction"`,
	role:             string                `json:"role"`,
	owner_account_id: i64                   `json:"owner_account_id"`,
	created_at:       i64                   `json:"created_at"`,
	members:          int                   `json:"members"`,
	roster:           []Social_Member_Wire  `json:"roster"`,
}

@(private = "file")
Social_Friend_Wire :: struct {
	account_id: i64    `json:"account_id"`,
	username:   string `json:"username"`,
	faction:    string `json:"faction"`,
	avatar_url: string `json:"avatar_url"`,
	since:      i64    `json:"since"`,
}

@(private = "file")
Social_Request_Wire :: struct {
	account_id: i64    `json:"account_id"`,
	username:   string `json:"username"`,
	faction:    string `json:"faction"`,
	avatar_url: string `json:"avatar_url"`,
	created_at: i64    `json:"created_at"`,
}

@(private = "file")
Social_Overview_Wire :: struct {
	account:           Social_Account_Wire   `json:"account"`,
	profile:           Social_Profile_Wire   `json:"profile"`,
	clan:              Social_Clan_Wire      `json:"clan"`,
	friends:           []Social_Friend_Wire  `json:"friends"`,
	incoming_requests: []Social_Request_Wire `json:"incoming_requests"`,
	outgoing_requests: []Social_Request_Wire `json:"outgoing_requests"`,
}

@(private = "file")
Social_Message_Wire :: struct {
	id:         i64    `json:"id"`,
	channel:    string `json:"channel"`,
	faction:    string `json:"faction"`,
	clan_id:    i64    `json:"clan_id"`,
	sender_id:  i64    `json:"sender_id"`,
	sender:     string `json:"sender"`,
	target_id:  i64    `json:"target_id"`,
	target:     string `json:"target"`,
	text:       string `json:"text"`,
	created_at: i64    `json:"created_at"`,
}

@(private = "file")
Social_Chat_Reply :: struct {
	messages:  []Social_Message_Wire `json:"messages"`,
	latest_id: i64                   `json:"latest_id"`,
}

@(private = "file")
Social_Send_Reply :: struct {
	message: Social_Message_Wire `json:"message"`,
}

@(private = "file")
Social_Send_Body :: struct {
	channel: string `json:"channel"`,
	text:    string `json:"text"`,
	to:      string `json:"to,omitempty"`,
}

// ---------------------------------------------------------------------------------
// One request on its thread

Social_Fetch_Kind :: enum {
	Overview,
	Chat_Initial,
	Chat_Poll,
	Send,
}

@(private = "file")
Social_Fetch :: struct {
	thread: ^thread.Thread,
	done:   bool, // atomic: the thread's work is over, and what follows may be read
	kind:   Social_Fetch_Kind,
	method: string,
	url:    string,
	body:   string,
	token:  string,
	reply:  []u8,
	status: int,
	ok:     bool,
}

@(private = "file")
social_fetch_free :: proc(f: ^Social_Fetch) {
	if f.thread != nil {
		thread.join(f.thread)
		thread.destroy(f.thread)
	}
	delete(f.url)
	delete(f.body)
	delete(f.token)
	delete(f.reply)
	free(f)
}

@(private = "file")
social_start_fetch :: proc(s: ^Social, kind: Social_Fetch_Kind, method, url, body, token: string) -> bool {
	if s.fetch != nil do return false
	f := new(Social_Fetch)
	f.kind = kind
	f.method = method
	f.url = strings.clone(url)
	f.body = strings.clone(body)
	f.token = strings.clone(token)
	f.thread = thread.create_and_start_with_data(f, proc(data: rawptr) {
		f := (^Social_Fetch)(data)
		f.reply, f.status, f.ok = http.request_json(f.method, f.url, f.body, f.token, AGENT, context.allocator)
		sync.atomic_store(&f.done, true)
	})
	if f.thread == nil {
		delete(f.url)
		delete(f.body)
		delete(f.token)
		free(f)
		return false
	}
	s.fetch = f
	return true
}

// ---------------------------------------------------------------------------------
// Life

social_init :: proc(s: ^Social) {
	s^ = {}
	_ = virtual.arena_init_growing(&s.arena)
	s.tab = .Faction
	s.status = .Idle
}

social_destroy :: proc(s: ^Social) {
	if s.fetch != nil {
		social_fetch_free(s.fetch)
		s.fetch = nil
	}
	virtual.arena_destroy(&s.arena)
	s^ = {}
}

social_enter :: proc(menu: ^Menu) {
	menu.social.active = true
	social_refresh(menu)
}

social_leave :: proc(s: ^Social) {
	s.active = false
	s.refresh_wanted = false
	s.send_wanted = false
}

@(private = "file")
social_platform_url :: proc(menu: ^Menu) -> string {
	return strings.trim_right(strings.trim_space(menu.config.network.platform), "/")
}

@(private = "file")
social_set_short :: proc(s: ^utils.Short_String($N), text: string) {
	if len(text) <= N {
		utils.short_string_set(s, text)
		return
	}
	cut := N
	for cut > 0 && (text[cut] & 0xC0) == 0x80 do cut -= 1 // don't cut a character in two
	utils.short_string_set(s, text[:cut])
}

@(private = "file")
social_reply_error :: proc(reply: []u8, status: int) -> string {
	if status == 0 do return "The Soldat Reloaded website can't be reached right now."
	if len(reply) > 0 {
		err: Api_Error
		if json.unmarshal(reply, &err, allocator = context.temp_allocator) == nil && err.error != "" do return err.error
	}
	if status > 0 do return fmt.tprintf("The website answered %d. Try again.", status)
	return "The website's answer couldn't be read."
}

@(private = "file")
social_set_notice :: proc(s: ^Social, text: string, is_error: bool) {
	social_set_short(&s.notice, text)
	s.notice_error = is_error
}

@(private = "file")
social_signed_out :: proc(menu: ^Menu, expired: bool) {
	s := &menu.social
	ui.edit_stop(&menu.kit)
	if expired do menu.config.account.token = "" // the session isn't accepted; Gather signs in again
	s.status = .SignedOut
	social_set_short(&s.error, "Your session expired. Sign in again on the Gather page." if expired else "Sign in on the Gather page to use Faction, Clan and Friends chat.")
	s.chat_started = false
	s.message_count = 0
	s.latest_id = 0
	s.chat_error = {}
	s.notice = {}
	s.notice_error = false
	s.send_wanted = false
	s.sending = false
	s.refresh_wanted = false
}

// ---------------------------------------------------------------------------------
// Refreshing, polling and sending

social_refresh :: proc(menu: ^Menu) {
	s := &menu.social
	ui.edit_stop(&menu.kit) // the input goes with the loading page
	s.refresh_wanted = true
	s.notice = {}
	s.notice_error = false
	if s.fetch == nil do social_start_refresh(menu)
}

@(private = "file")
social_start_refresh :: proc(menu: ^Menu) {
	s := &menu.social
	s.refresh_wanted = false
	s.send_wanted = false
	s.sending = false
	s.notice = {}
	s.notice_error = false
	s.chat_error = {}
	s.chat_started = false
	s.message_count = 0
	s.latest_id = 0
	s.last_poll = 0
	s.error = {}
	token := menu.config.account.token
	if token == "" {
		social_signed_out(menu, false)
		return
	}
	base := social_platform_url(menu)
	if base == "" {
		s.status = .Failed
		social_set_short(&s.error, "Set the account website on the Gather page first.")
		return
	}
	s.status = .Loading
	url := fmt.tprintf("%s/api/social", base)
	if !social_start_fetch(s, .Overview, "GET", url, "", token) {
		s.status = .Failed
		social_set_short(&s.error, "The social request couldn't be started.")
	}
}

@(private = "file")
social_start_chat :: proc(menu: ^Menu, after: i64, kind: Social_Fetch_Kind) -> bool {
	s := &menu.social
	base := social_platform_url(menu)
	token := menu.config.account.token
	if base == "" || token == "" do return false
	url := fmt.tprintf("%s/api/social/chat?after=%d&limit=%d", base, after, SOCIAL_CHAT_LIMIT)
	return social_start_fetch(s, kind, "GET", url, "", token)
}

@(private = "file")
social_start_send :: proc(menu: ^Menu) -> bool {
	s := &menu.social
	if s.sending do return false
	base := social_platform_url(menu)
	token := menu.config.account.token
	if base == "" || token == "" {
		s.send_wanted = false
		return false
	}
	channel: string
	switch s.pending_channel {
	case .Faction: channel = "faction"
	case .Clan:    channel = "clan"
	case .DM:      channel = "dm"
	}
	body := Social_Send_Body {
		channel = channel,
		text    = utils.short_string_text(&s.pending_text),
		to      = utils.short_string_text(&s.pending_to) if s.pending_channel == .DM else "",
	}
	data, err := json.marshal(body, allocator = context.temp_allocator)
	if err != nil {
		social_set_notice(s, "The client couldn't build the message.", true)
		s.send_wanted = false
		return false
	}
	url := fmt.tprintf("%s/api/social/chat", base)
	s.send_wanted = false
	s.sending = true
	if !social_start_fetch(s, .Send, "POST", url, string(data), token) {
		s.sending = false
		s.send_wanted = true
		return false
	}
	return true
}

// A message to send, from the input and the tab's channel; the input stays until the
// server accepts it. True if it may be sent.
social_send :: proc(menu: ^Menu) {
	s := &menu.social
	if s.status != .Ready || s.sending || s.send_wanted do return
	to := ""
	switch s.tab {
	case .Faction:
		if s.faction == .None {
			social_set_notice(s, "Choose a faction on the website to send faction chat.", true)
			return
		}
	case .Clan:
		if !s.has_clan {
			social_set_notice(s, "Join or create a clan on the website to send clan chat.", true)
			return
		}
	case .Friends:
		to = utils.short_string_text(&s.selected_friend)
		if to == "" {
			social_set_notice(s, "Pick a friend above to send a direct message.", true)
			return
		}
	}
	raw := utils.short_string_text(&s.input)
	text := strings.trim_space(raw)
	if text == "" {
		social_set_notice(s, "Type a message first.", true)
		return
	}
	// snapshot what is being sent, so a later edit isn't lost when this one is accepted
	utils.short_string_set(&s.pending_raw, raw)
	utils.short_string_set(&s.pending_text, text)
	utils.short_string_set(&s.pending_to, to)
	s.pending_channel = .Faction if s.tab == .Faction else .Clan if s.tab == .Clan else .DM
	s.send_wanted = true
	s.notice = {}
	s.notice_error = false
}

// Each frame the menu runs: a request taken when it is done; and while the page is open,
// the next step scheduled — a refresh if asked, a queued send, or the chat poll.
social_update :: proc(menu: ^Menu) {
	s := &menu.social
	if s.fetch != nil && sync.atomic_load(&s.fetch.done) {
		f := s.fetch
		s.fetch = nil
		social_take(menu, f)
		social_fetch_free(f)
	}
	if !s.active || menu.in_game || menu.page != .Social do return
	if s.status == .Idle do s.refresh_wanted = true
	if s.fetch != nil do return
	if s.refresh_wanted {
		social_start_refresh(menu)
		return
	}
	if s.status == .Ready && s.send_wanted && !s.sending {
		if social_start_send(menu) do return
	}
	if s.status != .Ready do return
	now := rl.GetTime()
	if !s.chat_started {
		if s.last_poll == 0 || now - s.last_poll >= SOCIAL_POLL_SECONDS {
			s.last_poll = now
			_ = social_start_chat(menu, 0, .Chat_Initial)
		}
	} else if s.last_poll == 0 || now - s.last_poll >= SOCIAL_POLL_SECONDS {
		s.last_poll = now
		_ = social_start_chat(menu, s.latest_id, .Chat_Poll)
	}
}

// ---------------------------------------------------------------------------------
// Taking the answers

@(private = "file")
social_take :: proc(menu: ^Menu, f: ^Social_Fetch) {
	switch f.kind {
	case .Overview:     social_take_overview(menu, f)
	case .Chat_Initial: social_take_chat(menu, f, initial = true)
	case .Chat_Poll:    social_take_chat(menu, f, initial = false)
	case .Send:         social_take_send(menu, f)
	}
}

@(private = "file")
social_append_message :: proc(s: ^Social, msg: Social_Message) {
	for &existing in s.messages[:s.message_count] {
		if msg.id != 0 && existing.id == msg.id do return
	}
	if s.message_count >= SOCIAL_CHAT_MAX {
		for i in 0 ..< SOCIAL_CHAT_MAX - 1 do s.messages[i] = s.messages[i + 1]
		s.message_count = SOCIAL_CHAT_MAX - 1
	}
	s.messages[s.message_count] = msg
	s.message_count += 1
	if msg.id > s.latest_id do s.latest_id = msg.id
}

@(private = "file")
social_append_wire :: proc(s: ^Social, wire: ^Social_Message_Wire) -> bool {
	msg: Social_Message
	switch wire.channel {
	case "faction": msg.channel = .Faction
	case "clan":    msg.channel = .Clan
	case "dm":      msg.channel = .DM
	case:           return false
	}
	msg.id = wire.id
	msg.sender_id = wire.sender_id
	msg.target_id = wire.target_id
	social_set_short(&msg.sender, wire.sender)
	social_set_short(&msg.target, wire.target)
	social_set_short(&msg.text, wire.text)
	msg.created_at = wire.created_at
	social_append_message(s, msg)
	return true
}

@(private = "file")
social_take_overview :: proc(menu: ^Menu, f: ^Social_Fetch) {
	s := &menu.social
	if f.status == 401 {
		social_signed_out(menu, true)
		return
	}
	if !f.ok {
		s.status = .Failed
		social_set_short(&s.error, social_reply_error(f.reply, f.status))
		return
	}
	overview: Social_Overview_Wire
	if err := json.unmarshal(f.reply, &overview, allocator = context.temp_allocator); err != nil {
		s.status = .Failed
		social_set_short(&s.error, "The website sent a social profile the client couldn't read.")
		return
	}

	virtual.arena_free_all(&s.arena)
	s.clan_roster = nil
	s.friends = nil
	s.clan_name, s.clan_tag, s.clan_role, s.clan_faction, s.clan_members = {}, {}, {}, .None, 0

	s.account_id = overview.account.id
	name := overview.account.username
	if name == "" do name = menu.config.account.username
	social_set_short(&s.username, name)
	s.faction = social_faction_from(overview.profile.faction)

	s.has_clan = overview.clan.id != 0 || overview.clan.name != ""
	if s.has_clan {
		social_set_short(&s.clan_name, overview.clan.name)
		social_set_short(&s.clan_tag, overview.clan.tag)
		social_set_short(&s.clan_role, overview.clan.role)
		s.clan_faction = social_faction_from(overview.clan.faction)
		s.clan_members = overview.clan.members
		if len(overview.clan.roster) > 0 {
			roster := make([]Social_Member, len(overview.clan.roster), virtual.arena_allocator(&s.arena))
			for member, i in overview.clan.roster {
				social_set_short(&roster[i].username, member.username)
				social_set_short(&roster[i].role, member.role)
			}
			s.clan_roster = roster
		}
	}
	if len(overview.friends) > 0 {
		friends := make([]Social_Friend, len(overview.friends), virtual.arena_allocator(&s.arena))
		for friend, i in overview.friends {
			social_set_short(&friends[i].username, friend.username)
			friends[i].faction = social_faction_from(friend.faction)
		}
		s.friends = friends
	}
	s.incoming = len(overview.incoming_requests)
	s.outgoing = len(overview.outgoing_requests)
	if utils.short_string_text(&s.selected_friend) != "" {
		found := false
		for &friend in s.friends {
			if strings.equal_fold(utils.short_string_text(&friend.username), utils.short_string_text(&s.selected_friend)) do found = true
		}
		if !found do s.selected_friend = {}
	}

	s.status = .Ready
	s.error = {}
	s.chat_started = false
	s.message_count = 0
	s.latest_id = 0
	s.chat_error = {}
	s.last_poll = 0
}

@(private = "file")
social_take_chat :: proc(menu: ^Menu, f: ^Social_Fetch, initial: bool) {
	s := &menu.social
	if f.status == 401 {
		social_signed_out(menu, true)
		return
	}
	now := rl.GetTime()
	if !f.ok {
		social_set_short(&s.chat_error, social_reply_error(f.reply, f.status))
		s.last_poll = now
		return
	}
	reply: Social_Chat_Reply
	if err := json.unmarshal(f.reply, &reply, allocator = context.temp_allocator); err != nil {
		social_set_short(&s.chat_error, "The website sent chat the client couldn't read.")
		s.last_poll = now
		return
	}
	if initial {
		s.message_count = 0
		s.latest_id = 0
		s.chat_started = true
	}
	s.chat_error = {}
	if reply.latest_id > s.latest_id do s.latest_id = reply.latest_id
	for &wire in reply.messages do social_append_wire(s, &wire)
	s.last_poll = now
}

@(private = "file")
social_take_send :: proc(menu: ^Menu, f: ^Social_Fetch) {
	s := &menu.social
	s.sending = false
	if f.status == 401 {
		social_signed_out(menu, true)
		return
	}
	if !f.ok {
		social_set_notice(s, social_reply_error(f.reply, f.status), true)
		return
	}
	reply: Social_Send_Reply
	if err := json.unmarshal(f.reply, &reply, allocator = context.temp_allocator); err != nil {
		social_set_notice(s, "The website sent a message the client couldn't read.", true)
		return
	}
	_ = social_append_wire(s, &reply.message)
	// Clear what was sent, unless the player has already started another line.
	if utils.short_string_text(&s.input) == utils.short_string_text(&s.pending_raw) {
		utils.short_string_set(&s.input, "")
		if menu.kit.edit.key == &s.input do ui.edit_begin(&menu.kit, &s.input, "", SOCIAL_INPUT_MAX)
	}
	s.notice = {}
	s.notice_error = false
	s.send_wanted = false
}

// ---------------------------------------------------------------------------------
// Small questions the page asks

@(private = "file")
social_faction_from :: proc(text: string) -> Social_Faction {
	switch text {
	case "communists": return .Communists
	case "fascists":   return .Fascists
	}
	return .None
}

social_faction_name :: proc(f: Social_Faction) -> string {
	switch f {
	case .Communists: return "Communists"
	case .Fascists:   return "Fascists"
	case .None:       return "No faction"
	}
	return "No faction"
}

social_faction_short :: proc(f: Social_Faction) -> string {
	switch f {
	case .Communists: return "Communists"
	case .Fascists:   return "Fascists"
	case .None:       return "No faction"
	}
	return "No faction"
}
