package client_test

import "core:testing"

import "../../apps/client/menu"
import res "../../core/resources"

// The Gostek page's Secondary dropdown must include every secondary the game supports,
// including the shuriken, in the Weapon enum order weapon_select maps through.
@(test)
gostek_secondary_includes_shuriken :: proc(t: ^testing.T) {
	testing.expect_value(t, len(menu.SECONDARY_NAMES), 5)
	testing.expect_value(t, menu.SECONDARY_NAMES[4], "Shuriken")
	want := [5]res.Weapon{.USSOCOM, .Knife, .Chainsaw, .LAW, .Shuriken}
	for name, i in menu.SECONDARY_NAMES {
		testing.expectf(t, res.Weapon(int(res.Weapon.USSOCOM) + i) == want[i], "%s is at index %d", name, i)
		testing.expectf(t, name != "", "index %d has a label", i)
	}
}
