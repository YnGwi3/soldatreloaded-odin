package client_test

import "core:testing"

import match "../../apps/client/match"
import net "../../core/network"
import online "../../apps/client/online"

// The offline training character mixes a primary special and a secondary power. Throw /
// projectile powers use the ranged damage ratio, melee powers the full ratio; the kick is
// its own low foot hit.
@(test)
ssf3_custom_training_powers_show_mixed_damage :: proc(t: ^testing.T) {
	hadouken := online.ssf3_primary_power_info(.Hadouken)
	shoryuken := online.ssf3_primary_power_info(.Shoryuken)
	testing.expect_value(t, hadouken.kind, online.SSF3_Power_Kind.Throw)
	testing.expect_value(t, shoryuken.kind, online.SSF3_Power_Kind.Melee)
	testing.expect(t, hadouken.damage < hadouken.base_damage, "the throw ratio lowers Hadouken")
	testing.expect_value(t, shoryuken.damage, shoryuken.base_damage)

	mixed_special := match.ssf3_off_attack_def(.Ryu, .Shoryuken, .Hadouken, .Special)
	testing.expect(t, mixed_special.range > 0 && !mixed_special.projectile, "Shoryuken is now the primary special")
	testing.expect_value(t, mixed_special.damage, shoryuken.damage)
	mixed_power := match.ssf3_off_attack_def(.Ryu, .Shoryuken, .Hadouken, .Secondary)
	testing.expect(t, mixed_power.projectile, "Hadouken is now the secondary power")
	testing.expect_value(t, mixed_power.damage, online.ssf3_secondary_power_info(.Hadouken).damage)

	kick := match.ssf3_off_attack_def(.Ryu, .Hadouken, .Shoryuken, net.SSF3_Attack.Kick)
	testing.expect_value(t, kick.damage, match.ssf3_off_kick_damage(.Ryu))
	testing.expect(t, kick.hit_height < 100.0, "the kick is low, below body height")
}
