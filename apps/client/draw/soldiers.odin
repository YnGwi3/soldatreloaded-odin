package draw

import rlgl "vendor:raylib/rlgl"

import sim "../../../core/game"
import "../../../core/utils"

// The soldiers, living and dead, each its gostek where the frame shows it; with
// `original`, each but `me` as Soldat 1's, whatever its style (draw_gostek): the player
// still sees themselves in the style they picked. From the C client's render/render.c.

@(private = "package")
draw_soldiers :: proc(art: ^Art, game: ^sim.Game, frame: ^Frame, grenade_color: Maybe(utils.Rgba), original := false, me: sim.Soldier_Id = 0, no_team_colors := false) {
	standing := sim.round_standing(&game.round) // the round standing, no jets burn, though their buttons stay held
	visual_scale := art.gostek_scale if art.gostek_scale > 0 else 1
	for &soldier, id in game.world.soldiers {
		if !soldier.active || soldier.team == .Spectator do continue
		hair_player: ^Poa_Hair_Player
		if id < len(art.gostek.poa.players) do hair_player = &art.gostek.poa.players[id]
		// Super Soldat Mates: enlarge the gostek about its feet for drawing only (the map, camera,
		// collisions and physics stay at normal scale).
		scaled := visual_scale != 1
		if scaled {
			anchor := (frame.figures[id].points[0] + frame.figures[id].points[1]) / 2
			rlgl.PushMatrix()
			rlgl.Translatef(anchor.x, anchor.y, 0)
			rlgl.Scalef(visual_scale, visual_scale, 1)
			rlgl.Translatef(-anchor.x, -anchor.y, 0)
		}
		shirt := shirt_worn(&soldier)
		if no_team_colors do shirt = soldier.player.look.shirt
		draw_gostek(&art.gostek, &soldier, &frame.figures[id], shirt, grenade_color, standing, original && sim.Soldier_Id(id) != me, hair_player, frame.alpha, !no_team_colors)
		if scaled do rlgl.PopMatrix()
	}
}
