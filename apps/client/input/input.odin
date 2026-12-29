package input

// The keyboard and mouse made into a command for my soldier, through the player's binds;
// and the keys the menus and chat read.
//
// A key bound to a button's command ("+left", "+fire") holds that button down while it
// is; the one-shot buttons (throw, change, prone, …) are kept from the frame they go
// down until a tick takes them, so a press between two ticks is never lost or counted
// twice. A key bound to anything else ("escmenu", "chat") is an action, handed to the
// caller the frame it goes down. A key pressed with modifiers held is bound as the most
// of them that have a bind with it: "alt+shift+q", else "alt+q" or "shift+q", else "q".
//
// The mouse is the original's: the system cursor is hidden and held in the window (the
// client holds it while a match is shown), and the game keeps its own, moved by the
// mouse's motion times the sensitivity and kept inside the view, in the view's units
// (480 tall, whatever the window), so it feels the same at any window size. The motion
// is the mouse's raw counts, as SDL's relative mode gives the original's: raylib turns
// GLFW's raw motion on with the cursor held, so no acceleration of the system's is in it.
// The live pointer (cursor) moves every frame, for menus and the HUD's pointers; the
// classic mouse (controls.classic_mouse) keeps the original's 1.7.1 cursor instead:
// motion gathered each frame is applied to the aim cursor once a tick, at its start,
// and the cursor is drawn, as the camera is, `alpha` of the way from the previous tick's
// aim (MousePrev) to this tick's, a constant speed one tick behind the mouse. Off, the
// aim cursor is the live pointer at the tick's start and the drawn cursor eases from
// there toward the live pointer through the tick.
//
// Uses: raylib, core/game. From the C client: input/input.c.

import sa "core:container/small_array"
import "core:strings"

import rl "vendor:raylib"

import sim "../../../core/game"
import res "../../../core/resources"

Input :: struct {
	held:    sim.Buttons, // the buttons whose keys are down
	pressed: sim.Buttons, // the one-shot buttons gone down since a tick last took them
	cursor:  [2]f32,      // the live pointer, in view units from the view's top-left, moved every frame
	aim:     [2]f32,      // the cursor a tick aims with (classic: applied at its start; off: cursor at its start)
	prev:    [2]f32,      // where the drawn cursor comes from this tick
	pending: [2]f32,      // the mouse's motion since the last tick, applied at its start in classic mode
	view:    [2]f32,      // the view's size it was last kept in, so a resized window keeps its place
	clicked: bool,        // a menu took the left button's press: it is no bind's until let go
	alone:   sim.Buttons, // of the CONFLICTING buttons, the one a tick last had alone
	last:    sim.Buttons, // classic: the buttons the last tick read, which this tick acts on
	spent:   Maybe(int),  // the number key a menu took: no menu's again until it is let go (input_held_digit)
}

// The buttons of which a tick takes one at a time (AreConflictingKeysPressed): the
// grenade, the change, the drop and the reload.
CONFLICTING :: sim.Buttons{.Throw, .Change, .Drop, .Reload}

// Whether the one-shot reload button went down since the last tick. A run mode takes
// that press as its retry (a self-kill) before the ordinary command is built.
input_reload_pressed :: proc(input: ^Input) -> bool {
	return .Reload in input.pressed
}

// What an open menu takes this frame, before the binds: the left click, a number key and
// whether Ctrl is held with it.
Menu_Keys :: struct {
	click: bool,
	digit: Maybe(int),
	ctrl:  bool,
}

MAX_ACTIONS :: 8

Actions :: sa.Small_Array(MAX_ACTIONS, string)

// The buttons' commands, the original's.
@(private = "file", rodata)
BUTTON_COMMANDS := [?]struct {
	command: string,
	button:  sim.Button,
} {
	{"+left", .Left}, {"+right", .Right}, {"+jump", .Jump}, {"+crouch", .Crouch}, {"+prone", .Prone},
	{"+jet", .Jet}, {"+fire", .Fire}, {"+throw", .Throw}, {"+reload", .Reload}, {"+change", .Change},
	{"+drop", .Drop}, {"+flagthrow", .Flag_Throw},
}

// The game's cursor in the middle of a view this size. The system's is hidden and held
// by the client while a match is on screen (main's cursor_follow).
input_start :: proc(input: ^Input, view: [2]f32) {
	input^ = {cursor = view / 2, prev = view / 2, aim = view / 2, view = view}
}

// The game's cursor back in the middle of the view, with nothing to come from, as the
// original's goes on a new map and on a switch of whom the camera follows.
input_centre :: proc(input: ^Input) {
	input.cursor, input.prev, input.aim = input.view / 2, input.view / 2, input.view / 2
	input.pending = {}
	input.last = {}
}

// Each frame's mouse motion, already times the sensitivity: the live pointer moves with
// it at once, and classic mode gathers the same motion for the next tick, unclamped as
// Soldat's mouse is, the tick keeping it inside the view.
input_mouse_motion :: proc(input: ^Input, motion: [2]f32) {
	input.cursor = {clamp(input.cursor.x + motion.x, 0, input.view.x), clamp(input.cursor.y + motion.y, 0, input.view.y)}
	input.pending += motion
}

// As each tick begins: in classic mode apply the motion gathered since the last tick to
// the aim cursor and draw from the aim it had before; otherwise the cursor is drawn from
// the live pointer as this tick found it.
input_tick_begin :: proc(input: ^Input, classic := false) {
	if classic {
		input.prev = input.aim
		input.aim = {
			clamp(input.aim.x + input.pending.x, 0, input.view.x),
			clamp(input.aim.y + input.pending.y, 0, input.view.y),
		}
	} else {
		input.prev = input.cursor
		input.aim = input.cursor
	}
	input.pending = {}
}

// The cursor as it is drawn, `alpha` of the way from where the tick began to its end:
// classic to the tick's aim cursor, otherwise to the live pointer, which keeps moving
// between ticks (so its motion and alpha would multiply if it were drawn from the tick's
// start).
input_cursor_between :: proc(input: ^Input, alpha: f32, classic := false) -> [2]f32 {
	to := input.aim if classic else input.cursor
	return input.prev + (to - input.prev) * alpha
}

// The cursor the game aims with this tick, and the camera leads toward: classic the
// previous tick's, where the drawn cursor starts, as Soldat 1.7.1 reads the mouse after
// its tick for the next one; otherwise the live pointer as it is.
input_aim_cursor :: proc(input: ^Input, classic := false) -> [2]f32 {
	return input.prev if classic else input.cursor
}

// Hold the cursor at `at`, as the emote wheel does while it owns the mouse: in classic
// mode the motion gathered for the next tick is cancelled too.
input_cursor_hold :: proc(input: ^Input, at: [2]f32, classic := false) {
	input.cursor = at
	if classic do input.pending = at - input.aim
	else do input.pending = {}
}

input_stop :: proc(input: ^Input) {
	input^ = {}
}

// Each frame: the mouse's motion, and the keys through the binds. The actions whose
// keys went down this frame. With a `menu` open, the left button and the number keys,
// plain or with Ctrl, are its own (input_menu_keys), not their binds'; with the radio
// menu open, its `radio` calls' plain digits are its own (input_radio_digit) and the
// rest of the keys go on to their binds, the mouse too. While `typing`, the keys are the chat's: nothing
// going down reaches a bind, but a key held before is let go of. Without `controls` (the
// weapons or the team menu open, Control.pas), no button is held or pressed: my soldier
// stands, the cursor still aims, and the other binds still act.
input_poll :: proc(input: ^Input, config: ^res.Client_Config, view: [2]f32, menu: bool, radio: int, typing: bool, controls: bool) -> (actions: Actions) {
	if input.view != {} && input.view != view { // the same place in a window resized
		scale := view / input.view
		input.cursor *= scale
		input.prev *= scale
		input.aim *= scale
		input.pending *= scale
	}
	input.view = view
	if rl.IsWindowFocused() { // the original's moves only with the window's input focus
		motion := rl.GetMouseDelta() * config.controls.sensitivity
		input_mouse_motion(input, motion)
	}

	if input.clicked && !rl.IsMouseButtonDown(.LEFT) do input.clicked = false
	if spent, ok := input.spent.?; ok && !rl.IsKeyDown(digit_key(spent)) do input.spent = nil // let go of: any menu's again
	was_held := input.held
	radio_mods := radio_modifiers(config) if radio > 0 else {}
	input.held = {}
	for name, command in config.binds {
		modifiers, key, is_key := key_parse(name)
		if !is_key || command == "" || !modifiers_down(modifiers) || overridden(config, modifiers, key) do continue
		if menu_owns(input, modifiers, key, menu, radio, radio_mods) do continue

		if button, is_button := button_of(command); is_button {
			if !controls do continue
			if key_down(key) do input.held += {button}
			if !typing && key_pressed(key) && button in sim.ONE_SHOT_BUTTONS do input.pressed += {button}
		} else if !typing && key_pressed(key) {
			sa.append(&actions, command)
		}
	}
	if typing do input.held &= was_held // only let go of: what goes down is the chat's
	// the prone key once a press (controls.prone_press): the press alone goes to a tick,
	// so a key held on doesn't bring the soldier up again, and down, and up
	if config.controls.prone_press do input.held -= {.Prone}
	if !controls do input.pressed = {} // nor a press from before the menu came up
	return
}

// With a menu open, after input_poll: what the menu takes of the keys this frame. A click
// the menu takes stays its own until the button is let go, so a click that closes a
// menu fires nothing. A number key with Alt or Shift held is no menu's: it is a taunt's.
input_menu_keys :: proc(input: ^Input) -> (keys: Menu_Keys) {
	if rl.IsMouseButtonPressed(.LEFT) {
		keys.click = true
		input.clicked = true
	}
	if !modifier_down(.Alt) && !modifier_down(.Shift) {
		for digit in 0 ..= 9 {
			if rl.IsKeyPressed(digit_key(digit)) do keys.digit, input.spent = digit, digit
		}
	}
	keys.ctrl = modifier_down(.Ctrl)
	return
}

// A number key held down, plain or with Ctrl, and which: the weapons menu, come up while
// it is held (a round begun, a first spawn, a key held through it), takes it as pressed.
// Not one a menu took already, still held: the team picked with it, the weapons menu come
// up after, takes no weapon of it.
input_held_digit :: proc(input: ^Input) -> (digit: int, held: bool) {
	if modifier_down(.Alt) || modifier_down(.Shift) do return
	for d in 0 ..= 9 {
		if spent, ok := input.spent.?; ok && spent == d do continue
		if rl.IsKeyDown(digit_key(d)) do return d, true
	}
	return
}

// The command for a tick, aimed at `aim` in the world: the buttons held, and the
// presses since the last, which it takes. With `legacy_flag_throw`, jump and crouch held
// together throw the flag too, as the original's LocalInput has it. With `glide_roll`
// off (its default in the client's settings), an airborne Crouch + direction + Jet is
// sent without the crouch, so the move the server would start never begins and the jets
// behave as they did before it existed. With `classic`, the tick acts on the buttons the
// last tick read, as Soldat 1.7.1 reads its keys after its tick for the next one; the
// presses are kept for it, and the rules after it see the tick that acts on them.
input_take_command :: proc(input: ^Input, sequence: u32, aim: [2]f32, legacy_flag_throw := false, glide_roll := true, airborne := false, classic := false) -> sim.Command {
	buttons := input.held + input.pressed
	if classic do buttons, input.last = input.last, buttons
	else do input.last = {}
	command := sim.Command{sequence = sequence, buttons = buttons, aim = aim}
	command.buttons = one_at_a_time(input, command.buttons)
	if legacy_flag_throw && (sim.Buttons{.Jump, .Crouch} <= command.buttons) do command.buttons += {.Flag_Throw}
	if !glide_roll && airborne && (sim.Buttons{.Crouch, .Jet} <= command.buttons) &&
	   ((.Left in command.buttons) || (.Right in command.buttons)) {
		command.buttons -= {.Crouch}
	}
	input.pressed = {}
	return command
}

// Of the CONFLICTING buttons, one a tick, as the original's ControlSprite has it: the one
// held before a second goes down is let go of, so a grenade wound up is thrown as the
// change, the drop or the reload is pressed; of several gone down at once, the reload
// gives way first, then the change, the drop and the grenade.
@(private = "file")
one_at_a_time :: proc(input: ^Input, buttons: sim.Buttons) -> sim.Buttons {
	buttons := buttons
	if card(buttons & CONFLICTING) <= 1 {
		input.alone = buttons & CONFLICTING
		return buttons
	}
	switch {
	case .Throw in input.alone:  buttons -= {.Throw}
	case .Change in input.alone: buttons -= {.Change}
	case .Drop in input.alone:   buttons -= {.Drop}
	case .Reload in input.alone: buttons -= {.Reload}
	}
	for button in ([?]sim.Button{.Reload, .Change, .Drop, .Throw}) {
		if card(buttons & CONFLICTING) <= 1 do break
		buttons -= {button}
	}
	return buttons
}

// With the radio menu open, after input_poll: the call chosen this frame, a digit from
// 1 to `calls` with no modifier held (ControlGame.pas), but one that is itself the radio's
// key (radio_modifiers): Shift bound to the radio, held as the call is picked, is no
// taunt's Shift then.
input_radio_digit :: proc(config: ^res.Client_Config, calls: int) -> (digit: int, chosen: bool) {
	own := radio_modifiers(config)
	for m in Modifier {
		if m != .None && m not_in own && modifier_down(m) do return
	}
	for d in 1 ..= calls {
		if rl.IsKeyPressed(digit_key(d)) do return d, true
	}
	return
}

// The modifiers bound to open the radio themselves (`shift` or `rshift` to +radio, and
// so on): held, they are the radio's, and its digits still its own.
@(private = "file")
radio_modifiers :: proc(config: ^res.Client_Config) -> (own: Modifiers) {
	for name, command in config.binds {
		if !strings.equal_fold(strings.trim_space(command), "+radio") do continue
		switch name {
		case "shift", "rshift": own += {.Shift}
		case "ctrl", "rctrl":   own += {.Ctrl}
		case "alt", "ralt":     own += {.Alt}
		}
	}
	return
}

// The keys a menu has for its own: the left button, while open or while its click is
// held; the number keys, plain or with Ctrl (the weapons menu's secondaries), while
// open: with Alt or Shift they are the taunts'. The radio menu's: its calls' plain digits,
// and those with a modifier that is the radio's own key (radio_modifiers).
@(private = "file")
menu_owns :: proc(input: ^Input, modifiers: Modifiers, key: Key, menu: bool, radio: int, radio_mods: Modifiers) -> bool {
	#partial switch k in key {
	case rl.MouseButton:  return k == .LEFT && (menu || input.clicked)
	case rl.KeyboardKey:
		if menu do return k >= .ZERO && k <= .NINE && modifiers <= {.Ctrl}
		digit := int(k) - int(rl.KeyboardKey.ZERO)
		return modifiers <= radio_mods && digit >= 1 && digit <= radio
	}
	return false
}

@(private = "file")
digit_key :: proc(digit: int) -> rl.KeyboardKey {
	return rl.KeyboardKey(int(rl.KeyboardKey.ZERO) + digit)
}

@(private = "file")
button_of :: proc(command: string) -> (button: sim.Button, ok: bool) {
	for b in BUTTON_COMMANDS {
		if b.command == command do return b.button, true
	}
	return
}

// A key's bind with `modifiers` gives way to the same key's with more of the modifiers
// held, where that has a bind of its own: "q" to "alt+q", "shift+equals" to
// "alt+shift+equals".
@(private = "file")
overridden :: proc(config: ^res.Client_Config, modifiers: Modifiers, key: Key) -> bool {
	held := modifiers_held()
	if held - modifiers == {} do return false // none held besides its own
	for name, command in config.binds {
		if command == "" do continue
		with, other, is_key := key_parse(name)
		if is_key && modifiers < with && with <= held && key_same(key, other) do return true
	}
	return false
}

// Every key let go of, as the menus come up over the game: what was held is held no
// more, and a press not yet taken is dropped.
input_release_all :: proc(input: ^Input) {
	input.held = {}
	input.pressed = {}
}

// Whether a key bound to `command` is down, with its modifiers if it has any: a held
// command's, as the emote wheel's is open while its key is.
input_command_held :: proc(config: ^res.Client_Config, command: string) -> bool {
	for name, bound in config.binds {
		if strings.trim_space(bound) != command do continue
		modifiers, key, is_key := key_parse(name)
		if is_key && modifiers_down(modifiers) && key_down(key) do return true
	}
	return false
}
