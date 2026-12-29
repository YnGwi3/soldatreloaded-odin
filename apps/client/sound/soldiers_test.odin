package sound

import "core:testing"

import sim "../../../core/game"

@(test)
spas_shell_loaded_once_per_ammo_change :: proc(t: ^testing.T) {
	was := sim.Weapon_State{weapon = .Spas12, ammo = 1}
	now := sim.Weapon_State{weapon = .Spas12, ammo = 2}
	testing.expect(t, spas_shell_loaded(was, now), "loading one shell plays once")
	testing.expect(t, !spas_shell_loaded(now, now), "the same ammo does not play again")

	other := sim.Weapon_State{weapon = .AK74, ammo = 2}
	testing.expect(t, !spas_shell_loaded(was, other), "another weapon does not use the SPAS sound")
	testing.expect(t, !spas_shell_loaded(other, now), "changing weapons does not count as a shell")

	resynced := sim.Weapon_State{weapon = .Spas12, ammo = 3}
	testing.expect(t, spas_shell_loaded(was, resynced), "an online resync plays the increase once")
}
