package client_test

import "core:testing"

import draw "../../apps/client/draw"
import res "../../core/resources"

// The Super Soldat Mates explosion cue makes the normal Soldat blast sparks: the
// M79/LAW explosion animation, smoke, dirt and flying sparks, not just the sound.
@(test)
ssf3_explosion_cue_makes_soldat_explosion_sparks :: proc(t: ^testing.T) {
	sparks: draw.Sparks
	draw.sparks_init(&sparks)
	draw.sparks_explosion(&sparks, {10, 20}, res.Weapon.M79)
	blast, smoke, dirt, fire := 0, 0, 0, 0
	for spark in sparks.pool {
		#partial switch spark.kind {
		case .M79_Explosion: blast += 1
		case .Explosion_Smoke, .Big_Smoke: smoke += 1
		case .Dirt, .Small_Dirt: dirt += 1
		case .Fire_Spark, .Blast_Flame: fire += 1
		}
	}
	testing.expect(t, blast == 1, "the explosion animation is spawned once")
	testing.expect(t, smoke >= 2, "the blast raises smoke")
	testing.expect(t, dirt > 0, "the blast throws dirt")
	testing.expect(t, fire > 0, "the blast throws fire sparks")
}
