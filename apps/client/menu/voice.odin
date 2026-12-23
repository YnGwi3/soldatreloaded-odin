package menu

import "core:strings"
import "core:time"

import "../sound"
import "../ui"

// The Settings page's Voice tab: how voice chat is used (off, push to talk, or open), the
// microphone and voice output devices, the microphone's gain and the voices' volume, and
// what the player needs to know: where the push-to-talk key is bound, and who hears them.
// Voice output is a device of its own; the game's own sounds stay on the system's default
// (raylib's), which is said plainly here because there is no picker for them.
//
// The devices are listed anew as the tab is shown (not every frame), so a microphone or
// headset plugged in since the game started shows up when the page is opened again or
// Refresh is pressed. The settings themselves are the config's and take effect at once:
// the sound engine reads them each frame.

@(private = "file", rodata)
VOICE_MODE_NAMES := [3]string{"Off", "Push to talk", "Open microphone"} // in res.Voice_Mode's order

// How often the tab lists the devices anew while it is open.
DEVICE_REFRESH :: 2 * time.Second

@(private = "file")
devices_at: time.Tick

tab_voice :: proc(menu: ^Menu) {
	k := &menu.kit
	config := menu.config
	now := time.tick_now()
	if devices_at == {} || time.tick_diff(devices_at, now) >= DEVICE_REFRESH {
		devices_at = now
		sound.voice_refresh_devices()
	}

	ui.section(k, "VOICE CHAT")
	ui.enum_select(k, "Voice chat", &config.voice.mode, VOICE_MODE_NAMES[:])
	ui.slider(k, "Microphone gain", &config.voice.input_gain, 0, 200, 5, "%d%%")
	ui.slider(k, "Voice output volume", &config.voice.output_volume, 0, 100, 5, "%d%%")

	ui.section(k, "DEVICES")
	device_picker(menu, "Microphone", .Input, &config.voice.input_device)
	device_picker(menu, "Voice output", .Output, &config.voice.output_device)
	device_reset_row(menu)
	if sound.voice_device_count(.Input) == 0 {
		voice_note(menu, "No microphone was found: you can hear the others, but they can't hear you. Plug one in, then Refresh or open this page again.")
	}
	if sound.voice_device_count(.Output) == 0 {
		voice_note(menu, "No voice output device was found: the others' voices won't play. Plug one in, then Refresh or open this page again.")
	}

	ui.section(k, "HOW IT WORKS")
	voice_note(menu, "Push to talk: hold the key bound to Push to talk, n by default. It is in the TALK group of the Controls page; pause, menus and the chat prompt don't stop it, and it never takes a chat key.")
	voice_note(menu, "Voice keys: Shift+F1 toggles your microphone, Shift+F2 and Shift+F3 toggle the first and second teammate in voice, and Shift+F4 toggles all teammates. All four are rebindable in the TALK group of the Controls page.")
	voice_note(menu, "In the lobby, waiting room and deathmatch everyone hears you; during team games and gathers only your teammates do.")
	voice_note(menu, "Voice output here is for voice chat alone: the game's own sounds play on the system's default output.")
	voice_note(menu, "Changes take effect at once.")
}

// A picker for one of voice chat's devices: "System default" ("") then the devices the
// system names now, and the saved device if it is gone, so the page still shows what is
// set. Picking one saves its name in the config.
@(private = "file")
device_picker :: proc(menu: ^Menu, label: string, kind: sound.Voice_Device_Kind, value: ^string) {
	k := &menu.kit
	count := sound.voice_device_count(kind)
	names := make([dynamic]string, 0, count + 2, context.temp_allocator)
	append(&names, "System default")
	current := 0
	matched := value^ == ""
	for i in 0 ..< count {
		name := sound.voice_device_name(kind, i)
		append(&names, name)
		if !matched && name == value^ {
			current = len(names) - 1
			matched = true
		}
	}
	if !matched && value^ != "" {
		append(&names, value^) // the saved device isn't here now: listed, and still set
		current = len(names) - 1
	}
	if picked := ui.select_box(k, label, names[:], nil, current); picked >= 0 {
		chosen := "" if picked == 0 else names[picked]
		if chosen != value^ do value^ = strings.clone(chosen, config_allocator(menu))
	}
}

// A row with a button that lists the devices again now.
@(private = "file")
device_reset_row :: proc(menu: ^Menu) {
	k := &menu.kit
	r := ui.row(k, ui.ROW_H, true)
	if !r.shown do return
	ui.row_label(k, r, "Look for audio devices again")
	bw := ui.button_w(k, "Refresh")
	if ui.button_at(k, ui.ctrl_x(r) + ui.ctrl_w(r) - bw, ui.ctrl_y(r), bw, ui.CTRL_H, "Refresh", false, false) {
		sound.voice_refresh_devices()
		devices_at = time.tick_now()
	}
}

// A player-facing note in the tab, wrapped to the page; its row is as tall as the text so
// the page scrolls it with the rest.
@(private = "file")
voice_note :: proc(menu: ^Menu, text: string) {
	k := &menu.kit
	lh := ui.height_of(k.ui, ui.BODY) + 2
	lines := 1
	line := ""
	rest := text
	for word in strings.fields_iterator(&rest) {
		trial := strings.concatenate({line, " " if line != "" else "", word}, context.temp_allocator)
		if line != "" && ui.width_of(k.ui, ui.BODY, trial) > k.w - 4 {
			lines += 1
			line = word
		} else {
			line = trial
		}
	}
	r := ui.row(k, f32(lines) * lh, false)
	if r.shown do ui.text_wrap(k, ui.BODY, text, r.x + 2, r.y, r.w - 4, ui.MUTED)
	ui.gap(k, 4)
}
