package menu

import "core:fmt"

import rl "vendor:raylib"

import net "../../../core/network"
import "../online"
import "../ui"

// Offline SSF3 training: build a custom fighter from a primary special and a secondary
// power, with each choice's damage and the combined damage shown. No server, account,
// gather queue or rating is involved; the match screen reuses the SSF3 overlay, controls,
// gostek preview and sounds.
page_ssf3 :: proc(menu: ^Menu) {
	k := &menu.kit
	x, w := k.x, k.w
	line_row :: proc(k: ^ui.Kit, text: string, color: rl.Color) {
		r := ui.row(k, 20, false)
		if r.shown do ui.text_fit(k, ui.BODY, text, r.x + 2, r.y + r.h / 2, r.w - 4, color)
	}
	kind_text :: proc(kind: online.SSF3_Power_Kind) -> string {
		return "melee" if kind == .Melee else "throw"
	}

	primary_names: [4]string
	for power in net.SSF3_Primary_Power {
		info := online.ssf3_primary_power_info(power)
		primary_names[int(power)] = fmt.tprintf("%s %d", info.name, info.damage)
	}
	current_primary := int(online.ssf3_offline_primary_pick())
	ui.section(k, "PRIMARY SPECIAL")
	picked_primary := ui.tabs(k, primary_names[:], current_primary)
	if picked_primary != current_primary do online.ssf3_offline_primary_set(net.SSF3_Primary_Power(picked_primary))
	primary := online.ssf3_primary_power_info(net.SSF3_Primary_Power(picked_primary))
	line_row(k, fmt.tprintf("%s - %s", primary.name, primary.hint), ui.TEXT)
	line_row(k, fmt.tprintf("%s - %d base damage x %.2f = %d damage", kind_text(primary.kind), primary.base_damage, primary.kind == .Melee ? online.SSF3_MELEE_DAMAGE_RATIO : online.SSF3_THROW_DAMAGE_RATIO, primary.damage), ui.MUTED)

	secondary_names: [4]string
	for power in net.SSF3_Secondary_Power {
		info := online.ssf3_secondary_power_info(power)
		secondary_names[int(power)] = fmt.tprintf("%s %d", info.name, info.damage)
	}
	current_secondary := int(online.ssf3_offline_secondary_pick())
	ui.gap(k, 8)
	ui.section(k, "SECONDARY POWER")
	picked_secondary := ui.tabs(k, secondary_names[:], current_secondary)
	if picked_secondary != current_secondary do online.ssf3_offline_secondary_set(net.SSF3_Secondary_Power(picked_secondary))
	secondary := online.ssf3_secondary_power_info(net.SSF3_Secondary_Power(picked_secondary))
	line_row(k, fmt.tprintf("%s - %s · 3s cooldown", secondary.name, secondary.hint), ui.TEXT)
	line_row(k, fmt.tprintf("%s - %d base damage x %.2f = %d damage", kind_text(secondary.kind), secondary.base_damage, secondary.kind == .Melee ? online.SSF3_MELEE_DAMAGE_RATIO : online.SSF3_THROW_DAMAGE_RATIO, secondary.damage), ui.MUTED)

	ui.gap(k, 8)
	ui.section(k, "COMBINATION")
	line_row(k, fmt.tprintf("%s + %s", primary.name, secondary.name), ui.TEXT)
	line_row(k, fmt.tprintf("Both connect: %d damage  ·  melee x%.2f  ·  throw x%.2f", primary.damage + secondary.damage, online.SSF3_MELEE_DAMAGE_RATIO, online.SSF3_THROW_DAMAGE_RATIO), ui.ACCENT)
	line_row(k, "Kick: foot hit (F/C by default) - low, hits crouchers and is avoided by jumping.", ui.MUTED)
	line_row(k, "Movement and jet/backflip: the usual SSF3 keys. Controls: Settings > Keybinds > SSF3.", ui.MUTED)
	ui.gap(k, 10)
	ui.text_wrap(k, ui.TINY, "Offline training runs on this machine alone. It never joins the public gather or clan queue, and nothing here is rated. The character's powers can be changed here before starting; the practice dummy is fixed.", x + 2, k.y, w - 4, ui.MUTED)

	pressed, bx := big_button(menu, x + w, "PLAY", true, false)
	if pressed do menu.request = Play_Ssf3{}
	footer_text(menu, x, bx - x - 12, "Custom fighter · Training Dummy · no queue · no rating.", ui.MUTED)
}
