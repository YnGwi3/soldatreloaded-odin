package menu

import "core:fmt"

import rl "vendor:raylib"

import net "../../../core/network"
import "../online"
import "../ui"

// Offline SSF3 training: choose a fighter and start the local practice screen against
// the idle Training Dummy. No server, account, gather queue or rating is involved; the
// match screen reuses the SSF3 overlay, controls, gostek preview and sounds.
page_ssf3 :: proc(menu: ^Menu) {
	k := &menu.kit
	x, w := k.x, k.w
	names: [net.SSF3_FIGHTER_COUNT]string
	for fighter in net.SSF3_Fighter do names[int(fighter)] = online.ssf3_fighter_name(fighter)
	current := int(online.ssf3_fighter_pick())
	if current < 0 || current >= net.SSF3_FIGHTER_COUNT do current = 0

	ui.section(k, "FIGHTER")
	picked := ui.tabs(k, names[:], current)
	if picked != current do online.ssf3_fighter_set(net.SSF3_Fighter(picked))
	info := online.ssf3_fighter_info(net.SSF3_Fighter(picked))

	line_row :: proc(k: ^ui.Kit, text: string, color: rl.Color) {
		r := ui.row(k, 20, false)
		if r.shown do ui.text_fit(k, ui.BODY, text, r.x + 2, r.y + r.h / 2, r.w - 4, color)
	}
	ui.gap(k, 8)
	ui.section(k, "MOVES")
	line_row(k, fmt.tprintf("Special: %s - %s", info.special, info.hint), ui.TEXT)
	line_row(k, fmt.tprintf("Power: %s - Secondary (3s cooldown)", info.secondary), ui.MUTED)
	line_row(k, "Movement and jet/backflip: the usual SSF3 keys.", ui.MUTED)
	line_row(k, "Controls: Settings > Keybinds > SSF3. Practice keeps the full clock and resets on KO.", ui.MUTED)
	ui.gap(k, 10)
	ui.text_wrap(k, ui.TINY, "Offline training runs on this machine alone. It never joins the public gather or clan queue, and nothing here is rated.", x + 2, k.y, w - 4, ui.MUTED)

	pressed, bx := big_button(menu, x + w, "PLAY", true, false)
	if pressed do menu.request = Play_Ssf3{}
	footer_text(menu, x, bx - x - 12, "Training Dummy · no queue · no rating.", ui.MUTED)
}
