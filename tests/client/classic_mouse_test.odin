package client_test

// The classic mouse (controls.classic_mouse): the cursor's motion is applied once a
// tick, as Soldat 1.7.1's is, and drawn between the last two ticks, so a steady hand
// moves it a constant distance each frame; without it, the live cursor moves each frame
// and is then eased toward by alpha, so its speed pulses through the tick.

import "core:testing"

import "../../apps/client/input"

// Four frames to a tick, the mouse moving 15 units a frame (60 a tick): the cursor
// drawn each frame, with alpha 1/4, 1/2 and 3/4 then the new tick's alpha 0.
@(private = "file")
tick_frames :: proc(state: ^input.Input, classic: bool, cycles: int) -> [dynamic][2]f32 {
	drawn := make([dynamic][2]f32)
	input.input_tick_begin(state, classic)
	for _ in 0 ..< cycles {
		for frame in 0 ..< 4 {
			input.input_mouse_motion(state, {15, 0})
			if frame == 3 {
				input.input_tick_begin(state, classic)
				append(&drawn, input.input_cursor_between(state, 0, classic))
			} else {
				append(&drawn, input.input_cursor_between(state, f32(frame + 1) / 4, classic))
			}
		}
	}
	return drawn
}

@(test)
classic_mouse_constant_speed :: proc(t: ^testing.T) {
	view := [2]f32{640, 480}
	state: input.Input
	input.input_start(&state, view)
	drawn := tick_frames(&state, true, 3)
	defer delete(drawn)

	// the second and third ticks are the steady state: 15 units a frame, every frame
	expected := [?]f32{15, 30, 45, 60, 75, 90, 105, 120}
	for want, i in expected {
		at := drawn[4 + i]
		testing.expectf(t, at.x == 320 + want && at.y == 240, "classic frame %d is %.2f from the start, not %.2f", i, want, at.x - 320)
	}
}

@(test)
nonclassic_mouse_pulses_speed :: proc(t: ^testing.T) {
	view := [2]f32{640, 480}
	state: input.Input
	input.input_start(&state, view)
	drawn := tick_frames(&state, false, 2)
	defer delete(drawn)

	// the same steady hand: the frame steps through a tick are the original code's
	steps := [?]f32{3.75, 11.25, 18.75, 26.25}
	previous := drawn[3].x - 320
	for want, i in steps {
		now := drawn[4 + i].x - 320
		testing.expectf(t, now - previous == want, "non-classic step %d is %.2f, not %.2f", i, now - previous, want)
		previous = now
	}
}

@(test)
classic_mouse_live_pointer_and_aim :: proc(t: ^testing.T) {
	view := [2]f32{640, 480}
	state: input.Input
	input.input_start(&state, view)
	input.input_tick_begin(&state, true)

	// the live pointer (for menus and HUD panels) moves every frame
	for frame in 0 ..< 4 {
		input.input_mouse_motion(&state, {15, 0})
		testing.expect_value(t, state.cursor.x, 320 + 15 * f32(frame + 1))
		testing.expect_value(t, state.aim.x, f32(320))
	}
	// the tick takes the motion and keeps it inside the view
	input.input_tick_begin(&state, true)
	testing.expect_value(t, state.prev.x, f32(320))
	testing.expect_value(t, state.aim.x, f32(380))

	input.input_mouse_motion(&state, {1000, 0})
	testing.expect_value(t, state.cursor.x, f32(640))
	input.input_tick_begin(&state, true)
	testing.expect_value(t, state.aim.x, f32(640))
}
