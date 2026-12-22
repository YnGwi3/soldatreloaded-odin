package server

// The public lobby's queue-status message in Discord. A webhook URL is read from
// DISCORD_QUEUE_WEBHOOK; each queue change posts the current six slots, with the empty
// ones left as snowflakes. Posting runs on its own thread so a slow Discord never stops
// the server's tick.

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:thread"

import "../../core/http"
import "../../core/utils"

DISCORD_QUEUE_ENV :: "DISCORD_QUEUE_WEBHOOK"
DISCORD_QUEUE_COLOR :: 8964601
DISCORD_QUEUE_FOOTER :: "You cannot add to this queue from Discord."
DISCORD_SNOWFLAKE :: "❄️"

@(private = "file")
Discord_Post :: struct {
	url:  string,
	body: string,
}

@(private = "file")
discord_json_string :: proc(b: ^strings.Builder, value: string) {
	strings.write_byte(b, '"')
	for c in value {
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				fmt.sbprintf(b, `\u%04x`, c)
			} else {
				strings.write_rune(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

// The exact webhook payload: the queue embed with the names in the six slots, each name
// linked to the player's profile on the website when the account is known.
discord_queue_body :: proc(names, usernames: []string) -> string {
	desc := strings.builder_make()
	strings.write_string(&desc, "🇺🇸 SR Queue [ ")
	for i in 0 ..< GATHER_QUEUE_SIZE {
		if i > 0 do strings.write_string(&desc, " · ")
		name := names[i] if i < len(names) else ""
		username := usernames[i] if i < len(usernames) else ""
		if name == "" {
			strings.write_string(&desc, DISCORD_SNOWFLAKE)
		} else if username != "" {
			strings.write_byte(&desc, '[')
			for c in name {
				if c == '\\' || c == '[' || c == ']' do strings.write_byte(&desc, '\\')
				strings.write_rune(&desc, c)
			}
			strings.write_string(&desc, "](https://soldat.c0ns.gripe/player/")
			escaped := net.percent_encode(username, context.temp_allocator)
			strings.write_string(&desc, escaped)
			strings.write_byte(&desc, ')')
		} else {
			strings.write_string(&desc, name)
		}
	}
	strings.write_string(&desc, " ]\n\n[How to play](https://soldat.c0ns.gripe/tutorial) · [Download for Windows & Linux](https://soldat.c0ns.gripe/downloads)")
	b := strings.builder_make()
	strings.write_string(&b, `{"content":null,"embeds":[{"description":`)
	discord_json_string(&b, strings.to_string(desc))
	strings.write_string(&b, `,"color":`)
	fmt.sbprintf(&b, "%d", DISCORD_QUEUE_COLOR)
	strings.write_string(&b, `,"footer":{"text":`)
	discord_json_string(&b, DISCORD_QUEUE_FOOTER)
	strings.write_string(&b, `}}],"attachments":[]}`)
	strings.builder_destroy(&desc)
	return strings.to_string(b)
}

@(private = "file")
discord_post_run :: proc(post: Discord_Post) {
	context.allocator = runtime.heap_allocator()
	reply, status, ok := http.request_json("POST", post.url, post.body, "", "soldatreloaded-server", runtime.heap_allocator())
	delete(reply, runtime.heap_allocator())
	if !ok {
		fmt.eprintfln("discord queue webhook failed (status %d)", status)
	}
	delete(post.url)
	delete(post.body)
}

@(private = "file")
discord_queue_post :: proc(body: string) {
	url := os.get_env(DISCORD_QUEUE_ENV, context.allocator)
	if url == "" {
		// No webhook configured (local development, tests): nothing to send.
		delete(body)
		return
	}
	post := Discord_Post{url = url, body = strings.clone(body)}
	delete(body)
	if thread.create_and_start_with_poly_data(post, discord_post_run, self_cleanup = true) == nil {
		delete(post.url)
		delete(post.body)
	}
}

// Compare the public queue with the last message posted and send a fresh embed when a
// player joins or leaves. The empty starting queue is the base state, so startup doesn't
// post a message until the queue changes.
gather_discord_queue_check :: proc(sv: ^Server) {
	g := &sv.gather
	if !g.lobby || !g.enabled || g.db.conn == nil do return
	if g.queue_kind != .Open do return
	ids: [GATHER_QUEUE_SIZE]i64
	names: [GATHER_QUEUE_SIZE]string
	usernames: [GATHER_QUEUE_SIZE]string
	count := min(g.queue_count, GATHER_QUEUE_SIZE)
	for i in 0 ..< count {
		slot := g.queue[i]
		if int(slot) >= MAX_PLAYERS do continue
		player := &sv.players[slot]
		ids[i] = player.account_id
		if player.joined {
			// The queue shows bare account names, without the in-game clan tag, and the
			// same account username feeds the profile link.
			name := utils.short_string_text(&player.account_name)
			if name == "" do name = utils.short_string_text(&player.name)
			names[i] = name
			usernames[i] = utils.short_string_text(&player.account_name)
		}
	}
	changed := count != g.discord_queue_count
	if !changed {
		for i in 0 ..< count {
			if ids[i] != g.discord_queue_ids[i] do changed = true
		}
	}
	if !changed do return
	g.discord_queue_ids = ids
	g.discord_queue_count = count
	discord_queue_post(discord_queue_body(names[:count] if count > 0 else nil, usernames[:count] if count > 0 else nil))
}
