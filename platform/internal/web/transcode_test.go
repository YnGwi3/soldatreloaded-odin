package web

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

// TestClipTranscodeLimits pins the transcode timeout and output cap the upload handler
// relies on: 1080p30 clips get two minutes and the MP4 may be at most 64 MiB.
func TestClipTranscodeLimits(t *testing.T) {
	if clipVideoTranscodeTimeout != 120*time.Second {
		t.Errorf("clipVideoTranscodeTimeout = %s, want 120s", clipVideoTranscodeTimeout)
	}
	if maxClipVideoMP4Bytes != 64<<20 {
		t.Errorf("maxClipVideoMP4Bytes = %d, want 64 MiB", maxClipVideoMP4Bytes)
	}
}

func TestClipVideoFFmpegArgs(t *testing.T) {
	const (
		avi  = "/tmp/clip/video.avi"
		wav  = "/tmp/clip/voice.wav"
		game = "/tmp/clip/game.wav"
		out  = "/tmp/clip/out.mp4"
		base = "-hide_banner -loglevel error -nostdin -y -i " + avi
	)
	videoOpts := []string{
		"-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
		"-c:v", "libx264", "-preset", "fast", "-crf", "20", "-pix_fmt", "yuv420p",
		"-movflags", "+faststart",
	}
	mix := "[1:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=1.0[v];" +
		"[2:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=0.9[g];" +
		"[v][g]amix=inputs=2:duration=longest:normalize=0,alimiter=limit=0.95[a]"

	// Video only: no audio input, no -ss, no audio mapping, filter or encoder.
	wantVideoOnly := append([]string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", avi,
		"-map", "0:v:0",
	}, append(append([]string{}, videoOpts...), "-shortest", "-f", "mp4", out)...)
	if got := clipVideoFFmpegArgs(avi, "", "", out, 0); !reflect.DeepEqual(got, wantVideoOnly) {
		t.Errorf("video-only args:\n got: %q\nwant: %q", got, wantVideoOnly)
	}

	// Voice only: mux the voice WAV, no -ss at offset 0.
	wantVoice := append([]string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", avi,
		"-i", wav,
		"-map", "0:v:0", "-map", "1:a:0",
	}, append(append([]string{}, videoOpts...), "-c:a", "aac", "-b:a", "128k", "-shortest", "-f", "mp4", out)...)
	if got := clipVideoFFmpegArgs(avi, wav, "", out, 0); !reflect.DeepEqual(got, wantVoice) {
		t.Errorf("voice args at start 0:\n got: %q\nwant: %q", got, wantVoice)
	}

	// Game audio only: the second input, still mapped as 1:a:0.
	wantGame := append([]string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", avi,
		"-i", game,
		"-map", "0:v:0", "-map", "1:a:0",
	}, append(append([]string{}, videoOpts...), "-c:a", "aac", "-b:a", "128k", "-shortest", "-f", "mp4", out)...)
	if got := clipVideoFFmpegArgs(avi, "", game, out, 0); !reflect.DeepEqual(got, wantGame) {
		t.Errorf("game-only args:\n got: %q\nwant: %q", got, wantGame)
	}

	// Both tracks at an offset: -ss trims each input, then the mix maps [a].
	wantBoth := append([]string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", avi,
		"-ss", "1.500", "-i", wav,
		"-ss", "1.500", "-i", game,
		"-map", "0:v:0",
		"-filter_complex", mix,
		"-map", "[a]",
	}, append(append([]string{}, videoOpts...), "-c:a", "aac", "-b:a", "128k", "-shortest", "-f", "mp4", out)...)
	if got := clipVideoFFmpegArgs(avi, wav, game, out, 1500); !reflect.DeepEqual(got, wantBoth) {
		t.Errorf("voice+game args at start 1500ms:\n got: %q\nwant: %q", got, wantBoth)
	}

	// A negative start is treated as no offset rather than passed to ffmpeg; both audio
	// inputs still reach the mix.
	wantNegative := append([]string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", avi,
		"-i", wav, "-i", game,
		"-map", "0:v:0",
		"-filter_complex", mix,
		"-map", "[a]",
	}, append(append([]string{}, videoOpts...), "-c:a", "aac", "-b:a", "128k", "-shortest", "-f", "mp4", out)...)
	if got := clipVideoFFmpegArgs(avi, wav, game, out, -250); !reflect.DeepEqual(got, wantNegative) {
		t.Errorf("voice+game args at negative start:\n got: %q\nwant: %q", got, wantNegative)
	}

	// The output path is the last argument and -y precedes the input, so ffmpeg overwrites
	// only the temp output and never prompts.
	args := clipVideoFFmpegArgs(avi, wav, game, out, 1500)
	if args[len(args)-1] != out {
		t.Errorf("last arg = %q, want output %q", args[len(args)-1], out)
	}
	if idx := indexOfString(args, "-y"); idx < 0 || idx > indexOfString(args, "-i") {
		t.Errorf("-y at %d, want before the first -i at %d", idx, indexOfString(args, "-i"))
	}
	if idx := indexOfString(args, "-nostdin"); idx < 0 || idx > indexOfString(args, "-i") {
		t.Errorf("-nostdin at %d, want before the first -i at %d", idx, indexOfString(args, "-i"))
	}

	// Millisecond -> seconds formatting for -ss.
	for _, tc := range []struct {
		ms   int
		want string
	}{
		{0, "0.000"}, {1500, "1.500"}, {1234, "1.234"}, {120000, "120.000"}, {-50, "0.000"},
	} {
		if got := clipVideoStartSeconds(tc.ms); got != tc.want {
			t.Errorf("clipVideoStartSeconds(%d) = %q, want %q", tc.ms, got, tc.want)
		}
	}
}

func indexOfString(list []string, want string) int {
	for i, item := range list {
		if item == want {
			return i
		}
	}
	return -1
}

// clipFakeFFmpeg writes an executable shell script standing in for ffmpeg. The script
// records its arguments to argsFile and then runs body (usually writing the output file,
// which is the last argument, via "$last").
func clipFakeFFmpeg(t *testing.T, dir, name, argsFile, body string) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("fake ffmpeg script test needs a POSIX shell")
	}
	script := filepath.Join(dir, name)
	content := fmt.Sprintf("#!/bin/sh\nprintf '%%s\\n' \"$@\" > %q\nfor last do :; done\n%s\n", argsFile, body)
	if err := os.WriteFile(script, []byte(content), 0o755); err != nil {
		t.Fatal(err)
	}
	return script
}

func TestTranscodeClipVideoFakeFFmpeg(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("fake ffmpeg script test needs a POSIX shell")
	}
	dir := t.TempDir()
	avi := clipTestAVI("frames")
	voice := []byte("RIFF\x24\x00\x00\x00WAVEfmt data")
	game := []byte("RIFF\x24\x00\x00\x00WAVEfmt game data")
	ctx := context.Background()

	// --- success: args reach ffmpeg, the output is read and the temp dir is cleaned up ---
	argsFile := filepath.Join(dir, "args.txt")
	script := clipFakeFFmpeg(t, dir, "ffmpeg-ok", argsFile, `printf 'FAKEMP4-BYTES' > "$last"`)
	mp4, err := transcodeClipVideo(ctx, script, avi, voice, game, 2500)
	if err != nil {
		t.Fatalf("transcode with fake ffmpeg: %v", err)
	}
	if string(mp4) != "FAKEMP4-BYTES" {
		t.Fatalf("transcode output = %q, want the bytes written to out.mp4", mp4)
	}
	rawArgs, err := os.ReadFile(argsFile)
	if err != nil {
		t.Fatalf("read recorded args: %v", err)
	}
	args := strings.Split(strings.TrimSpace(string(rawArgs)), "\n")
	if len(args) < 10 || args[0] != "-hide_banner" {
		t.Fatalf("recorded args look wrong: %q", args)
	}
	aviPath := args[indexOfString(args, "-i")+1]
	wavPath, gamePath := "", ""
	for i, a := range args {
		if strings.HasSuffix(a, string(filepath.Separator)+"voice.wav") {
			wavPath = a
		}
		if strings.HasSuffix(a, string(filepath.Separator)+"game.wav") {
			gamePath = a
		}
		_ = i
	}
	outPath := args[len(args)-1]
	if !strings.HasSuffix(aviPath, string(filepath.Separator)+"video.avi") {
		t.Errorf("ffmpeg video input = %q, want the temp video.avi", aviPath)
	}
	if wavPath == "" || gamePath == "" {
		t.Errorf("ffmpeg audio inputs = voice %q game %q, want temp voice.wav and game.wav", wavPath, gamePath)
	}
	if !strings.HasSuffix(outPath, string(filepath.Separator)+"clip.mp4") {
		t.Errorf("ffmpeg output = %q, want the temp clip.mp4", outPath)
	}
	if !strings.Contains(strings.Join(args, " "), "-ss 2.500 -i "+wavPath) || !strings.Contains(strings.Join(args, " "), "-ss 2.500 -i "+gamePath) {
		t.Errorf("-ss/audio ordering wrong: %q", args)
	}
	if idx := indexOfString(args, "-i"); idx < 0 || args[idx+1] != aviPath {
		t.Errorf("first -i is not the AVI: %q", args)
	}
	for _, want := range []string{"-map", "0:v:0", "-map", "[a]", "-filter_complex", "-c:v", "libx264", "-preset", "fast", "-crf", "20", "-pix_fmt", "yuv420p", "-movflags", "+faststart", "-c:a", "aac", "-b:a", "128k", "-shortest", "-f", "mp4"} {
		if indexOfString(args, want) < 0 {
			t.Errorf("ffmpeg args missing %q: %q", want, args)
		}
	}
	// Both audio tracks are trimmed and fed to the mix.
	if strings.Count(strings.Join(args, " "), "-ss 2.500") != 2 || !strings.Contains(strings.Join(args, " "), "[1:a]") || !strings.Contains(strings.Join(args, " "), "[2:a]") {
		t.Errorf("ffmpeg mix args wrong: %q", args)
	}
	// The temporary directory holding the AVI/WAV/MP4 is removed after the call.
	if _, err := os.Stat(filepath.Dir(aviPath)); !os.IsNotExist(err) {
		t.Errorf("temp dir %s was not removed after transcoding (err %v)", filepath.Dir(aviPath), err)
	}

	// --- no voice: -ss and the audio input/mapping/encoder are absent ---
	argsFile2 := filepath.Join(dir, "args-video-only.txt")
	script2 := clipFakeFFmpeg(t, dir, "ffmpeg-video-only", argsFile2, `printf 'VIDEOONLY' > "$last"`)
	mp4, err = transcodeClipVideo(ctx, script2, avi, nil, nil, 2500)
	if err != nil || string(mp4) != "VIDEOONLY" {
		t.Fatalf("video-only fake transcode: %q, %v", mp4, err)
	}
	rawArgs, _ = os.ReadFile(argsFile2)
	args = strings.Split(strings.TrimSpace(string(rawArgs)), "\n")
	for _, unwanted := range []string{"-ss", "-c:a", "aac", "1:a:0", "-filter_complex"} {
		if indexOfString(args, unwanted) >= 0 {
			t.Errorf("video-only ffmpeg args unexpectedly contain %q: %q", unwanted, args)
		}
	}
	for _, a := range args {
		if strings.HasSuffix(a, "voice.wav") {
			t.Errorf("video-only ffmpeg args unexpectedly reference a WAV: %q", args)
		}
	}

	// --- missing binary: an error, never a panic ---
	if _, err := transcodeClipVideo(ctx, filepath.Join(dir, "no-such-ffmpeg"), avi, nil, nil, 0); err == nil {
		t.Error("transcode with a missing ffmpeg binary succeeded, want an error")
	} else if !strings.Contains(err.Error(), "ffmpeg") {
		t.Errorf("missing ffmpeg error = %v, want it to mention ffmpeg", err)
	}

	// --- failing ffmpeg: stderr is surfaced in the error ---
	failing := clipFakeFFmpeg(t, dir, "ffmpeg-fails", filepath.Join(dir, "args-fail.txt"), `echo "Invalid data found when processing input" >&2; exit 3`)
	if _, err := transcodeClipVideo(ctx, failing, avi, nil, nil, 0); err == nil {
		t.Error("failing ffmpeg succeeded, want an error")
	} else if !strings.Contains(err.Error(), "Invalid data found") {
		t.Errorf("failing ffmpeg error = %v, want it to include ffmpeg's stderr", err)
	}

	// --- empty output is rejected ---
	empty := clipFakeFFmpeg(t, dir, "ffmpeg-empty", filepath.Join(dir, "args-empty.txt"), `: > "$last"`)
	if _, err := transcodeClipVideo(ctx, empty, avi, nil, nil, 0); err == nil || !strings.Contains(err.Error(), "empty") {
		t.Errorf("empty ffmpeg output: err = %v, want an empty-output error", err)
	}

	// --- output above the 64 MiB cap is rejected ---
	tooBig := clipFakeFFmpeg(t, dir, "ffmpeg-big", filepath.Join(dir, "args-big.txt"),
		fmt.Sprintf(`head -c %d /dev/zero > "$last"`, maxClipVideoMP4Bytes+1))
	if _, err := transcodeClipVideo(ctx, tooBig, avi, nil, nil, 0); err == nil || !strings.Contains(err.Error(), "too large") {
		t.Errorf("oversized ffmpeg output: err = %v, want a too-large error", err)
	}

	// --- no input video is an error before ffmpeg runs ---
	if _, err := transcodeClipVideo(ctx, script, nil, nil, nil, 0); err == nil {
		t.Error("transcode with no AVI succeeded, want an error")
	}
}

// clipRunFFmpeg runs an ffmpeg command for generating test sources.
func clipRunFFmpeg(ffmpegPath string, args ...string) error {
	cmd := exec.Command(ffmpegPath, append([]string{"-hide_banner", "-loglevel", "error", "-y"}, args...)...)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("%v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

// clipProbeMP4 writes mp4 to a temp file and runs ffprobe, returning the stream/format
// text and the container duration in seconds.
func clipProbeMP4(t *testing.T, ffprobePath, dir, name string, mp4 []byte) (streams string, duration float64) {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, mp4, 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(ffprobePath,
		"-v", "error",
		"-show_entries", "stream=codec_type,codec_name,width,height,channels,sample_rate",
		"-show_entries", "format=duration",
		"-of", "default=noprint_wrappers=1",
		path,
	).CombinedOutput()
	if err != nil {
		t.Fatalf("ffprobe %s: %v: %s", name, err, out)
	}
	text := string(out)
	for _, line := range strings.Split(text, "\n") {
		if strings.HasPrefix(line, "duration=") {
			duration, _ = strconv.ParseFloat(strings.TrimSpace(strings.TrimPrefix(line, "duration=")), 64)
		}
	}
	return text, duration
}

func TestTranscodeClipVideoRealFFmpeg(t *testing.T) {
	ffmpegPath, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg is not installed")
	}
	encoders, err := exec.Command(ffmpegPath, "-hide_banner", "-encoders").CombinedOutput()
	if err != nil || !strings.Contains(string(encoders), "libx264") || !strings.Contains(string(encoders), " aac ") {
		t.Skip("ffmpeg lacks the libx264 or aac encoder")
	}
	ffprobePath, err := exec.LookPath("ffprobe")
	if err != nil {
		t.Skip("ffprobe is not installed")
	}

	dir := t.TempDir()
	aviPath := filepath.Join(dir, "src.avi")
	oddPath := filepath.Join(dir, "odd.avi")
	wavPath := filepath.Join(dir, "voice.wav")
	gamePath := filepath.Join(dir, "game.wav")

	// 2 s 160x120 MJPEG AVI, a 1 s 161x121 (odd) AVI and a 2 s 16 kHz mono PCM WAV.
	if err := clipRunFFmpeg(ffmpegPath,
		"-f", "lavfi", "-i", "testsrc=size=160x120:rate=15:duration=2",
		"-c:v", "mjpeg", "-q:v", "5", "-f", "avi", aviPath); err != nil {
		t.Skipf("ffmpeg cannot generate the MJPEG AVI test source: %v", err)
	}
	if err := clipRunFFmpeg(ffmpegPath,
		"-f", "lavfi", "-i", "testsrc=size=161x121:rate=15:duration=1",
		"-c:v", "mjpeg", "-pix_fmt", "yuvj444p", "-q:v", "5", "-f", "avi", oddPath); err != nil {
		t.Skipf("ffmpeg cannot generate the odd-size MJPEG AVI test source: %v", err)
	}
	if err := clipRunFFmpeg(ffmpegPath,
		"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000:duration=2",
		"-ac", "1", "-c:a", "pcm_s16le", wavPath); err != nil {
		t.Skipf("ffmpeg cannot generate the WAV test source: %v", err)
	}
	if err := clipRunFFmpeg(ffmpegPath,
		"-f", "lavfi", "-i", "sine=frequency=220:sample_rate=48000:duration=2",
		"-ac", "2", "-c:a", "pcm_s16le", gamePath); err != nil {
		t.Skipf("ffmpeg cannot generate the game-audio WAV test source: %v", err)
	}
	avi, err := os.ReadFile(aviPath)
	if err != nil {
		t.Fatal(err)
	}
	odd, err := os.ReadFile(oddPath)
	if err != nil {
		t.Fatal(err)
	}
	voice, err := os.ReadFile(wavPath)
	if err != nil {
		t.Fatal(err)
	}
	game, err := os.ReadFile(gamePath)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	// --- AVI + WAV, full length: H.264 + AAC, faststart puts moov before mdat ---
	mp4, err := transcodeClipVideo(ctx, ffmpegPath, avi, voice, nil, 0)
	if err != nil {
		t.Fatalf("real transcode (avi+voice): %v", err)
	}
	if len(mp4) < 12 || string(mp4[4:8]) != "ftyp" {
		t.Fatalf("transcoded output is not an MP4 (first bytes % x)", mp4[:minInt(len(mp4), 12)])
	}
	moovAt, mdatAt := bytes.Index(mp4, []byte("moov")), bytes.Index(mp4, []byte("mdat"))
	if moovAt < 0 || mdatAt < 0 || moovAt > mdatAt {
		t.Errorf("+faststart not applied: moov at %d, mdat at %d", moovAt, mdatAt)
	}
	streams, duration := clipProbeMP4(t, ffprobePath, dir, "full.mp4", mp4)
	for _, want := range []string{"codec_name=h264", "codec_type=video", "codec_name=aac", "codec_type=audio", "width=160", "height=120"} {
		if !strings.Contains(streams, want) {
			t.Errorf("full transcode probe missing %q:\n%s", want, streams)
		}
	}
	if duration < 1.8 || duration > 2.3 {
		t.Errorf("full transcode duration = %.3fs, want about 2s", duration)
	}

	// --- video_start_ms=1000 trims the voice WAV, so the muxed output is shorter ---
	trimmed, err := transcodeClipVideo(ctx, ffmpegPath, avi, voice, nil, 1000)
	if err != nil {
		t.Fatalf("real transcode (avi+voice, start 1000ms): %v", err)
	}
	streams, duration = clipProbeMP4(t, ffprobePath, dir, "trimmed.mp4", trimmed)
	if !strings.Contains(streams, "codec_name=h264") || !strings.Contains(streams, "codec_name=aac") {
		t.Errorf("trimmed transcode probe missing h264/aac:\n%s", streams)
	}
	if duration < 0.7 || duration > 1.3 {
		t.Errorf("trimmed transcode duration = %.3fs, want about 1s (audio trimmed by 1s)", duration)
	}

	// --- voice + game audio: mixed stereo 48 kHz AAC, same length as the video ---
	both, err := transcodeClipVideo(ctx, ffmpegPath, avi, voice, game, 0)
	if err != nil {
		t.Fatalf("real transcode (avi+voice+game): %v", err)
	}
	streams, duration = clipProbeMP4(t, ffprobePath, dir, "both.mp4", both)
	for _, want := range []string{"codec_name=h264", "codec_name=aac", "codec_type=audio", "channels=2", "sample_rate=48000"} {
		if !strings.Contains(streams, want) {
			t.Errorf("voice+game transcode probe missing %q:\n%s", want, streams)
		}
	}
	if duration < 1.8 || duration > 2.3 {
		t.Errorf("voice+game transcode duration = %.3fs, want about 2s", duration)
	}

	// The mix is trimmed by video_start_ms just like the voice alone.
	bothTrimmed, err := transcodeClipVideo(ctx, ffmpegPath, avi, voice, game, 1000)
	if err != nil {
		t.Fatalf("real transcode (avi+voice+game, start 1000ms): %v", err)
	}
	streams, duration = clipProbeMP4(t, ffprobePath, dir, "both-trimmed.mp4", bothTrimmed)
	if !strings.Contains(streams, "codec_name=aac") || !strings.Contains(streams, "channels=2") {
		t.Errorf("trimmed voice+game probe missing stereo aac:\n%s", streams)
	}
	if duration < 0.7 || duration > 1.3 {
		t.Errorf("trimmed voice+game duration = %.3fs, want about 1s", duration)
	}

	// --- game audio only: still an AAC stereo track ---
	gameOnly, err := transcodeClipVideo(ctx, ffmpegPath, avi, nil, game, 0)
	if err != nil {
		t.Fatalf("real transcode (game only): %v", err)
	}
	streams, _ = clipProbeMP4(t, ffprobePath, dir, "game-only.mp4", gameOnly)
	for _, want := range []string{"codec_name=aac", "channels=2", "sample_rate=48000"} {
		if !strings.Contains(streams, want) {
			t.Errorf("game-only transcode probe missing %q:\n%s", want, streams)
		}
	}

	// --- no voice: video-only MP4, no audio stream ---
	videoOnly, err := transcodeClipVideo(ctx, ffmpegPath, avi, nil, nil, 0)
	if err != nil {
		t.Fatalf("real transcode (video only): %v", err)
	}
	streams, _ = clipProbeMP4(t, ffprobePath, dir, "video-only.mp4", videoOnly)
	if !strings.Contains(streams, "codec_name=h264") {
		t.Errorf("video-only probe missing h264:\n%s", streams)
	}
	if strings.Contains(streams, "codec_type=audio") || strings.Contains(streams, "codec_name=aac") {
		t.Errorf("video-only transcode unexpectedly has audio:\n%s", streams)
	}

	// --- odd source dimensions (161x121) are scaled to even ones for yuv420p ---
	oddMP4, err := transcodeClipVideo(ctx, ffmpegPath, odd, nil, nil, 0)
	if err != nil {
		t.Fatalf("real transcode (odd dimensions): %v", err)
	}
	streams, _ = clipProbeMP4(t, ffprobePath, dir, "odd.mp4", oddMP4)
	if !strings.Contains(streams, "codec_name=h264") || !strings.Contains(streams, "width=160") || !strings.Contains(streams, "height=120") {
		t.Errorf("odd-dimension transcode probe:\n%s", streams)
	}
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}
