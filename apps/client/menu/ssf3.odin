package menu

import "core:fmt"

import rl "vendor:raylib"

import "../ui"

// Offline Super Soldat Mates practice: on one of the six real fight maps, picked at random,
// against 1-3 simple AI bots. No server, account, gather queue or rating; the page also
// explains the rules and holds the key/mouse bindings used by the mini-game.

SSF3_Control :: struct {
	label, command: string,
}

@(private = "file", rodata)
SSF3_STANDARD_CONTROLS := [?]SSF3_Control {
	{"Move left", "+left"}, {"Move right", "+right"}, {"Jump", "+jump"}, {"Crouch", "+crouch"},
	{"Prone", "+prone"}, {"Jet", "+jet"}, {"Fire", "+fire"}, {"Switch weapon", "+change"},
	{"Reload / charge", "+reload"}, {"Throw / drop weapon", "+drop"},
}

@(private = "file", rodata)
SSF3_ALT_CONTROLS := [?]SSF3_Control {
	{"Fight left", "+ssf3_left"}, {"Fight right", "+ssf3_right"}, {"Fight jump", "+ssf3_jump"},
	{"Fight crouch / roll", "+ssf3_crouch"}, {"Fight jet", "+ssf3_jet"}, {"Fight prone / glide", "+ssf3_prone"},
	{"Fight shield", "+ssf3_block"}, {"Fight fire (alt)", "+ssf3_light"}, {"Fight fire (alt 2)", "+ssf3_secondary"},
	{"Fight throw / drop (alt)", "+ssf3_heavy"},
}

page_ssf3 :: proc(menu: ^Menu) {
	k := &menu.kit
	x, w := k.x, k.w
	line_row :: proc(k: ^ui.Kit, text: string, color: rl.Color) {
		r := ui.row(k, 20, false)
		if r.shown do ui.text_fit(k, ui.BODY, text, r.x + 2, r.y + r.h / 2, r.w - 4, color)
	}

	ui.section(k, "SUPER SOLDAT MATES · UP TO 6 FIGHTERS ONLINE")
	line_row(k, "A fast Smash-style stock free-for-all on six real Soldat maps, picked at random:", ui.TEXT)
	line_row(k, "Peach's Castle · Sector Z · Dream Land · Hyrule Castle · Planet Zebes · Saffron City.", ui.ACCENT)
	line_row(k, "Same movement as Soldat: WASD, jump, crouch, prone, jets at 25% of the map's fuel, and the glide roll — and the whole fight simulation runs 1.33× faster for more chaotic fights. Gosteks, bullets, loose weapons and their collision reach are drawn/checked 2× larger; hitboxes scale with them.", ui.MUTED)
	line_row(k, "Every fighter has 3 stocks. A death costs a stock and waits 5 seconds, then respawns you near the living fighters under a parachute with a 5-second shield; lose all three and you are out. A round is 1:30 — at the bell, more stocks wins, then less damage taken.", ui.MUTED)
	line_row(k, "Soldat ragdoll deaths: bodies fall and tumble with Soldat's gore, and stay on the stage until the fighter respawns. Head/limb kills sever, blasts gib.", ui.MUTED)
	line_row(k, "Soldat sounds: gunfire, hits, deaths, explosions, wall knocks, pickups, spawns, jet loops, a managed chainsaw loop and the Jedi/Sith lightsaber ignition, hum, swing and hit. Footsteps, jumps and landings play at 5% volume.", ui.MUTED)
	line_row(k, "A secondary weapon falls every 10s: USSOCOM (6 bullets, no reload), LAW (uncharged — R loads it, fire crouched or prone), M79 (uncharged — R loads its one grenade, vanishes after the shot), Spas-12 (3 shells, no reload, vanishes after its last shot), Chainsaw (50 charges, no recharge), Knife, Shuriken, and the Jedi/Sith Lightsaber (knife damage, triple melee reach, its blade and hitbox follow your aim, with a one-second cooldown between damaging hits, and its own lightsaber hit sound; F drops it harmlessly like a gun, never as a damaging thrown blade). Weapons vanish after 10s on the ground; knives stay.", ui.MUTED)
	line_row(k, "A kit falls every 30s: Berserk (4× damage, 7s; the gostek pours blood) and Predator (invisible to enemies, 14s). They use Soldat's Berserk and Predator kit sprites.", ui.MUTED)
	line_row(k, "Damage is one fifth: punch 7% of a life, knife and Lightsaber 10%, chainsaw 1.8% per hit, USSOCOM 1/25 of normal, Spas-12 at the same one-fifth scale. M79 gets 30% more base damage and a 60% blast boost, LAW a 50% boost, both limited to half a life per hit; headshots 1.5×, torso 1×, legs and feet 0.5×. Two quick kills show DOUBLE KILL, three TRIPLE KILL, four or more MULTI KILL.", ui.MUTED)
	line_row(k, "Shield (Block): 0.5 seconds blocking all attack damage, 2 seconds cooldown; its ring is drawn 1.5× smaller. Deadly map floors still kill. Unlike Soldat there are no reloads for USSOCOM/Spas-12/Chainsaw, no primary weapons or grenades, and these stock/parachute/shield rules.", ui.MUTED)
	line_row(k, "Above each name: weapon and charges; below: stocks (x3) and remaining life percentage. Movement is smoothly rendered at any frame rate.", ui.MUTED)

	ui.gap(k, 8)
	ui.section(k, "CONTROLS · CLICK A KEY, THEN PRESS THE NEW KEY OR MOUSE BUTTON")
	for control, i in SSF3_STANDARD_CONTROLS {
		keys := keys_of(menu.config, control.command)
		if chip, key, changed := ui.key_row(k, control.label, 200 + i, keys); changed {
			set_key(menu, keys[chip], key, control.command)
		}
	}
	ui.gap(k, 4)
	ui.text_fit(k, ui.TINY, "The Super Soldat Mates alternate keys are separate from these Soldat bindings; either one works in Super Soldat Mates.", x + 2, k.y + 4, w - 4, ui.MUTED)
	k.y += 20
	for control, i in SSF3_ALT_CONTROLS {
		keys := ssf3_keys_of(menu.config, control.command)
		if chip, key, changed := ui.key_row(k, control.label, 100 + i, keys); changed {
			ssf3_set_key(menu, keys[chip], key, control.command)
		}
	}

	ui.gap(k, 8)
	ui.section(k, "PRACTICE · RANDOM MAP, NO QUEUE, NO RATING")
	line_row(k, "Choose 1, 2 or 3 simple bots. They chase, jump, jet, aim, shoot, shield and fight each other as well as you.", ui.MUTED)
	r := ui.row(k, 30, false)
	if r.shown {
		bw := f32(112)
		for n in 1 ..= 3 {
			caption := fmt.tprintf("%d BOT%s", n, "" if n == 1 else "S")
			if ui.button_at(k, r.x + f32(n - 1) * (bw + 8), r.y + 3, bw, 24, caption, menu.ssf3_bots == n, false) {
				menu.ssf3_bots = n
			}
		}
	}
	line_row(k, "Practice is continuous: stock losses respawn you, and each fighter starts a fresh three stocks after losing all of them.", ui.MUTED)

	pressed, bx := big_button(menu, x + w, "PRACTICE", true, false)
	if pressed do menu.request = Play_Ssf3{bots = menu.ssf3_bots}
	footer_text(menu, x, bx - x - 12, fmt.tprintf("Random map · %d bot%s · no queue · no rating.", menu.ssf3_bots, "" if menu.ssf3_bots == 1 else "s"), ui.MUTED)
}
