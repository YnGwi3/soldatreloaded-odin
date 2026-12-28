package menu

// The News page (the menu's first page) and the clip-of-the-week popup.
//
// The page reads GET /api/news once when the main menu opens (plus its REFRESH button):
// the website's news items, and the clip of the week. Community items (written by
// players, with their author shown and their own items the player may delete) and the
// official Soldat Reloaded items are merged newest first by publication day and hour.
// The clip is featured in a card on the
// page, with a button to the Clips tab; and, once per run, a modal popup about it opens
// over the main menu at boot unless the player turned popups off or dismissed this
// week's.
//
// The popup has two forms, by what the website stored for the featured clip:
//   - a clip with its source video (`has_source`): the popup plays it as a 16:9 windowed
//     video embedded in the popup, autoplaying with its voice and game audio, and its
//     buttons are CLOSE, DON'T SHOW AGAIN THIS WEEK and TURN OFF POPUPS. The source AVI,
//     game WAV and voice WAV are fetched into demos/ (reusing any already cached) in the
//     background; the popup says it is loading, and an error offers RETRY. It never
//     starts the full-screen demo;
//   - an older clip without a source: the metadata popup with PLAY CLIP, as before; PLAY
//     CLIP opens the Clips tab and plays the clip there (its cached demo full screen, or
//     a windowed player when the clip has a source by then).
//
// A signed-in player also has the WRITE NEWS composer at the end of the page (POST
// /api/news through the same request helper); a guest is pointed to the Gather page to
// sign in. Requests run on threads of their own (menu/web_client.odin), so an unreachable
// website never holds a frame; their errors are shown on the page.
//
//   menu/news.odin           this: the page, the composer, the delete action, the popup
//   menu/clip_playback.odin  the shared windowed Player and the cached downloads

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"

import rl "vendor:raylib"

import "../../../core/utils"
import "../ui"

// How wide a space there is between cards and the card's inner padding, in units.
NEWS_CARD_PAD :: f32(12)
NEWS_CARD_GAP :: f32(8)
// The in-game cards show a shortened post; the full text is on the website's /news.
// Keeping a card under the page's viewport height lets every post be scrolled into view
// (rows outside the body are not drawn), and keeps the first item visible when the page
// opens.
NEWS_BODY_MAX_RUNES :: 700

// The composer's fields, in bytes as the ui's text fields take them (ui.EDIT_MAX is 256),
// and the lengths the platform validates, in runes. The field caps keep every draft
// within the platform's limits.
NEWS_TITLE_BYTES_MAX :: 100
NEWS_TAG_BYTES_MAX :: 24
NEWS_BODY_BYTES_MAX :: ui.EDIT_MAX
NEWS_TITLE_RUNES_MIN :: 3
NEWS_TITLE_RUNES_MAX :: 100
NEWS_TAG_RUNES_MIN :: 1
NEWS_TAG_RUNES_MAX :: 24
NEWS_BODY_RUNES_MIN :: 1
NEWS_BODY_RUNES_MAX :: 4000

// The boot popup is shown at most once per process run: playing a game and coming back
// to the menu doesn't bring it up again.
@(private = "file")
news_popup_shown_this_run: bool

News_Item :: struct {
	id:         i64,
	tag:        string,
	title:      string,
	body:       string,
	date:       string,
	author:     string,
	account_id: i64,
	created_at: i64,
	official:   bool,
	mine:       bool, // the bearer's own community item, which may be deleted
}

// What the player is writing: the three fields of POST /api/news.
News_Draft :: struct {
	title: string,
	tag:   string,
	body:  string,
}

// What the mutation request (POST /api/news or DELETE /api/news/{id}) in flight is.
News_Mutation :: enum {
	None,
	Publish,
	Delete,
}

News_Clip :: struct {
	id:               i64,
	title:            string,
	author:           string,
	map_name:         string,
	duration_seconds: i64,
	created_at:       i64,
	week:             string,
	has_voice:        bool,
	has_video:        bool, // the website's transcoded MP4 (not played in game)
	has_source:       bool, // the original MJPEG AVI the popup's windowed player plays
	has_game_audio:   bool, // the game-sounds WAV the player mixes under the voice
}

News_UI :: struct {
	arena:            virtual.Arena,
	items:            []News_Item,
	featured:         News_Clip,
	has_featured:     bool,
	week:             utils.Short_String(16), // the ISO week the featured clip is for, "YYYY-Www"
	attempted:        bool, // the boot fetch has been started
	loaded:           bool, // at least one fetch has succeeded
	loading:          bool,
	refresh_queued:   bool, // REFRESH while a fetch was already on its way
	error:            utils.Short_String(240),
	popup_open:       bool,
	popup_considered: bool, // this menu's boot popup has been decided: never twice
	// The popup's embedded video player (the featured clip has a source AVI).
	popup_video:       bool,
	popup_state:       Clip_Play_State,
	popup_open_failed: bool, // the cached/downloaded AVI couldn't be opened; RETRY fetches it again
	popup_error:       utils.Short_String(240),
	popup_warning:     utils.Short_String(160),
	fetch:            Site_Fetch, // GET /api/news
	// The composer and the delete action. The draft has an arena of its own, so a news
	// fetch replacing the list never frees what is being typed.
	draft_arena:      virtual.Arena,
	draft:            News_Draft,
	mutate:           Site_Fetch, // POST /api/news, or DELETE /api/news/{id}
	mutate_kind:      News_Mutation,
	mutate_id:        i64, // the item a delete in flight is for
	compose_status:   utils.Short_String(240), // the form's error, or "Published..."
	compose_error:    bool,
	confirm_delete:   i64, // the own item waiting for its second click (0 for none)
	action_status:    utils.Short_String(240), // a delete's progress or result, over the page
	action_error:     bool,
}

// The menu's state: one main menu at a time, and the in-game settings menu ignores
// this page (news_update returns early over a game).
@(private = "file")
news_ui: News_UI

// ---------------------------------------------------------------------------------
// Life

news_init :: proc(menu: ^Menu) {
	n := &news_ui
	n^ = {}
	_ = virtual.arena_init_growing(&n.arena)
	_ = virtual.arena_init_growing(&n.draft_arena)
}

news_destroy :: proc(menu: ^Menu) {
	n := &news_ui
	clip_player_close_owner(.Popup) // the popup's windowed player stops its audio with the menu
	site_fetch_cancel(&n.fetch)
	site_fetch_cancel(&n.mutate)
	virtual.arena_destroy(&n.arena)
	virtual.arena_destroy(&n.draft_arena)
	n^ = {}
}

// Where the composer's draft strings live: the draft's own arena, which nothing else
// frees until the form is cleared.
@(private = "file")
news_draft_allocator :: proc(menu: ^Menu) -> mem.Allocator {
	return virtual.arena_allocator(&news_ui.draft_arena)
}

// Empties the composer: the draft and any text field editing it.
@(private = "file")
news_draft_clear :: proc(menu: ^Menu) {
	n := &news_ui
	virtual.arena_free_all(&n.draft_arena)
	n.draft = {}
	ui.edit_stop(&menu.kit)
	menu.kit.edit.dirty = nil
	menu.kit.edit.entered = nil
}

// Whether the boot popup should open: there is a clip, popups are on, this week's popup
// hasn't been dismissed, it hasn't shown this run, and there is a week to compare.
news_popup_should_show :: proc(has_clip: bool, popup_enabled: bool, dismissed_week, week: string, shown_this_run: bool) -> bool {
	if !has_clip || !popup_enabled || shown_this_run do return false
	if week == "" do return false
	if dismissed_week == "" do return true
	return !strings.equal_fold(dismissed_week, week)
}

// The platform's limits on what a player may publish: title 3..100 runes, tag 1..24,
// body 1..4000. The in-game fields are capped tighter (100, 24 and ui.EDIT_MAX bytes),
// so whatever the form accepts fits. "" and true when the draft is fine, else what is
// wrong with it.
news_validate_draft :: proc(title, tag, body: string) -> (problem: string, ok: bool) {
	t := strings.trim_space(title)
	g := strings.trim_space(tag)
	b := strings.trim_space(body)
	tn := utf8.rune_count_in_string(t)
	if tn < NEWS_TITLE_RUNES_MIN || tn > NEWS_TITLE_RUNES_MAX do return "Give the news a title of 3 to 100 characters.", false
	gn := utf8.rune_count_in_string(g)
	if gn < NEWS_TAG_RUNES_MIN || gn > NEWS_TAG_RUNES_MAX do return "Give the news a tag of 1 to 24 characters.", false
	bn := utf8.rune_count_in_string(b)
	if bn < NEWS_BODY_RUNES_MIN || bn > NEWS_BODY_RUNES_MAX do return "Write something in the body: 1 to 4000 characters.", false
	return "", true
}

// Who wrote a news item, as its card says it: community items "by <author>"; official
// items are the game's own, "Soldat Reloaded".
news_byline :: proc(item: ^News_Item) -> string {
	if item.official do return "Soldat Reloaded"
	if item.author != "" do return fmt.tprintf("by %s", item.author)
	return "by a community player"
}

// Starts GET /api/news. `attempted` keeps it to once per menu until REFRESH asks again.
@(private = "file")
news_begin_fetch :: proc(menu: ^Menu) {
	n := &news_ui
	n.attempted = true
	n.loading = true
	n.error = {}
	base := site_platform_url(menu)
	if base == "" {
		n.loading = false
		utils.short_string_set(&n.error, "Set the account website first, on the Gather page.")
		return
	}
	url := strings.concatenate({base, "/api/news"}, context.temp_allocator)
	if !site_fetch_start(&n.fetch, "GET", url, menu.config.account.token) {
		n.loading = false
		utils.short_string_set(&n.error, "The Soldat Reloaded website can't be reached right now.")
	}
}

// Asks for the news again: after publishing or deleting, or from the page's REFRESH.
news_refresh :: proc(menu: ^Menu) {
	n := &news_ui
	n.confirm_delete = 0
	if site_fetch_busy(&n.fetch) {
		n.refresh_queued = true
		return
	}
	news_begin_fetch(menu)
}

// The page's own REFRESH button: also puts away the last action's message.
@(private = "file")
news_refresh_clicked :: proc(menu: ^Menu) {
	n := &news_ui
	n.action_status = {}
	n.action_error = false
	if !n.compose_error do n.compose_status = {}
	news_refresh(menu)
}

// Publishes the composer's draft: POST /api/news with the bearer token. The platform's
// limits are checked first, so an obviously bad draft never leaves the client.
@(private = "file")
news_publish :: proc(menu: ^Menu) {
	n := &news_ui
	if site_fetch_busy(&n.mutate) do return
	title := strings.trim_space(n.draft.title)
	tag := strings.trim_space(n.draft.tag)
	body := strings.trim_space(n.draft.body)
	if problem, ok := news_validate_draft(title, tag, body); !ok {
		utils.short_string_set(&n.compose_status, problem)
		n.compose_error = true
		return
	}
	if menu.config.account.token == "" {
		utils.short_string_set(&n.compose_status, "Sign in on the Gather page to publish news.")
		n.compose_error = true
		return
	}
	base := site_platform_url(menu)
	if base == "" {
		utils.short_string_set(&n.compose_status, "Set the account website on the Gather page first.")
		n.compose_error = true
		return
	}
	encoded, err := json.marshal(Site_News_Post{title = title, tag = tag, body = body}, allocator = context.temp_allocator)
	if err != nil {
		utils.short_string_set(&n.compose_status, "The client couldn't build the news request.")
		n.compose_error = true
		return
	}
	url := strings.concatenate({base, "/api/news"}, context.temp_allocator)
	if !site_fetch_start_body(&n.mutate, "POST", url, string(encoded), menu.config.account.token) {
		utils.short_string_set(&n.compose_status, "The news request couldn't be started.")
		n.compose_error = true
		return
	}
	n.mutate_kind = .Publish
	n.mutate_id = 0
	n.compose_status = {}
	n.compose_error = false
	n.confirm_delete = 0
}

// Deletes one of the bearer's own community items: DELETE /api/news/{id}. Only reached
// from the card's CONFIRM DELETE, which is only shown when item.mine && !item.official.
@(private = "file")
news_delete_start :: proc(menu: ^Menu, item: ^News_Item) {
	n := &news_ui
	if site_fetch_busy(&n.mutate) do return
	if !item.mine || item.official do return
	if menu.config.account.token == "" {
		utils.short_string_set(&n.action_status, "Sign in on the Gather page to delete your news.")
		n.action_error = true
		return
	}
	base := site_platform_url(menu)
	if base == "" {
		utils.short_string_set(&n.action_status, "Set the account website on the Gather page first.")
		n.action_error = true
		return
	}
	url := fmt.tprintf("%s/api/news/%d", base, item.id)
	if !site_fetch_start_body(&n.mutate, "DELETE", url, "", menu.config.account.token) {
		utils.short_string_set(&n.action_status, "The delete request couldn't be started.")
		n.action_error = true
		return
	}
	n.mutate_kind = .Delete
	n.mutate_id = item.id
	n.confirm_delete = 0
	utils.short_string_set(&n.action_status, "Deleting...")
	n.action_error = false
}

// Takes the composer's or a delete's answer: clears the form and refreshes the news on
// success, or says what went wrong; an expired session is signed out (the token dropped,
// as the Gather page does).
@(private = "file")
news_mutate_poll :: proc(menu: ^Menu) {
	n := &news_ui
	reply, status, ok, done := site_fetch_poll(&n.mutate)
	if !done do return
	kind := n.mutate_kind
	n.mutate_kind = .None
	n.mutate_id = 0
	switch kind {
	case .None:
	case .Publish:
		if ok {
			news_draft_clear(menu)
			utils.short_string_set(&n.compose_status, "Published. It is at the top of the news.")
			n.compose_error = false
			news_refresh(menu)
		} else if status == 401 {
			menu.config.account.token = ""
			utils.short_string_set(&n.compose_status, "Your session expired. Sign in again on the Gather page.")
			n.compose_error = true
		} else {
			utils.short_string_set(&n.compose_status, site_error_text(reply, status))
			n.compose_error = true
		}
	case .Delete:
		if ok {
			utils.short_string_set(&n.action_status, "Deleted your news.")
			n.action_error = false
			news_refresh(menu)
		} else if status == 401 {
			menu.config.account.token = ""
			utils.short_string_set(&n.action_status, "Your session expired. Sign in again on the Gather page.")
			n.action_error = true
		} else {
			utils.short_string_set(&n.action_status, site_error_text(reply, status))
			n.action_error = true
		}
	}
	if reply != nil do delete(reply)
}

// Each frame, before the menu draws: the answer when it has come, and the popup's input
// while it is open. Only on the main menu: over a game the menu is its settings alone,
// so no request is made and no popup can open.
news_update :: proc(menu: ^Menu) {
	n := &news_ui
	if menu.in_game do return

	opened := false
	if reply, status, ok, done := site_fetch_poll(&n.fetch); done {
		n.loading = false
		if ok {
			if news_apply_reply(menu, reply) do opened = news_popup_decide(menu)
		} else {
			utils.short_string_set(&n.error, site_error_text(reply, status))
		}
		if reply != nil do delete(reply)
		if n.refresh_queued {
			n.refresh_queued = false
			if !site_fetch_busy(&n.fetch) do news_begin_fetch(menu)
		}
	}

	// The composer's or a delete's request, when it has come (it may refresh the news).
	news_mutate_poll(menu)

	if !n.attempted do news_begin_fetch(menu)

	if opened {
		// The popup has just come up: swallow this frame's input, so the click or key
		// meant for the page neither reaches it nor lands on a popup button by chance.
		news_popup_consume(menu)
		return
	}
	if n.popup_open {
		if n.popup_video do news_popup_video_update(menu)
		news_popup_input(menu)
	}
}

// Takes the news reply into the arena. False, with `error` set, when it can't be read.
@(private = "file")
news_apply_reply :: proc(menu: ^Menu, reply: []u8) -> bool {
	n := &news_ui
	wire: Site_News_Reply
	if err := json.unmarshal(reply, &wire, allocator = context.temp_allocator); err != nil {
		utils.short_string_set(&n.error, "The website sent news the client couldn't read.")
		return false
	}
	week := wire.week
	if week == "" do week = site_week_text(site_now_unix())

	// Everything is cloned into the arena, so the old news goes whole.
	virtual.arena_free_all(&n.arena)
	alloc := virtual.arena_allocator(&n.arena)
	n.items = make([]News_Item, len(wire.items), alloc)
	for item, i in wire.items {
		n.items[i] = News_Item {
			id         = item.id,
			tag        = strings.clone(item.tag, alloc),
			title      = strings.clone(item.title, alloc),
			body       = strings.clone(item.body, alloc),
			date       = strings.clone(item.date, alloc),
			author     = strings.clone(item.author, alloc),
			account_id = item.account_id,
			created_at = item.created_at,
			official   = item.official,
			mine       = item.mine,
		}
	}
	n.has_featured = false
	n.featured = {}
	if clip, has := wire.featured_clip.?; has && clip.title != "" {
		n.has_featured = true
		n.featured = News_Clip {
			id               = clip.id,
			title            = strings.clone(clip.title, alloc),
			author           = strings.clone(clip.author, alloc),
			map_name         = strings.clone(clip.map_name, alloc),
			duration_seconds = clip.duration_seconds,
			created_at       = clip.created_at,
			week             = strings.clone(clip.week, alloc),
			has_voice        = clip.has_voice,
			has_video        = clip.has_video,
			has_source       = clip.has_source,
			has_game_audio   = clip.has_game_audio,
		}
	}
	utils.short_string_set(&n.week, week)
	n.loaded = true
	n.error = {}
	return true
}

// The popup's embedded video, started as the popup opens: an already cached clip opens
// the player at once; otherwise its missing source AVI, game WAV and voice WAV are
// fetched into demos/ in the background and the popup shows its loading note until they
// are ready.
@(private = "file")
news_popup_video_begin :: proc(menu: ^Menu) {
	n := &news_ui
	name := clip_community_name(n.featured.id)
	if clip_media_missing(name, .Source, n.featured.has_voice, n.featured.has_game_audio) == {} {
		if clip_player_open(.Popup, name, false, n.featured.has_voice, n.featured.has_game_audio) {
			n.popup_state = .Playing
		} else {
			n.popup_state = .Error
			n.popup_open_failed = true
			utils.short_string_set(&n.popup_error, "The clip's video couldn't be opened.")
		}
		return
	}
	if !clip_media_start(menu, name, .Source, n.featured.has_voice, n.featured.has_game_audio, n.featured.id, n.featured.title) {
		n.popup_state = .Error
		utils.short_string_set(&n.popup_error, "The clip's video download couldn't be started. Check the account website on the Gather page.")
	}
}

// Each frame while the popup is open: the download's progress, and the player opened
// when the files are ready. A failed voice or game WAV only warns; the video plays.
@(private = "file")
news_popup_video_update :: proc(menu: ^Menu) {
	n := &news_ui
	if n.popup_state != .Loading do return
	name := clip_community_name(n.featured.id)
	res := clip_media_poll(name, .Source, n.featured.has_voice, n.featured.has_game_audio)
	switch res.state {
	case .Loading:
	case .Ready:
		if clip_player_open(.Popup, name, false, n.featured.has_voice, n.featured.has_game_audio) {
			n.popup_state = .Playing
			n.popup_open_failed = false
			n.popup_error = {}
			n.popup_warning = res.warning
		} else {
			n.popup_state = .Error
			n.popup_open_failed = true
			utils.short_string_set(&n.popup_error, "The clip's video couldn't be opened.")
		}
	case .Failed:
		n.popup_state = .Error
		n.popup_open_failed = false
		n.popup_error = res.error
	case .None:
		// The download went away without producing the files: ask for them once more.
		if !clip_media_start(menu, name, .Source, n.featured.has_voice, n.featured.has_game_audio, n.featured.id, n.featured.title) {
			n.popup_state = .Error
			utils.short_string_set(&n.popup_error, "The clip's video download couldn't be started.")
		}
	}
}

// RETRY on the video popup: a cached file the player couldn't open is removed so it is
// fetched afresh; otherwise the missing files are asked for again.
@(private = "file")
news_popup_video_retry :: proc(menu: ^Menu) {
	n := &news_ui
	name := clip_community_name(n.featured.id)
	if n.popup_open_failed {
		clip_media_forget_source(name)
		n.popup_open_failed = false
	}
	n.popup_state = .Loading
	n.popup_error = {}
	n.popup_warning = {}
	if !clip_media_start(menu, name, .Source, n.featured.has_voice, n.featured.has_game_audio, n.featured.id, n.featured.title) {
		n.popup_state = .Error
		utils.short_string_set(&n.popup_error, "The clip's video download couldn't be started. Check the account website on the Gather page.")
	}
}

// The boot popup's one decision, made on the first news that arrives: true when it was
// opened now (so this frame's input must be swallowed).
@(private = "file")
news_popup_decide :: proc(menu: ^Menu) -> bool {
	n := &news_ui
	if n.popup_considered do return false
	n.popup_considered = true
	week := utils.short_string_text(&n.week)
	if !news_popup_should_show(n.has_featured, menu.config.interface.clip_popup, menu.config.interface.dismissed_clip_week, week, news_popup_shown_this_run) do return false
	n.popup_open = true
	n.popup_video = n.featured.has_source
	n.popup_state = .Loading
	n.popup_open_failed = false
	n.popup_error = {}
	n.popup_warning = {}
	news_popup_shown_this_run = true
	if n.popup_video do news_popup_video_begin(menu)
	return true
}

@(private = "file")
news_popup_close :: proc(menu: ^Menu) {
	_ = menu
	n := &news_ui
	if n.popup_video do clip_player_close_owner(.Popup) // stops the audio; the download, if any, keeps caching
	n.popup_open = false
}

// The menu left the News page: the popup and its player go with it (the download, if any,
// keeps fetching into demos/ for the next play).
news_page_leave :: proc(menu: ^Menu) {
	if news_ui.popup_open do news_popup_close(menu)
}

// While the popup is open, nothing under it takes this frame's input: the kit's gathered
// keys and clicks are cleared before the page is drawn (a text field under it loses the
// keyboard too, and a drag ends).
@(private = "file")
news_popup_consume :: proc(menu: ^Menu) {
	clip_modal_consume(menu)
}

// The featured clip's one-line summary: "by author · map · date · m:ss".
@(private = "file")
news_clip_meta :: proc(clip: ^News_Clip) -> string {
	b := strings.builder_make(context.temp_allocator)
	sep :: proc(b: ^strings.Builder) {
		if strings.builder_len(b^) > 0 do strings.write_string(b, " · ")
	}
	if clip.author != "" {
		sep(&b)
		fmt.sbprintf(&b, "by %s", clip.author)
	}
	if clip.map_name != "" {
		sep(&b)
		strings.write_string(&b, clip.map_name)
	}
	if date := site_date_text(clip.created_at); date != "" {
		sep(&b)
		strings.write_string(&b, date)
	}
	if length := site_duration_text(clip.duration_seconds); length != "" {
		sep(&b)
		strings.write_string(&b, length)
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------
// The boot popup

NEWS_POPUP_BTN_H :: f32(28)

@(private = "file")
NEWS_POPUP_DESC :: "The community's favourite clip this week. Watch it, and upload your own, in the Clips tab."

News_Popup_Action :: enum {
	None,
	Play,
	Toggle, // pause/resume the embedded video (or start it again once ended)
	Retry,  // the video download or open failed: ask for it again
	Dismiss_Week,
	Disable,
	Close,
}

News_Popup_Layout :: struct {
	x, y, w, h:  f32,
	inner_x:     f32,
	inner_w:     f32,
	heading_y:   f32,
	title_y:     f32,
	meta_y:      f32,
	desc_y:      f32,
	note_y:      f32, // the warning line, when the video plays without a track
	video:       rl.Rectangle, // the embedded 16:9 player, zero in the metadata popup
	play:        rl.Rectangle,
	close:       rl.Rectangle,
	dismiss:     rl.Rectangle,
	disable:     rl.Rectangle,
	retry:       rl.Rectangle, // left of the close button in the video popup's error state
}

// The embedded video's 16:9 rectangle, `inner_w` wide from `inner_x`, its top at `top`.
news_popup_video_rect :: proc(inner_x, top, inner_w: f32) -> rl.Rectangle {
	return {inner_x, top, inner_w, inner_w * 9 / 16}
}

// Whether the boot popup is open (and the menu's modal block and video drawing go by it).
news_popup_is_open :: proc() -> bool {
	return news_ui.popup_open
}

// Where the open video popup's player draws, in view units, for menu_draw's last pass.
news_popup_video_rect_now :: proc(k: ^ui.Kit) -> (rect: rl.Rectangle, ok: bool) {
	n := &news_ui
	if !n.popup_open || !n.popup_video do return
	note := utils.short_string_text(&n.popup_warning)
	lay := news_popup_layout(k, n.featured.title, true, note)
	return lay.video, true
}

// The popup centred over the view: its box and every button's. Shared by the input and
// the drawing, so what is seen and what is clicked are the same.
news_popup_layout :: proc(k: ^ui.Kit, title: string, video: bool, note: string) -> (lay: News_Popup_Layout) {
	u := k.ui
	lay.w = clamp(u.width * 0.68, 320, 460)
	lay.x = (u.width - lay.w) / 2
	lay.inner_x = lay.x + 20
	lay.inner_w = lay.w - 40

	heading_h := ui.height_of(u, ui.SECTION)
	title_h := site_text_height(k, ui.BOLD, title, lay.inner_w)
	if title_h <= 0 do title_h = ui.height_of(u, ui.BOLD)
	meta_h := ui.height_of(u, ui.TINY)

	top := f32(16)
	heading_rel := top
	title_rel := heading_rel + heading_h + 6
	meta_rel := title_rel + title_h + 4

	close_caption :: "CLOSE"
	dismiss_caption :: "DON'T SHOW AGAIN THIS WEEK"
	disable_caption :: "TURN OFF POPUPS"
	close_w := ui.width_of(u, ui.BUTTON, close_caption) + 36
	dismiss_w := ui.width_of(u, ui.BUTTON, dismiss_caption) + 32
	disable_w := ui.width_of(u, ui.BUTTON, disable_caption) + 32

	if video {
		// The embedded player's popup: title and meta above the 16:9 video, then RETRY
		// (in an error) and CLOSE on one row, and the two preference buttons on the next.
		note_h := ui.height_of(u, ui.TINY) if note != "" else 0
		note_rel := meta_rel + meta_h + 4
		video_rel := note_rel + note_h + (8 if note_h > 0 else 6)
		video_rect := news_popup_video_rect(lay.inner_x, 0, lay.inner_w)
		btn_rel := video_rel + video_rect.height + 12
		retry_w := ui.width_of(u, ui.BUTTON, "RETRY") + 36
		row2_rel := btn_rel + NEWS_POPUP_BTN_H + 8
		stack := dismiss_w + 8 + disable_w > lay.inner_w
		h := row2_rel + NEWS_POPUP_BTN_H + 16
		if stack do h += NEWS_POPUP_BTN_H + 8

		lay.h = h
		lay.y = (ui.VIEW_HEIGHT - h) / 2
		if lay.y < 8 do lay.y = 8
		lay.heading_y = lay.y + heading_rel
		lay.title_y = lay.y + title_rel
		lay.meta_y = lay.y + meta_rel
		lay.note_y = lay.y + note_rel
		lay.video = {lay.inner_x, lay.y + video_rel, video_rect.width, video_rect.height}
		lay.retry = {lay.inner_x, lay.y + btn_rel, retry_w, NEWS_POPUP_BTN_H}
		lay.close = {lay.inner_x + lay.inner_w - close_w, lay.y + btn_rel, close_w, NEWS_POPUP_BTN_H}
		lay.dismiss = {lay.inner_x, lay.y + row2_rel, dismiss_w, NEWS_POPUP_BTN_H}
		lay.disable = {lay.inner_x + dismiss_w + 8, lay.y + row2_rel, disable_w, NEWS_POPUP_BTN_H}
		if stack {
			lay.disable = {lay.inner_x, lay.y + row2_rel + NEWS_POPUP_BTN_H + 8, disable_w, NEWS_POPUP_BTN_H}
		}
		return
	}

	// The older clip's metadata popup, unchanged: PLAY CLIP and CLOSE, then the two
	// preference buttons.
	desc_h := site_text_height(k, ui.TINY, NEWS_POPUP_DESC, lay.inner_w)
	desc_rel := meta_rel + meta_h + 4
	btn_rel := desc_rel + desc_h + 12
	play_caption :: "PLAY CLIP"
	play_w := ui.width_of(u, ui.BUTTON, play_caption) + 36

	row2_rel := btn_rel + NEWS_POPUP_BTN_H + 8
	stack := dismiss_w + 8 + disable_w > lay.inner_w
	h := row2_rel + NEWS_POPUP_BTN_H + 16
	if stack do h += NEWS_POPUP_BTN_H + 8

	lay.h = h
	lay.y = (ui.VIEW_HEIGHT - h) / 2
	lay.heading_y = lay.y + heading_rel
	lay.title_y = lay.y + title_rel
	lay.meta_y = lay.y + meta_rel
	lay.desc_y = lay.y + desc_rel
	lay.play = {lay.inner_x, lay.y + btn_rel, play_w, NEWS_POPUP_BTN_H}
	lay.close = {lay.inner_x + play_w + 8, lay.y + btn_rel, close_w, NEWS_POPUP_BTN_H}
	lay.dismiss = {lay.inner_x, lay.y + row2_rel, dismiss_w, NEWS_POPUP_BTN_H}
	lay.disable = {lay.inner_x + dismiss_w + 8, lay.y + row2_rel, disable_w, NEWS_POPUP_BTN_H}
	if stack {
		lay.disable = {lay.inner_x, lay.y + row2_rel + NEWS_POPUP_BTN_H + 8, disable_w, NEWS_POPUP_BTN_H}
	}
	return
}

// The popup's keys and clicks: Escape (or a click outside it) closes, and the buttons do
// what they say. In the metadata popup Enter plays; in the video popup Enter and a click
// on the video pause/resume it (or start it again once ended), and an error's RETRY asks
// for the video again. Everything is consumed either way, so the page under the popup,
// its rail and its footer take nothing this frame.
@(private = "file")
news_popup_input :: proc(menu: ^Menu) {
	n, k := &news_ui, &menu.kit
	g := &k.gathered
	action := News_Popup_Action.None
	note := utils.short_string_text(&n.popup_warning) if n.popup_video else ""
	lay := news_popup_layout(k, n.featured.title, n.popup_video, note)
	if g.back || rl.IsKeyPressed(.ESCAPE) {
		action = .Close
	} else if g.enter {
		if n.popup_video {
			switch n.popup_state {
			case .Playing: action = .Toggle
			case .Error:   action = .Retry
			case .Loading:
			}
		} else {
			action = .Play
		}
	} else if g.click && k.ui != nil {
		mouse := k.ui.mouse
		switch {
		case n.popup_video && n.popup_state == .Error && ui.inside(mouse, lay.retry.x, lay.retry.y, lay.retry.width, lay.retry.height):
			action = .Retry
		case n.popup_video && n.popup_state == .Playing && ui.inside(mouse, lay.video.x, lay.video.y, lay.video.width, lay.video.height):
			action = .Toggle
		case ui.inside(mouse, lay.dismiss.x, lay.dismiss.y, lay.dismiss.width, lay.dismiss.height):
			action = .Dismiss_Week
		case ui.inside(mouse, lay.disable.x, lay.disable.y, lay.disable.width, lay.disable.height):
			action = .Disable
		case ui.inside(mouse, lay.close.x, lay.close.y, lay.close.width, lay.close.height):
			action = .Close
		case !n.popup_video && ui.inside(mouse, lay.play.x, lay.play.y, lay.play.width, lay.play.height):
			action = .Play
		case !ui.inside(mouse, lay.x, lay.y, lay.w, lay.h):
			action = .Close
		}
	}
	news_popup_consume(menu)
	switch action {
	case .None:
	case .Play:
		news_popup_close(menu)
		clips_play_featured()
		go_page(menu, .Clips)
	case .Toggle:
		clip_player_toggle()
	case .Retry:
		news_popup_video_retry(menu)
	case .Dismiss_Week:
		if week := utils.short_string_text(&n.week); week != "" {
			menu.config.interface.dismissed_clip_week = strings.clone(week, config_allocator(menu))
		}
		news_popup_close(menu)
	case .Disable:
		menu.config.interface.clip_popup = false
		news_popup_close(menu)
	case .Close:
		news_popup_close(menu)
	}
}

// Draws the popup over the page: called after the page, in menu_draw. Its input was
// taken in news_update; the embedded video itself is drawn last by menu_draw (through
// clip_modal_draw_video), over the well drawn here, so it lands in the menu's batch.
news_popup_draw :: proc(menu: ^Menu, u: ^ui.Ui) {
	n, k := &news_ui, &menu.kit
	if !n.popup_open do return
	note := utils.short_string_text(&n.popup_warning) if n.popup_video else ""
	lay := news_popup_layout(k, n.featured.title, n.popup_video, note)

	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {0, 0, 0, 150}) // the menu, dimmed
	ui.rrect(u, lay.x + 3, lay.y + 5, lay.w, lay.h, ui.RADIUS + 3, ui.SHADE)
	ui.box(u, lay.x, lay.y, lay.w, lay.h, ui.POPUP, ui.POPUP_EDGE)
	ui.rrect(u, lay.inner_x, lay.y, 34, 2, 1, ui.ACCENT) // an accent mark at its top

	ui.text_at(k, ui.SECTION, "CLIP OF THE WEEK", lay.inner_x, lay.heading_y, ui.ACCENT)
	site_draw_text(k, ui.BOLD, n.featured.title, lay.inner_x, lay.title_y, lay.inner_w, ui.TEXT)
	ui.text_fit(k, ui.TINY, news_clip_meta(&n.featured), lay.inner_x, lay.meta_y + ui.height_of(u, ui.TINY) / 2, lay.inner_w, ui.MUTED)

	if !n.popup_video {
		// The older clip's metadata popup: PLAY CLIP opens the Clips tab and replays the
		// cached demo full screen.
		site_draw_text(k, ui.TINY, NEWS_POPUP_DESC, lay.inner_x, lay.desc_y, lay.inner_w, ui.MUTED)
		clip_modal_draw_button(k, lay.play, "PLAY CLIP", true)
		clip_modal_draw_button(k, lay.close, "CLOSE", false)
		clip_modal_draw_button(k, lay.dismiss, "DON'T SHOW AGAIN THIS WEEK", false)
		clip_modal_draw_button(k, lay.disable, "TURN OFF POPUPS", false)
		return
	}

	if note != "" do ui.text_fit(k, ui.TINY, note, lay.inner_x, lay.note_y + ui.height_of(u, ui.TINY) / 2, lay.inner_w, ui.WARN)
	// The video's placeholder: a well with the loading or error note in it. While it
	// plays, the player draws over it (clip_modal_draw_video).
	ui.box(u, lay.video.x, lay.video.y, lay.video.width, lay.video.height, {0, 0, 0, 235}, ui.LINE)
	switch n.popup_state {
	case .Loading:
		clip_note_center(k, lay.video, "Loading the clip...", ui.BODY, ui.MUTED)
	case .Error:
		clip_note_center(k, lay.video, utils.short_string_text(&n.popup_error), ui.BODY, ui.WARN)
	case .Playing:
	}

	if n.popup_state == .Error {
		clip_modal_draw_button(k, lay.retry, "RETRY", true)
		clip_modal_draw_button(k, lay.close, "CLOSE", false)
	} else {
		clip_modal_draw_button(k, lay.close, "CLOSE", true)
	}
	clip_modal_draw_button(k, lay.dismiss, "DON'T SHOW AGAIN THIS WEEK", false)
	clip_modal_draw_button(k, lay.disable, "TURN OFF POPUPS", false)
}

// ---------------------------------------------------------------------------------
// The News page

// A note of its own, wrapped: an error, a loading line, an empty state.
@(private = "file")
news_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	k := &menu.kit
	width := k.w - 8
	h := site_text_height(k, ui.BODY, text, width)
	if h <= 0 do return
	r := ui.row(k, h + 4, false)
	if r.shown do site_draw_text(k, ui.BODY, text, r.x + 4, r.y + 2, r.w - 8, color)
}

@(private = "file")
news_tiny_note :: proc(menu: ^Menu, text: string, color: rl.Color) {
	k := &menu.kit
	width := k.w - 8
	h := site_text_height(k, ui.TINY, text, width)
	if h <= 0 do return
	r := ui.row(k, h + 2, false)
	if r.shown do site_draw_text(k, ui.TINY, text, r.x + 4, r.y + 1, r.w - 8, color)
}

// A news item's date: the website's own words for it (day and hour, UTC), or the day it was posted when it
// carries none.
@(private = "file")
news_item_date :: proc(item: ^News_Item) -> string {
	if item.date != "" do return item.date
	if item.created_at > 0 do return site_date_text(item.created_at)
	return ""
}

// A news item's body as the in-game card shows it: the full text for ordinary posts,
// or its first NEWS_BODY_MAX_RUNES runes and an ellipsis for a very long community post
// (which the website's /news page has in full). The shortened text is in temp memory.
@(private = "file")
news_body_short :: proc(body: string) -> (text: string, cut: bool) {
	if utf8.rune_count_in_string(body) <= NEWS_BODY_MAX_RUNES do return body, false
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	count := 0
	for r in body {
		if count >= NEWS_BODY_MAX_RUNES do break
		strings.write_rune(&b, r)
		count += 1
	}
	strings.write_string(&b, "…")
	return strings.to_string(b), true
}

// The featured clip's card: its title, author, map, date and an OPEN CLIPS button; when
// there is no clip, a graceful line saying so instead. True when OPEN CLIPS was pressed
// (the page has changed: the caller stops drawing the News page this pass).
@(private = "file")
news_featured_card :: proc(menu: ^Menu) -> (went: bool) {
	k, n := &menu.kit, &news_ui
	ui.section(k, "CLIP OF THE WEEK")

	if n.has_featured {
		inner := k.w - 2 * NEWS_CARD_PAD
		title_h := site_text_height(k, ui.BOLD, n.featured.title, inner)
		if title_h <= 0 do title_h = ui.height_of(k.ui, ui.BOLD)
		meta_h := ui.height_of(k.ui, ui.TINY)
		btn_h := f32(28)
		content_h := NEWS_CARD_PAD + title_h + 4 + meta_h + 8 + 10 + btn_h + NEWS_CARD_PAD
		outer := ui.row(k, content_h + NEWS_CARD_GAP, false)
		if !outer.shown do return
		ui.box(k.ui, outer.x, outer.y, outer.w, content_h, ui.WELL, ui.with_alpha(ui.ACCENT, 130))
		x, y := outer.x + NEWS_CARD_PAD, outer.y + NEWS_CARD_PAD
		y += site_draw_text(k, ui.BOLD, n.featured.title, x, y, inner, ui.TEXT)
		y += 4
		ui.text_fit(k, ui.TINY, news_clip_meta(&n.featured), x, y + meta_h / 2, inner, ui.MUTED)
		y += meta_h + 8 + 10
		bw := max(ui.button_w(k, "OPEN CLIPS"), 130)
		if ui.button_at(k, x, y, bw, btn_h, "OPEN CLIPS", true, false) {
			go_page(menu, .Clips)
			return true
		}
		return false
	}

	inner := k.w - 2 * NEWS_CARD_PAD
	body := "No clip of the week yet. Save a clip in game and upload it on the Clips tab: the best one each week is featured here."
	body_h := site_text_height(k, ui.TINY, body, inner)
	btn_h := f32(28)
	content_h := NEWS_CARD_PAD + body_h + 10 + btn_h + NEWS_CARD_PAD
	outer := ui.row(k, content_h + NEWS_CARD_GAP, false)
	if !outer.shown do return
	ui.box(k.ui, outer.x, outer.y, outer.w, content_h, ui.WELL, ui.LINE)
	x, y := outer.x + NEWS_CARD_PAD, outer.y + NEWS_CARD_PAD
	y += site_draw_text(k, ui.TINY, body, x, y, inner, ui.MUTED)
	y += 10
	bw := max(ui.button_w(k, "OPEN CLIPS"), 130)
	if ui.button_at(k, x, y, bw, btn_h, "OPEN CLIPS", false, false) {
		go_page(menu, .Clips)
		return true
	}
	return false
}

// The WRITE NEWS composer: Title, Tag and Body for a signed-in player, with PUBLISH and
// CLEAR; a note to sign in on the Gather page (and the button to get there) for a guest.
// The body is one line of up to ui.EDIT_MAX bytes; longer, multi-paragraph articles are
// written on the website's /news page, which the form points at.
@(private = "file")
news_composer :: proc(menu: ^Menu) {
	k, n := &menu.kit, &news_ui
	ui.section(k, "WRITE NEWS")

	if menu.config.account.token == "" {
		if n.compose_error && n.compose_status.length > 0 {
			news_note(menu, utils.short_string_text(&n.compose_status), ui.WARN)
		}
		news_note(menu, "Sign in on the Gather page to write news for the community.", ui.MUTED)
		r := ui.row(k, ui.CTRL_H + 10, false)
		if r.shown {
			gw := max(ui.button_w(k, "GO TO GATHER"), 140)
			if ui.button_at(k, r.x + 8, r.y + 5, gw, ui.CTRL_H, "GO TO GATHER", false, false) {
				go_page(menu, .Gather)
			}
		}
		return
	}

	alloc := news_draft_allocator(menu)
	mutating := site_fetch_busy(&n.mutate)
	publishing := mutating && n.mutate_kind == .Publish
	if name := menu.config.account.username; name != "" {
		news_tiny_note(menu, fmt.tprintf("Posting as %s.", name), ui.MUTED)
	}
	if typed, changed := ui.field_row(k, "Title", &n.draft.title, n.draft.title, NEWS_TITLE_BYTES_MAX, "3 to 100 characters"); changed {
		n.draft.title = strings.clone(typed, alloc)
		n.compose_status = {}
		n.compose_error = false
	}
	if typed, changed := ui.field_row(k, "Tag", &n.draft.tag, n.draft.tag, NEWS_TAG_BYTES_MAX, "e.g. Community (max 24)"); changed {
		n.draft.tag = strings.clone(typed, alloc)
		n.compose_status = {}
		n.compose_error = false
	}
	if typed, changed := ui.field_row(k, "Body", &n.draft.body, n.draft.body, NEWS_BODY_BYTES_MAX, "One line, up to 256 bytes"); changed {
		n.draft.body = strings.clone(typed, alloc)
		n.compose_status = {}
		n.compose_error = false
	}

	r := ui.row(k, ui.CTRL_H + 10, false)
	if r.shown {
		x, y := r.x + 8, r.y + 5
		pw := max(ui.button_w(k, "PUBLISH"), 104)
		if ui.button_at(k, x, y, pw, ui.CTRL_H, "PUBLISH", true, mutating) {
			news_publish(menu)
		}
		cw := max(ui.button_w(k, "CLEAR"), 80)
		if ui.button_at(k, x + pw + 8, y, cw, ui.CTRL_H, "CLEAR", false, mutating) {
			news_draft_clear(menu)
			n.compose_status = {}
			n.compose_error = false
		}
	}
	if n.compose_status.length > 0 {
		news_note(menu, utils.short_string_text(&n.compose_status), ui.WARN if n.compose_error else ui.GOOD)
	} else if publishing {
		news_note(menu, "Publishing...", ui.MUTED)
	}
	note := "Longer or multi-paragraph articles: write them on the website's /news page."
	if base := site_platform_url(menu); base != "" {
		note = fmt.tprintf("Longer or multi-paragraph articles: write them on %s/news.", base)
	}
	news_tiny_note(menu, note, ui.MUTED)
}

// The news items: one card each, with its tag and date, its title, who wrote it and its
// wrapped body. Items come newest first, as the website sends them, and the bearer's own
// community items say YOURS and can be deleted (after a confirming second click).
@(private = "file")
news_items :: proc(menu: ^Menu) {
	k, n := &menu.kit, &news_ui
	ui.section(k, "NEWS")
	if len(n.items) == 0 {
		news_note(menu, "No news yet. Check back soon.", ui.MUTED)
		return
	}
	pad := NEWS_CARD_PAD
	inner := k.w - 2 * pad
	line_h := ui.height_of(k.ui, ui.TINY)
	del_row_h := f32(ui.CTRL_H) + 8
	signed_in := menu.config.account.token != ""
	mutating := site_fetch_busy(&n.mutate)
	busy := mutating || n.loading
	for &item in n.items {
		title_h := site_text_height(k, ui.BOLD, item.title, inner)
		if title_h <= 0 do title_h = ui.height_of(k.ui, ui.BOLD)
		body_text, body_cut := news_body_short(item.body)
		body_h := site_text_height(k, ui.BODY, body_text, inner)
		can_delete := item.mine && !item.official && signed_in
		body_note_h := (line_h + 4) if body_cut else 0
		card_h := pad + line_h + 6 + title_h + 4 + line_h + 4 + body_h + body_note_h + pad
		if can_delete do card_h += del_row_h
		r := ui.row(k, card_h + NEWS_CARD_GAP, false)
		if !r.shown do continue
		ui.box(k.ui, r.x, r.y, r.w, card_h, ui.WELL, ui.LINE)
		x, y := r.x + pad, r.y + pad

		// The tag and date; the bearer's own items also say YOURS.
		date := news_item_date(&item)
		date_w := ui.width_of(k.ui, ui.TINY, date) if date != "" else 0
		tag := strings.to_upper(item.tag, context.temp_allocator)
		if can_delete {
			tag = fmt.tprintf("YOURS · %s", tag) if tag != "" else "YOURS"
		}
		if tag != "" {
			ui.text_fit(k, ui.TINY, tag, x, y + line_h / 2, inner - date_w - 10, ui.ACCENT)
		}
		if date != "" {
			ui.text_mid(k, ui.TINY, date, x + inner - date_w, y + line_h / 2, ui.MUTED)
		}
		y += line_h + 6
		y += site_draw_text(k, ui.BOLD, item.title, x, y, inner, ui.TEXT)
		y += 4
		ui.text_fit(k, ui.TINY, news_byline(&item), x, y + line_h / 2, inner, ui.MUTED)
		y += line_h + 4
		y += site_draw_text(k, ui.BODY, body_text, x, y, inner, ui.TEXT)
		if body_cut {
			y += 4
			ui.text_fit(k, ui.TINY, "Read the full post on the website's News page.", x, y + line_h / 2, inner, ui.MUTED)
			y += line_h
		}

		if !can_delete do continue
		y += 8
		if n.confirm_delete == item.id {
			cw := max(ui.button_w(k, "CANCEL"), 84)
			if ui.button_at(k, x, y, cw, ui.CTRL_H, "CANCEL", false, false) {
				n.confirm_delete = 0
			}
			dw := max(ui.button_w(k, "CONFIRM DELETE"), 140)
			if ui.button_at(k, x + cw + 8, y, dw, ui.CTRL_H, "CONFIRM DELETE", true, busy) {
				n.confirm_delete = 0
				news_delete_start(menu, &item)
			}
		} else {
			dw := max(ui.button_w(k, "DELETE"), 76)
			if ui.button_at(k, x, y, dw, ui.CTRL_H, "DELETE", false, busy) {
				n.confirm_delete = item.id
				n.action_status = {}
				n.action_error = false
			}
		}
	}
}

page_news :: proc(menu: ^Menu) {
	k, n := &menu.kit, &news_ui

	// What the page is doing, a jump to the composer, and a refresh of the news.
	top := ui.row(k, ui.CTRL_H + 12, false)
	bw := max(ui.button_w(k, "REFRESH"), 88)
	ww := max(ui.button_w(k, "WRITE NEWS"), 110)
	jump_to_composer := false
	if top.shown {
		status := ""
		status_color := ui.MUTED
		switch {
		case n.error.length > 0 && !n.loaded:
			status = utils.short_string_text(&n.error)
			status_color = ui.WARN
		case n.loading && !n.loaded:
			status = "Loading the news from the website..."
		case n.loading:
			status = "Refreshing the news..."
		case n.loaded:
			status = "News from the Soldat Reloaded website."
		}
		buttons_w := bw
		if n.loaded do buttons_w += ww + 8
		if status != "" do ui.text_fit(k, ui.TINY, status, top.x + 4, top.y + top.h / 2, top.w - buttons_w - 18, status_color)
		if n.loaded {
			if ui.button_at(k, top.x + top.w - bw - 8 - ww, top.y + 6, ww, ui.CTRL_H, "WRITE NEWS", false, false) {
				jump_to_composer = true
			}
		}
		if ui.button_at(k, top.x + top.w - bw, top.y + 6, bw, ui.CTRL_H, "REFRESH", false, false) {
			news_refresh_clicked(menu)
			return
		}
	}

	if n.loaded {
		// A refresh that failed keeps the last news, and says so.
		if n.error.length > 0 {
			news_note(menu, utils.short_string_text(&n.error), ui.WARN)
			news_note(menu, "Showing the news from the last time it loaded. Refresh to try again.", ui.MUTED)
		}
		// A delete's progress or result.
		if n.action_status.length > 0 {
			news_note(menu, utils.short_string_text(&n.action_status), ui.WARN if n.action_error else ui.GOOD)
		}
		// The news first: the page opens with readable posts, and the clip of the week
		// card follows them (its popup still shows the clip on boot).
		news_items(menu)
		if news_featured_card(menu) do return
		news_composer(menu)
		// WRITE NEWS in the top row brings the composer (the last thing on the page) into view.
		if jump_to_composer do k.scroll = max(k.extent - k.bottom, 0)
		return
	}

	if n.error.length > 0 {
		news_note(menu, utils.short_string_text(&n.error), ui.WARN)
		news_note(menu, "Check the account website on the Gather page, then refresh.", ui.MUTED)
		r := ui.row(k, ui.CTRL_H + 10, false)
		if r.shown {
			bw2 := max(ui.button_w(k, "REFRESH"), 96)
			if ui.button_at(k, r.x + 8, r.y + 5, bw2, ui.CTRL_H, "REFRESH", true, false) {
				news_refresh_clicked(menu)
				return
			}
			gw := max(ui.button_w(k, "GO TO GATHER"), 140)
			if ui.button_at(k, r.x + 8 + bw2 + 8, r.y + 5, gw, ui.CTRL_H, "GO TO GATHER", false, false) {
				go_page(menu, .Gather)
				return
			}
		}
		return
	}

	news_note(menu, "Loading the news from the website...", ui.MUTED)
}
