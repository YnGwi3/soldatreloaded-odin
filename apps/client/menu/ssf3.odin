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
	line_row(k, "Real Soldat movement at 1:1 speed: WASD, jump, crouch, prone, jets at 0.75% of the map's fuel (effectively none), and the glide roll. Soldier gravity is stock Soldat 1:1 (no compensation). The maps (geometry, scenery and spawns) are scaled to 2/3× (1.5× smaller) while gosteks, bullets and loose weapons keep native Soldat size; the auto-zoom still follows all fighters. Online, every fighter is drawn in their own selected gostek, with no team colours or classic-soldier override.", ui.MUTED)
	line_row(k, "Every fighter has 3 stocks. The fight starts with everyone dropping in under a parachute while some weapons already lie on the floor. A death waits 5 seconds, then respawns you near the living fighters under a parachute with a 5-second shield; lose all three and you are out. A round is 1:30 — points decide the winner: +2 a kill, +1 for the most damage on a player who selfkills, -1 for a selfkill. Ties go to kills, then stocks, then less damage taken.", ui.MUTED)
	line_row(k, "Soldat ragdoll deaths: bodies fall and tumble with Soldat's gore, and stay on the stage until the fighter respawns. Every hit, anywhere on the body, throws blood; head/limb kills sever, blasts gib.", ui.MUTED)
	line_row(k, "Soldat sounds: gunfire, hits, deaths, explosions, wall knocks, pickups, spawns, jet loops, a managed chainsaw loop and the Jedi/Sith lightsaber ignition, hum, swing and hit. Footsteps, jumps and landings play at 5% volume.", ui.MUTED)
	line_row(k, "A weapon falls about every 5.7s (1.75× the old rate): USSOCOM (12 bullets, no reload), Desert Eagles (3 trigger pulls, a pair of 4.9% bullets each, no reload), AK-74 (10 bullets, no reload), Ruger 77 (2 bullets, no reload), Barrett (uncharged — R loads its one shot, vanishes after it), LAW (uncharged — R loads it, fire crouched or prone), M79 (uncharged — R loads its one grenade, vanishes after the shot), Spas-12 (3 shells, no reload, vanishes after its last shot), Chainsaw (50 charges, no recharge), Knife, Shuriken, and the Jedi/Sith Lightsaber (knife damage, triple melee reach, its blade and hitbox follow your aim, with a one-second cooldown between damaging hits, and its own lightsaber hit sound; F drops it harmlessly like a gun, never as a damaging thrown blade). Loose guns tumble with physics under 1.2× gravity and show their rotation; they vanish after 10s on the ground, knives stay.", ui.MUTED)
	line_row(k, "A kit falls every 30s: Berserk (4× damage, 7s; the gostek pours blood) and Predator (invisible to enemies, 14s). They use Soldat's Berserk and Predator kit sprites.", ui.MUTED)
	line_row(k, "Hit locations are 1.5× head, 1× torso, 0.5× legs/feet; knife and thrown-knife headshots are 3×. Punch takes 7% of a life, knife and Lightsaber 10%, chainsaw 2.7% a hit; USSOCOM is 1/25 of normal, AK-74 2/25, Spas-12 keeps its one-fifth pellet scale; Desert Eagles 4.9% per bullet, Ruger 25%, Barrett 50%. M79 blasts hit for a flat 100% of a life; LAW blasts hit for a flat 50%, capped there. Two quick kills show DOUBLE KILL, three TRIPLE KILL, four or more MULTI KILL.", ui.MUTED)
	line_row(k, "Shield (Block): 0.5 seconds blocking all attack damage, 2 seconds cooldown; its ring is drawn at 0.25× its previous size. Deadly map floors still kill. Unlike Soldat, USSOCOM, Desert Eagles, AK-74, Ruger, Spas-12 and Chainsaw never reload; M79, LAW and Barrett load one round with R; there are no starting guns or grenades, and these stock/parachute/shield rules.", ui.MUTED)
	line_row(k, "The round timer sits at the top. Above each name: points, weapon and charges; below: stocks (x3) and remaining life percentage. Predator hides only the body — the profile and auto-zoom still include it. Movement is smoothly rendered at any frame rate.", ui.MUTED)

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
