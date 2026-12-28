package server

import "core:testing"

import "../../core/game"
import "../../core/utils"

// Mint is the original map again: it draws with the classic mod's textures and scenery
// and has no map art folder of its own, so the server offers no memorial or custom art
// for it. The two new random-pool maps must load cleanly too.
@(test)
map_art_offers_no_mint_memorial_and_pool_maps_load :: proc(t: ^testing.T) {
	gather_test_enter_assets()
	g := new(game.Game)
	defer free(g)
	testing.expect(t, game.game_init(g, game.DEFAULT_GAME_SETTINGS, authority = true))
	defer game.game_destroy(g)

	testing.expect(t, game.game_start_round(g, "ctf_Mint", seed = 7), "ctf_Mint loads")
	sv := new(Server)
	defer free(sv)
	sv.game = g
	sv.options.data_dir = "data"
	utils.short_string_set(&sv.map_name, "ctf_Mint")
	map_identify(sv)
	defer map_art_clear(sv)
	testing.expect_value(t, len(sv.map_art), 0)
	for art in sv.map_art {
		testing.expect(t, art.path != "scenery-gfx/rip-nico.png", "Mint no longer offers the Nico memorial scenery")
	}

	for name in ([2]string{"ctf_Chispas", "ctf_redshep"}) {
		testing.expectf(t, game.game_start_round(g, name, seed = 7), "%s loads", name)
	}
}
