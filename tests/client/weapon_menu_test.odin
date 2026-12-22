package client_test

import "core:testing"

import sa "core:container/small_array"

import "../../apps/client/hud"
import res "../../core/resources"

// The weapons menu is vertically centred at the left, with a Movement section of two
// selectable rows after the secondaries: Jets and Rope. Clicking them picks that gear;
// Rope is refused when the server has the rope off.
@(test)
weapons_menu_movement_section :: proc(t: ^testing.T) {
	menus := hud.Menus{open = {.Weapons}, width = 640, rope = true}
	box := hud.menu_box(&menus, .Weapons)
	testing.expect_value(t, box.y, f32(60))
	buttons := hud.menu_buttons(&menus, .Weapons)
	testing.expect_value(t, sa.len(buttons), 17)
	jets := sa.get(buttons, hud.MOVEMENT_JETS)
	rope := sa.get(buttons, hud.MOVEMENT_ROPE)
	testing.expect(t, jets.rect.y > box.y + box.height, "movement sits under the primary box")
	testing.expect(t, rope.rect.y > jets.rect.y, "Rope is the second Movement row")
	testing.expect(t, rope.rect.y + rope.rect.height <= box.y + hud.WEAPONS_MENU_H, "the menu fits its centred total height")

	menus.cursor = {jets.rect.x + jets.rect.width / 2, jets.rect.y + jets.rect.height / 2}
	action := hud.menus_click(&menus, false)
	#partial switch a in action {
	case hud.Pick_Gear:
		testing.expect_value(t, a.gear, res.Gear.Jets)
	case:
		testing.expect(t, false, "clicking Jets did not pick the jets")
	}
	menus.cursor = {rope.rect.x + rope.rect.width / 2, rope.rect.y + rope.rect.height / 2}
	action = hud.menus_click(&menus, false)
	#partial switch a in action {
	case hud.Pick_Gear:
		testing.expect_value(t, a.gear, res.Gear.Rope)
	case:
		testing.expect(t, false, "clicking Rope did not pick the rope")
	}
	menus.rope = false
	testing.expect(t, hud.menus_click(&menus, false) == nil, "Rope is not pickable when the server forbids it")
}
