package sound

// Voice chat: 16 kHz mono signed 16-bit PCM, 20 ms a frame (320 samples, 640 bytes), on
// miniaudio. One capture device and one playback device, opened only while voice chat is
// on (not Off); the microphone's samples sit in a lock-free ring for the match to take as
// 20 ms frames, and each other player's frames go into a ring of their own for the
// playback callback to mix into the output.
//
// The microphone test (the Voice settings page's "Test microphone") uses the same two
// devices, opened even while voice chat is Off, and a ring of its own: the capture
// callback fills it while the test runs (with the gain, without the sensitivity gate) and
// the playback callback mixes it straight into the voice output. Nothing of the test goes
// to the capture ring, the players' rings or the network, and voice chat sends nothing
// while it runs. Stopping the test returns the devices to what voice chat's mode asks.
//
// What is sent is gated by the microphone sensitivity: the peak of each 20 ms frame,
// after the gain, must reach voice_gate_threshold(sensitivity), or the frame is sent as
// silence. 100 has no gate; 0 passes only the loudest peaks. The test bypasses the gate.
//
// The engine is driven from the main thread (configure, talk, take, hear, reset); the
// miniaudio callbacks only touch their own end of the rings, their indices atomic. A
// missing microphone or output device, or one that fails to open, is a warning and a
// retry now and then: what can work still does, and the game goes on. Voice output is its
// own device; the game's own sounds stay on the system's default (raylib's).
//
// The device list is enumerated once when the engine starts and refreshed by the Voice
// settings page (voice_refresh_devices), so the pickers name the devices the system has
// now. Devices are saved by name in Voice_Settings; "" is the system default, and a name
// no longer present falls back to it with a warning.

import "core:log"
import "core:math"
import "core:sync"
import "core:time"

import ma "vendor:miniaudio"

import sim "../../../core/game"
import network "../../../core/network"
import res "../../../core/resources"

// The devices listed for the settings page's pickers, each kind: enough for any desktop,
// and with "System default" (and a saved device that is gone) under the popup's 22 rows.
VOICE_DEVICES_MAX :: 16
VOICE_NAME_MAX :: 256 // miniaudio's MAX_DEVICE_NAME_LENGTH + 1

// The capture ring: 128 ms at 16 kHz, a power of two. The match takes whole 20 ms frames
// from it; a backlog beyond this is dropped by the callback, never the newest overwriting
// samples still to be taken.
VOICE_CAPTURE_RING :: 2048
VOICE_CAPTURE_MASK :: VOICE_CAPTURE_RING - 1

// Each player's playback ring: 128 ms at 16 kHz, a power of two. A player's voice starts
// once two frames (40 ms) are buffered, so a late frame doesn't click; on an underrun it
// waits for two again. A full ring drops the incoming frame.
VOICE_PLAY_RING :: 2048
VOICE_PLAY_MASK :: VOICE_PLAY_RING - 1
VOICE_PREBUFFER :: network.VOICE_FRAME_SAMPLES * 2

// The microphone test's ring: 128 ms at 16 kHz, a power of two. The capture callback
// fills it while the test runs and the playback callback plays it itself; the test never
// touches the capture ring or the players' rings.
VOICE_MONITOR_RING :: 2048
VOICE_MONITOR_MASK :: VOICE_MONITOR_RING - 1

// The Voice tab keeps the test alive each frame it is shown. If it stops doing so (the
// tab, the page or the menu was left through a path with no direct hook), the test stops
// within this long.
VOICE_TEST_KEEPALIVE :: time.Second

// The sensitivity gate's ceiling, in i16 sample units: at sensitivity 0 only peaks this
// loud pass. At 100 the threshold is 0 and every frame is sent. Kept inside normal speech
// range (the old 30000 was beyond almost any microphone's speech peaks, so 0 muted
// everyone); the default 75 sits at 1250, letting ordinary speech through and cutting
// quiet background.
VOICE_GATE_MAX_PEAK :: 10000

// How often devices that were missing are tried again (only while voice chat is on).
VOICE_RETRY :: 5 * time.Second

// Which picker a device list is for.
Voice_Device_Kind :: enum {
	Input,
	Output,
}

// Why the microphone test couldn't run, if it didn't.
Voice_Test_Error :: enum {
	None,
	Unavailable, // miniaudio didn't start the voice engine at all
	No_Microphone,
	No_Output,
}

// The microphone test as the Voice settings page shows it: running (or why not), and the
// devices it is using. A name of "" is the system default.
Voice_Test_Status :: struct {
	active:      bool,
	error:       Voice_Test_Error,
	input_ok:    bool,
	output_ok:   bool,
	input_name:  string,
	output_name: string,
}

// A capture or playback device the system names: its name as the config saves it, and the
// id miniaudio opens it by (the same context that enumerated it).
Voice_Device :: struct {
	name:       [VOICE_NAME_MAX]u8,
	name_len:   int,
	id:         ma.device_id,
	is_default: bool,
}

// The devices enumerated, package-wide: the engine opens from it and the settings page
// lists it. `ctx` is the engine's context while it runs, nil otherwise.
@(private = "file")
Device_List :: struct {
	inputs:       [VOICE_DEVICES_MAX]Voice_Device,
	input_count:  int,
	outputs:      [VOICE_DEVICES_MAX]Voice_Device,
	output_count: int,
	ctx:          ^ma.context_type,
}

@(private = "file")
device_list: Device_List

// The client's one voice engine, for the settings page's package-level microphone test
// calls (the menu holds the Sound's package, not the Sound value). Set by
// voice_engine_init and cleared by voice_engine_destroy.
@(private = "file")
active_voice_engine: ^Voice_Engine

// Whether a test was asked for before the voice engine could start (miniaudio failed):
// the Voice tab says so plainly until it is left.
@(private = "file")
test_missing_engine: bool
@(private = "file")
test_missing_seen: time.Tick

// One player's buffered voice: the main thread writes at `write`, the playback callback
// reads at `read`. `primed` is the callback's alone.
Voice_Slot :: struct {
	samples: [VOICE_PLAY_RING]i16,
	write:   u32, // atomic: the main thread's, samples written so far
	read:    u32, // atomic: the playback callback's, samples played so far
	primed:  bool, // the callback's: two frames are in hand
}

// The voice engine: its miniaudio context, the devices opened, the rings, and the
// settings in effect. Owned by Sound (`sound.voice`), initialized by sound_init and
// destroyed by sound_destroy.
Voice_Engine :: struct {
	// miniaudio's context and devices are large structs: on the heap, so the client's
	// Sound (and the Client holding it) stays small.
	ctx:         ^ma.context_type,
	ctx_ok:      bool,
	initialized: bool,

	cap_device:  ^ma.device,
	cap_open:    bool,
	play_device: ^ma.device,
	play_open:   bool,

	// The capture ring, samples; the callback writes at cap_write, the main thread reads
	// at cap_read. `talking` (0 or 1) gates the callback: samples are kept only while the
	// microphone is being sent.
	cap_samples: [VOICE_CAPTURE_RING]i16,
	cap_write:   u32, // atomic: the capture callback's
	cap_read:    u32, // atomic: the main thread's
	talking:     u32, // atomic: 1 while the microphone's samples are wanted

	// The microphone test: its own ring, the callback's indices and the main thread's
	// state. `monitoring` (0 or 1) gates the capture callback's monitor writes and the
	// playback callback's mixing; `mon_restart` tells the playback callback to jump to
	// the newest samples when a test starts, so an old test's tail is never replayed.
	mon_samples:      [VOICE_MONITOR_RING]i16,
	mon_write:        u32, // atomic: the capture callback's
	mon_read:         u32, // atomic: the playback callback's
	monitoring:       u32, // atomic: 1 while the test's monitor plays
	mon_restart:      u32, // atomic: the main thread's, bumped when a test starts
	mon_gain:         u32, // atomic: the microphone gain for the monitor, percent
	mon_seen_restart: u32, // the playback callback's
	mon_primed:       bool, // the playback callback's: the prebuffer is in hand
	test_active:      bool, // the main thread's
	test_error:       Voice_Test_Error, // the main thread's
	test_seen:        time.Tick, // the main thread's: when the Voice tab last kept it alive

	// Each player's playback ring, allocated by voice_engine_init: sim.MAX_PLAYERS slots.
	slots: []Voice_Slot,
	// The playback callback clears every slot when this changes (voice_engine_reset, from
	// the main thread), and remembers the last value it acted on.
	flush:      u32, // atomic: the main thread's
	seen_flush: u32, // the playback callback's

	// The settings in effect, main thread: the mode, the devices asked for, and the
	// names of the devices actually open (to reopen on a change).
	mode:       res.Voice_Mode,
	configured: bool,
	in_name:    [VOICE_NAME_MAX]u8,
	in_len:     int,
	out_name:   [VOICE_NAME_MAX]u8,
	out_len:    int,
	open_in:    [VOICE_NAME_MAX]u8,
	open_in_len: int,
	open_out:   [VOICE_NAME_MAX]u8,
	open_out_len: int,
	gain:       i32, // percent, 0 to 200, on captured samples
	sensitivity: i32, // 0 to 100, the send gate's (voice_gate_threshold)
	volume:     i32, // percent, 0 to 100, on heard samples
	was_talking: bool,
	tried:      time.Tick, // when the missing devices were last tried

	// Counts for the log and a sanity check; the callback's are atomic.
	cap_frames_in:   u64, // atomic: samples the capture callback kept
	play_frames_out: u64, // atomic: samples the playback callback wrote
	heard_frames:    u64, // 20 ms frames queued to play
	dropped_samples: u64, // atomic: captured samples the ring had no room for
}

Voice_Stats :: struct {
	capture_frames:  u64,
	playback_frames: u64,
	heard_frames:    u64,
	dropped_samples: u64,
}

// ---------------------------------------------------------------------------------
// The device list

// A device's name as shown to a person in a message.
@(private = "file")
voice_name_shown :: proc(name: string) -> string {
	return name if name != "" else "the system default"
}

// Every capture and playback device the context names, into `device_list`. False if the
// backend couldn't enumerate; the list is then empty.
@(private = "file")
voice_enumerate :: proc(ctx: ^ma.context_type) -> bool {
	device_list.input_count = 0
	device_list.output_count = 0
	if ctx == nil do return false
	r := ma.context_enumerate_devices(ctx, voice_enum_callback, &device_list)
	if r != .SUCCESS {
		log.warnf("voice chat: could not list the audio devices: %v", r)
		return false
	}
	return true
}

@(private = "file")
voice_enum_callback :: proc "c" (pContext: ^ma.context_type, deviceType: ma.device_type, pInfo: ^ma.device_info, pUserData: rawptr) -> b32 {
	list := (^Device_List)(pUserData)
	if list == nil || pInfo == nil do return true
	n := 0
	for n < VOICE_NAME_MAX - 1 && pInfo.name[n] != 0 do n += 1
	if n == 0 do return true

	d: ^Voice_Device
	#partial switch deviceType {
	case .playback:
		if list.output_count >= VOICE_DEVICES_MAX do return true
		d = &list.outputs[list.output_count]
		list.output_count += 1
	case .capture:
		if list.input_count >= VOICE_DEVICES_MAX do return true
		d = &list.inputs[list.input_count]
		list.input_count += 1
	case:
		return true
	}
	for i in 0 ..< VOICE_NAME_MAX do d.name[i] = u8(pInfo.name[i])
	d.name_len = n
	d.id = pInfo.id
	d.is_default = bool(pInfo.isDefault)
	return true
}

// The devices listed now for `kind`'s picker.
voice_device_count :: proc(kind: Voice_Device_Kind) -> int {
	switch kind {
	case .Input:  return device_list.input_count
	case .Output: return device_list.output_count
	}
	return 0
}

// The `index`-th device's name, as the config saves it; "" out of range.
voice_device_name :: proc(kind: Voice_Device_Kind, index: int) -> string {
	d: ^Voice_Device
	switch kind {
	case .Input:
		if index < 0 || index >= device_list.input_count do return ""
		d = &device_list.inputs[index]
	case .Output:
		if index < 0 || index >= device_list.output_count do return ""
		d = &device_list.outputs[index]
	}
	return string(d.name[:d.name_len])
}

// Lists the devices anew, for the Voice settings page as it opens: a microphone or
// headset plugged in since the game started shows up. False when the engine isn't
// running (no list to make).
voice_refresh_devices :: proc() -> bool {
	if device_list.ctx == nil do return false
	return voice_enumerate(device_list.ctx)
}

// The id to open `name` by; nil for the system default, and for a device the system no
// longer names. `found` is true when the name was found (or none was asked for).
@(private = "file")
voice_device_id :: proc(kind: Voice_Device_Kind, name: string, log_missing: bool) -> (id: ^ma.device_id, found: bool) {
	if name == "" do return nil, true
	switch kind {
	case .Input:
		for i in 0 ..< device_list.input_count {
			d := &device_list.inputs[i]
			if string(d.name[:d.name_len]) == name do return &d.id, true
		}
	case .Output:
		for i in 0 ..< device_list.output_count {
			d := &device_list.outputs[i]
			if string(d.name[:d.name_len]) == name do return &d.id, true
		}
	}
	if log_missing do log.warnf("voice chat: the %s '%s' isn't available; the system default is used", "microphone" if kind == .Input else "voice output device", name)
	return nil, false
}

// ---------------------------------------------------------------------------------
// The audio callbacks

// The microphone's frames: to the capture ring while talking (for the match to send), and
// to the monitor ring while the microphone test runs (with the gain, without the gate, for
// the playback callback to play straight to the voice output). Never blocks on the main
// thread; a full ring drops the samples that don't fit.
@(private) // package-private, so voice_test.odin can drive it with no device
voice_capture_callback :: proc "c" (pDevice: ^ma.device, pOutput, pInput: rawptr, frameCount: u32) {
	v := (^Voice_Engine)(pDevice.pUserData)
	if v == nil || pInput == nil || frameCount == 0 do return
	talk := sync.atomic_load_explicit(&v.talking, .Acquire) != 0
	mon := sync.atomic_load_explicit(&v.monitoring, .Acquire) != 0
	if !talk && !mon do return
	sync.atomic_add(&v.cap_frames_in, u64(frameCount))

	input := ([^]i16)(pInput)
	if mon {
		// The microphone test: the samples go to the monitor ring with the gain applied,
		// but bypassing the sensitivity gate so the player can always hear themselves.
		gain := i32(sync.atomic_load_explicit(&v.mon_gain, .Relaxed))
		write := sync.atomic_load_explicit(&v.mon_write, .Relaxed)
		read := sync.atomic_load_explicit(&v.mon_read, .Acquire)
		backlog := write - read
		free := u32(VOICE_MONITOR_RING) - backlog if backlog < u32(VOICE_MONITOR_RING) else 0
		n := frameCount if frameCount <= free else free
		for i in 0 ..< int(n) {
			v.mon_samples[(write + u32(i)) & VOICE_MONITOR_MASK] = voice_scale(input[i], gain)
		}
		sync.atomic_store_explicit(&v.mon_write, write + n, .Release)
	}
	if talk {
		write := sync.atomic_load_explicit(&v.cap_write, .Relaxed)
		read := sync.atomic_load_explicit(&v.cap_read, .Acquire)
		free := u32(VOICE_CAPTURE_RING) - (write - read)
		n := frameCount if frameCount <= free else free
		if n < frameCount do sync.atomic_add(&v.dropped_samples, u64(frameCount - n))
		for i in 0 ..< int(n) {
			v.cap_samples[(write + u32(i)) & VOICE_CAPTURE_MASK] = input[i]
		}
		sync.atomic_store_explicit(&v.cap_write, write + n, .Release)
	}
}

// The output: every player's ring mixed sample by sample, clipped, scaled already by the
// volume as the frames were queued, and the microphone test's monitor mixed in as it is
// (the test bypasses the gate and the players' volume).
@(private) // package-private, so voice_test.odin can drive it with no device
voice_playback_callback :: proc "c" (pDevice: ^ma.device, pOutput, pInput: rawptr, frameCount: u32) {
	v := (^Voice_Engine)(pDevice.pUserData)
	if v == nil || pOutput == nil || frameCount == 0 do return
	slots := v.slots
	count := len(slots)
	if count == 0 do return
	out := ([^]i16)(pOutput)
	sync.atomic_add(&v.play_frames_out, u64(frameCount))

	// A reset asked for from the main thread: drop what each player's ring holds, from
	// this callback's side (the read end is ours).
	flush := sync.atomic_load_explicit(&v.flush, .Acquire)
	if flush != v.seen_flush {
		v.seen_flush = flush
		for s in 0 ..< count {
			slot := &slots[s]
			read := sync.atomic_load_explicit(&slot.write, .Acquire)
			sync.atomic_store_explicit(&slot.read, read, .Release)
			slot.primed = false
		}
	}

	// The microphone test's monitor: where in its ring this callback plays from (`mon_end`
	// is where it stops). A fresh test jumps to the newest samples, so the last test's
	// tail isn't replayed; two frames are buffered first, as for a player's voice.
	mon_on := sync.atomic_load_explicit(&v.monitoring, .Acquire) != 0
	mon_read := u32(0)
	mon_end := u32(0)
	if mon_on {
		restart := sync.atomic_load_explicit(&v.mon_restart, .Relaxed)
		if restart != v.mon_seen_restart {
			v.mon_seen_restart = restart
			sync.atomic_store_explicit(&v.mon_read, sync.atomic_load_explicit(&v.mon_write, .Acquire), .Release)
			v.mon_primed = false
		}
		write := sync.atomic_load_explicit(&v.mon_write, .Acquire)
		read := sync.atomic_load_explicit(&v.mon_read, .Relaxed)
		avail := write - read if write >= read else 0
		if avail > u32(VOICE_MONITOR_RING) {
			read = write
			avail = 0
			v.mon_primed = false
		}
		if avail == 0 {
			v.mon_primed = false
		} else if !v.mon_primed {
			if avail >= VOICE_PREBUFFER {
				v.mon_primed = true
			} else {
				avail = 0
			}
		}
		mon_read = read
		if v.mon_primed {
			n := min(avail, frameCount)
			mon_end = read + n
			if n < frameCount do v.mon_primed = false
		}
	}

	for i in 0 ..< int(frameCount) {
		sum := i32(0)
		for s in 0 ..< count {
			slot := &slots[s]
			read := sync.atomic_load_explicit(&slot.read, .Relaxed)
			write := sync.atomic_load_explicit(&slot.write, .Acquire)
			avail := write - read
			if avail == 0 {
				slot.primed = false
				continue
			}
			if !slot.primed {
				if avail < VOICE_PREBUFFER do continue
				slot.primed = true
			}
			sum += i32(slot.samples[read & VOICE_PLAY_MASK])
			sync.atomic_store_explicit(&slot.read, read + 1, .Release)
		}
		if mon_read < mon_end {
			sum += i32(v.mon_samples[mon_read & VOICE_MONITOR_MASK])
			mon_read += 1
		}
		out[i] = i16(clamp(sum, -32768, 32767))
	}
	if mon_on {
		sync.atomic_store_explicit(&v.mon_read, mon_read, .Release)
	}
}

// ---------------------------------------------------------------------------------
// Opening and closing the devices (main thread only)

@(private = "file")
voice_clear_slots :: proc(v: ^Voice_Engine) {
	for i in 0 ..< len(v.slots) {
		slot := &v.slots[i]
		sync.atomic_store_explicit(&slot.write, 0, .Release)
		sync.atomic_store_explicit(&slot.read, 0, .Release)
		slot.primed = false
	}
}

@(private = "file")
voice_close_capture :: proc(v: ^Voice_Engine) {
	if !v.cap_open do return
	ma.device_stop(v.cap_device)
	ma.device_uninit(v.cap_device)
	free(v.cap_device)
	v.cap_device = nil
	v.cap_open = false
	v.open_in_len = 0
	sync.atomic_store_explicit(&v.talking, 0, .Release)
	v.was_talking = false
	voice_drain_capture(v)
}

@(private = "file")
voice_close_playback :: proc(v: ^Voice_Engine) {
	if !v.play_open do return
	ma.device_stop(v.play_device)
	ma.device_uninit(v.play_device)
	free(v.play_device)
	v.play_device = nil
	v.play_open = false
	v.open_out_len = 0
	voice_clear_slots(v) // the callback has stopped
}

@(private = "file")
voice_open_capture :: proc(v: ^Voice_Engine, name: string, log_failures: bool) -> bool {
	// A fresh ring for this device.
	sync.atomic_store_explicit(&v.cap_write, 0, .Release)
	sync.atomic_store_explicit(&v.cap_read, 0, .Release)
	sync.atomic_store_explicit(&v.talking, 0, .Release)
	v.was_talking = false

	id, _ := voice_device_id(.Input, name, log_failures)
	cfg := ma.device_config_init(.capture)
	cfg.sampleRate = network.VOICE_RATE
	cfg.periodSizeInFrames = network.VOICE_FRAME_SAMPLES
	cfg.periods = 4
	cfg.capture.format = .s16
	cfg.capture.channels = 1
	cfg.capture.pDeviceID = id
	cfg.dataCallback = voice_capture_callback
	cfg.pUserData = v
	v.cap_device = new(ma.device)
	r := ma.device_init(v.ctx, &cfg, v.cap_device)
	if r != .SUCCESS {
		free(v.cap_device)
		v.cap_device = nil
		if log_failures do log.warnf("voice chat: no microphone %s (%v); the others can't hear you", voice_name_shown(name), r)
		return false
	}
	r = ma.device_start(v.cap_device)
	if r != .SUCCESS {
		ma.device_uninit(v.cap_device)
		free(v.cap_device)
		v.cap_device = nil
		if log_failures do log.warnf("voice chat: the microphone %s wouldn't start (%v); the others can't hear you", voice_name_shown(name), r)
		return false
	}
	v.cap_open = true
	copy(v.open_in[:], name)
	v.open_in_len = min(len(name), VOICE_NAME_MAX)
	if log_failures do log.infof("voice chat: microphone %s", voice_name_shown(name))
	return true
}

@(private = "file")
voice_open_playback :: proc(v: ^Voice_Engine, name: string, log_failures: bool) -> bool {
	voice_clear_slots(v) // no callback is running yet
	v.seen_flush = sync.atomic_load_explicit(&v.flush, .Relaxed)
	v.mon_primed = false

	id, _ := voice_device_id(.Output, name, log_failures)
	cfg := ma.device_config_init(.playback)
	cfg.sampleRate = network.VOICE_RATE
	cfg.periodSizeInFrames = network.VOICE_FRAME_SAMPLES
	cfg.periods = 4
	cfg.playback.format = .s16
	cfg.playback.channels = 1
	cfg.playback.pDeviceID = id
	cfg.dataCallback = voice_playback_callback
	cfg.pUserData = v
	v.play_device = new(ma.device)
	r := ma.device_init(v.ctx, &cfg, v.play_device)
	if r != .SUCCESS {
		free(v.play_device)
		v.play_device = nil
		if log_failures do log.warnf("voice chat: no output device %s (%v); the others' voices won't play", voice_name_shown(name), r)
		return false
	}
	r = ma.device_start(v.play_device)
	if r != .SUCCESS {
		ma.device_uninit(v.play_device)
		free(v.play_device)
		v.play_device = nil
		if log_failures do log.warnf("voice chat: the output device %s wouldn't start (%v); the others' voices won't play", voice_name_shown(name), r)
		return false
	}
	v.play_open = true
	copy(v.open_out[:], name)
	v.open_out_len = min(len(name), VOICE_NAME_MAX)
	if log_failures do log.infof("voice chat: output %s", voice_name_shown(name))
	return true
}

// The devices as the settings now say: Off closes both; Listen_Only closes the input and
// opens the output; the speaking modes open both. The microphone test opens both on its
// own, whatever the mode is.
@(private = "file")
voice_apply :: proc(v: ^Voice_Engine, log_failures: bool) {
	in_name := string(v.in_name[:v.in_len])
	out_name := string(v.out_name[:v.out_len])
	capture_needed := v.test_active || v.mode == .Push_To_Talk || v.mode == .Open
	playback_needed := v.test_active || v.mode != .Off
	if !capture_needed {
		voice_close_capture(v)
	} else {
		if v.cap_open && string(v.open_in[:v.open_in_len]) != in_name do voice_close_capture(v)
		if !v.cap_open do voice_open_capture(v, in_name, log_failures)
	}
	if !playback_needed {
		voice_close_playback(v)
	} else {
		if v.play_open && string(v.open_out[:v.open_out_len]) != out_name do voice_close_playback(v)
		if !v.play_open do voice_open_playback(v, out_name, log_failures)
	}
}

// ---------------------------------------------------------------------------------
// The engine, from the main thread

// The context, the device list and the rings. False if miniaudio couldn't start; voice
// chat is then off for the run.
voice_engine_init :: proc(v: ^Voice_Engine) -> bool {
	v^ = {}
	v.ctx = new(ma.context_type)
	cfg := ma.context_config_init()
	r := ma.context_init(nil, 0, &cfg, v.ctx)
	if r != .SUCCESS {
		free(v.ctx)
		v.ctx = nil
		log.warnf("voice chat: could not start its audio (%v); voice chat is off", r)
		return false
	}
	v.ctx_ok = true
	v.slots = make([]Voice_Slot, sim.MAX_PLAYERS)
	v.gain = 100
	v.sensitivity = 75
	v.mon_gain = 100
	v.volume = 80

	device_list = {}
	device_list.ctx = v.ctx
	voice_enumerate(v.ctx)
	v.initialized = true
	active_voice_engine = v
	test_missing_engine = false
	log.infof("voice chat: %d microphone%s and %d output device%s", device_list.input_count, "" if device_list.input_count == 1 else "s", device_list.output_count, "" if device_list.output_count == 1 else "s")
	return true
}

voice_engine_destroy :: proc(v: ^Voice_Engine) {
	if !v.initialized do return
	sync.atomic_store_explicit(&v.monitoring, 0, .Release)
	v.test_active = false
	v.test_error = .None
	voice_close_playback(v)
	voice_close_capture(v)
	if v.ctx_ok && v.ctx != nil {
		ma.context_uninit(v.ctx)
		v.ctx_ok = false
	}
	if v.ctx != nil {
		free(v.ctx)
		v.ctx = nil
	}
	delete(v.slots)
	device_list = {}
	if active_voice_engine == v do active_voice_engine = nil
	test_missing_engine = false
	v^ = {}
}

// The Voice settings, applied now: a change of mode or device opens or closes the devices
// at once, and the gain, sensitivity and volume change with no restart. Without
// initialization (a Sound not started, as a test's) this does nothing.
//
// This is also where the microphone test's keep-alive is checked: tab_voice calls
// voice_test_pump while the Voice tab is shown, and this runs every frame from main, so a
// test whose tab or page was left through a path without our hook stops here.
voice_engine_configure :: proc(v: ^Voice_Engine, config: ^res.Client_Config) {
	if !v.initialized do return
	now := time.tick_now()
	if v.test_active && time.tick_diff(v.test_seen, now) >= VOICE_TEST_KEEPALIVE do voice_test_stop(v)
	if v.test_error != .None && time.tick_diff(v.test_seen, now) >= VOICE_TEST_KEEPALIVE do v.test_error = .None
	if test_missing_engine && time.tick_diff(test_missing_seen, now) >= VOICE_TEST_KEEPALIVE do test_missing_engine = false

	mode := config.voice.mode
	in_name := config.voice.input_device
	out_name := config.voice.output_device
	in_len := min(len(in_name), VOICE_NAME_MAX)
	out_len := min(len(out_name), VOICE_NAME_MAX)

	mode_changed := !v.configured || v.mode != mode
	in_changed := in_len != v.in_len || string(v.in_name[:v.in_len]) != in_name[:in_len]
	out_changed := out_len != v.out_len || string(v.out_name[:v.out_len]) != out_name[:out_len]

	gain := clamp(config.voice.input_gain, 0, 200)
	v.gain = gain
	sync.atomic_store_explicit(&v.mon_gain, u32(gain), .Relaxed) // the monitor's copy, read by the capture callback
	v.sensitivity = clamp(config.voice.input_sensitivity, 0, 100)
	v.volume = clamp(config.voice.output_volume, 0, 100)

	// A different device ends the test (the monitor was for the old one) and clears a
	// failed test's error; a mode change alone clears the error but leaves a running test.
	if in_changed || out_changed {
		if v.test_active || v.test_error != .None do voice_test_stop(v)
	} else if mode_changed {
		v.test_error = .None
	}

	if mode_changed || in_changed || out_changed {
		v.configured = true
		v.mode = mode
		v.in_len = in_len
		copy(v.in_name[:in_len], in_name[:in_len])
		v.out_len = out_len
		copy(v.out_name[:out_len], out_name[:out_len])
		v.tried = time.tick_now()
		voice_apply(v, true)
		return
	}
	// A device that was missing may have been plugged in: try again now and then, quietly.
	capture_needed := mode == .Push_To_Talk || mode == .Open
	playback_needed := mode != .Off
	if (capture_needed && !v.cap_open) || (playback_needed && !v.play_open) {
		if time.tick_diff(v.tried, now) >= VOICE_RETRY {
			v.tried = now
			voice_enumerate(v.ctx)
			voice_apply(v, false)
		}
	}
}

// Whether the microphone's samples are wanted now (push-to-talk held, or open, and the
// line joined): the capture callback keeps them only while this is true. On the way in,
// and on the way out, the ring is emptied so a frame from before is never sent.
//
// While the microphone test runs, voice chat sends nothing: talking is held off and the
// capture ring is left alone (the test's samples have a ring of their own).
voice_engine_talk :: proc(v: ^Voice_Engine, talking: bool) {
	if !v.initialized do return
	if sync.atomic_load_explicit(&v.monitoring, .Acquire) != 0 {
		if v.was_talking {
			sync.atomic_store_explicit(&v.talking, 0, .Release)
			v.was_talking = false
		}
		return
	}
	if talking {
		if !v.was_talking {
			voice_drain_capture(v)
			sync.atomic_store_explicit(&v.talking, 1, .Release)
			v.was_talking = true
		}
	} else {
		if v.was_talking {
			sync.atomic_store_explicit(&v.talking, 0, .Release)
			v.was_talking = false
		}
		voice_drain_capture(v)
	}
}

// The next 20 ms frame the microphone captured, `out` 640 bytes of 16 kHz mono s16le with
// the gain applied; false when fewer than 320 samples are in hand (or no microphone).
//
// The sensitivity gate is applied here, on the send path: if the frame's loudest sample,
// after the gain, is below voice_gate_threshold(sensitivity), the frame is zeroed (sent as
// silence) rather than dropped, so the others still know the microphone is open while
// nothing quiet leaks out. False while the microphone test runs: nothing is sent then.
voice_engine_take :: proc(v: ^Voice_Engine, out: ^[network.VOICE_FRAME_BYTES]u8) -> bool {
	if !v.initialized || !v.cap_open do return false
	if sync.atomic_load_explicit(&v.monitoring, .Acquire) != 0 do return false
	read := sync.atomic_load_explicit(&v.cap_read, .Relaxed)
	write := sync.atomic_load_explicit(&v.cap_write, .Acquire)
	if write - read < u32(network.VOICE_FRAME_SAMPLES) do return false
	gain := v.gain
	peak := i32(0)
	for i in 0 ..< network.VOICE_FRAME_SAMPLES {
		scaled := voice_scale(v.cap_samples[(read + u32(i)) & VOICE_CAPTURE_MASK], gain)
		loudness := i32(scaled)
		if loudness < 0 do loudness = -loudness
		if loudness > peak do peak = loudness
		bits := u16(scaled)
		out[2 * i] = u8(bits & 0xFF)
		out[2 * i + 1] = u8(bits >> 8)
	}
	sync.atomic_store_explicit(&v.cap_read, read + u32(network.VOICE_FRAME_SAMPLES), .Release)
	if !voice_gate_open(v.sensitivity, peak) {
		for i in 0 ..< network.VOICE_FRAME_BYTES do out[i] = 0
	}
	return true
}

// One 20 ms frame heard from the player in `slot`: scaled by the volume and queued in
// that player's ring for the playback callback to mix. A frame the ring has no room for
// (the output stalled) is dropped.
voice_engine_hear :: proc(v: ^Voice_Engine, slot: int, data: []u8) {
	if !v.initialized || !v.play_open || slot < 0 || slot >= len(v.slots) do return
	if len(data) != network.VOICE_FRAME_BYTES do return
	s := &v.slots[slot]
	write := sync.atomic_load_explicit(&s.write, .Relaxed)
	read := sync.atomic_load_explicit(&s.read, .Acquire)
	if write - read + u32(network.VOICE_FRAME_SAMPLES) > u32(VOICE_PLAY_RING) do return
	vol := v.volume
	for i in 0 ..< network.VOICE_FRAME_SAMPLES {
		sample := i16(u16(data[2 * i]) | (u16(data[2 * i + 1]) << 8))
		s.samples[(write + u32(i)) & VOICE_PLAY_MASK] = voice_scale(sample, vol)
	}
	sync.atomic_store_explicit(&s.write, write + u32(network.VOICE_FRAME_SAMPLES), .Release)
	sync.atomic_add(&v.heard_frames, 1)
}

// The match is left (or started over): the microphone's ring is emptied, talking stops,
// and the playback callback drops everything queued for the players.
voice_engine_reset :: proc(v: ^Voice_Engine) {
	if !v.initialized do return
	sync.atomic_store_explicit(&v.talking, 0, .Release)
	v.was_talking = false
	voice_drain_capture(v)
	sync.atomic_add(&v.flush, 1)
}

// ---------------------------------------------------------------------------------
// The microphone test, from the main thread

// Starts the test: opens the selected devices if voice chat had them closed, starts the
// monitor afresh, and holds voice chat's send off. False, with test_error saying why, if
// a device couldn't be opened; the devices then return to the configured state.
@(private = "file")
voice_test_start :: proc(v: ^Voice_Engine) -> bool {
	if !v.initialized do return false
	if v.test_active do return true
	v.test_seen = time.tick_now()
	in_name := string(v.in_name[:v.in_len])
	out_name := string(v.out_name[:v.out_len])

	// The test uses the selected devices: with voice chat on they are open already; with
	// it Off (or after a failed attempt) they are opened just for the test.
	if v.cap_open && string(v.open_in[:v.open_in_len]) != in_name do voice_close_capture(v)
	if v.play_open && string(v.open_out[:v.open_out_len]) != out_name do voice_close_playback(v)
	if !v.cap_open do voice_open_capture(v, in_name, true)
	if !v.cap_open {
		v.test_error = .No_Microphone
		if v.mode == .Off do voice_close_playback(v)
		return false
	}
	if !v.play_open do voice_open_playback(v, out_name, true)
	if !v.play_open {
		v.test_error = .No_Output
		if v.mode == .Off || v.mode == .Listen_Only do voice_close_capture(v)
		return false
	}

	// The monitor starts from the newest samples; nothing is sent while it runs.
	v.test_error = .None
	sync.atomic_store_explicit(&v.talking, 0, .Release)
	v.was_talking = false
	voice_drain_capture(v)
	sync.atomic_add(&v.mon_restart, 1)
	sync.atomic_store_explicit(&v.monitoring, 1, .Release)
	v.test_active = true
	return true
}

// Stops the test: the monitor stops and the devices return to what voice chat's mode
// asks (Off closes the devices the test opened again). Any error is cleared.
@(private = "file")
voice_test_stop :: proc(v: ^Voice_Engine) {
	if !v.initialized do return
	was_running := v.test_active || sync.atomic_load_explicit(&v.monitoring, .Acquire) != 0
	v.test_active = false
	v.test_error = .None
	if !was_running do return
	sync.atomic_store_explicit(&v.monitoring, 0, .Release)
	sync.atomic_store_explicit(&v.talking, 0, .Release)
	v.was_talking = false
	voice_apply(v, false)
}

// What the engine has done so far: samples captured, samples played, frames heard, and
// captured samples dropped when the ring was full. For the log and a sanity check.
voice_engine_stats :: proc(v: ^Voice_Engine) -> Voice_Stats {
	return {
		capture_frames  = sync.atomic_load_explicit(&v.cap_frames_in, .Relaxed),
		playback_frames = sync.atomic_load_explicit(&v.play_frames_out, .Relaxed),
		heard_frames    = sync.atomic_load_explicit(&v.heard_frames, .Relaxed),
		dropped_samples = sync.atomic_load_explicit(&v.dropped_samples, .Relaxed),
	}
}

// ---------------------------------------------------------------------------------
// The helpers

// The main thread lets go of everything the microphone has captured but the match hasn't
// taken: the read end catches up with the callback's write end.
@(private = "file")
voice_drain_capture :: proc(v: ^Voice_Engine) {
	write := sync.atomic_load_explicit(&v.cap_write, .Acquire)
	sync.atomic_store_explicit(&v.cap_read, write, .Release)
}

// The send gate's threshold for `sensitivity` (0..100), in i16 sample units: 0 at 100
// (everything is sent). As sensitivity falls the threshold rises, reaching
// VOICE_GATE_MAX_PEAK at 0 (only the loudest speech passes). The curve is quiet^1.5 so
// the default 75 (1250) cuts quiet background while normal speech (a few thousand) gets
// through, and 0 (10000) still lets loud speech pass instead of being an effective mute.
voice_gate_threshold :: proc(sensitivity: i32) -> i32 {
	s := clamp(sensitivity, 0, 100)
	if s >= 100 do return 0
	quiet := f32(100 - s) / 100
	return i32(quiet * math.sqrt(quiet) * f32(VOICE_GATE_MAX_PEAK))
}

// Whether a frame whose loudest sample (after the gain) is `peak` is sent at
// `sensitivity`: always at 100; otherwise only when it reaches the threshold.
voice_gate_open :: proc(sensitivity: i32, peak: i32) -> bool {
	threshold := voice_gate_threshold(sensitivity)
	return threshold == 0 || peak >= threshold
}

// A sample scaled by a percent, 0 to 200, clipped to 16 bits. 100 leaves it as it was.
@(private = "file")
voice_scale :: proc "contextless" (sample: i16, percent: i32) -> i16 {
	return i16(clamp(i32(sample) * percent / 100, -32768, 32767))
}

// ---------------------------------------------------------------------------------
// Sound's face of the engine: what the match calls, on the client's Sound.

// The microphone sends while `talking` (push-to-talk held, or open, on a joined line).
voice_talk :: proc(s: ^Sound, talking: bool) {
	voice_engine_talk(&s.voice, talking)
}

// The next captured 20 ms frame, if one is in hand.
voice_capture :: proc(s: ^Sound, out: ^[network.VOICE_FRAME_BYTES]u8) -> bool {
	return voice_engine_take(&s.voice, out)
}

// A 20 ms frame heard from the player in `slot`, to mix into the voice output.
voice_hear :: proc(s: ^Sound, slot: int, data: []u8) {
	voice_engine_hear(&s.voice, slot, data)
}

// The match is left: drop what was captured and what was queued to play.
voice_clear :: proc(s: ^Sound) {
	voice_engine_reset(&s.voice)
}

// ---------------------------------------------------------------------------------
// Sound's face of the microphone test: what the Voice settings page calls, by package,
// since the menu doesn't hold the client's Sound.

// The "Test microphone" button: starts or stops the live monitor.
voice_test_set :: proc(on: bool) {
	if on {
		v := active_voice_engine
		if v == nil || !v.initialized {
			test_missing_engine = true
			test_missing_seen = time.tick_now()
			return
		}
		test_missing_engine = false
		voice_test_start(v)
		return
	}
	test_missing_engine = false
	if v := active_voice_engine; v != nil && v.initialized {
		voice_test_stop(v)
	}
}

// Called every frame by the Voice tab while it is shown: keeps the running test (and the
// error shown for a failed one) alive until the tab is left.
voice_test_pump :: proc() {
	now := time.tick_now()
	if test_missing_engine do test_missing_seen = now
	if v := active_voice_engine; v != nil && v.initialized {
		if v.test_active || v.test_error != .None do v.test_seen = now
	}
}

// Whether the microphone test is running now.
voice_testing :: proc() -> bool {
	v := active_voice_engine
	return v != nil && v.initialized && v.test_active
}

// The test's state for the Voice tab's status lines. While the test runs the names are
// the devices actually in use ("" is the system default); when it failed they are the
// configured ones.
voice_test_status :: proc() -> Voice_Test_Status {
	if test_missing_engine do return Voice_Test_Status{error = .Unavailable}
	v := active_voice_engine
	if v == nil || !v.initialized do return Voice_Test_Status{}
	st := Voice_Test_Status{
		active    = v.test_active,
		error     = v.test_error,
		input_ok  = v.cap_open,
		output_ok = v.play_open,
	}
	if !st.active && st.error == .None do return st
	if st.active {
		input := string(v.open_in[:v.open_in_len])
		if _, found := voice_device_id(.Input, input, false); !found do input = ""
		output := string(v.open_out[:v.open_out_len])
		if _, found := voice_device_id(.Output, output, false); !found do output = ""
		st.input_name = input
		st.output_name = output
	} else {
		st.input_name = string(v.in_name[:v.in_len])
		st.output_name = string(v.out_name[:v.out_len])
	}
	return st
}
