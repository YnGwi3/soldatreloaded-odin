package sound

import "core:sync"
import "core:testing"

import ma "vendor:miniaudio"

import network "../../../core/network"

// The microphone sensitivity gate, on its own: the thresholds and what passes at them,
// and the send path's gate in voice_engine_take. No audio device is touched.

@(test)
voice_sensitivity_gate :: proc(t: ^testing.T) {
	// 100 has no gate: even silence is transmitted.
	testing.expect_value(t, voice_gate_threshold(100), i32(0))
	testing.expect(t, voice_gate_open(100, 0), "100 transmits everything, silence included")

	// The default lets normal speech through and cuts quiet background.
	default := voice_gate_threshold(75)
	testing.expect(t, default > 0, "the default has a gate")
	testing.expect(t, voice_gate_open(75, 3000), "normal speech passes at the default")
	testing.expect(t, !voice_gate_open(75, default - 1), "a peak just under the default's threshold is cut")

	// Lowering the sensitivity raises the gate, up to only the loudest at 0.
	testing.expect(t, voice_gate_threshold(0) > voice_gate_threshold(25), "0 is stricter than 25")
	testing.expect(t, voice_gate_threshold(25) > voice_gate_threshold(50), "25 is stricter than 50")
	testing.expect(t, voice_gate_threshold(50) > voice_gate_threshold(75), "50 is stricter than 75")
	testing.expect(t, voice_gate_threshold(75) > voice_gate_threshold(100), "75 is stricter than 100")
	testing.expect(t, !voice_gate_open(0, 20000), "ordinary speech is cut at 0")
	testing.expect(t, voice_gate_open(0, 32000), "the loudest passes at 0")

	// Out of range is held to the range.
	testing.expect_value(t, voice_gate_threshold(-20), voice_gate_threshold(0))
	testing.expect_value(t, voice_gate_threshold(250), voice_gate_threshold(100))
}

@(private = "file")
gate_frame_silent :: proc(frame: ^[network.VOICE_FRAME_BYTES]u8) -> bool {
	for b in frame^ do if b != 0 do return false
	return true
}

@(private = "file")
gate_frame_peak :: proc(frame: ^[network.VOICE_FRAME_BYTES]u8) -> i32 {
	peak := i32(0)
	for i in 0 ..< network.VOICE_FRAME_SAMPLES {
		s := i32(i16(u16(frame[2 * i]) | (u16(frame[2 * i + 1]) << 8)))
		if s < 0 do s = -s
		if s > peak do peak = s
	}
	return peak
}

// A ready capture ring with one 20 ms frame of alternating +amplitude / -amplitude.
@(private = "file")
gate_engine :: proc(v: ^Voice_Engine, amplitude: i16, sensitivity, gain: i32) {
	v^ = {}
	v.initialized = true
	v.cap_open = true
	v.gain = gain
	v.sensitivity = sensitivity
	for i in 0 ..< network.VOICE_FRAME_SAMPLES {
		v.cap_samples[i] = amplitude if i % 2 == 0 else -amplitude
	}
	sync.atomic_store_explicit(&v.cap_write, u32(network.VOICE_FRAME_SAMPLES), .Release)
	sync.atomic_store_explicit(&v.cap_read, 0, .Release)
}

@(test)
voice_send_gate :: proc(t: ^testing.T) {
	frame: [network.VOICE_FRAME_BYTES]u8
	v: Voice_Engine

	// A quiet frame at the default is sent as silence, but still taken (the stream goes on).
	gate_engine(&v, 1000, 75, 100)
	testing.expect(t, voice_engine_take(&v, &frame), "a gated frame is still taken")
	testing.expect(t, gate_frame_silent(&frame), "a peak under the threshold is sent as silence")

	// The same quiet frame passes once the gain lifts it over the threshold...
	gate_engine(&v, 1000, 75, 200)
	testing.expect(t, voice_engine_take(&v, &frame), "a loud-enough frame is taken")
	testing.expect(t, !gate_frame_silent(&frame), "the gain is applied before the gate")
	testing.expect_value(t, gate_frame_peak(&frame), i32(2000))

	// ...and normal speech passes at the default with no extra gain.
	gate_engine(&v, 3000, 75, 100)
	testing.expect(t, voice_engine_take(&v, &frame), "normal speech is taken")
	testing.expect_value(t, gate_frame_peak(&frame), i32(3000))

	// 100 transmits anything, even a very quiet frame.
	gate_engine(&v, 50, 100, 100)
	testing.expect(t, voice_engine_take(&v, &frame), "100 transmits a quiet frame")
	testing.expect_value(t, gate_frame_peak(&frame), i32(50))

	// 0 cuts ordinary speech and passes only the loudest.
	gate_engine(&v, 20000, 0, 100)
	testing.expect(t, voice_engine_take(&v, &frame), "0 still takes the frame")
	testing.expect(t, gate_frame_silent(&frame), "0 cuts ordinary speech")
	gate_engine(&v, 31000, 0, 100)
	testing.expect(t, voice_engine_take(&v, &frame), "0 takes the loud frame")
	testing.expect_value(t, gate_frame_peak(&frame), i32(31000))
}

@(test)
voice_test_blocks_chat_send :: proc(t: ^testing.T) {
	// While the microphone test runs, the match's voice chat takes no frames and holds
	// talking off: the microphone belongs to the monitor.
	v: Voice_Engine
	gate_engine(&v, 5000, 75, 100)
	sync.atomic_store_explicit(&v.monitoring, 1, .Release)
	voice_engine_talk(&v, true)
	testing.expect_value(t, sync.atomic_load_explicit(&v.talking, .Acquire), u32(0))
	frame: [network.VOICE_FRAME_BYTES]u8
	testing.expect(t, !voice_engine_take(&v, &frame), "no voice chat frame is taken during the test")

	// With the test off, talking and taking work again.
	sync.atomic_store_explicit(&v.monitoring, 0, .Release)
	voice_engine_talk(&v, true)
	testing.expect_value(t, sync.atomic_load_explicit(&v.talking, .Acquire), u32(1))
	gate_engine(&v, 5000, 75, 100)
	testing.expect(t, voice_engine_take(&v, &frame), "a frame is taken again")
	voice_engine_talk(&v, false)
	testing.expect_value(t, sync.atomic_load_explicit(&v.talking, .Acquire), u32(0))
}

// The audio callbacks can be driven directly, with no device: a stack ma.device carries
// only the engine pointer they read.
@(private = "file")
monitor_capture :: proc(v: ^Voice_Engine, samples: []i16) {
	d := new(ma.device)
	defer free(d)
	d.pUserData = v
	voice_capture_callback(d, nil, raw_data(samples), u32(len(samples)))
}

@(private = "file")
monitor_playback :: proc(v: ^Voice_Engine, out: []i16) {
	d := new(ma.device)
	defer free(d)
	d.pUserData = v
	voice_playback_callback(d, raw_data(out), nil, u32(len(out)))
}

@(private = "file")
monitor_engine :: proc(v: ^Voice_Engine, gain: i32) {
	v^ = {}
	v.initialized = true
	v.slots = make([]Voice_Slot, 1) // the playback callback needs its slots
	v.gain = gain
	v.mon_gain = u32(gain)
	v.sensitivity = 0 // the monitor must bypass the gate, even at its strictest
}

@(private = "file")
monitor_frames :: proc(value: i16) -> [network.VOICE_FRAME_SAMPLES]i16 {
	frames: [network.VOICE_FRAME_SAMPLES]i16
	for i in 0 ..< len(frames) do frames[i] = value
	return frames
}

@(test)
voice_test_monitor_ring :: proc(t: ^testing.T) {
	v: Voice_Engine
	monitor_engine(&v, 100)
	defer delete(v.slots)

	// The test starts: the monitor is on, voice chat's send is off, and the playback
	// callback is told to start afresh (as voice_test_start does).
	sync.atomic_add(&v.mon_restart, 1)
	sync.atomic_store_explicit(&v.monitoring, 1, .Release)
	out: [network.VOICE_FRAME_SAMPLES]i16
	monitor_playback(&v, out[:])
	testing.expect_value(t, out[0], i16(0))

	// Two quiet frames (the prebuffer) go only to the monitor ring, never to voice chat's
	// capture ring, and play straight through: gain applied, sensitivity bypassed.
	quiet := monitor_frames(300)
	monitor_capture(&v, quiet[:])
	monitor_capture(&v, quiet[:])
	testing.expect_value(t, sync.atomic_load_explicit(&v.cap_write, .Acquire), u32(0))
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(300))
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(300))

	// The gain applies to the monitor, and running dry plays silence, not old samples.
	v.mon_gain = 200
	loud := monitor_frames(1000)
	monitor_capture(&v, loud[:])
	monitor_capture(&v, loud[:])
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(2000))
	monitor_playback(&v, out[:])
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(0))

	// A new test jumps to the newest samples: a tail fed before the restart is dropped.
	v.mon_gain = 100
	tail := monitor_frames(700)
	monitor_capture(&v, tail[:])
	monitor_capture(&v, tail[:])
	sync.atomic_add(&v.mon_restart, 1)
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(0))
	fresh := monitor_frames(500)
	monitor_capture(&v, fresh[:])
	monitor_capture(&v, fresh[:])
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(500))

	// With the monitor off, the callbacks leave the monitor ring alone; talking feeds the
	// capture ring again.
	sync.atomic_store_explicit(&v.monitoring, 0, .Release)
	mon_write := sync.atomic_load_explicit(&v.mon_write, .Acquire)
	monitor_capture(&v, fresh[:])
	testing.expect_value(t, sync.atomic_load_explicit(&v.mon_write, .Acquire), mon_write)
	sync.atomic_store_explicit(&v.talking, 1, .Release)
	monitor_capture(&v, fresh[:])
	testing.expect_value(t, sync.atomic_load_explicit(&v.cap_write, .Acquire), u32(network.VOICE_FRAME_SAMPLES))
	testing.expect_value(t, sync.atomic_load_explicit(&v.mon_write, .Acquire), mon_write)
	monitor_playback(&v, out[:])
	for s in out do testing.expect_value(t, s, i16(0))
}

@(test)
voice_test_without_engine :: proc(t: ^testing.T) {
	// These tests run with no Sound started: the button says plainly that the engine is
	// unavailable, and leaving the tab clears it.
	testing.expect(t, !voice_testing(), "no engine, no running test")
	voice_test_set(true)
	testing.expect_value(t, voice_test_status().error, Voice_Test_Error.Unavailable)
	testing.expect_value(t, voice_test_status().active, false)
	voice_test_pump()
	testing.expect_value(t, voice_test_status().error, Voice_Test_Error.Unavailable)
	voice_test_set(false)
	testing.expect_value(t, voice_test_status().error, Voice_Test_Error.None)
}
