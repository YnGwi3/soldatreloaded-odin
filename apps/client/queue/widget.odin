package queue

// The queue widget: the compact horizontal bar the client becomes while a queued player
// waits on the desktop: a queue status line (count and queued players) with the options
// below it (OPEN and LEAVE QUEUE). The window is dragged with the mouse; main owns its
// window position and moving it.
//
//   widget_model   what it says, from the line's gather state
//   widget_layout  its fixed boxes, in design units (the bar is 440 x 64 at 100%)
//   widget_draw    its drawing; the whole bar scales by interface.widget_size

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

import rl "vendor:raylib"
import rlgl "vendor:raylib/rlgl"

import network "../../../core/network"
import res "../../../core/resources"
import "../online"
import "../ui"

WIDGET_W :: 440 // a wide, shallow bar: the status line on top, the options below
WIDGET_H :: 64
WIDGET_MARGIN :: 24 // from the display's edge where it first appears
WIDGET_ACCENT_W :: 3 // the accent strip down the bar's left edge
WIDGET_PAD :: 12

// The bar's scale from interface.widget_size (100 is its 440 x 64 self), clamped to the
// settings' bounds.
widget_scale :: proc(size_percent: i32) -> f32 {
	return f32(clamp(size_percent, res.QUEUE_WIDGET_SIZE_LOWEST, res.QUEUE_WIDGET_SIZE_HIGHEST)) / 100
}

// The widget window's pixel size for interface.widget_size: the 440 x 64 bar scaled as a
// whole (so its text, padding and buttons stay in proportion).
widget_window_size :: proc(size_percent: i32) -> [2]i32 {
	scale := widget_scale(size_percent)
	return {
		max(i32(f32(WIDGET_W) * scale + 0.5), 1),
		max(i32(f32(WIDGET_H) * scale + 0.5), 1),
	}
}

// `pos`, the widget's top-left of pixel `size`, kept inside one monitor's usable rectangle
// `area` (x, y, width, height). A bar larger than the area stays at its top-left.
widget_position_in_area :: proc(pos, size: [2]i32, area: [4]i32) -> [2]i32 {
	right := area[0] + max(area[2], 0)
	bottom := area[1] + max(area[3], 0)
	return {
		clamp(pos.x, area[0], max(area[0], right - max(size.x, 0))),
		clamp(pos.y, area[1], max(area[1], bottom - max(size.y, 0))),
	}
}

// Whether the rectangle at `pos` of `size` is entirely covered by the union of the
// monitors' usable rectangles `areas`. Side-by-side monitors meet at a seam, so a bar
// straddling that seam is covered; a bar partly in the dead space below a shorter display
// is not.
widget_rect_covered :: proc(pos, size: [2]i32, areas: [][4]i32) -> bool {
	if size.x <= 0 || size.y <= 0 do return true
	left, top := pos.x, pos.y
	right, bottom := pos.x + size.x, pos.y + size.y
	xs := make([dynamic]i32, 0, 2 + 2 * len(areas), context.temp_allocator)
	defer delete(xs)
	append(&xs, left, right)
	for area in areas {
		if area[2] <= 0 || area[3] <= 0 do continue
		x0 := max(left, area[0])
		x1 := min(right, area[0] + area[2])
		if x0 < x1 do append(&xs, x0, x1)
	}
	slice.sort(xs[:])
	ys := make([dynamic][2]i32, 0, len(areas), context.temp_allocator)
	defer delete(ys)
	for i in 0 ..< len(xs) - 1 {
		x0, x1 := xs[i], xs[i + 1]
		if x1 <= x0 do continue
		clear(&ys)
		for area in areas {
			if area[2] <= 0 || area[3] <= 0 do continue
			if area[0] <= x0 && x1 <= area[0] + area[2] {
				y0 := max(top, area[1])
				y1 := min(bottom, area[1] + area[3])
				if y0 < y1 do append(&ys, [2]i32{y0, y1})
			}
		}
		if len(ys) == 0 do return false
		slice.sort_by(ys[:], proc(a, b: [2]i32) -> bool {
			return a[0] < b[0] || (a[0] == b[0] && a[1] < b[1])
		})
		covered := top
		for y in ys {
			if y[0] > covered do return false
			if y[1] > covered do covered = y[1]
		}
		if covered < bottom do return false
	}
	return true
}

// `pos`, the widget's top-left of pixel `size`, kept on the desktop's monitors `areas`
// (each monitor's usable x, y, width, height). A place whose whole bar is covered by the
// monitors is kept, so the widget moves 1:1 with the pointer and can cross the seam
// between displays. A place that would hang off the desktop or fall into the dead space
// around mismatched displays is clamped into the nearest monitor. With no areas known,
// `pos` is returned as it is.
widget_position_clamp :: proc(pos, size: [2]i32, areas: [][4]i32) -> [2]i32 {
	if len(areas) == 0 do return pos
	if widget_rect_covered(pos, size, areas) do return pos
	best := widget_position_in_area(pos, size, areas[0])
	best_x, best_y := i64(best.x) - i64(pos.x), i64(best.y) - i64(pos.y)
	best_dist := best_x * best_x + best_y * best_y
	for area in areas[1:] {
		cand := widget_position_in_area(pos, size, area)
		dx, dy := i64(cand.x) - i64(pos.x), i64(cand.y) - i64(pos.y)
		dist := dx * dx + dy * dy
		if dist < best_dist {
			best, best_dist = cand, dist
		}
	}
	return best
}

Widget_Action :: enum {
	None,
	Open,
	Leave_Queue,
}

Widget_Model :: struct {
	queued:      bool,
	count:       int,
	left:        int,
	count_text:  string,
	status_text: string,
	names:       [network.GATHER_ROSTER_MAX]string,
	name_count:  int,
	can_leave:   bool,
}

Widget_Layout :: struct {
	open:  rl.Rectangle,
	leave: rl.Rectangle,
}

// The widget's boxes: the buttons share the bar's lower row, on its right; the status
// text sits to their left and the queue line takes the row above. Fixed: the window is
// always WIDGET_W by WIDGET_H.
widget_layout :: proc() -> (l: Widget_Layout) {
	y := f32(WIDGET_H - 9 - 21)
	open_w, leave_w := f32(52), f32(88)
	l.open = {f32(WIDGET_W - 8 - open_w), y, open_w, 21}
	l.leave = {l.open.x - 6 - leave_w, y, leave_w, 21}
	return
}

widget_model :: proc(line: ^online.Line) -> (m: Widget_Model) {
	m.status_text = "Not in the queue."
	if line == nil || !online.line_live(line) || !line.gather_known do return
	state := &line.gather
	signed_in := line.hello.token.length > 0
	pui := online.gather_party_ui(state, &line.gather_party, line.gather_party_known, u8(line.slot), signed_in)
	m.queued = pui.queued
	m.count = int(state.queue_count)
	m.left = max(6 - m.count, 0)
	m.count_text = fmt.tprintf("%d/6", m.count)
	m.name_count = online.gather_queue_names(state, &m.names)
	m.can_leave = pui.queue_leave
	switch {
	case state.phase == .Accept:
		m.status_text = fmt.tprintf("Gather ready · accepted %d/6", int(state.accept_count))
	case pui.queued:
		m.status_text = fmt.tprintf("%d left · you're in the queue", m.left)
		if m.left == 0 do m.status_text = "Gather ready · waiting for acceptance"
	case m.count > 0:
		m.status_text = fmt.tprintf("%d left · not in the queue", m.left)
	}
	return
}

@(private = "file")
rect_inside :: proc(p: rl.Vector2, r: rl.Rectangle) -> bool {
	return p.x >= r.x && p.x < r.x + r.width && p.y >= r.y && p.y < r.y + r.height
}

// The button the pointer `point` (window pixels) is on, if any. Anywhere else is the
// widget's drag area.
widget_action_at :: proc(m: ^Widget_Model, l: ^Widget_Layout, point: rl.Vector2) -> Widget_Action {
	if rect_inside(point, l.open) do return .Open
	if rect_inside(point, l.leave) && m.can_leave do return .Leave_Queue
	return .None
}

// Whether `point` is on one of the widget's buttons, enabled or not (so a click there is
// not a drag).
widget_on_button :: proc(l: ^Widget_Layout, point: rl.Vector2) -> bool {
	return rect_inside(point, l.open) || rect_inside(point, l.leave)
}

@(private = "file")
WIDGET_TITLE :: ui.Style{.Bold, 10, 0.08}
@(private = "file")
WIDGET_COUNT :: ui.Style{.Display, 14, 0.02}
@(private = "file")
WIDGET_NAMES_STYLE :: ui.Style{.Regular, 10.5, 0}
@(private = "file")
WIDGET_STATUS :: ui.Style{.Regular, 10, 0}
@(private = "file")
WIDGET_BUTTON_STYLE :: ui.Style{.Bold, 9.5, 0.05}
@(private = "file")
WIDGET_HINT :: ui.Style{.Regular, 8.5, 0.12}

@(private = "file")
widget_text_mid :: proc(u: ^ui.Ui, style: ui.Style, text: string, cx, y: f32, color: rl.Color) {
	ui.write(u, style, text, {cx - ui.width_of(u, style, text) / 2, y}, color)
}

// The queued names on the bar's one status line, separated by " · ". Names that do not
// fit are counted as "+N" at the end; a single name too long for the line is shortened.
@(private = "file")
widget_name_line :: proc(u: ^ui.Ui, m: ^Widget_Model, width: f32) -> string {
	if m.name_count == 0 do return "Waiting for players..."
	line := ""
	for i in 0 ..< m.name_count {
		rest := m.name_count - i - 1
		sep := " · " if line != "" else ""
		trial := strings.concatenate({line, sep, m.names[i]}, context.temp_allocator)
		more := ""
		if rest > 0 do more = fmt.tprintf("  +%d", rest)
		if ui.width_of(u, WIDGET_NAMES_STYLE, trial) + ui.width_of(u, WIDGET_NAMES_STYLE, more) <= width {
			line = trial
			continue
		}
		if line != "" {
			return strings.concatenate({line, fmt.tprintf("  +%d", rest + 1)}, context.temp_allocator)
		}
		// The first name alone is wider than the line: shorten it, keeping any "+N".
		suffix := fmt.tprintf("  +%d", rest + 1) if rest > 0 else ""
		room := width - ui.width_of(u, WIDGET_NAMES_STYLE, suffix)
		trimmed := m.names[i]
		for len(trimmed) > 0 && ui.width_of(u, WIDGET_NAMES_STYLE, trimmed) > room {
			_, width := utf8.decode_last_rune_in_string(trimmed)
			if width <= 0 do width = 1
			trimmed = trimmed[:len(trimmed) - width]
		}
		return strings.concatenate({trimmed, suffix}, context.temp_allocator)
	}
	return line
}

@(private = "file")
widget_button :: proc(u: ^ui.Ui, b: rl.Rectangle, label: string, primary, enabled, hovered: bool) {
	fill, border, text := ui.CONTROL, ui.BORDER_HOT, ui.TEXT
	switch {
	case !enabled:
		fill, border, text = {26, 30, 40, 255}, ui.DISABLED_EDGE, ui.FAINT
	case primary:
		fill, border, text = ui.ACCENT, ui.ACCENT_HOT, ui.TEXT
		if hovered do fill, border, text = ui.ACCENT_HOT, {255, 208, 158, 255}, {255, 255, 255, 255}
	case hovered:
		fill, border, text = ui.CONTROL_HOT, ui.ACCENT, ui.ACCENT_HOT
	}
	ui.box(u, b.x, b.y, b.width, b.height, fill, border)
	widget_text_mid(u, WIDGET_BUTTON_STYLE, label, b.x + b.width / 2, b.y + (b.height - ui.height_of(u, WIDGET_BUTTON_STYLE)) / 2, text)
}

// The widget drawn at `scale` (1 is its 440 x 64 design size): `u`'s faces, with the view
// set to the bar's design units for the pass and put back after it. `mouse` is in those
// design units (window pixels divided by `scale`). (The Ui itself is not copied: its fonts
// keep their glyph tables in dynamic arrays, which a copy would share and both would grow.)
widget_draw :: proc(u: ^ui.Ui, m: ^Widget_Model, l: ^Widget_Layout, mouse: rl.Vector2, scale: f32) {
	saved_scale, saved_width, saved_origin, saved_mouse := u.scale, u.width, u.origin, u.mouse
	defer {
		u.scale, u.width, u.origin, u.mouse = saved_scale, saved_width, saved_origin, saved_mouse
	}
	u.scale = scale
	u.width = f32(WIDGET_W)
	u.origin = {}
	u.mouse = mouse

	// The widget is the whole frame and the screen under it was the hub (whose popup leaves
	// GL with its default blend and culling on): its boxes are plain, un-premultiplied,
	// either-wound triangles, so reset what the last draw left GL in.
	rl.EndBlendMode()
	rlgl.DisableBackfaceCulling()
	defer rlgl.EnableBackfaceCulling()

	// The bar: a dark strip, a hairline edge and a short accent down its left side.
	ui.box(u, 0, 0, WIDGET_W, WIDGET_H, {10, 13, 21, 255}, ui.BORDER_HOT)
	ui.rect(u, 1, 1, 1 + WIDGET_ACCENT_W, WIDGET_H - 1, ui.ACCENT if m.queued else ui.FAINT)

	// The status line: what queue, how many, who.
	title := "GATHER QUEUE"
	x := f32(WIDGET_PAD)
	ui.write(u, WIDGET_TITLE, title, {x, 7}, ui.TEXT)
	x += ui.width_of(u, WIDGET_TITLE, title) + 10
	ui.write(u, WIDGET_COUNT, m.count_text, {x, 3}, ui.ACCENT if m.queued else ui.MUTED)
	x += ui.width_of(u, WIDGET_COUNT, m.count_text) + 10
	names_room := f32(WIDGET_W - WIDGET_PAD) - x
	ui.write(u, WIDGET_NAMES_STYLE, widget_name_line(u, m, names_room), {x, 6}, ui.TEXT if m.queued else ui.MUTED)
	ui.rect(u, f32(WIDGET_PAD), 27, f32(WIDGET_W - 8), 27 + ui.hairline(u), ui.BORDER)

	// The lower row: the wait's status on the left (with a quiet drag hint when it fits),
	// the options on the right.
	status_y := l.open.y + (l.open.height - ui.height_of(u, WIDGET_STATUS)) / 2
	ui.write(u, WIDGET_STATUS, m.status_text, {f32(WIDGET_PAD), status_y}, ui.MUTED)
	status_w := ui.width_of(u, WIDGET_STATUS, m.status_text)
	hint := "  ·  drag to move"
	hint_room := l.leave.x - 8 - (f32(WIDGET_PAD) + status_w)
	if ui.width_of(u, WIDGET_HINT, hint) <= hint_room {
		ui.write(u, WIDGET_HINT, hint, {f32(WIDGET_PAD) + status_w, status_y + (ui.height_of(u, WIDGET_STATUS) - ui.height_of(u, WIDGET_HINT)) / 2}, ui.FAINT)
	}

	widget_button(u, l.leave, "LEAVE QUEUE", false, m.can_leave, m.can_leave && rect_inside(mouse, l.leave))
	widget_button(u, l.open, "OPEN", true, true, rect_inside(mouse, l.open))
}
