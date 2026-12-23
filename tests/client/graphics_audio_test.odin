package client_test

import "core:strings"
import "core:testing"

import draw "../../apps/client/draw"
import sound "../../apps/client/sound"
import sim "../../core/game"
import res "../../core/resources"

// Hiding a hairstyle on other players: a built-in cut is named as POA_HAIR_NAMES names
// it, a custom POA hair by its JSON file stem; matched without regard to case, drawn as
// the bald cut with no custom POA hair, and never on the player's own soldier.
@(test)
hidden_hair_is_drawn_bald :: proc(t: ^testing.T) {
	h: draw.Poa_Hair
	h.custom = make([]draw.Poa_Hair_Entry, 2)
	defer delete(h.custom)
	h.custom[0] = {name = "metal hair"}
	h.custom[1] = {name = "clown"}

	// a built-in cut hidden by its canonical name, whatever its case
	punk := sim.Look{hair_style = .Punk}
	bald := draw.poa_hair_effective(&h, punk, []string{"Punk"})
	testing.expect_value(t, bald.hair_style, res.Hair_Style.Baldcut)
	testing.expect_value(t, bald.hair_custom, u8(0))
	testing.expectf(t, draw.poa_hair_hidden(&h, punk, []string{"punk"}), "punk is hidden")
	// my own soldier keeps what I picked
	testing.expect_value(t, draw.poa_hair_effective(&h, punk, []string{"punk"}, own = true).hair_style, res.Hair_Style.Punk)
	// a cut I didn't hide is as it was
	afro := sim.Look{hair_style = .Afro}
	testing.expect_value(t, draw.poa_hair_effective(&h, afro, []string{"punk"}).hair_style, res.Hair_Style.Afro)

	// a custom POA hair hidden by its file stem (as the Gostek page lists it)
	custom := sim.Look{hair_style = .Army, hair_custom = 1}
	hidden := draw.poa_hair_effective(&h, custom, []string{"metal hair"})
	testing.expect_value(t, hidden.hair_style, res.Hair_Style.Baldcut)
	testing.expect_value(t, hidden.hair_custom, u8(0))
	testing.expect_value(t, draw.poa_hair_effective(&h, custom, []string{"METAL HAIR"}).hair_custom, u8(0))
	// another custom hair, not hidden, keeps its number and style
	kept := draw.poa_hair_effective(&h, custom, []string{"clown"})
	testing.expect_value(t, kept.hair_style, res.Hair_Style.Army)
	testing.expect_value(t, kept.hair_custom, u8(1))
	// a custom number past the loaded ones names the built-in cut it falls back to
	testing.expect_value(t, draw.poa_hair_name(&h, sim.Look{hair_style = .Emo, hair_custom = 9}), "emo")
}

// Custom POA hair names come from gostek-gfx/poa-hair, sorted by name without regard to
// case and de-duplicated, as poa_hair_load finds them.
@(test)
custom_poa_hair_names_found_sorted :: proc(t: ^testing.T) {
	names := draw.poa_hair_custom_names(context.temp_allocator)
	want := [?]string{"black power", "clown", "curly hair", "dreads", "gon", "long hair", "metal hair", "ponytail", "spiky"}
	testing.expect_value(t, len(names), len(want))
	for name, i in want {
		if i < len(names) do testing.expect_value(t, names[i], name)
	}
	seen := make(map[string]bool, context.temp_allocator)
	for name in names {
		folded := strings.to_lower(name, context.temp_allocator)
		testing.expectf(t, !seen[folded], "%q listed once", name)
		seen[folded] = true
	}
}

// The kill confirmation option reaches Sound, off by default; the shuriken contact and
// kill confirmation samples play through their own groups.
@(test)
kill_confirm_reaches_sound :: proc(t: ^testing.T) {
	config := res.DEFAULT_CLIENT_CONFIG
	testing.expect(t, !config.sound.kill_confirm, "off by default")
	config.sound.kill_confirm = true
	s: sound.Sound
	sound.sound_configure(&s, &config)
	testing.expect(t, s.kill_confirm, "sound_configure takes kill_confirm from the config")
	testing.expect_value(t, s.levels[.Kill_Confirm], f32(1))

	shuriken, shuriken_ok := sound.sound_group("sword-deflection.wav")
	confirm, confirm_ok := sound.sound_group("kill-confirm.wav")
	testing.expect(t, shuriken_ok && shuriken == .Shuriken, "sword-deflection.wav is shuriken contact, not a ricochet")
	testing.expect(t, confirm_ok && confirm == .Kill_Confirm, "kill-confirm.wav is the kill confirmation")
}
