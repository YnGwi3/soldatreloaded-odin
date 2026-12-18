package menu

import "../ui"

// The keys: what each control does and the two keys that can do it, by what it is for, in
// two columns where there is room. A click on a key, or Enter on it, waits for the next
// key; a right-click, or Delete, lets it go. A demo's keys (demo_pause and the rest) are
// the config's alone: they are no menu's.
// Under them, the flag thrown the old way, by jump and crouch together, and how the
// radio sits with the weapons menu.

@(private = "file")
Control :: struct {
	label, command: string,
}

@(private = "file", rodata)
CONTROLS := [?]Control {
	{"Left", "+left"}, {"Right", "+right"}, {"Jump", "+jump"}, {"Crouch", "+crouch"},
	{"Prone", "+prone"}, {"Jet", "+jet"}, {"Fire", "+fire"}, {"Throw grenade", "+throw"},
	{"Reload", "+reload"}, {"Change weapon", "+change"}, {"Throw weapon", "+drop"}, {"Throw flag", "+flagthrow"},
	{"Chat", "chat"}, {"Team chat", "teamchat"}, {"Command", "cmd"},
	{"Radio", "+radio"}, {"Push to talk", "+voice"}, {"Emote wheel", "+emotes"},
	{"Weapons menu", "weaponsmenu"}, {"Team menu", "teammenu"}, {"Scoreboard", "fragsmenu"},
	{"Weapon stats", "statsmenu"}, {"Minimap", "toggle ui_minimap"},
	{"Fullscreen", "togglewindow"}, {"Minimize", "minimize"}, {"Screenshot", "screenshot"}, {"Record demo", "togglerecord"}, {"Save clip", "clip"},
	{"Vote yes", "say /yes"}, {"Vote no", "say /no"},
	{"Volume up", "volume +5"}, {"Volume down", "volume -5"},
	{"Sensitivity up", "sensitivity +5"}, {"Sensitivity down", "sensitivity -5"},
}

// The groups, as runs of CONTROLS, and the column each goes in.
@(private = "file")
Control_Group :: struct {
	title:        string,
	first, count: int,
	column:       int,
}

@(private = "file", rodata)
CONTROL_GROUPS := [?]Control_Group {
	{"MOVEMENT", 0, 6, 0},
	{"COMBAT", 6, 6, 0},
	{"TALK", 12, 6, 1},
	{"MENUS", 18, 5, 1},
	{"DISPLAY", 23, 5, 1},
	{"VOTES", 28, 2, 1},
	{"VOLUME & MOUSE", 30, 4, 0}, // 5% a press; last in one column, under COMBAT in two
}

// The SSF3 mini-game's own controls: its own section at the end of the page, with its own
// bind map (ssf3_binds), so WASD and the mouse buttons can move and attack in SSF3 while
// the game's controls above stay as they are. LMB light, RMB heavy, MMB secondary and M4
// block by default, J/K/U/L as the alternates.
@(private = "file", rodata)
SSF3_CONTROLS := [?]Control {
	{"Left", "+ssf3_left"},
	{"Right", "+ssf3_right"},
	{"Jump", "+ssf3_jump"},
	{"Crouch / roll", "+ssf3_crouch"},
	{"Jet (backflip / air trigger)", "+ssf3_jet"},
	{"Prone (toggle; jet while prone glides)", "+ssf3_prone"},
	{"Light (primary / special)", "+ssf3_light"},
	{"Heavy", "+ssf3_heavy"},
	{"Kick (feet)", "+ssf3_kick"},
	{"Block", "+ssf3_block"},
	{"Secondary power", "+ssf3_secondary"},
}

page_controls :: proc(menu: ^Menu) {
	k := &menu.kit
	x, w, top_y := k.x, k.w, k.y
	two := w >= 600 // below that a label and its two keys would be too narrow side by side
	col_w := (w - 20) / 2 if two else w
	ends := [2]f32{top_y, top_y}
	for group in CONTROL_GROUPS {
		column := group.column if two else 0
		k.x = x + f32(column) * (col_w + 20)
		k.w = col_w
		k.y = ends[column]
		ui.section(k, group.title)
		for i in group.first ..< group.first + group.count {
			control := CONTROLS[i]
			keys := keys_of(menu.config, control.command)
			if chip, key, changed := ui.key_row(k, control.label, i, keys); changed {
				set_key(menu, keys[chip], key, control.command)
			}
		}
		ui.gap(k, 6)
		ends[column] = k.y
	}
	k.x, k.w = x, w
	k.y = max(ends[0], ends[1])
	ui.gap(k, 6)
	ui.toggle(k, "Legacy flag throw (w+s to throw)", &menu.config.controls.legacy_flag_throw) // jump and crouch together throw the flag
	ui.toggle(k, "Prone once per press (hold doesn't get back up)", &menu.config.controls.prone_press)
	ui.toggle(k, "Prioritize weapons menu over radio", &menu.config.radio.weapons_first) // both open, the number keys pick a weapon
	ui.toggle(k, "Auto close radio when weapons menu opens", &menu.config.radio.close_on_weapons)

	// SSF3's own controls: the fighting mini-game's keys, apart from the game's above.
	ui.gap(k, 8)
	ui.section(k, "SSF3")
	for control, i in SSF3_CONTROLS {
		keys := ssf3_keys_of(menu.config, control.command)
		if chip, key, changed := ui.key_row(k, control.label, 100 + i, keys); changed {
			ssf3_set_key(menu, keys[chip], key, control.command)
		}
	}
	note := ui.row(k, 22, false)
	if note.shown {
		ui.text_fit(k, ui.TINY, "SSF3: the same Soldat movement, faster; the jet is the Soldat backflip/air trigger (no fuel, no flying); any key, mouse button or wheel can be bound.", note.x + 10, note.y + 11, note.w - 20, ui.MUTED)
	}
}
