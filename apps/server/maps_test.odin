package server

import "core:testing"

import "../../core/game"
import "../../core/utils"

// The new Mint ships its own map art folder: the texture, its edge texture and the
// scenery images (including the rip-nico memorial). The server must offer them with the
// map so clients render them. The two new random-pool maps must load cleanly too.
@(test)
map_art_offers_mint_art_and_pool_maps_load :: proc(t: ^testing.T) {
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
	has_texture, has_edges, has_nico := false, false, false
	for art in sv.map_art {
		switch art.path {
		case "textures/mint.png":      has_texture = true
		case "textures/edges/mint.png": has_edges = true
		case "scenery-gfx/rip-nico.png": has_nico = true
		}
	}
	testing.expect(t, has_texture, "Mint offers its own map texture")
	testing.expect(t, has_edges, "Mint offers its own edge texture")
	testing.expect(t, has_nico, "Mint offers the Nico memorial scenery")

	for name in ([2]string{"ctf_Chispas", "ctf_redshep"}) {
		testing.expectf(t, game.game_start_round(g, name, seed = 7), "%s loads", name)
	}
}
