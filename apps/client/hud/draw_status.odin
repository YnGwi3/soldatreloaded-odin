package hud

import "core:fmt"
import "core:math"

import rl "vendor:raylib"

import "../draw"
import "../ui"

// What the HUD says of where I stand beyond the game: the frame rate and the line's
// numbers stacked in the top-right corner, each as the settings show it, with the demo
// being recorded blinking over them, and the clocks beside them; whom the camera follows
// while I watch; the round's time left, if it is shown; and the demo playing, how far
// through it is.

// Each as it is set to show; off a server the line's read 0.
Stat :: enum {
	FPS,
	Ping,
	Loss,
	Jitter,
}

Stats :: bit_set[Stat]

STATS_EDGE :: 4 // from the view's top and right
STATS_FONT :: SMALLEST_FONT
STATS_ROW :: 11

// The corner's lines, top down: REC while a demo is recorded, then each stat shown.
draw_readouts :: proc(u: ^ui.Ui, data: ^Hud_Data) {
	y: f32 = STATS_EDGE
	if data.recording {
		blink := u8(abs(math.sin(5.1 * data.seconds / 2)) * 255)
		readout(u, "REC", &y, {195, 0, 0, blink})
	}
	shown := data.stats
	if .FPS in shown do readout(u, fmt.tprintf("FPS: %d", data.fps), &y, data.stats_color)
	if .Ping in shown do readout(u, fmt.tprintf("Ping: %d ms", data.players[data.me].ping), &y, data.stats_color)
	if .Loss in shown do readout(u, fmt.tprintf("Loss: %d%%", data.loss), &y, data.stats_color)
	if .Jitter in shown do readout(u, fmt.tprintf("Jitter: %d ms", data.jitter), &y, data.stats_color)
}

// The clocks, with their settings: the round's time left (time_left_position) and the
// time of day (local_time), in a row along the top, left of the corner's lines, in the time's colour. The
// lines are made room for at their widest likely numbers, so the row stays put as they
// change.
draw_clocks :: proc(u: ^ui.Ui, data: ^Hud_Data) {
	if !data.clock_right && !data.local_time do return
	room: f32
	widest :: proc(u: ^ui.Ui, room: ^f32, likely, text: string) {
		room^ = max(room^, text_width(u, likely, STATS_FONT), text_width(u, text, STATS_FONT))
	}
	shown := data.stats
	if data.recording do widest(u, &room, "REC", "REC")
	if .FPS in shown do widest(u, &room, "FPS: 9999", fmt.tprintf("FPS: %d", data.fps))
	if .Ping in shown do widest(u, &room, "Ping: 999 ms", fmt.tprintf("Ping: %d ms", data.players[data.me].ping))
	if .Loss in shown do widest(u, &room, "Loss: 100%", fmt.tprintf("Loss: %d%%", data.loss))
	if .Jitter in shown do widest(u, &room, "Jitter: 999 ms", fmt.tprintf("Jitter: %d ms", data.jitter))
	if room > 0 do room += 12
	text := fmt.tprintf("Time %02d:%02d", data.time_left / 60, data.time_left % 60) if data.clock_right else ""
	if data.local_time do text = fmt.tprintf("%s   %s", text, data.time_of_day) if text != "" else data.time_of_day
	write(u, text, {u.width - STATS_EDGE - room - text_width(u, text, STATS_FONT), STATS_EDGE}, STATS_FONT, data.time_color)
}

// Where the corner's lines end, for what is drawn under them.
readouts_bottom :: proc(data: ^Hud_Data) -> f32 {
	return STATS_EDGE + f32(card(data.stats) + int(data.recording)) * STATS_ROW
}

@(private = "file")
readout :: proc(u: ^ui.Ui, text: string, y: ^f32, color: rl.Color) {
	write(u, text, {u.width - STATS_EDGE - text_width(u, text, STATS_FONT), y^}, STATS_FONT, color)
	y^ += STATS_ROW
}

// Watching: the free camera, or the player followed, redder while they are dead.
draw_watching :: proc(u: ^ui.Ui, data: ^Hud_Data) {
	text: string
	color := rl.Color{205, 205, 205, 255}
	if data.free_camera {
		text = "Free Camera"
	} else if followed, following := data.follow.?; following && followed != data.me {
		player := &data.players[followed]
		text = fmt.tprintf("Following %s", player.name)
		if player.dead do color = {205, 100, 100, 255}
	}
	if text == "" do return
	write(u, text, {(u.width - text_width(u, text, SMALL_FONT)) / 2, 430}, SMALL_FONT, color)
}

// The time left in the round, M:SS, in the middle at the top: under the respawn box, and
// under the minimap while it is shown. Paused, it stands; once the round is over it is
// gone, the scoreboard having the round's last word. The original shows the time only on
// the scoreboard (InterfaceGraphics.pas, "Time %.2d:%.2d"), whose colour it keeps unless
// the settings give it another.
draw_time_left :: proc(u: ^ui.Ui, data: ^Hud_Data, minimap: ^draw.Minimap) {
	if data.run do return
	if data.ended do return
	y: f32 = 26
	if data.minimap && minimap.image.texture.id != 0 do y = max(y, MINIMAP_AT.y + minimap.size.y + 3)
	text := fmt.tprintf("%d:%02d", data.time_left / 60, data.time_left % 60)
	write(u, text, {(u.width - text_width(u, text, MENU_FONT)) / 2, y}, MENU_FONT, data.time_color)
}

// The run race's own timer, at the top where the round clock would be: the mode and the
// running time, then the next checkpoint (or Finish), and for a moment above them the
// time of the run just finished.
@(private = "file")
run_clock_text :: proc(ticks: i32) -> string {
	ms := (max(ticks, 0) * 1000 + 30) / 60
	if ms >= 60_000 do return fmt.tprintf("%d:%02d.%03d", ms / 60_000, ms / 1000 % 60, ms % 1000)
	return fmt.tprintf("%d.%03d", ms / 1000, ms % 1000)
}

draw_run_status :: proc(u: ^ui.Ui, data: ^Hud_Data) {
	if !data.run do return
	label := "ROPE RUN" if data.mode == .Rope_Run else "RUN"
	timer_color := rl.Color{120, 255, 140, 255}
	ticks := i32(0)
	switch {
	case data.run_running:
		ticks = data.run_elapsed
	case data.run_has_last && data.run_last_age < 3 * 60:
		ticks = data.run_last_ticks
		timer_color = {255, 215, 0, 255}
	case:
		timer_color = {210, 210, 210, 255}
	}
	text := fmt.tprintf("%s  %s", label, run_clock_text(ticks))
	write(u, text, {(u.width - text_width(u, text, MENU_FONT)) / 2, 26}, MENU_FONT, timer_color)

	progress := "Ready at the start"
	if data.run_running {
		checkpoints := data.run_points - 2
		if data.run_next >= data.run_points - 1 {
			progress = "Finish ahead"
		} else if checkpoints > 0 {
			progress = fmt.tprintf("Checkpoint %d/%d", data.run_next, checkpoints)
		}
	}
	write(u, progress, {(u.width - text_width(u, progress, SMALL_FONT)) / 2, 46}, SMALL_FONT, {225, 225, 225, 255})
	if data.run_has_last && data.run_last_age < 3 * 60 && (!data.run_running || data.run_elapsed > 0) {
		last := fmt.tprintf("Last %s", run_clock_text(data.run_last_ticks))
		write(u, last, {(u.width - text_width(u, last, SMALL_FONT)) / 2, 62}, SMALL_FONT, {255, 215, 0, 255})
	}
}
