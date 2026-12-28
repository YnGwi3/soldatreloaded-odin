package client_test

import "core:encoding/json"
import "core:strings"
import "core:testing"

import "../../apps/client/menu"

// The clip-of-the-week popup's gating: a clip must exist, popups must be on, the week
// must be known, it must not have been dismissed for that week, and it must not already
// have shown this run.
@(test)
clip_popup_gating :: proc(t: ^testing.T) {
	week := "2026-W03"
	testing.expect(t, menu.news_popup_should_show(true, true, "", week, false))
	testing.expect(t, menu.news_popup_should_show(true, true, "2026-W02", week, false), "a dismissal from another week doesn't suppress this one")
	testing.expect(t, !menu.news_popup_should_show(false, true, "", week, false), "no clip, no popup")
	testing.expect(t, !menu.news_popup_should_show(true, false, "", week, false), "popups turned off")
	testing.expect(t, !menu.news_popup_should_show(true, true, week, week, false), "dismissed this week")
	testing.expect(t, !menu.news_popup_should_show(true, true, week, week, true), "already shown this run")
	testing.expect(t, !menu.news_popup_should_show(true, true, "", week, true), "already shown this run, even without a dismissal")
	testing.expect(t, !menu.news_popup_should_show(true, true, "", "", false), "no week to compare")
}

// The clip popup's embedded player is 16:9 inside the popup: its rectangle keeps that
// shape at every popup width, and the gating (once a week, once a run, popups on) is the
// same whether the featured clip has a source video or is an older one.
@(test)
clip_popup_video_layout :: proc(t: ^testing.T) {
	for inner_w in ([]f32{280, 320, 395, 420}) {
		rect := menu.news_popup_video_rect(20, 100, inner_w)
		testing.expect_value(t, rect.x, f32(20))
		testing.expect_value(t, rect.y, f32(100))
		testing.expect_value(t, rect.width, inner_w)
		testing.expectf(t, abs(rect.height - inner_w * 9 / 16) < 0.001, "16:9 for width %v: height %v", inner_w, rect.height)
		testing.expectf(t, abs(rect.height * 16 - rect.width * 9) < 0.01, "16:9 ratio for width %v", inner_w)
	}
	// The popup still comes up once a week and once a run, and never when turned off.
	testing.expect(t, menu.news_popup_should_show(true, true, "", "2026-W03", false), "a source clip opens the popup like any other")
	testing.expect(t, !menu.news_popup_should_show(true, false, "", "2026-W03", false), "popups off still suppress the video popup")
	testing.expect(t, !menu.news_popup_should_show(true, true, "2026-W03", "2026-W03", false), "dismissed this week still suppresses the video popup")
	testing.expect(t, !menu.news_popup_should_show(true, true, "", "2026-W03", true), "once per run still holds for the video popup")
}

// The ISO week the popup's dismissal is keyed by, as the platform reports it in
// "YYYY-Www": UTC, Monday first, the week of its Thursday.
@(test)
clip_popup_iso_week :: proc(t: ^testing.T) {
	cases := []struct {
		unix: i64,
		week: string,
	}{
		{1767225600, "2026-W01"}, // 2026-01-01, a Thursday
		{1798675200, "2026-W53"}, // 2026-12-31, a Thursday
		{1798761600, "2026-W53"}, // 2027-01-01, a Friday
		{1609459200, "2020-W53"}, // 2021-01-01, a Friday
		{1609372800, "2020-W53"}, // 2020-12-31, a Thursday
		{1577664000, "2020-W01"}, // 2019-12-30, a Monday
		{1577836800, "2020-W01"}, // 2020-01-01, a Wednesday
		{1609718400, "2021-W01"}, // 2021-01-04, a Monday
	}
	for c in cases {
		got := menu.site_week_text(c.unix)
		testing.expectf(t, got == c.week, "week of unix %d is %s, got %s", c.unix, c.week, got)
		y, w := menu.site_iso_week(c.unix)
		testing.expectf(t, y == int(c.week[0] - '0') * 1000 + int(c.week[1] - '0') * 100 + int(c.week[2] - '0') * 10 + int(c.week[3] - '0'), "iso year of unix %d", c.unix)
		testing.expectf(t, w == int(c.week[6] - '0') * 10 + int(c.week[7] - '0'), "iso week number of unix %d", c.unix)
	}
}

// The small formatting helpers the News and Leaderboards pages draw with.
@(test)
website_text_helpers :: proc(t: ^testing.T) {
	testing.expect_value(t, menu.site_date_text(1767225600), "2026-01-01")
	testing.expect_value(t, menu.site_date_text(0), "")
	testing.expect_value(t, menu.site_duration_text(42), "0:42")
	testing.expect_value(t, menu.site_duration_text(65), "1:05")
	testing.expect_value(t, menu.site_duration_text(0), "")
	testing.expect_value(t, menu.site_ratio_text(1.234), "1.23")
	testing.expect_value(t, menu.site_percent_text(0.573), "57.3%")
	testing.expect_value(t, menu.site_path_escape("Alice_1"), "Alice_1")
	testing.expect_value(t, menu.site_path_escape("a b/c"), "a%20b%2Fc")
}

// The shapes the platform's API answers with, as the pages unmarshal them. Field tags
// are easy to get wrong (the clip's "map" is not Odin's `map`), so keep a sample of each.
@(test)
website_api_shapes :: proc(t: ^testing.T) {
	// Community and official items share one shape, newest first by publication day and
	// hour, with author/account_id/created_at/official/mine alongside the original five.
	news := `{
		"items": [
			{"id": 12, "title": "My first gather", "tag": "Community", "body": "First line.\n\nSecond line.", "date": "23 Dec 2026 12:00 UTC", "author": "Alice", "account_id": 3, "created_at": 1798027200, "official": false, "mine": true},
			{"id": 1000008, "title": "Nico is alive: a correction", "tag": "Mental health", "body": "A correction.", "date": "28 Dec 2026 14:00 UTC", "author": "Soldat Reloaded", "account_id": 0, "created_at": 1798466400, "official": true, "mine": false}
		],
		"featured_clip": {"id": 7, "title": "Mint run", "author": "Alice", "account_id": 3, "map": "ctf_Mint", "duration_seconds": 42, "created_at": 1767225600, "week": "2026-W01", "demo_size": 1000, "voice_size": 200, "has_voice": true, "has_video": true, "has_source": true, "has_game_audio": true, "mine": false, "reported": false},
		"week": "2026-W01"
	}`
	nr: menu.Site_News_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)news, &nr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(nr.items), 2)
	testing.expect_value(t, nr.items[0].title, "My first gather")
	testing.expect_value(t, nr.items[0].tag, "Community")
	testing.expect_value(t, nr.items[0].date, "23 Dec 2026 12:00 UTC")
	testing.expect_value(t, nr.items[0].author, "Alice")
	testing.expect_value(t, nr.items[0].account_id, i64(3))
	testing.expect_value(t, nr.items[0].created_at, i64(1798027200))
	testing.expect_value(t, nr.items[0].official, false)
	testing.expect_value(t, nr.items[0].mine, true)
	testing.expect_value(t, nr.items[1].title, "Nico is alive: a correction")
	testing.expect_value(t, nr.items[1].tag, "Mental health")
	testing.expect_value(t, nr.items[1].date, "28 Dec 2026 14:00 UTC")
	testing.expect_value(t, nr.items[1].created_at, i64(1798466400))
	testing.expect_value(t, nr.items[1].author, "Soldat Reloaded")
	testing.expect_value(t, nr.items[1].official, true)
	testing.expect_value(t, nr.items[1].mine, false)
	testing.expect_value(t, nr.week, "2026-W01")

	// An older answer without the community fields still reads: they default to zero.
	old_news := `{"items": [{"id": 1, "title": "Old news", "tag": "News", "body": "Old body.", "date": "1 Jan 2026"}], "featured_clip": null, "week": "2026-W01"}`
	onr: menu.Site_News_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)old_news, &onr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, onr.items[0].author, "")
	testing.expect_value(t, onr.items[0].official, false)
	testing.expect_value(t, onr.items[0].mine, false)
	clip, has_clip := nr.featured_clip.?
	testing.expect(t, has_clip)
	testing.expect_value(t, clip.map_name, "ctf_Mint")
	testing.expect_value(t, clip.author, "Alice")
	testing.expect_value(t, clip.duration_seconds, i64(42))
	testing.expect_value(t, clip.has_voice, true)
	testing.expect_value(t, clip.has_video, true)
	testing.expect_value(t, clip.has_source, true)
	testing.expect_value(t, clip.has_game_audio, true)

	// An older featured clip without the source/game-audio fields still reads: the new
	// fields default to false, so the popup keeps its metadata + PLAY CLIP behaviour.
	old_clip_news := `{"items": [], "featured_clip": {"id": 2, "title": "Old clip", "author": "Bob", "account_id": 1, "map": "ctf_Ash", "duration_seconds": 10, "created_at": 1767225600, "week": "2026-W01", "demo_size": 10, "voice_size": 0, "has_voice": false, "mine": false, "reported": false}, "week": "2026-W01"}`
	ocnr: menu.Site_News_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)old_clip_news, &ocnr, allocator = context.temp_allocator), nil)
	old_clip, has_old_clip := ocnr.featured_clip.?
	testing.expect(t, has_old_clip)
	testing.expect_value(t, old_clip.has_voice, false)
	testing.expect_value(t, old_clip.has_video, false)
	testing.expect_value(t, old_clip.has_source, false)
	testing.expect_value(t, old_clip.has_game_audio, false)

	empty_news := `{"items": [], "featured_clip": null, "week": "2026-W02"}`
	enr: menu.Site_News_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)empty_news, &enr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(enr.items), 0)
	_, has_none := enr.featured_clip.?
	testing.expect(t, !has_none)

	gather := `{
		"players": [
			{"account": {"id": 3, "username": "Alice", "mmr": 1123, "mmr_games": 9, "honour": 4, "dishonour": 1, "honour_score": 3},
				"stats": {"matches": 9, "match_wins": 5, "match_draws": 1, "match_losses": 3, "kd_ratio": 1.25, "win_rate": 0.6, "rating": {"score": 6.4, "rounds": 21, "profile": "all-round"}}},
			{"account": {"id": 4, "username": "Private", "mmr": 1010, "honour_score": 2}, "stats": {}, "private": true}
		],
		"sort": "mmr"
	}`
	gr: menu.Site_Ladder_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)gather, &gr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(gr.players), 2)
	testing.expect_value(t, gr.players[0].account.username, "Alice")
	testing.expect_value(t, gr.players[0].account.honour_score, 3)
	testing.expect_value(t, gr.players[0].stats.match_wins, 5)
	testing.expect_value(t, gr.players[0].stats.rating.rounds, 21)
	testing.expect_value(t, gr.players[0].stats.rating.profile, "all-round")
	testing.expect(t, !gr.players[0].is_private, "older public rows default to visible")
	testing.expect(t, gr.players[1].is_private, "private rows expose their visibility state")
	testing.expect_value(t, gr.players[1].account.mmr, 1010)
	testing.expect_value(t, gr.players[1].account.honour_score, 2)
	testing.expect_value(t, gr.players[1].stats.matches, 0)
	testing.expect_value(t, gr.sort, "mmr")

	list := `{"entries": [
		{"account": {"id": 3, "username": "Alice", "mmr": 1010}, "kills": 40, "deaths": 20, "rounds": 12, "kd_ratio": 2.0, "wins": 6, "win_rate": 0.5, "mmr": 1040},
		{"account": {"id": 4, "username": "Private", "mmr": 900}, "private": true, "mmr": 900}
	]}`
	lr: menu.Site_List_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)list, &lr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(lr.entries), 2)
	testing.expect_value(t, lr.entries[0].account.username, "Alice")
	testing.expect_value(t, lr.entries[0].wins, 6)
	testing.expect_value(t, lr.entries[0].kills, 40)
	testing.expect_value(t, lr.entries[0].mmr, 1040)
	testing.expect(t, lr.entries[1].is_private, "private deathmatch and SSM rows expose their visibility state")
	testing.expect_value(t, lr.entries[1].account.mmr, 900)

	no_matches := `{"entries": null}`
	lnr: menu.Site_List_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)no_matches, &lnr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, len(lnr.entries), 0)

	profile := `{
		"private": false,
		"account": {"id": 3, "username": "Alice", "mmr": 1123, "mmr_games": 9, "honour": 4, "dishonour": 1, "honour_score": 3},
		"stats": {"matches": 9, "match_wins": 5, "match_draws": 1, "match_losses": 3, "maps_played": 22, "map_wins": 11, "map_draws": 2, "map_losses": 9,
			"kills": 120, "deaths": 96, "assists": 14, "kd_ratio": 1.25, "win_rate": 0.6, "damage_ratio": 1.1, "caps_per_map": 0.7, "accuracy": 0.42,
			"rating": {"score": 6.4, "damage_lane": 5.9, "objective_lane": 6.6, "rounds": 21, "mvps": 2, "profile": "all-round", "provisional": false}},
		"deathmatch": {"rounds": 12, "kills": 40, "deaths": 20, "wins": 6, "kd_ratio": 2.0, "win_rate": 0.5, "mmr": 1040},
		"ssm": {"rounds": 5, "kills": 18, "deaths": 15, "wins": 2, "kd_ratio": 1.2, "win_rate": 0.4, "mmr": 980}
	}`
	pr: menu.Site_Profile_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)profile, &pr, allocator = context.temp_allocator), nil)
	testing.expect(t, !pr.is_private)
	testing.expect_value(t, pr.account.username, "Alice")
	testing.expect_value(t, pr.stats.map_wins, 11)
	testing.expect_value(t, pr.stats.rating.objective_lane, 6.6)
	testing.expect_value(t, pr.stats.rating.profile, "all-round")
	testing.expect_value(t, pr.deathmatch.rounds, 12)
	testing.expect_value(t, pr.deathmatch.kd_ratio, 2.0)
	testing.expect_value(t, pr.ssm.rounds, 5)
	testing.expect_value(t, pr.ssm.mmr, 980)

	private_profile := `{"private": true, "account": {"username": "Private", "mmr": 1010}}`
	ppr: menu.Site_Profile_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)private_profile, &ppr, allocator = context.temp_allocator), nil)
	testing.expect(t, ppr.is_private)
	testing.expect_value(t, ppr.account.mmr, 1010)
	testing.expect_value(t, ppr.stats.matches, 0)
}

// The composer's draft rules mirror the platform's: title 3..100 runes, tag 1..24, body
// 1..4000. Character (rune) counts, not bytes, and the ends are trimmed first.
@(test)
news_draft_validation :: proc(t: ^testing.T) {
	// A good draft, and the whitespace around it trimmed.
	_, ok := menu.news_validate_draft("Hello there", "Community", "A body.")
	testing.expect(t, ok, "a normal draft is fine")
	_, ok = menu.news_validate_draft("  Hello there  ", "  Community  ", "  A body.  ")
	testing.expect(t, ok, "whitespace around the fields is trimmed")

	// Title: 3 to 100 runes.
	if _, ok := menu.news_validate_draft("ab", "Community", "A body."); ok do testing.expect(t, false, "a 2-character title is too short")
	if _, ok := menu.news_validate_draft("   ab   ", "Community", "A body."); ok do testing.expect(t, false, "a 2-character title is too short after trimming")
	if _, ok := menu.news_validate_draft("abc", "Community", "A body."); !ok do testing.expect(t, false, "a 3-character title is fine")
	if _, ok := menu.news_validate_draft(strings.repeat("a", 100, context.temp_allocator), "Community", "A body."); !ok do testing.expect(t, false, "a 100-character title is fine")
	if _, ok := menu.news_validate_draft(strings.repeat("a", 101, context.temp_allocator), "Community", "A body."); ok do testing.expect(t, false, "a 101-character title is too long")

	// Tag: 1 to 24 runes.
	if _, ok := menu.news_validate_draft("Hello there", "", "A body."); ok do testing.expect(t, false, "an empty tag is not allowed")
	if _, ok := menu.news_validate_draft("Hello there", "   ", "A body."); ok do testing.expect(t, false, "a blank tag is not allowed")
	if _, ok := menu.news_validate_draft("Hello there", "Community", "A body."); !ok do testing.expect(t, false, "a tag is fine")
	if _, ok := menu.news_validate_draft("Hello there", strings.repeat("t", 24, context.temp_allocator), "A body."); !ok do testing.expect(t, false, "a 24-character tag is fine")
	if _, ok := menu.news_validate_draft("Hello there", strings.repeat("t", 25, context.temp_allocator), "A body."); ok do testing.expect(t, false, "a 25-character tag is too long")

	// Body: 1 to 4000 runes.
	if _, ok := menu.news_validate_draft("Hello there", "Community", ""); ok do testing.expect(t, false, "an empty body is not allowed")
	if _, ok := menu.news_validate_draft("Hello there", "Community", "   "); ok do testing.expect(t, false, "a blank body is not allowed")
	if _, ok := menu.news_validate_draft("Hello there", "Community", "x"); !ok do testing.expect(t, false, "a one-character body is fine")
	if _, ok := menu.news_validate_draft("Hello there", "Community", strings.repeat("b", 4000, context.temp_allocator)); !ok do testing.expect(t, false, "a 4000-character body is fine")
	if _, ok := menu.news_validate_draft("Hello there", "Community", strings.repeat("b", 4001, context.temp_allocator)); ok do testing.expect(t, false, "a 4001-character body is too long")

	// Runes, not bytes: é is two bytes, so 100 of them are 200 bytes but 100 characters.
	if _, ok := menu.news_validate_draft(strings.repeat("é", 100, context.temp_allocator), "Community", "A body."); !ok do testing.expect(t, false, "a 100-rune multibyte title is fine")
	if _, ok := menu.news_validate_draft(strings.repeat("é", 101, context.temp_allocator), "Community", "A body."); ok do testing.expect(t, false, "a 101-rune multibyte title is too long")
	if _, ok := menu.news_validate_draft("Hello there", strings.repeat("é", 24, context.temp_allocator), "A body."); !ok do testing.expect(t, false, "a 24-rune multibyte tag is fine")
	if _, ok := menu.news_validate_draft("Hello there", strings.repeat("é", 25, context.temp_allocator), "A body."); ok do testing.expect(t, false, "a 25-rune multibyte tag is too long")

	// Every refusal says what is wrong.
	problem, valid := menu.news_validate_draft("ab", "Community", "A body.")
	testing.expect(t, !valid && problem != "", "a bad title has a message")
	problem, valid = menu.news_validate_draft("Hello there", "", "A body.")
	testing.expect(t, !valid && problem != "", "a missing tag has a message")
	problem, valid = menu.news_validate_draft("Hello there", "Community", "")
	testing.expect(t, !valid && problem != "", "a missing body has a message")
}

// The byline a news card shows: community items "by <author>", official items "Soldat
// Reloaded", and a sensible fallback for a community item without an author.
@(test)
news_byline_helper :: proc(t: ^testing.T) {
	community := menu.News_Item{author = "Alice", official = false}
	testing.expect_value(t, menu.news_byline(&community), "by Alice")
	official := menu.News_Item{author = "Soldat Reloaded", official = true}
	testing.expect_value(t, menu.news_byline(&official), "Soldat Reloaded")
	official_nameless := menu.News_Item{official = true}
	testing.expect_value(t, menu.news_byline(&official_nameless), "Soldat Reloaded")
	nameless := menu.News_Item{official = false}
	testing.expect_value(t, menu.news_byline(&nameless), "by a community player")
}

// What POST /api/news sends, and the 201 {"item": {...}} the platform answers with.
@(test)
news_post_shapes :: proc(t: ^testing.T) {
	post := menu.Site_News_Post{title = "Hello news", tag = "Community", body = "Body text."}
	data, err := json.marshal(post, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(data), `{"title":"Hello news","tag":"Community","body":"Body text."}`)

	reply := `{"item": {"id": 5, "title": "Hello news", "tag": "Community", "body": "Body text.", "date": "23 Dec 2026", "author": "Alice", "account_id": 3, "created_at": 1767225600, "official": false, "mine": true}}`
	pr: menu.Site_News_Post_Reply
	testing.expect_value(t, json.unmarshal(transmute([]u8)reply, &pr, allocator = context.temp_allocator), nil)
	testing.expect_value(t, pr.item.id, i64(5))
	testing.expect_value(t, pr.item.title, "Hello news")
	testing.expect_value(t, pr.item.tag, "Community")
	testing.expect_value(t, pr.item.body, "Body text.")
	testing.expect_value(t, pr.item.date, "23 Dec 2026")
	testing.expect_value(t, pr.item.author, "Alice")
	testing.expect_value(t, pr.item.account_id, i64(3))
	testing.expect_value(t, pr.item.created_at, i64(1767225600))
	testing.expect_value(t, pr.item.official, false)
	testing.expect_value(t, pr.item.mine, true)
}
