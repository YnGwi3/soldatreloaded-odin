package hud

import "core:fmt"
import "core:math"

import rl "vendor:raylib"

import "../ui"

// A run's course, marked in the world: every point is a translucent circle of the
// course's touch radius, with a ring and its name. The point ahead of me is bright
// green (the finish gold); points already passed and the rest of the course are dimmer.

draw_run_markers :: proc(u: ^ui.Ui, data: ^Hud_Data) {
	if !data.run || len(data.run_route) == 0 do return
	zoom := data.zoom if data.zoom > 0 else 1
	radius := max(data.run_radius, 1) * zoom
	last := len(data.run_route) - 1
	for point, i in data.run_route {
		at := in_view(data, point)
		if at.x + radius < 0 || at.x - radius > u.width || at.y + radius < 0 || at.y - radius > ui.VIEW_HEIGHT {
			continue
		}
		next := data.run_running && i == data.run_next
		passed := data.run_running && i < data.run_next
		finish := i == last
		start := i == 0
		fill := rl.Color{190, 190, 190, 10}
		edge := rl.Color{190, 190, 190, 70}
		ink := rl.Color{210, 210, 210, 160}
		switch {
		case passed:
			fill = {120, 120, 120, 6}
			edge = {150, 150, 150, 45}
			ink = {160, 160, 160, 95}
		case next && finish:
			fill = {255, 200, 60, 45}
			edge = {255, 215, 0, 230}
			ink = {255, 225, 80, 255}
		case next:
			fill = {80, 255, 120, 45}
			edge = {80, 255, 120, 230}
			ink = {120, 255, 150, 255}
		case finish:
			fill = {255, 200, 60, 18}
			edge = {255, 215, 0, 120}
			ink = {255, 215, 0, 185}
		case start:
			fill = {100, 180, 255, 16}
			edge = {100, 180, 255, 110}
			ink = {150, 205, 255, 175}
		}
		ui.circle(u, at.x, at.y, radius, fill)
		SEGMENTS :: 28
		for s in 0 ..< SEGMENTS {
			a0 := 2 * math.PI * f32(s) / SEGMENTS
			a1 := 2 * math.PI * f32(s + 1) / SEGMENTS
			p0 := [2]f32{at.x + radius * math.cos(a0), at.y + radius * math.sin(a0)}
			p1 := [2]f32{at.x + radius * math.cos(a1), at.y + radius * math.sin(a1)}
			ui.line(u, p0, p1, 1.5, edge)
		}
		// A small centre tick helps aim exactly at the point.
		ui.rect(u, at.x - 2, at.y - 0.75, at.x + 2, at.y + 0.75, edge)
		ui.rect(u, at.x - 0.75, at.y - 2, at.x + 0.75, at.y + 2, edge)

		label := "START" if start else "FINISH" if finish else fmt.tprintf("CP %d", i)
		lw := text_width(u, label, SMALL_FONT)
		write(u, label, {at.x - lw / 2, at.y - radius - 18}, SMALL_FONT, ink)
	}
}
