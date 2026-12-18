package client_test

import "core:strings"
import "core:testing"

import match "../../apps/client/match"
import net "../../core/network"
import online "../../apps/client/online"
import res "../../core/resources"
import utils "../../core/utils"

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

// Online SSF3 shows and sends the custom primary/secondary powers, never named
// characters; the kick uses the leg kick POA and the attacks use their own POA poses.
@(test)
ssf3_online_custom_powers_and_poa_poses :: proc(t: ^testing.T) {
	state: net.Msg_SSF3_State
	state.active = true
	state.phase = .Waiting
	state.champion = {slot = 1, fighter = .Ryu, name = utils.short_string(net.NAME_LEN, "P1"), primary_power = .Shoryuken, secondary_power = .Yoga_Flame}
	got_primary, got_secondary := online.ssf3_selected_powers(&state, true, 1)
	testing.expect_value(t, got_primary, net.SSF3_Primary_Power.Shoryuken)
	testing.expect_value(t, got_secondary, net.SSF3_Secondary_Power.Yoga_Flame)
	testing.expect(t, !strings.contains(online.ssf3_status(&state, false, nil), "Ryu"), "the status names no legacy character")
	testing.expect(t, strings.contains(online.ssf3_status(&state, false, nil), "Shoryuken"), "the status names the chosen powers")
	testing.expect_value(t, online.ssf3_primary_chip_label(.Hadouken), "Hadouken 9")
	testing.expect_value(t, online.ssf3_secondary_chip_label(.Hadouken), "Hadouken 10")

	frame: net.SSF3_Fighter_Frame
	frame.attack = .Kick
	_, _, legs, kick_override := match.ssf3_attack_pose(&frame)
	testing.expect_value(t, legs, res.Animation_Id.SSF3_Kick)
	testing.expect(t, kick_override, "the kick overrides the legs animation with the leg kick")
	// Light/heavy and the power bodies keep Soldat's old animations; only the kick differs.
	frame.attack = .Light
	body, _, _, _ := match.ssf3_attack_pose(&frame)
	testing.expect_value(t, body, res.Animation_Id.Punch)
	frame.attack = .Heavy
	body, _, _, _ = match.ssf3_attack_pose(&frame)
	testing.expect_value(t, body, res.Animation_Id.Melee)
	frame.attack = .Special
	frame.primary_power = .Shoryuken
	body, _, _, _ = match.ssf3_attack_pose(&frame)
	testing.expect_value(t, body, res.Animation_Id.Melee)
	frame.primary_power = .Electric_Thunder
	body, _, _, _ = match.ssf3_attack_pose(&frame)
	testing.expect_value(t, body, res.Animation_Id.Melee)
	frame.primary_power = .Yoga_Fire
	body, _, _, _ = match.ssf3_attack_pose(&frame)
	testing.expect_value(t, body, res.Animation_Id.Punch)
	frame.attack = .Secondary
	frame.secondary_power = .Hadouken
	body, _, _, _ = match.ssf3_attack_pose(&frame)
	testing.expect_value(t, body, res.Animation_Id.Punch)
}
