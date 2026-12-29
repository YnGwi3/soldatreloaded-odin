#ifndef CLIPMP4_H
#define CLIPMP4_H

/*
 * Clip MP4 encoder: H.264 Constrained Baseline + AAC-LC in an MP4 with the moov atom
 * before mdat (faststart). A thin C wrapper around minih264, minimp4 and vo-aacenc;
 * implemented in clipmp4.c. See README.md for the vendored versions and licences.
 *
 * Video frames are RGBA, top-down, `stride` bytes from row to row. Audio is interleaved
 * signed 16-bit PCM at 48 kHz, mono or stereo. Feed the first video frame before any
 * audio for the usual audio/video interleaving; audio given earlier is buffered until
 * the first frame is written.
 *
 * Every operation returns 0 on success, or a non-zero value with the reason available
 * from clipmp4_error(). A failed handle is finished and closed as usual.
 */

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ClipMp4 ClipMp4;

/* Open `path` (overwritten) for a video of width x height (both multiples of 16) at
 * fps (15, 20 or 30: a whole number of frames per second dividing the clip clock's 60)
 * with the video rate control aiming at video_kbps. Audio is AAC-LC at audio_kbps,
 * sample_rate 48000 and channels 1 or 2. Null on failure. */
ClipMp4 *clipmp4_open(
    const char *path, int width, int height, int fps, int video_kbps,
    int audio_kbps, int sample_rate, int channels);

/* Add one RGBA video frame. */
int clipmp4_add_frame(ClipMp4 *m, const uint8_t *rgba, int stride);

/* Add `frames` interleaved PCM frames (frames * channels int16 samples). */
int clipmp4_add_audio(ClipMp4 *m, const int16_t *pcm, int frames);

/* Flush the final audio, close the MP4 boxes, rewrite it with the moov atom first,
 * and close the file. The handle stays valid for clipmp4_error/close. */
int clipmp4_finish(ClipMp4 *m);

/* Free the handle and its encoders; safe after finish, or without it. */
void clipmp4_close(ClipMp4 *m);

/* The last failure's message, or "" while none. */
const char *clipmp4_error(const ClipMp4 *m);

#ifdef __cplusplus
}
#endif

#endif /* CLIPMP4_H */
