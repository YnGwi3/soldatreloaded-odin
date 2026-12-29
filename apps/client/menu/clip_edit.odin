package menu

// The Clips tab's editor: a local clip's video with a timeline bar where the seconds to
// keep are selected. Several ranges can be selected; on save the selected frames are
// joined in order (gaps cut out), the voice and game WAVs are cut to the same spans and
// overwrite the clip's .avi / .wav / .game.wav after a confirmation. The demo stays the
// full original, and a clip already uploaded to the website is not changed.
//
// Input is the editor's own: while it is open the page under it is blocked and its
// keys/clicks are swallowed. The shared windowed Player previews the original clip in
// the panel; clicking the video (or Enter) pauses/resumes it.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

import rl "vendor:raylib"

import "../../../core/utils"
import "../clipvideo"
import "../demo"
import "../ui"

CLIP_EDITOR_PAD :: f32(18)
CLIP_EDITOR_VIDEO_W :: f32(400)
CLIP_EDITOR_BAR_H :: f32(30)
CLIP_EDITOR_BTN_H :: f32(28)
CLIP_EDITOR_SMALL_H :: f32(20)
CLIP_EDITOR_HINT :: "Drag empty space to add a segment, drag its edges to trim, drag it to move; right-click or Delete removes it. Click the video to pause or play."

Clip_Editor_Drag :: enum {
	None,
	Create,
	Left,
	Right,
	Move,
}

Clip_Editor :: struct {
	open:        bool,
	confirm:     bool,
	name:        utils.Short_String(96),
	title:       utils.Short_String(240),
	meta:        utils.Short_String(180),
	frame_count: int,
	fps:         f64,
	duration:    f64,
	width:       int,
	height:      int,
	ranges:      [dynamic]clipvideo.Frame_Range, // selected frames, in order
	drag:        Clip_Editor_Drag,
	drag_index:  int,
	drag_anchor: int, // the frame a move/create drag started on
	drag_orig:   clipvideo.Frame_Range,
	drag_moved:  bool,
	hovered:     int,
	error:       utils.Short_String(240),
}

@(private = "file")
Clip_Editor_Layout :: struct {
	x, y, w, h:     f32,
	inner_x:        f32,
	inner_w:        f32,
	heading_y:      f32,
	title_y:        f32,
	meta_y:         f32,
	video:          rl.Rectangle,
	info_y:         f32,
	all:            rl.Rectangle,
	clear:          rl.Rectangle,
	bar:            rl.Rectangle,
	note_y:         f32,
	note:           string,
	note_warn:      bool,
	save:           rl.Rectangle,
	cancel:         rl.Rectangle,
	confirm_title_y: f32,
	confirm_text_y:  f32,
	overwrite:       rl.Rectangle,
	back:            rl.Rectangle,
}

clips_editor_selected_frames :: proc(e: ^Clip_Editor) -> int {
	total := 0
	for r in e.ranges do total += max(r.end - r.start, 0)
	return total
}

@(private = "file")
clips_editor_selected_seconds :: proc(e: ^Clip_Editor) -> f64 {
	if e.fps <= 0 do return 0
	return f64(clips_editor_selected_frames(e)) / e.fps
}

@(private = "file")
clips_editor_selected_text :: proc(e: ^Clip_Editor) -> string {
	frames := clips_editor_selected_frames(e)
	if frames <= 0 do return "Nothing selected - drag on the bar to add a segment."
	segments := len(e.ranges)
	plural := "" if segments == 1 else "s"
	return fmt.tprintf("Selected %.2f s of %.2f s  ·  %d segment%s", f64(frames) / e.fps, e.duration, segments, plural)
}

@(private = "file")
clips_editor_note :: proc(e: ^Clip_Editor) -> (text: string, warn: bool) {
	if msg := utils.short_string_text(&e.error); msg != "" do return msg, true
	return CLIP_EDITOR_HINT, false
}

@(private = "file")
clips_editor_confirm_text :: proc(e: ^Clip_Editor) -> string {
	segments := len(e.ranges)
	plural := "" if segments == 1 else "s"
	return fmt.tprintf("The local clip's video and audio will be replaced by the selected %d segment%s (%.2f s). The demo keeps the full original, and any copy already uploaded isn't changed. This can't be undone.",
		segments, plural, clips_editor_selected_seconds(e))
}

@(private = "file")
clips_editor_frame_at :: proc(e: ^Clip_Editor, bar: rl.Rectangle, mx: f32) -> int {
	if bar.width <= 0 || e.frame_count <= 0 do return 0
	t := clamp((mx - bar.x) / bar.width, 0, 1)
	return clamp(int(math.round_f64(f64(t) * f64(e.frame_count))), 0, e.frame_count)
}

@(private = "file")
clips_editor_x_at :: proc(e: ^Clip_Editor, bar: rl.Rectangle, frame: int) -> f32 {
	if e.frame_count <= 0 do return bar.x
	return bar.x + f32(frame) / f32(e.frame_count) * bar.width
}

// The range under `mx`, with a handle's edge region when the mouse is near one.
@(private = "file")
clips_editor_hit :: proc(e: ^Clip_Editor, bar: rl.Rectangle, mx: f32) -> (index: int, region: Clip_Editor_Drag) {
	index, region = -1, .None
	if bar.width <= 0 || e.frame_count <= 0 do return
	best := f32(1e9)
	HANDLE :: f32(7)
	for r, i in e.ranges {
		x0 := clips_editor_x_at(e, bar, r.start)
		x1 := clips_editor_x_at(e, bar, r.end)
		if d := abs(mx - x0); d <= HANDLE && d < best {
			best, index, region = d, i, .Left
		}
		if d := abs(mx - x1); d <= HANDLE && d < best {
			best, index, region = d, i, .Right
		}
	}
	if region != .None do return
	for r, i in e.ranges {
		x0 := clips_editor_x_at(e, bar, r.start)
		x1 := clips_editor_x_at(e, bar, r.end)
		if mx >= x0 && mx <= x1 do return i, .Move
	}
	return
}

@(private = "file")
clips_editor_remove_at :: proc(e: ^Clip_Editor, index: int) {
	if index < 0 || index >= len(e.ranges) do return
	copy(e.ranges[:index], e.ranges[index + 1:])
	resize(&e.ranges, len(e.ranges) - 1)
	e.hovered = -1
	e.error = {}
}

@(private = "file")
clips_editor_set_error :: proc(e: ^Clip_Editor, message: string) {
	e.confirm = false
	e.drag = .None
	utils.short_string_set(&e.error, message)
}

@(private = "file")
clips_editor_button_w :: proc(k: ^ui.Kit, caption: string) -> f32 {
	return ui.width_of(k.ui, ui.BUTTON, caption) + 28
}

@(private = "file")
clips_editor_layout :: proc(k: ^ui.Kit, e: ^Clip_Editor) -> (lay: Clip_Editor_Layout) {
	u := k.ui
	w := clamp(u.width * 0.72, 400, 560)
	inner_w := w - 2 * CLIP_EDITOR_PAD
	video_w := min(inner_w, CLIP_EDITOR_VIDEO_W)
	video_h := video_w * 9 / 16

	heading_h := ui.height_of(u, ui.SECTION)
	title_h := ui.height_of(u, ui.BOLD)
	meta_h := ui.height_of(u, ui.TINY)
	top := f32(14)
	heading_rel := top
	title_rel := heading_rel + heading_h + 4
	meta_rel := title_rel + title_h + 2
	video_rel := meta_rel + meta_h + 8
	controls_rel := video_rel + video_h + 10

	if e.confirm {
		ct_h := ui.height_of(u, ui.BOLD)
		detail := clips_editor_confirm_text(e)
		detail_h := site_text_height(k, ui.TINY, detail, inner_w)
		btn_rel := controls_rel + ct_h + 4 + detail_h + 10
		lay.h = btn_rel + CLIP_EDITOR_BTN_H + 14
		lay.y = max((ui.VIEW_HEIGHT - lay.h) / 2, 8)
		lay.x = (u.width - w) / 2
		lay.w = w
		lay.inner_x = lay.x + CLIP_EDITOR_PAD
		lay.inner_w = inner_w
		lay.heading_y = lay.y + heading_rel
		lay.title_y = lay.y + title_rel
		lay.meta_y = lay.y + meta_rel
		lay.video = {lay.x + (w - video_w) / 2, lay.y + video_rel, video_w, video_h}
		lay.confirm_title_y = lay.y + controls_rel
		lay.confirm_text_y = lay.y + controls_rel + ct_h + 4
		overwrite_w := clips_editor_button_w(k, "OVERWRITE")
		back_w := clips_editor_button_w(k, "KEEP EDITING")
		lay.overwrite = {lay.inner_x + inner_w - overwrite_w, lay.y + btn_rel, overwrite_w, CLIP_EDITOR_BTN_H}
		lay.back = {lay.overwrite.x - 8 - back_w, lay.y + btn_rel, back_w, CLIP_EDITOR_BTN_H}
		return
	}

	note, warn := clips_editor_note(e)
	note_h := site_text_height(k, ui.TINY, note, inner_w)
	bar_rel := controls_rel + CLIP_EDITOR_SMALL_H + 4
	note_rel := bar_rel + CLIP_EDITOR_BAR_H + 6
	btn_rel := note_rel + note_h + 10
	lay.h = btn_rel + CLIP_EDITOR_BTN_H + 14
	lay.y = max((ui.VIEW_HEIGHT - lay.h) / 2, 8)
	lay.x = (u.width - w) / 2
	lay.w = w
	lay.inner_x = lay.x + CLIP_EDITOR_PAD
	lay.inner_w = inner_w
	lay.heading_y = lay.y + heading_rel
	lay.title_y = lay.y + title_rel
	lay.meta_y = lay.y + meta_rel
	lay.video = {lay.x + (w - video_w) / 2, lay.y + video_rel, video_w, video_h}
	lay.info_y = lay.y + controls_rel + CLIP_EDITOR_SMALL_H / 2
	clear_w := clips_editor_button_w(k, "CLEAR") - 8
	all_w := clips_editor_button_w(k, "ALL") - 8
	lay.clear = {lay.inner_x + inner_w - clear_w, lay.y + controls_rel, clear_w, CLIP_EDITOR_SMALL_H}
	lay.all = {lay.clear.x - 6 - all_w, lay.y + controls_rel, all_w, CLIP_EDITOR_SMALL_H}
	lay.bar = {lay.inner_x, lay.y + bar_rel, inner_w, CLIP_EDITOR_BAR_H}
	lay.note_y = lay.y + note_rel
	lay.note = note
	lay.note_warn = warn
	save_w := clips_editor_button_w(k, "SAVE")
	cancel_w := clips_editor_button_w(k, "CANCEL")
	lay.save = {lay.inner_x + inner_w - save_w, lay.y + btn_rel, save_w, CLIP_EDITOR_BTN_H}
	lay.cancel = {lay.save.x - 8 - cancel_w, lay.y + btn_rel, cancel_w, CLIP_EDITOR_BTN_H}
	return
}

@(private = "file")
clips_editor_button :: proc(k: ^ui.Kit, rect: rl.Rectangle, caption: string, primary, disabled: bool) {
	if rect.width <= 0 || rect.height <= 0 do return
	hot := k.ui != nil && !disabled && ui.inside(k.ui.mouse, rect.x, rect.y, rect.width, rect.height)
	ui.button_ground(k, rect.x, rect.y, rect.width, rect.height, primary, disabled, hot)
	tw := ui.width_of(k.ui, ui.BUTTON, caption)
	ui.text_mid(k, ui.BUTTON, caption, rect.x + (rect.width - tw) / 2, rect.y + rect.height / 2, ui.MUTED if disabled else ui.TEXT)
}

@(private = "file")
clips_editor_draw_bar :: proc(k: ^ui.Kit, e: ^Clip_Editor, bar: rl.Rectangle) {
	u := k.ui
	ui.rrect(u, bar.x, bar.y, bar.width, bar.height, 6, ui.LINE)
	ui.rrect(u, bar.x + 1, bar.y + 1, bar.width - 2, bar.height - 2, 5, ui.WELL)
	// a tick each second (or each 5/10 s on long clips)
	if e.duration > 0 {
		step := 1
		if e.duration > 60 do step = 10
		else if e.duration > 20 do step = 5
		for sec := step; f64(sec) < e.duration; sec += step {
			x := bar.x + f32(sec) / f32(e.duration) * bar.width
			ui.rect(u, x, bar.y + bar.height - 7, x + 1, bar.y + bar.height - 3, ui.with_alpha(ui.TEXT, 50))
		}
	}
	for r, i in e.ranges {
		x0 := clips_editor_x_at(e, bar, r.start)
		x1 := clips_editor_x_at(e, bar, r.end)
		if x1 - x0 < 2 do x1 = x0 + 2
		col := ui.with_alpha(ui.ACCENT, 255 if i == e.hovered else 215)
		ui.rrect(u, x0, bar.y + 3, x1 - x0, bar.height - 6, 4, col)
		ui.rrect(u, x0, bar.y + 1, 2, bar.height - 2, 1, ui.TEXT)
		ui.rrect(u, x1 - 2, bar.y + 1, 2, bar.height - 2, 1, ui.TEXT)
	}
}

// Opens the editor on a local clip with a video. The clip is selected on the page too.
clips_editor_open :: proc(menu: ^Menu, c: ^Clips_Page, name: string) {
	k := &menu.kit
	e := &c.editor
	index := clips_local_find(c, name)
	if index < 0 do return
	lc := &c.local[index]
	if !lc.has_video {
		clips_set_error(c, "That clip has no video to edit.")
		return
	}
	data, err := os.read_entire_file(demo.avi_path(name), context.allocator)
	if err != nil || len(data) == 0 {
		clips_set_error(c, "That clip's video couldn't be read for editing.")
		return
	}
	defer delete(data)
	info, parsed := clipvideo.parse_avi(data, context.temp_allocator)
	if !parsed {
		clips_set_error(c, "That clip's video couldn't be read for editing.")
		return
	}
	defer clipvideo.avi_info_destroy(&info, context.temp_allocator)

	// close anything else modal or playing before taking over
	clips_overlay_close(menu)
	clip_player_close_owner(.Editor)
	if e.ranges != nil do delete(e.ranges)
	e^ = {}
	e.open = true
	e.frame_count = info.frame_count
	e.fps = info.fps
	e.duration = info.duration
	e.width, e.height = info.width, info.height
	e.hovered = -1
	utils.short_string_set(&e.name, name)
	title := clips_default_title(&lc.listing)
	if c.selected_local == index && c.title != "" do title = c.title
	utils.short_string_set(&e.title, title)
	utils.short_string_set(&e.meta, fmt.tprintf("%s  ·  %s  ·  %dx%d  ·  %s",
		utils.short_string_text(&lc.listing.header.map_name), clip_clock_text(f32(e.duration)), e.width, e.height, name))
	append(&e.ranges, clipvideo.Frame_Range{0, e.frame_count})
	clips_select_local(k, c, index)
	c.play_request = {}
	if !clip_player_open(.Editor, name, true, false, false) {
		clips_editor_close(menu)
		clips_set_error(c, "That clip's video couldn't be opened for editing.")
	}
}

// Closes the editor, stopping its preview's audio and letting the selection go.
clips_editor_close :: proc(menu: ^Menu) {
	_ = menu
	e := &clips_page.editor
	clip_player_close_owner(.Editor)
	if e.ranges != nil do delete(e.ranges)
	e^ = {}
}

clips_editor_is_open :: proc() -> bool {
	return clips_page.editor.open
}

// Where the open editor's video draws, in view units, for menu_draw's last pass.
clips_editor_video_rect_now :: proc(k: ^ui.Kit) -> (rect: rl.Rectangle, ok: bool) {
	e := &clips_page.editor
	if !e.open do return
	lay := clips_editor_layout(k, e)
	return lay.video, true
}

@(private = "file")
clips_editor_finish_drag :: proc(e: ^Clip_Editor) {
	if e.drag == .Create && !e.drag_moved {
		clips_editor_remove_at(e, e.drag_index)
	} else if len(e.ranges) > 0 {
		norm := clipvideo.normalize_ranges(e.ranges[:], e.frame_count, context.temp_allocator)
		clear(&e.ranges)
		if len(norm) > 0 do append(&e.ranges, ..norm)
	}
	e.drag = .None
	e.drag_moved = false
	e.drag_index = -1
}

// The editor's input each frame: the confirm step, buttons, video pause/play, timeline
// drags and range removal. Everything else in the frame's input is swallowed.
clips_editor_update :: proc(menu: ^Menu, c: ^Clips_Page) {
	k := &menu.kit
	e := &c.editor
	if !e.open || k.ui == nil do return
	lay := clips_editor_layout(k, e)
	mouse := k.ui.mouse
	left_press := rl.IsMouseButtonPressed(.LEFT)
	left_held := rl.IsMouseButtonDown(.LEFT)
	left_release := rl.IsMouseButtonReleased(.LEFT)
	right_press := rl.IsMouseButtonPressed(.RIGHT)
	inside :: proc(mouse: rl.Vector2, r: rl.Rectangle) -> bool {
		return ui.inside(mouse, r.x, r.y, r.width, r.height)
	}

	if e.confirm {
		switch {
		case k.gathered.back || rl.IsKeyPressed(.ESCAPE):
			e.confirm = false
		case k.gathered.enter || (left_press && inside(mouse, lay.overwrite)):
			clips_editor_commit(menu, c)
		case left_press && inside(mouse, lay.back):
			e.confirm = false
		}
		clip_modal_consume(menu)
		return
	}

	if k.gathered.back || rl.IsKeyPressed(.ESCAPE) {
		clips_editor_close(menu)
		clip_modal_consume(menu)
		return
	}

	// The preview: a click on the video, or Enter, pauses/resumes it.
	if (left_press && inside(mouse, lay.video)) || k.gathered.enter do clip_player_toggle()

	if left_press {
		switch {
		case inside(mouse, lay.all):
			clear(&e.ranges)
			append(&e.ranges, clipvideo.Frame_Range{0, e.frame_count})
			e.error = {}
			e.hovered = -1
		case inside(mouse, lay.clear):
			clear(&e.ranges)
			e.error = {}
			e.hovered = -1
		case inside(mouse, lay.cancel):
			clips_editor_close(menu)
			clip_modal_consume(menu)
			return
		case inside(mouse, lay.save):
			if clips_editor_selected_frames(e) > 0 {
				e.confirm = true
				e.drag = .None
				e.drag_moved = false
				e.error = {}
			}
		}
	}

	// The timeline: hover, remove, then the drags.
	e.hovered = -1
	if !left_held && e.drag != .None do clips_editor_finish_drag(e)
	if inside(mouse, lay.bar) && e.drag == .None {
		index, _ := clips_editor_hit(e, lay.bar, mouse.x)
		e.hovered = index
	}
	if right_press && inside(mouse, lay.bar) && e.drag == .None {
		if index, region := clips_editor_hit(e, lay.bar, mouse.x); region != .None {
			clips_editor_remove_at(e, index)
		}
	}
	if k.gathered.erase && e.drag == .None && e.hovered >= 0 {
		clips_editor_remove_at(e, e.hovered)
	}

	if left_press && inside(mouse, lay.bar) && e.drag == .None {
		index, region := clips_editor_hit(e, lay.bar, mouse.x)
		frame := clips_editor_frame_at(e, lay.bar, mouse.x)
		switch region {
		case .Left:
			e.drag, e.drag_index, e.drag_moved = .Left, index, false
			e.drag_orig = e.ranges[index]
		case .Right:
			e.drag, e.drag_index, e.drag_moved = .Right, index, false
			e.drag_orig = e.ranges[index]
		case .Move:
			e.drag, e.drag_index, e.drag_anchor, e.drag_moved = .Move, index, frame, false
			e.drag_orig = e.ranges[index]
		case .Create, .None:
			if e.frame_count > 0 {
				anchor := clamp(frame, 0, e.frame_count - 1)
				append(&e.ranges, clipvideo.Frame_Range{anchor, min(anchor + 1, e.frame_count)})
				e.drag = .Create
				e.drag_index = len(e.ranges) - 1
				e.drag_anchor = anchor
				e.drag_moved = false
				e.error = {}
			}
		}
	}
	if e.drag != .None && left_held {
		frame := clips_editor_frame_at(e, lay.bar, mouse.x)
		r := &e.ranges[e.drag_index]
		switch e.drag {
		case .Create:
			a := min(e.drag_anchor, frame)
			b := max(e.drag_anchor, frame)
			if b <= a do b = min(a + 1, e.frame_count)
			r.start, r.end = a, b
			if frame != e.drag_anchor do e.drag_moved = true
		case .Left:
			r.start = clamp(frame, 0, r.end - 1)
			e.drag_moved = true
		case .Right:
			r.end = clamp(frame, r.start + 1, e.frame_count)
			e.drag_moved = true
		case .Move:
			length := e.drag_orig.end - e.drag_orig.start
			delta := frame - e.drag_anchor
			start := clamp(e.drag_orig.start + delta, 0, max(e.frame_count - length, 0))
			r.start, r.end = start, start + length
			if delta != 0 do e.drag_moved = true
		case .None:
		}
	} else if e.drag != .None && (left_release || !left_held) {
		clips_editor_finish_drag(e)
	}
	clip_modal_consume(menu)
}

@(private = "file")
clips_editor_try_read :: proc(path: string) -> (data: []u8, ok: bool) {
	if !utils.file_exists(path) do return nil, true
	read, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, false
	return read, true
}

// The cut media written over the clip's files. Every file is first written to a .tmp
// beside it, then renamed into place; on an error the temps are removed and the clip is
// left as it was. The .edit marker goes last, with the new video/audio.
@(private = "file")
clips_editor_write_media :: proc(name: string, result: clipvideo.Edit_Result) -> (why: string, ok: bool) {
	final: [4]string
	tmp: [4]string
	datas: [4][]u8
	count := 0
	add :: proc(final: ^[4]string, tmp: ^[4]string, datas: ^[4][]u8, count: ^int, path: string, data: []u8) {
		final[count^] = path
		tmp[count^] = fmt.tprintf("%s.edit-tmp", path)
		datas[count^] = data
		count^ += 1
	}
	add(&final, &tmp, &datas, &count, demo.avi_path(name), result.avi)
	if result.voice != nil do add(&final, &tmp, &datas, &count, demo.wav_path(name), result.voice)
	if result.game != nil do add(&final, &tmp, &datas, &count, demo.game_audio_path(name), result.game)
	// The marker carries the cut's rounded length, so the local list can show the edited
	// clip's length while the demo keeps the full original.
	marker := fmt.tprintf("%d\n", int(result.duration + 0.5))
	add(&final, &tmp, &datas, &count, demo.edit_path(name), transmute([]u8)marker)

	cleanup :: proc(tmp: ^[4]string, count: int) {
		for i in 0 ..< count do _ = os.remove(tmp[i])
	}
	for i in 0 ..< count {
		if err := os.write_entire_file(tmp[i], datas[i]); err != nil {
			cleanup(&tmp, count)
			return "The edited files couldn't be written. The clip was left unchanged.", false
		}
	}
	for i in 0 ..< count {
		if err := os.rename(tmp[i], final[i]); err != nil {
			cleanup(&tmp, count)
			return "The edited files couldn't replace the clip. The clip may be partly changed; check its playback.", false
		}
	}
	return "", true
}

// Saves the selection: cuts the AVI and WAVs, overwrites the local clip's video and audio
// and its .edit marker, reloads the list and closes the editor. The demo and any uploaded
// copy are not touched.
@(private = "file")
clips_editor_commit :: proc(menu: ^Menu, c: ^Clips_Page) {
	e := &c.editor
	segments := len(e.ranges)
	seconds := clips_editor_selected_seconds(e)
	name := strings.clone(utils.short_string_text(&e.name), context.temp_allocator)
	title := strings.clone(utils.short_string_text(&e.title), context.temp_allocator)
	e.confirm = false
	e.error = {}

	avi_data, aerr := os.read_entire_file(demo.avi_path(name), context.allocator)
	if aerr != nil || len(avi_data) == 0 {
		clips_editor_set_error(e, "The clip's video couldn't be read; it was left unchanged.")
		return
	}
	defer delete(avi_data)
	voice_data, voice_ok := clips_editor_try_read(demo.wav_path(name))
	if !voice_ok {
		clips_editor_set_error(e, "The clip's voice track couldn't be read; it was left unchanged.")
		return
	}
	defer {
		if voice_data != nil do delete(voice_data)
	}
	game_data, game_ok := clips_editor_try_read(demo.game_audio_path(name))
	if !game_ok {
		clips_editor_set_error(e, "The clip's game audio couldn't be read; it was left unchanged.")
		return
	}
	defer {
		if game_data != nil do delete(game_data)
	}

	result, edited := clipvideo.edit_clip_media(avi_data, voice_data, game_data, e.ranges[:], context.allocator)
	if !edited {
		clips_editor_set_error(e, "The clip couldn't be edited: its video or audio isn't a form the editor can cut, or nothing is selected.")
		return
	}
	defer {
		delete(result.avi, context.allocator)
		if result.voice != nil do delete(result.voice, context.allocator)
		if result.game != nil do delete(result.game, context.allocator)
	}
	if why, wrote := clips_editor_write_media(name, result); !wrote {
		clips_editor_set_error(e, why)
		return
	}
	// The cut media replace the AVI and tracks; the MP4 made from the old ones is stale.
	// It is encoded again from the edited files when the clip is uploaded or rendered.
	_ = os.remove(demo.mp4_path(name))
	clips_editor_close(menu)
	clips_local_reload(&menu.kit, c)
	plural := "" if segments == 1 else "s"
	clips_set_status(c, fmt.tprintf("Edited \"%s\": %d segment%s (%.2f s). The local video and audio were replaced; its web video is encoded again on upload. The demo and any uploaded copy are unchanged.", title, segments, plural, seconds), false)
}

// Draws the editor over the Clips page: the dimmed page, the panel, the video well (the
// preview itself is drawn last by menu_draw, through clip_modal_draw_video), the timeline
// and the buttons. Its input was taken in clips_editor_update.
clips_editor_draw :: proc(menu: ^Menu, u: ^ui.Ui) {
	c := &clips_page
	e := &c.editor
	if !e.open do return
	k := &menu.kit
	lay := clips_editor_layout(k, e)

	ui.rect(u, 0, 0, u.width, ui.VIEW_HEIGHT, {0, 0, 0, 178})
	ui.rrect(u, lay.x + 3, lay.y + 5, lay.w, lay.h, ui.RADIUS + 3, ui.SHADE)
	ui.box(u, lay.x, lay.y, lay.w, lay.h, ui.POPUP, ui.POPUP_EDGE)
	ui.rrect(u, lay.inner_x, lay.y, 34, 2, 1, ui.ACCENT)

	ui.text_at(k, ui.SECTION, "EDIT CLIP", lay.inner_x, lay.heading_y, ui.ACCENT)
	ui.text_fit(k, ui.BOLD, utils.short_string_text(&e.title), lay.inner_x, lay.title_y + ui.height_of(u, ui.BOLD) / 2, lay.inner_w, ui.TEXT)
	ui.text_fit(k, ui.TINY, utils.short_string_text(&e.meta), lay.inner_x, lay.meta_y + ui.height_of(u, ui.TINY) / 2, lay.inner_w, ui.MUTED)

	ui.box(u, lay.video.x, lay.video.y, lay.video.width, lay.video.height, ui.WELL, ui.LINE)
	if !clip_player_is_open() {
		clip_note_center(k, lay.video, "Video preview isn't available; you can still cut the clip.", ui.TINY, ui.MUTED)
	}

	if e.confirm {
		ui.text_at(k, ui.BOLD, "OVERWRITE THIS CLIP?", lay.inner_x, lay.confirm_title_y, ui.TEXT)
		site_draw_text(k, ui.TINY, clips_editor_confirm_text(e), lay.inner_x, lay.confirm_text_y, lay.inner_w, ui.MUTED)
		clips_editor_button(k, lay.overwrite, "OVERWRITE", true, false)
		clips_editor_button(k, lay.back, "KEEP EDITING", false, false)
		return
	}

	ui.text_mid(k, ui.TINY, clips_editor_selected_text(e), lay.inner_x, lay.info_y, ui.WARN if clips_editor_selected_frames(e) == 0 else ui.MUTED)
	clips_editor_button(k, lay.all, "ALL", false, false)
	clips_editor_button(k, lay.clear, "CLEAR", false, len(e.ranges) == 0)
	clips_editor_draw_bar(k, e, lay.bar)
	site_draw_text(k, ui.TINY, lay.note, lay.inner_x, lay.note_y, lay.inner_w, ui.WARN if lay.note_warn else ui.MUTED)
	clips_editor_button(k, lay.save, "SAVE", true, clips_editor_selected_frames(e) == 0)
	clips_editor_button(k, lay.cancel, "CANCEL", false, false)
}
