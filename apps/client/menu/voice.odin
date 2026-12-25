package menu

import "core:fmt"
import "core:strings"
import "core:time"

import "../sound"
import "../ui"

// The Settings page's Voice tab: how voice chat is used (off, push to talk, or open), the
// microphone and voice output devices, the microphone's gain and sensitivity, the
// voices' volume, the live microphone test, and what the player needs to know: where the
// push-to-talk key is bound, and who hears them. Voice output is a device of its own; the
// game's own sounds stay on the system's default (raylib's), which is said plainly here
// because there is no picker for them.
//
// The microphone test plays the microphone straight to the voice output (through the
// gain, without the sensitivity gate) and sends nothing; it works even with voice chat
// Off. It stops when the tab is left, when the menu goes, or when the devices change.
//
// The devices are listed anew as the tab is shown (not every frame), so a microphone or
// headset plugged in since the game started shows up when the page is opened again or
// Refresh is pressed. The settings themselves are the config's and take effect at once:
// the sound engine reads them each frame.

@(private = "file", rodata)
VOICE_MODE_NAMES := [4]string{"Off", "Listen only", "Push to talk", "Open microphone"} // in res.Voice_Mode's order

// How often the tab lists the devices anew while it is open.
DEVICE_REFRESH :: 2 * time.Second

@(private = "file")
devices_at: time.Tick

// Leaving the Voice tab (or the menu): the microphone test, if it is running, stops.
voice_page_leave :: proc() {
	sound.voice_test_set(false)
}

tab_voice :: proc(menu: ^Menu) {
	k := &menu.kit
	config := menu.config
	sound.voice_test_pump() // while this tab is shown, the test stays alive
	now := time.tick_now()
	if devices_at == {} || time.tick_diff(devices_at, now) >= DEVICE_REFRESH {
		devices_at = now
		sound.voice_refresh_devices()
	}

	ui.section(k, "VOICE CHAT")
	ui.enum_select(k, "Voice chat", &config.voice.mode, VOICE_MODE_NAMES[:])
	voice_note(menu, "Off disables both your microphone and the voices you receive. Listen only lets you hear your team without sending microphone audio.")
	ui.slider(k, "Microphone gain", &config.voice.input_gain, 0, 200, 5, "%d%%")
	ui.slider(k, "Microphone sensitivity", &config.voice.input_sensitivity, 0, 100, 5, "%d%%")
	voice_note(menu, "0 sends only the loudest speech; 100 sends everything, the quietest background included. 75 lets normal speech through while cutting quiet background; the gain is applied first.")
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

	ui.section(k, "MICROPHONE TEST")
	voice_test_row(menu)
	voice_test_notes(menu)

	ui.section(k, "HOW IT WORKS")
	voice_note(menu, "Push to talk: hold the key bound to Push to talk, n by default. It is in the TALK group of the Controls page; pause, menus and the chat prompt don't stop it, and it never takes a chat key.")
	voice_note(menu, "Voice keys: Shift+F1 toggles your microphone, Shift+F2 and Shift+F3 toggle the first and second teammate in voice, Shift+F4 toggles all teammates, and Shift+F5 toggles your microphone and voice output together. All five are rebindable in the TALK group of the Controls page.")
	voice_note(menu, "In the lobby, waiting room and deathmatch everyone hears you; during team games and gathers only your teammates do. Listen only still lets you hear the voice channel.")
	voice_note(menu, "Microphone sensitivity: a gate on what is sent. 100 sends everything, 0 only the loudest speech, and 75 lets normal speech through while cutting quiet background. Your microphone gain is applied first.")
	voice_note(menu, "Test microphone: plays your microphone through the voice output so you can hear it, locally only; nothing is sent. It works even with Voice chat Off, bypasses the sensitivity gate, and stops when you leave this tab, leave the menu or change the devices.")
	voice_note(menu, "Voice output here is for voice chat and the microphone test alone: the game's own sounds play on the system's default output.")
	voice_note(menu, "Changes take effect at once.")
}

// The Test microphone button: starts and stops the live monitor; its caption says which.
@(private = "file")
voice_test_row :: proc(menu: ^Menu) {
	k := &menu.kit
	testing := sound.voice_testing()
	caption := "Stop test" if testing else "Test microphone"
	r := ui.row(k, ui.ROW_H, true)
	if !r.shown do return
	ui.row_label(k, r, "Hear your microphone through the voice output")
	bw := ui.button_w(k, "Test microphone") // one width for both captions, so the button doesn't jump
	if ui.button_at(k, ui.ctrl_x(r) + ui.ctrl_w(r) - bw, ui.ctrl_y(r), bw, ui.CTRL_H, caption, false, false) {
		sound.voice_test_set(!testing)
	}
}

// The test's status under its button: what it is doing and through which output, or why
// it couldn't start; a short word on what it does when it is off.
@(private = "file")
voice_test_notes :: proc(menu: ^Menu) {
	st := sound.voice_test_status()
	#partial switch st.error {
	case .Unavailable:
		voice_note(menu, "The voice audio engine could not start on this system, so the microphone can't be tested.", ui.WARN)
		return
	case .No_Microphone:
		voice_note(menu, fmt.tprintf("Could not open the microphone %s. Check the Microphone device above, plug one in if needed, and press Test microphone again.", voice_device_shown(st.input_name)), ui.WARN)
		return
	case .No_Output:
		voice_note(menu, fmt.tprintf("Could not open the voice output device %s. Check the Voice output device above and press Test microphone again.", voice_device_shown(st.output_name)), ui.WARN)
		return
	case .None:
	}
	if st.active {
		voice_note(menu, "Listening... speak into your microphone.", ui.GOOD)
		voice_note(menu, fmt.tprintf("Testing your microphone through %s.", voice_device_shown(st.output_name)), ui.MUTED)
		return
	}
	voice_note(menu, "Plays your microphone through the voice output so you can check it; nothing is sent. It works even with Voice chat Off.")
}

// A device's name as a player reads it in the test's status: the system default, or the
// named device in quotes.
@(private = "file")
voice_device_shown :: proc(name: string) -> string {
	return fmt.tprintf("'%s'", name) if name != "" else "the system default"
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
voice_note :: proc(menu: ^Menu, text: string, color := ui.MUTED) {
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
	if r.shown do ui.text_wrap(k, ui.BODY, text, r.x + 2, r.y, r.w - 4, color)
	ui.gap(k, 4)
}
