package sound

// Voice chat: 16 kHz mono signed 16-bit PCM, 20 ms a frame (320 samples, 640 bytes), on
// miniaudio. One capture device and one playback device, opened only while voice chat is
// on (not Off); the microphone's samples sit in a lock-free ring for the match to take as
// 20 ms frames, and each other player's frames go into a ring of their own for the
// playback callback to mix into the output.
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

// How often devices that were missing are tried again (only while voice chat is on).
VOICE_RETRY :: 5 * time.Second

// Which picker a device list is for.
Voice_Device_Kind :: enum {
	Input,
	Output,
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

// The microphone's frames: kept only while talking, appended to the capture ring. Never
// blocks on the main thread; a full ring drops the samples that don't fit.
@(private = "file")
voice_capture_callback :: proc "c" (pDevice: ^ma.device, pOutput, pInput: rawptr, frameCount: u32) {
	v := (^Voice_Engine)(pDevice.pUserData)
	if v == nil || pInput == nil || frameCount == 0 do return
	if sync.atomic_load_explicit(&v.talking, .Acquire) == 0 do return
	sync.atomic_add(&v.cap_frames_in, u64(frameCount))

	input := ([^]i16)(pInput)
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

// The output: every player's ring mixed sample by sample, clipped, scaled already by the
// volume as the frames were queued.
@(private = "file")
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
		out[i] = i16(clamp(sum, -32768, 32767))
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

// The devices as the settings now say: Off closes both; otherwise one whose device name
// changed is opened anew, and one that isn't open is tried.
@(private = "file")
voice_apply :: proc(v: ^Voice_Engine, log_failures: bool) {
	if v.mode == .Off {
		voice_close_playback(v)
		voice_close_capture(v)
		return
	}
	in_name := string(v.in_name[:v.in_len])
	out_name := string(v.out_name[:v.out_len])
	if v.cap_open && string(v.open_in[:v.open_in_len]) != in_name do voice_close_capture(v)
	if v.play_open && string(v.open_out[:v.open_out_len]) != out_name do voice_close_playback(v)
	if !v.cap_open do voice_open_capture(v, in_name, log_failures)
	if !v.play_open do voice_open_playback(v, out_name, log_failures)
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
	v.volume = 80

	device_list = {}
	device_list.ctx = v.ctx
	voice_enumerate(v.ctx)
	v.initialized = true
	log.infof("voice chat: %d microphone%s and %d output device%s", device_list.input_count, "" if device_list.input_count == 1 else "s", device_list.output_count, "" if device_list.output_count == 1 else "s")
	return true
}

voice_engine_destroy :: proc(v: ^Voice_Engine) {
	if !v.initialized do return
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
	v^ = {}
}

// The Voice settings, applied now: a change of mode or device opens or closes the devices
// at once, and the gain and volume change with no restart. Without initialization (a
// Sound not started, as a test's) this does nothing.
voice_engine_configure :: proc(v: ^Voice_Engine, config: ^res.Client_Config) {
	if !v.initialized do return
	mode := config.voice.mode
	in_name := config.voice.input_device
	out_name := config.voice.output_device
	in_len := min(len(in_name), VOICE_NAME_MAX)
	out_len := min(len(out_name), VOICE_NAME_MAX)

	mode_changed := !v.configured || v.mode != mode
	in_changed := in_len != v.in_len || string(v.in_name[:v.in_len]) != in_name[:in_len]
	out_changed := out_len != v.out_len || string(v.out_name[:v.out_len]) != out_name[:out_len]

	v.gain = clamp(config.voice.input_gain, 0, 200)
	v.volume = clamp(config.voice.output_volume, 0, 100)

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
	if mode != .Off && (!v.cap_open || !v.play_open) {
		now := time.tick_now()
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
voice_engine_talk :: proc(v: ^Voice_Engine, talking: bool) {
	if !v.initialized do return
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
voice_engine_take :: proc(v: ^Voice_Engine, out: ^[network.VOICE_FRAME_BYTES]u8) -> bool {
	if !v.initialized || !v.cap_open do return false
	read := sync.atomic_load_explicit(&v.cap_read, .Relaxed)
	write := sync.atomic_load_explicit(&v.cap_write, .Acquire)
	if write - read < u32(network.VOICE_FRAME_SAMPLES) do return false
	gain := v.gain
	for i in 0 ..< network.VOICE_FRAME_SAMPLES {
		bits := u16(voice_scale(v.cap_samples[(read + u32(i)) & VOICE_CAPTURE_MASK], gain))
		out[2 * i] = u8(bits & 0xFF)
		out[2 * i + 1] = u8(bits >> 8)
	}
	sync.atomic_store_explicit(&v.cap_read, read + u32(network.VOICE_FRAME_SAMPLES), .Release)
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

// A sample scaled by a percent, 0 to 200, clipped to 16 bits. 100 leaves it as it was.
@(private = "file")
voice_scale :: proc(sample: i16, percent: i32) -> i16 {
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
