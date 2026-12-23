package web

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Clip video transcoding. The game client records an MJPEG AVI (at most 30 s, up to
// 1920 px wide and 30 fps) and uploads it beside the demo, the match voice and the game's
// own sounds; the website cannot play AVI, so the platform turns it into an H.264/AAC MP4
// with ffmpeg. A transcode is best-effort: a missing ffmpeg or a failed encode never
// fails the upload, the clip is just stored without a web video (HasVideo false).
const (
	// clipVideoTranscodeTimeout bounds one ffmpeg run; a 30 s 1080p30 clip needs some
	// room on a small server, and the timeout stops a bad input from holding a request
	// open.
	clipVideoTranscodeTimeout = 120 * time.Second
	// clipAudioMixRate is the sample rate the voice and game tracks are mixed at.
	clipAudioMixRate = 48000
	// maxClipVideoMP4Bytes bounds the transcoded output; an H.264 CRF 20 encode of the
	// MJPEG source is normally far smaller, so anything past 64 MiB means something went
	// wrong.
	maxClipVideoMP4Bytes = 64 << 20
	// clipVideoStderrBytes is how much ffmpeg stderr is kept for the warning log.
	clipVideoStderrBytes = 8 << 10
)

// clipVideoTranscodeFunc turns an uploaded MJPEG AVI, the optional 16 kHz mono voice WAV
// and the optional 48 kHz stereo game-audio WAV (both trimmed by startMS when the video
// covers only the end of a longer clip) into web-playable MP4 bytes. It is a function
// type so tests can stub the ffmpeg call.
type clipVideoTranscodeFunc func(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error)

// clipVideoTranscoder is the transcoder the upload handler calls. Tests replace it with a
// stub to avoid running ffmpeg and restore it afterwards.
var clipVideoTranscoder clipVideoTranscodeFunc = transcodeClipVideo

// clipVideoStartSeconds renders a millisecond offset as the seconds argument for ffmpeg's
// input -ss option, e.g. 1500 -> "1.500".
func clipVideoStartSeconds(startMS int) string {
	if startMS < 0 {
		startMS = 0
	}
	return strconv.FormatFloat(float64(startMS)/1000.0, 'f', 3, 64)
}

// clipVideoFFmpegArgs builds the ffmpeg command line for one clip video:
//
//	ffmpeg -hide_banner -loglevel error -nostdin -y -i video.avi
//	  [-ss <sec> -i voice.wav] [-ss <sec> -i game.wav]
//	  -map 0:v:0
//	  [-filter_complex "...voice+game mix..." -map "[a]" | -map N:a:0]
//	  -vf scale=trunc(iw/2)*2:trunc(ih/2)*2
//	  -c:v libx264 -preset fast -crf 20 -pix_fmt yuv420p -movflags +faststart
//	  [-c:a aac -b:a 128k] -shortest -f mp4 out.mp4
//
// The scale filter rounds odd MJPEG frame dimensions down to even ones, which libx264
// requires with yuv420p. wavPath and gamePath may be empty; when the clip's video starts
// partway through the segment (startMS > 0) both audio inputs are trimmed by that offset
// so the muxed audio lines up with the video. With both tracks, the voice is kept at full
// volume and the game's sounds a little lower, mixed to stereo 48 kHz and limited so the
// sum doesn't clip; either track alone is muxed as it is.
func clipVideoFFmpegArgs(aviPath, wavPath, gamePath, outPath string, startMS int) []string {
	hasVoice := wavPath != ""
	hasGame := gamePath != ""
	args := []string{
		"-hide_banner", "-loglevel", "error", "-nostdin", "-y",
		"-i", aviPath,
	}
	voiceIndex, gameIndex := 0, 0
	if hasVoice {
		if startMS > 0 {
			// -ss before -i voice.wav trims the audio input by the offset.
			args = append(args, "-ss", clipVideoStartSeconds(startMS))
		}
		args = append(args, "-i", wavPath)
		voiceIndex = 1
	}
	if hasGame {
		if startMS > 0 {
			args = append(args, "-ss", clipVideoStartSeconds(startMS))
		}
		args = append(args, "-i", gamePath)
		gameIndex = 1
		if hasVoice {
			gameIndex = 2
		}
	}
	args = append(args, "-map", "0:v:0")
	audioCodec := []string{}
	switch {
	case hasVoice && hasGame:
		mix := fmt.Sprintf(
			"[%d:a]aresample=%d,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=1.0[v];"+
				"[%d:a]aresample=%d,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=0.9[g];"+
				"[v][g]amix=inputs=2:duration=longest:normalize=0,alimiter=limit=0.95[a]",
			voiceIndex, clipAudioMixRate, gameIndex, clipAudioMixRate)
		args = append(args, "-filter_complex", mix, "-map", "[a]")
		audioCodec = []string{"-c:a", "aac", "-b:a", "128k"}
	case hasVoice:
		args = append(args, "-map", fmt.Sprintf("%d:a:0", voiceIndex))
		audioCodec = []string{"-c:a", "aac", "-b:a", "128k"}
	case hasGame:
		args = append(args, "-map", fmt.Sprintf("%d:a:0", gameIndex))
		audioCodec = []string{"-c:a", "aac", "-b:a", "128k"}
	}
	args = append(args,
		"-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
		"-c:v", "libx264", "-preset", "fast", "-crf", "20", "-pix_fmt", "yuv420p",
		"-movflags", "+faststart",
	)
	args = append(args, audioCodec...)
	args = append(args, "-shortest", "-f", "mp4", outPath)
	return args
}

// clipVideoStderr keeps at most max bytes of ffmpeg's error output for the log while
// letting ffmpeg keep writing (Write always reports the full length consumed).
type clipVideoStderr struct {
	buf bytes.Buffer
	max int
}

func (w *clipVideoStderr) Write(p []byte) (int, error) {
	n := len(p)
	if room := w.max - w.buf.Len(); room > 0 {
		if len(p) > room {
			p = p[:room]
		}
		_, _ = w.buf.Write(p)
	}
	return n, nil
}

// transcodeClipVideo runs ffmpeg in a temporary directory to turn avi (with the optional
// voice WAV and audio start offset) into an H.264/AAC MP4 suitable for HTML5 playback.
// It returns the MP4 bytes, or an error when ffmpeg is missing, fails, times out or
// produces an empty or oversized file. The caller decides whether to store the clip
// without video on failure.
func transcodeClipVideo(ctx context.Context, ffmpegPath string, avi, voice, game []byte, startMS int) ([]byte, error) {
	if ffmpegPath == "" {
		ffmpegPath = "ffmpeg"
	}
	if len(avi) == 0 {
		return nil, errors.New("no video to transcode")
	}
	dir, err := os.MkdirTemp("", "soldat-clip-video-*")
	if err != nil {
		return nil, fmt.Errorf("create temp dir: %w", err)
	}
	defer os.RemoveAll(dir)

	aviPath := filepath.Join(dir, "video.avi")
	if err := os.WriteFile(aviPath, avi, 0o600); err != nil {
		return nil, fmt.Errorf("write uploaded video: %w", err)
	}
	wavPath := ""
	if len(voice) > 0 {
		wavPath = filepath.Join(dir, "voice.wav")
		if err := os.WriteFile(wavPath, voice, 0o600); err != nil {
			return nil, fmt.Errorf("write uploaded voice: %w", err)
		}
	}
	gamePath := ""
	if len(game) > 0 {
		gamePath = filepath.Join(dir, "game.wav")
		if err := os.WriteFile(gamePath, game, 0o600); err != nil {
			return nil, fmt.Errorf("write uploaded game audio: %w", err)
		}
	}
	outPath := filepath.Join(dir, "clip.mp4")

	runCtx, cancel := context.WithTimeout(ctx, clipVideoTranscodeTimeout)
	defer cancel()
	cmd := exec.CommandContext(runCtx, ffmpegPath, clipVideoFFmpegArgs(aviPath, wavPath, gamePath, outPath, startMS)...)
	stderr := &clipVideoStderr{max: clipVideoStderrBytes}
	cmd.Stderr = stderr
	if err := cmd.Run(); err != nil {
		if errors.Is(runCtx.Err(), context.DeadlineExceeded) {
			return nil, fmt.Errorf("ffmpeg timed out after %s", clipVideoTranscodeTimeout)
		}
		if lines := strings.TrimSpace(stderr.buf.String()); lines != "" {
			return nil, fmt.Errorf("ffmpeg: %w: %s", err, lines)
		}
		return nil, fmt.Errorf("ffmpeg: %w", err)
	}

	info, err := os.Stat(outPath)
	if err != nil {
		return nil, fmt.Errorf("stat transcoded video: %w", err)
	}
	if info.Size() == 0 {
		return nil, errors.New("ffmpeg produced an empty video")
	}
	if info.Size() > maxClipVideoMP4Bytes {
		return nil, fmt.Errorf("transcoded video is too large: %d bytes (maximum %d)", info.Size(), maxClipVideoMP4Bytes)
	}
	mp4, err := os.ReadFile(outPath)
	if err != nil {
		return nil, fmt.Errorf("read transcoded video: %w", err)
	}
	if len(mp4) == 0 {
		return nil, errors.New("ffmpeg produced an empty video")
	}
	return mp4, nil
}
