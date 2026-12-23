package client_test

import "core:testing"

import "../../apps/client/input"
import "../../core/game"
import res "../../core/resources"

// The client's own glide-roll toggle: off (the default), an airborne Crouch + direction
// + Jet is sent without the crouch so the server never starts the move and the jets work;
// on, the combo is sent as held. On the ground, and with the move on, nothing is stripped.
@(test)
glide_roll_client_toggle :: proc(t: ^testing.T) {
	testing.expect_value(t, res.DEFAULT_CLIENT_CONFIG.controls.glide_roll, false)
	keys: input.Input
	keys.held = {.Crouch, .Jet, .Right}

	off := input.input_take_command(&keys, 1, {}, glide_roll = false, airborne = true)
	testing.expect(t, .Jet in off.buttons && .Right in off.buttons, "the jet and direction are still sent")
	testing.expect(t, .Crouch not_in off.buttons, "with the glide roll off, the airborne combo doesn't carry the crouch")

	keys.held = {.Crouch, .Jet, .Right}
	on := input.input_take_command(&keys, 2, {}, glide_roll = true, airborne = true)
	testing.expect(t, game.Buttons{.Crouch, .Jet, .Right} <= on.buttons, "with it on, the combo is sent as held")

	keys.held = {.Crouch, .Jet, .Right}
	ground := input.input_take_command(&keys, 3, {}, glide_roll = false, airborne = false)
	testing.expect(t, game.Buttons{.Crouch, .Jet, .Right} <= ground.buttons, "on the ground the keys are untouched")

	keys.held = {.Crouch, .Jet}
	no_dir := input.input_take_command(&keys, 4, {}, glide_roll = false, airborne = true)
	testing.expect(t, game.Buttons{.Crouch, .Jet} <= no_dir.buttons, "without a direction there is no glide to suppress")
}
