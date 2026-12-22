package server

import "core:strings"
import "core:testing"

@(test)
discord_queue_embed_has_names_and_snowflakes :: proc(t: ^testing.T) {
	body := discord_queue_body([]string{"Anna", `Rat"tle`})
	defer delete(body)
	testing.expect(t, strings.contains(body, `"content":null`), "webhook content stays null")
	testing.expect(t, strings.contains(body, `"color":8964601`), "embed colour is the queue colour")
	testing.expect(t, strings.contains(body, `"text":"You cannot add to this queue from Discord."`), "footer is kept")
	testing.expect(t, strings.contains(body, `🇺🇸 SR Queue [ Anna · Rat\"tle · ❄️ · ❄️ · ❄️ · ❄️ ]`), "names fill the slots and the rest stay snowflakes")
	testing.expect(t, strings.contains(body, `"attachments":[]`), "empty attachments")
}
