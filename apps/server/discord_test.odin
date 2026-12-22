package server

import "core:strings"
import "core:testing"

@(test)
discord_queue_embed_has_names_and_snowflakes :: proc(t: ^testing.T) {
	body := discord_queue_body([]string{"Anna", `Rat"tle`}, []string{"Anna", `Rat"tle`})
	defer delete(body)
	testing.expect(t, strings.contains(body, `"content":null`), "webhook content stays null")
	testing.expect(t, strings.contains(body, `"color":8964601`), "embed colour is the queue colour")
	testing.expect(t, strings.contains(body, `"text":"You cannot add to this queue from Discord."`), "footer is kept")
	testing.expect(t, strings.contains(body, `[Anna](https://soldat.c0ns.gripe/player/Anna)`), "player names link to their profiles")
	testing.expect(t, strings.contains(body, `[Rat\"tle](https://soldat.c0ns.gripe/player/Rat%22tle)`), "the link is URL-escaped")
	testing.expect(t, strings.contains(body, `[Anna](https://soldat.c0ns.gripe/player/Anna) · [Rat\"tle](https://soldat.c0ns.gripe/player/Rat%22tle) · ❄️ · ❄️ · ❄️ · ❄️ ]`), "names fill the slots and the rest stay snowflakes")
	testing.expect(t, strings.contains(body, `[How to play](https://soldat.c0ns.gripe/tutorial)`), "how-to-play link")
	testing.expect(t, strings.contains(body, `[Download for Windows & Linux](https://soldat.c0ns.gripe/downloads)`), "download link")
	testing.expect(t, strings.contains(body, `"attachments":[]`), "empty attachments")
}
