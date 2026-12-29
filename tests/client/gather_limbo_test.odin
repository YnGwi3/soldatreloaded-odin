package client_test

import "core:strings"
import "core:testing"

import menu "../../apps/client/menu"
import online "../../apps/client/online"
import queue "../../apps/client/queue"
import net "../../core/network"
import res "../../core/resources"
import "../../core/utils"

// A line joined to a gather server, queued for the public gather in the idle lobby, not
// in either waiting-room mini-game: the limbo state the popup and the widget wait in.
@(private = "file")
queued_line :: proc() -> online.Line {
	line: online.Line
	line.state = .Joined
	line.slot = 2
	line.gather_known = true
	line.gather.phase = .Idle
	line.gather.queued = true
	line.gather.queue_count = 3
	utils.short_string_set(&line.gather.queue_names[0], "Alice")
	utils.short_string_set(&line.gather.queue_names[1], "Bob")
	utils.short_string_set(&line.gather.queue_names[2], "Carol")
	utils.short_string_set(&line.gather.dm_map, "Arena")
	line.gather.dm_count = 2
	utils.short_string_set(&line.hello.token, "token")
	line.ssm_known = true // the lobby runs Super Soldat Mates too (idle here)
	return line
}

// Limbo is exactly "queued, gather idle, in neither mini-game": the deathmatch and Super
// Soldat Mates are not limbo, a party member's queue is, and the accept window (or a
// running gather) is when the hub opens the game instead of waiting in the popup.
@(test)
gather_limbo_is_queued_idle_and_no_minigame :: proc(t: ^testing.T) {
	line := queued_line()
	testing.expect(t, online.line_gather_limbo(&line))
	testing.expect(t, !online.line_gather_accepting(&line))
	testing.expect(t, !online.line_gather_enter_now(&line))

	line.gather.dm_joined = true
	testing.expect(t, !online.line_gather_limbo(&line), "a deathmatch player is not in limbo")
	line.gather.dm_joined = false

	line.ssm.active = true
	line.ssm_known = true
	line.ssm.champion.slot = 2
	testing.expect(t, !online.line_gather_limbo(&line), "a Super Soldat Mates fighter is not in limbo")
	line.ssm = {}
	line.ssm_known = false
	testing.expect(t, online.line_gather_limbo(&line))

	line.gather.queued = false
	testing.expect(t, !online.line_gather_limbo(&line), "not queued, not in limbo")
	line.gather.queued = true

	line.gather.phase = .Accept
	testing.expect(t, !online.line_gather_limbo(&line))
	testing.expect(t, online.line_gather_accepting(&line))
	testing.expect(t, online.line_gather_enter_now(&line), "the accept window opens the game")

	line.gather.phase = .Vote
	testing.expect(t, online.line_gather_enter_now(&line), "a running gather opens the game")
	line.gather.queued = false
	line.gather.phase = .Idle
	testing.expect(t, !online.line_gather_accepting(&line))
	testing.expect(t, !online.line_gather_enter_now(&line), "an ordinary idle queue waits in the hub")
	line.gather.my_team = .Alpha
	testing.expect(t, online.line_gather_enter_now(&line), "a seat reconnected into a gather opens the game")
}

// The accept window belongs to every queue mode, not only the public queue: solos,
// friend parties and clan parties all see it, including a party member queued through
// their party rather than the solo queued flag. It needs no team or roster.
@(test)
gather_accept_window_covers_every_mode :: proc(t: ^testing.T) {
	for kind in ([3]net.Gather_Queue_Kind{.Open, .Friends, .Clan}) {
		line := queued_line()
		line.gather.phase = .Accept
		line.gather.queue_kind = kind
		line.gather.queue_count = 6
		line.gather.my_team = .None
		line.gather.roster_count = 0
		testing.expectf(t, online.line_gather_accepting(&line), "%v queue is accepting", kind)
		testing.expectf(t, online.line_gather_enter_now(&line), "%v accept opens the game window", kind)
		m := queue.limbo_model(&line, false, false)
		testing.expectf(t, m.accepting, "%v queue shows the accept panel", kind)
		testing.expectf(t, m.accept_count == 0 && !m.accept_ready, "%v accept starts unaccepted", kind)
	}

	// A clan party member is queued by their party, not by the solo queued flag.
	line := queued_line()
	line.gather.phase = .Accept
	line.gather.queue_kind = .Clan
	line.gather.queue_count = 6
	line.gather.queued = false
	line.gather_party_known = true
	line.gather_party.kind = .Clan
	line.gather_party.leader_slot = 1
	line.gather_party.member_count = 2
	line.gather_party.members[0] = {slot = 1, leader = true}
	line.gather_party.members[1] = {slot = 2, leader = false}
	line.gather_party.queued = true
	testing.expect(t, online.line_gather_accepting(&line), "a clan party member sees the accept window")
	testing.expect(t, online.line_gather_enter_now(&line), "a clan party member's game window opens for accept")
	m := queue.limbo_model(&line, false, false)
	testing.expect(t, m.accepting, "the clan member gets the same accept panel")
}

// A party member is queued without the server marking them solo queued: they are in
// limbo too, and the widget's LEAVE QUEUE is the leader's alone.
@(test)
gather_limbo_includes_a_queued_party_member :: proc(t: ^testing.T) {
	line := queued_line()
	line.gather.queued = false
	line.gather_party_known = true
	line.gather_party.kind = .Friends
	line.gather_party.leader_slot = 1
	line.gather_party.member_count = 2
	line.gather_party.members[0] = {slot = 1, leader = true}
	line.gather_party.members[1] = {slot = 2, leader = false}
	utils.short_string_set(&line.gather_party.members[0].name, "Alice")
	utils.short_string_set(&line.gather_party.members[1].name, "Me")
	line.gather_party.queued = true
	testing.expect(t, online.line_gather_limbo(&line), "a party member in the public queue is in limbo")

	m := queue.widget_model(&line)
	testing.expect(t, m.queued)
	testing.expect(t, !m.can_leave, "only the party leader may unqueue")
	l := queue.widget_layout()
	testing.expect_value(t, queue.widget_action_at(&m, &l, {l.leave.x + 4, l.leave.y + 4}), queue.Widget_Action.None)
	testing.expect(t, queue.widget_on_button(&l, {l.leave.x + 4, l.leave.y + 4}), "the dead button is still not the drag area")
}

// A gather match worker is recognised by its map pool (the public lobby never sends one);
// a seat reconnected into a running gather on that worker is not just a worker address to
// skip when the auto-queue looks for the lobby.
@(test)
gather_worker_is_not_the_lobby :: proc(t: ^testing.T) {
	line := queued_line()
	testing.expect(t, !online.line_is_gather_worker(&line), "the public lobby sends no map pool")
	line.gather_pool_known = true
	testing.expect(t, online.line_is_gather_worker(&line), "a worker with no team is a worker")
	line.gather.my_team = .Alpha
	testing.expect(t, !online.line_is_gather_worker(&line), "a seat in the running gather is not skipped")
}

// The limbo popup's content and clicks: the queue count and names, WAIT & MINIMIZE TO
// WIDGET, the four dedicated waiting servers, PLAY SUPER SOLDAT MATES and NOT NOW.
// The pack's own `live` state is the server's; only its choices are tested here.
@(test)
limbo_popup_offers_widget_waiting_servers_and_mates :: proc(t: ^testing.T) {
	line := queued_line()
	m := queue.limbo_model(&line, false, true)
	testing.expect_value(t, m.count, 3)
	testing.expect_value(t, m.left, 3)
	testing.expect_value(t, m.name_count, 3)
	testing.expect_value(t, m.names[1], "Bob")
	testing.expect(t, !m.accepting)
	testing.expect(t, len(m.wait_note) > 0)
	testing.expect_value(t, m.game_count, 4)
	testing.expect_value(t, m.games[0].game, online.Mini_Game.Deathmatch)
	testing.expect(t, m.games[0].enabled)
	testing.expect(t, strings.contains(m.games[0].note, "5 players"), "the deathmatch server has a five-player cap")
	testing.expect(t, strings.contains(m.games[0].note, "queue stays"), "the queue place is kept")
	testing.expect_value(t, m.games[1].game, online.Mini_Game.Run)
	testing.expect(t, m.games[1].enabled)
	testing.expect_value(t, m.games[2].game, online.Mini_Game.Rope)
	testing.expect(t, m.games[2].enabled)
	testing.expect_value(t, m.games[3].game, online.Mini_Game.Ssm)
	testing.expect(t, m.games[3].enabled)

	l := queue.limbo_layout(&m, 853)
	click := proc(m: ^queue.Limbo_Model, l: ^queue.Limbo_Layout, b: queue.Limbo_Box) -> queue.Limbo_Click {
		return queue.limbo_click(m, l, {b.x + b.w / 2, b.y + b.h / 2})
	}
	testing.expect_value(t, click(&m, &l, l.wait).action, queue.Limbo_Action.Wait_Widget)
	c := click(&m, &l, l.games[3])
	testing.expect_value(t, c.action, queue.Limbo_Action.Play_Mini_Game)
	testing.expect_value(t, c.game, online.Mini_Game.Ssm)
	c = click(&m, &l, l.games[0])
	testing.expect_value(t, c.game, online.Mini_Game.Deathmatch)
	c = click(&m, &l, l.games[1])
	testing.expect_value(t, c.game, online.Mini_Game.Run)
	c = click(&m, &l, l.games[2])
	testing.expect_value(t, c.game, online.Mini_Game.Rope)
	testing.expect_value(t, click(&m, &l, l.dismiss).action, queue.Limbo_Action.Dismiss)
	testing.expect_value(t, queue.limbo_click(&m, &l, {5, 5}).action, queue.Limbo_Action.None)
}

// All four waiting servers are dedicated now: every row works before the hub's map and
// without the gather server's local SSM state. Only the SSM server needs an account.
@(test)
limbo_choices_are_dedicated_servers :: proc(t: ^testing.T) {
	line := queued_line()
	m := queue.limbo_model(&line, false, false)
	testing.expect(t, m.games[0].enabled, "the deathmatch server needs no queue map")
	testing.expect(t, m.games[1].enabled, "the Run server needs no queue map")
	testing.expect(t, m.games[2].enabled, "the Rope Run server needs no queue map")
	testing.expect(t, m.games[3].enabled, "the Super Soldat Mates server needs no queue map or local SSM state")
	testing.expect(t, strings.contains(m.games[3].note, "Dedicated Super Soldat Mates"), "the mates row names its dedicated server")
	l := queue.limbo_layout(&m, 853)
	testing.expect_value(t, queue.limbo_click(&m, &l, {l.games[0].x + 4, l.games[0].y + 4}).game, online.Mini_Game.Deathmatch)
	testing.expect_value(t, queue.limbo_click(&m, &l, {l.wait.x + 4, l.wait.y + 4}).action, queue.Limbo_Action.Wait_Widget)

	line.ssm_known = false
	m = queue.limbo_model(&line, false, true)
	testing.expect(t, m.games[3].enabled, "the mates row no longer depends on the gather server's SSM state")
	testing.expect(t, m.games[0].enabled, "the deathmatch row is ready without it")

	line.hello.token = {}
	m = queue.limbo_model(&line, false, true)
	testing.expect(t, !m.games[3].enabled, "the dedicated SSM server still needs an account")
	testing.expect(t, strings.contains(m.games[3].note, "Sign in"), "the mates row says sign-in is needed")
}

// The accept fallback panel the hub shows while its map is still coming: the countdown,
// the six names and their accepted marks, and ACCEPT / DECLINE (ACCEPT only until this
// player has accepted).
@(test)
limbo_accept_panel_when_the_map_is_not_ready :: proc(t: ^testing.T) {
	line := queued_line()
	line.gather.phase = .Accept
	line.gather.vote_seconds = 17
	line.gather.accept_count = 2
	line.gather.queue_accepts[0] = true
	line.gather.queue_accepts[1] = true
	m := queue.limbo_model(&line, false, false)
	testing.expect(t, m.accepting)
	testing.expect_value(t, m.accept_seconds, 17)
	testing.expect_value(t, m.accept_count, 2)
	testing.expect(t, m.accept_flags[0] && !m.accept_flags[2])
	testing.expect(t, !m.accept_ready)
	l := queue.limbo_layout(&m, 853)
	testing.expect_value(t, queue.limbo_click(&m, &l, {l.accept.x + 4, l.accept.y + 4}).action, queue.Limbo_Action.Accept)
	testing.expect_value(t, queue.limbo_click(&m, &l, {l.decline.x + 4, l.decline.y + 4}).action, queue.Limbo_Action.Decline)

	line.gather.accept_ready = true
	m = queue.limbo_model(&line, false, false)
	testing.expect(t, m.accept_ready)
	testing.expect(t, queue.limbo_click(&m, &l, {l.accept.x + 4, l.accept.y + 4}).action == .None, "ACCEPT is spent once accepted")
	testing.expect_value(t, queue.limbo_click(&m, &l, {l.decline.x + 4, l.decline.y + 4}).action, queue.Limbo_Action.Decline)
}

// The queue widget: count, queued names, the status, OPEN and LEAVE QUEUE. Anywhere
// else on it is the drag area.
@(test)
queue_widget_shows_the_queue_and_its_buttons :: proc(t: ^testing.T) {
	line := queued_line()
	m := queue.widget_model(&line)
	testing.expect(t, m.queued)
	testing.expect_value(t, m.count_text, "3/6")
	testing.expect(t, strings.contains(m.status_text, "3 left"))
	testing.expect(t, strings.contains(m.status_text, "you're in"))
	testing.expect_value(t, m.name_count, 3)
	testing.expect_value(t, m.names[2], "Carol")
	testing.expect(t, m.can_leave)
	l := queue.widget_layout()
	testing.expect_value(t, queue.widget_action_at(&m, &l, {l.open.x + 4, l.open.y + 4}), queue.Widget_Action.Open)
	testing.expect_value(t, queue.widget_action_at(&m, &l, {l.leave.x + 4, l.leave.y + 4}), queue.Widget_Action.Leave_Queue)
	testing.expect_value(t, queue.widget_action_at(&m, &l, {20, 20}), queue.Widget_Action.None)
	testing.expect(t, queue.widget_on_button(&l, {l.leave.x + 4, l.leave.y + 4}), "a click on LEAVE QUEUE is not a drag")
	testing.expect(t, !queue.widget_on_button(&l, {20, 20}), "anywhere else is the drag area")

	line.gather.phase = .Accept
	line.gather.accept_count = 2
	m = queue.widget_model(&line)
	testing.expect(t, strings.contains(m.status_text, "Gather ready"), "the widget says the acceptance is on")

	line.gather.phase = .Idle
	line.gather.queued = false
	line.gather.queue_count = 0
	m = queue.widget_model(&line)
	testing.expect(t, !m.queued)
	testing.expect_value(t, m.status_text, "Not in the queue.")
	testing.expect(t, !m.can_leave)
	testing.expect_value(t, m.name_count, 0)
}

// The menu's design layout is 960x540 (16:9, 853 units across at a view 480 tall), so
// every page lays out as before; the hub window itself is a share of its display at that
// shape, 100% by default.
@(test)
client_hub_keeps_its_16_by_9_design_layout :: proc(t: ^testing.T) {
	testing.expect_value(t, menu.HUB_WINDOW, [2]i32{960, 540})
	testing.expect_value(t, menu.HUB_WINDOW.x * 9 / 16, menu.HUB_WINDOW.y)
	testing.expect(t, abs(f32(menu.HUB_WINDOW.x) / f32(menu.HUB_WINDOW.y) - 16.0 / 9.0) < 0.001, "16:9")
}

// The hub is interface.hub_size percent of the display it is on (100% by default): 100% of
// a 1280x720 screen is 1280x720; of a 1920x1080, 1920x1080. A display of another shape
// keeps the menu's 16:9 shape fitted inside that share (so the layout is never squeezed):
// on 1920x1200 it is 100% wide and 90% tall, on 1024x768 100% wide and 75% tall.
@(test)
client_hub_sizes_to_its_share_of_the_display :: proc(t: ^testing.T) {
	testing.expect_value(t, menu.hub_window_size(1280, 720, 60), [2]i32{768, 432})
	testing.expect_value(t, menu.hub_window_size(1920, 1080, 60), [2]i32{1152, 648})
	testing.expect_value(t, menu.hub_window_size(1920, 1200, 60), [2]i32{1152, 648})
	testing.expect_value(t, menu.hub_window_size(1024, 768, 60), [2]i32{614, 346})
	testing.expect_value(t, menu.hub_window_size(1920, 1080, 100), [2]i32{1920, 1080})
	testing.expect(t, menu.hub_window_size(1920, 1080, 10) == [2]i32{576, 324}, "below the lowest, clamped to 30%")
	testing.expect(t, menu.hub_window_size(1920, 1080, 999) == [2]i32{1920, 1080}, "above the highest, clamped to 100%")
	for size_percent in ([?]i32{30, 45, 60, 75, 90, 100}) {
		got := menu.hub_window_size(2560, 1440, size_percent)
		testing.expect(t, abs(f32(got.x) / f32(got.y) - 16.0 / 9.0) < 0.01, "the hub keeps the menu's 16:9 shape")
	}
}

// The hub's and the widget's size and opacity are the player's settings: 100% and opaque
// for the hub, the 440x64 bar at full size and opacity for the widget, by default.
@(test)
client_hub_and_queue_widget_appearance_are_configurable :: proc(t: ^testing.T) {
	iface := res.DEFAULT_CLIENT_CONFIG.interface
	testing.expect_value(t, iface.hub_size, i32(100))
	testing.expect_value(t, iface.hub_opacity, i32(100))
	testing.expect_value(t, iface.widget_size, i32(100))
	testing.expect_value(t, iface.widget_opacity, i32(100))
	testing.expect_value(t, menu.hub_window_size(1920, 1080, iface.hub_size), [2]i32{1920, 1080})
	testing.expect(t, res.CLIENT_HUB_SIZE_LOWEST < 60 && res.CLIENT_HUB_SIZE_HIGHEST >= 100, "the hub size allows 60 and the whole display")
	testing.expect(t, res.QUEUE_WIDGET_SIZE_LOWEST < 100 && res.QUEUE_WIDGET_SIZE_HIGHEST > 100, "the widget can shrink and grow from its 100% bar")
}

// The queue widget is a wide, shallow bar: a queue status line on top and the options
// below it. It scales as a whole with interface.widget_size.
@(test)
queue_widget_is_a_horizontal_bar_that_scales :: proc(t: ^testing.T) {
	testing.expect(t, queue.WIDGET_W >= queue.WIDGET_H * 5, "a horizontal bar, not a box")
	testing.expect_value(t, queue.widget_window_size(100), [2]i32{440, 64})
	testing.expect_value(t, queue.widget_window_size(70), [2]i32{308, 45})
	testing.expect_value(t, queue.widget_window_size(150), [2]i32{660, 96})
	testing.expect(t, queue.widget_window_size(10) == [2]i32{308, 45}, "below the lowest, clamped to 70%")
	testing.expect(t, queue.widget_window_size(999) == [2]i32{660, 96}, "above the highest, clamped to 150%")
	testing.expect_value(t, queue.widget_scale(100), f32(1))
	l := queue.widget_layout()
	testing.expect(t, l.open.y >= queue.WIDGET_H / 2, "the options are in the lower row")
	testing.expect(t, l.open.x > l.leave.x + l.leave.width, "OPEN sits right of LEAVE QUEUE")
	testing.expect(t, l.open.x + l.open.width <= queue.WIDGET_W, "the buttons fit the bar")
	testing.expect(t, l.leave.x >= queue.WIDGET_PAD, "the status text has room on the left")
}

// The queue widget can move between monitors but never leaves their usable area. On a
// mismatched dual desktop (a 1080x1920 portrait display left of a 2560x1440 one, each under
// a 40 px bar) the old union of all displays let the bar vanish into the dead space below
// the right display; clamping to one active monitor then kept it from moving to the other.
// A place covered by the monitors (including across their seam) is kept, so the drag
// follows the pointer; dead space and the desktop's outer edges clamp to the nearest
// monitor. Negative monitor origins and areas smaller than the bar work too.
@(test)
queue_widget_moves_between_monitors_without_entering_dead_space :: proc(t: ^testing.T) {
	bar := queue.widget_window_size(100)
	left := [4]i32{0, 40, 1080, 1880} // portrait: x 0..1080, y 40..1920
	right := [4]i32{1080, 40, 2560, 1400} // landscape: x 1080..3640, y 40..1440
	both := [2][4]i32{left, right}
	areas := both[:]

	// Places fully covered by a monitor, or straddling the seam between the two, are kept.
	testing.expect_value(t, queue.widget_position_clamp({1200, 200}, bar, areas), [2]i32{1200, 200})
	testing.expect_value(t, queue.widget_position_clamp({40, 1800}, bar, areas), [2]i32{40, 1800})
	testing.expect_value(t, queue.widget_position_clamp({400, 1000}, bar, areas), [2]i32{400, 1000})
	testing.expect_value(t, queue.widget_position_clamp({900, 300}, bar, areas), [2]i32{900, 300})

	// The dead space below the right display clamps to that display's bottom-right corner.
	testing.expect_value(t, queue.widget_position_clamp({3400, 1800}, bar, areas), [2]i32{3200, 1376})
	// Below the right display but near the seam, the nearer monitor wins.
	testing.expect_value(t, queue.widget_position_clamp({700, 1500}, bar, areas), [2]i32{640, 1500})
	testing.expect_value(t, queue.widget_position_clamp({950, 1500}, bar, areas), [2]i32{1080, 1376})

	// A single monitor's corners stop at its edges.
	left_only := [1][4]i32{left}
	right_only := [1][4]i32{right}
	testing.expect_value(t, queue.widget_position_clamp({-200, -100}, bar, left_only[:]), [2]i32{0, 40})
	testing.expect_value(t, queue.widget_position_clamp({2000, 1900}, bar, left_only[:]), [2]i32{640, 1856})
	testing.expect_value(t, queue.widget_position_clamp({1000, -50}, bar, right_only[:]), [2]i32{1080, 40})
	testing.expect_value(t, queue.widget_position_clamp({9999, 9999}, bar, right_only[:]), [2]i32{3200, 1376})

	// Monitors left of the origin and a seam between them.
	negative := [4]i32{-1920, 0, 1920, 1080}
	primary := [4]i32{0, 0, 1920, 1080}
	two := [2][4]i32{negative, primary}
	testing.expect_value(t, queue.widget_position_clamp({-3000, 2000}, bar, two[:]), [2]i32{-1920, 1016})
	testing.expect_value(t, queue.widget_position_clamp({-200, 200}, bar, two[:]), [2]i32{-200, 200})
	testing.expect_value(t, queue.widget_position_clamp({-1000, 1200}, bar, two[:]), [2]i32{-1000, 1016})

	// An area smaller than the bar pins it to the area's top-left; no areas known leaves it.
	small := [1][4]i32{{10, 20, 300, 50}}
	testing.expect_value(t, queue.widget_position_clamp({200, 200}, bar, small[:]), [2]i32{10, 20})
	none: [][4]i32
	testing.expect_value(t, queue.widget_position_clamp({500, 500}, bar, none), [2]i32{500, 500})
}
