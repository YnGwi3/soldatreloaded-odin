#include "clipmp4.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define H264E_MAX_THREADS 0
#define H264E_SVC_API 1
#include "minih264/minih264e.h"
#include "minimp4/minimp4.h"

#include "vo-aacenc/common/include/voAAC.h"
#include "vo-aacenc/common/include/voAudio.h"
#include "vo-aacenc/common/include/cmnMemory.h"

#define CLIPMP4_AAC_FRAMES 1024
#define CLIPMP4_AAC_OUT_MAX 16384
#define CLIPMP4_TIMESCALE 90000
#define CLIPMP4_YUV_ALIGN 64

struct ClipMp4 {
    char *path;
    FILE *file;
    MP4E_mux_t *mux;
    mp4_h26x_writer_t writer;
    int video_track;
    int audio_track;

    int width, height, fps;
    int video_kbps;
    int audio_kbps, sample_rate, channels;

    /* H.264 */
    H264E_create_param_t create;
    H264E_run_param_t run;
    H264E_persist_t *persist;
    H264E_scratch_t *scratch;
    unsigned char *yuv;
    int frame_index;

    /* AAC */
    VO_AUDIO_CODECAPI codec;
    VO_MEM_OPERATOR mem;
    VO_CODEC_INIT_USERDATA user;
    VO_HANDLE aac;
    int16_t *aac_pcm; /* CLIPMP4_AAC_FRAMES * channels */
    int aac_buffered; /* frames */

    int failed;
    int finished;
    char error[256];
};

static void set_error(ClipMp4 *m, const char *fmt, ...) {
    va_list args;
    if (m->failed)
        return;
    m->failed = 1;
    va_start(args, fmt);
    vsnprintf(m->error, sizeof(m->error), fmt, args);
    va_end(args);
    m->error[sizeof(m->error) - 1] = 0;
}

static void *align_alloc(size_t size, size_t align) {
    void *raw, *aligned;
    if (size == 0)
        size = 1;
    raw = malloc(size + align - 1 + sizeof(void *));
    if (!raw)
        return NULL;
    aligned = (void *)(((uintptr_t)raw + sizeof(void *) + align - 1) & ~(uintptr_t)(align - 1));
    ((void **)aligned)[-1] = raw;
    return aligned;
}

static void align_free(void *p) {
    if (p)
        free(((void **)p)[-1]);
}

static int write_callback(int64_t offset, const void *buffer, size_t size, void *token) {
    ClipMp4 *m = (ClipMp4 *)token;
    if (!m || !m->file)
        return -1;
    if (fseek(m->file, (long)offset, SEEK_SET) != 0)
        return -1;
    return fwrite(buffer, 1, size, m->file) == size ? 0 : -1;
}

static void rgba_to_yuv420(const uint8_t *rgba, int stride, int width, int height, uint8_t *yuv) {
    uint8_t *y = yuv;
    uint8_t *u = yuv + (size_t)width * height;
    uint8_t *v = u + (size_t)(width / 2) * (height / 2);
    int j, i;
    for (j = 0; j < height; j++) {
        const uint8_t *row = rgba + (size_t)j * stride;
        for (i = 0; i < width; i++) {
            int r = row[i * 4 + 0], g = row[i * 4 + 1], b = row[i * 4 + 2];
            int yy = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16;
            if (yy < 16) yy = 16;
            if (yy > 235) yy = 235;
            y[(size_t)j * width + i] = (uint8_t)yy;
        }
    }
    for (j = 0; j < height / 2; j++) {
        for (i = 0; i < width / 2; i++) {
            int r = 0, g = 0, b = 0, dy, dx;
            for (dy = 0; dy < 2; dy++) {
                for (dx = 0; dx < 2; dx++) {
                    const uint8_t *p = rgba + (size_t)(j * 2 + dy) * stride + (size_t)(i * 2 + dx) * 4;
                    r += p[0];
                    g += p[1];
                    b += p[2];
                }
            }
            r >>= 2;
            g >>= 2;
            b >>= 2;
            int uu = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
            int vv = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
            if (uu < 16) uu = 16;
            if (uu > 240) uu = 240;
            if (vv < 16) vv = 16;
            if (vv > 240) vv = 240;
            u[(size_t)j * (width / 2) + i] = (uint8_t)uu;
            v[(size_t)j * (width / 2) + i] = (uint8_t)vv;
        }
    }
}

static int encode_audio_chunk(ClipMp4 *m, const int16_t *pcm, int frames) {
    VO_CODECBUFFER in, out;
    VO_AUDIO_OUTPUTINFO info;
    uint8_t outbuf[CLIPMP4_AAC_OUT_MAX];

    (void)frames;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    memset(&info, 0, sizeof(info));
    in.Buffer = (uint8_t *)pcm;
    in.Length = CLIPMP4_AAC_FRAMES * m->channels * (int)sizeof(int16_t);
    out.Buffer = outbuf;
    out.Length = sizeof(outbuf);
    if (m->codec.SetInputData(m->aac, &in) != VO_ERR_NONE) {
        set_error(m, "AAC input failed");
        return -1;
    }
    if (m->codec.GetOutputData(m->aac, &out, &info) != VO_ERR_NONE || out.Length <= 0) {
        set_error(m, "AAC output failed");
        return -1;
    }
    if (MP4E_put_sample(m->mux, m->audio_track, outbuf, out.Length,
                        CLIPMP4_AAC_FRAMES * CLIPMP4_TIMESCALE / m->sample_rate,
                        MP4E_SAMPLE_RANDOM_ACCESS) != MP4E_STATUS_OK) {
        set_error(m, "MP4 audio sample failed");
        return -1;
    }
    return 0;
}

static int flush_full_audio_chunks(ClipMp4 *m) {
    if (m->frame_index <= 0)
        return 0;
    while (m->aac_buffered >= CLIPMP4_AAC_FRAMES) {
        if (encode_audio_chunk(m, m->aac_pcm, CLIPMP4_AAC_FRAMES) != 0)
            return -1;
        m->aac_buffered -= CLIPMP4_AAC_FRAMES;
        if (m->aac_buffered > 0) {
            memmove(m->aac_pcm,
                    m->aac_pcm + (size_t)CLIPMP4_AAC_FRAMES * m->channels,
                    (size_t)m->aac_buffered * m->channels * sizeof(int16_t));
        }
    }
    return 0;
}

static uint32_t mp4_read_u32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static uint64_t mp4_read_u64(const uint8_t *p) {
    return ((uint64_t)mp4_read_u32(p) << 32) | mp4_read_u32(p + 4);
}

static void mp4_write_u32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static void mp4_write_u64(uint8_t *p, uint64_t v) {
    mp4_write_u32(p, (uint32_t)(v >> 32));
    mp4_write_u32(p + 4, (uint32_t)v);
}

/* Add `shift` to every chunk offset in co64/stco boxes under a moov atom. */
static int shift_chunk_offsets(uint8_t *box, size_t size, uint64_t shift) {
    uint8_t *at = box;
    uint8_t *end = box + size;
    while (at + 8 <= end) {
        uint32_t type = mp4_read_u32(at + 4);
        uint64_t box_size = mp4_read_u32(at);
        uint8_t *payload;
        size_t payload_size;
        if (box_size == 1) {
            if (at + 16 > end)
                return -1;
            box_size = mp4_read_u64(at + 8);
            payload = at + 16;
        } else {
            if (box_size == 0)
                box_size = (uint64_t)(end - at);
            payload = at + 8;
        }
        if (box_size < (uint64_t)(payload - at) || (uint64_t)(end - at) < box_size)
            return -1;
        payload_size = (size_t)(box_size - (uint64_t)(payload - at));

        if (type == 0x7374636fu) { /* "stco" */
            uint32_t count, i;
            if (payload_size < 8)
                return -1;
            count = mp4_read_u32(payload + 4);
            if ((uint64_t)count * 4 + 8 > payload_size)
                return -1;
            for (i = 0; i < count; i++) {
                uint8_t *entry = payload + 8 + (size_t)i * 4;
                uint64_t v = (uint64_t)mp4_read_u32(entry) + shift;
                if (v > 0xffffffffu)
                    return -1;
                mp4_write_u32(entry, (uint32_t)v);
            }
        } else if (type == 0x636f3634u) { /* "co64" */
            uint32_t count, i;
            if (payload_size < 8)
                return -1;
            count = mp4_read_u32(payload + 4);
            if ((uint64_t)count * 8 + 8 > payload_size)
                return -1;
            for (i = 0; i < count; i++) {
                uint8_t *entry = payload + 8 + (size_t)i * 8;
                mp4_write_u64(entry, mp4_read_u64(entry) + shift);
            }
        } else if (type == 0x6d6f6f76u || type == 0x7472616bu || type == 0x6d646961u ||
                   type == 0x6d696e66u || type == 0x7374626cu || type == 0x64696e66u ||
                   type == 0x65647473u || type == 0x75647461u || type == 0x6d766578u) {
            if (shift_chunk_offsets(payload, payload_size, shift) != 0)
                return -1;
        }
        at += box_size;
    }
    return at == end ? 0 : -1;
}

/* Move the moov atom before mdat, adjusting its chunk offsets, so browsers can start
 * playing while the clip downloads. Best effort: on any failure the original file is
 * left as the muxer wrote it. */
static int mp4_faststart(const char *path) {
    FILE *f = NULL;
    uint8_t *data = NULL;
    uint8_t *out = NULL;
    char tmp[4096];
    long file_size;
    size_t at = 0, moov_at = 0, moov_size = 0, mdat_at = 0, mdat_size = 0;
    int have_moov = 0, have_mdat = 0;
    size_t out_at = 0;
    int rc = -1;

    if (snprintf(tmp, sizeof(tmp), "%s.faststart", path) >= (int)sizeof(tmp))
        return -1;
    f = fopen(path, "rb");
    if (!f)
        return -1;
    if (fseek(f, 0, SEEK_END) != 0)
        goto done;
    file_size = ftell(f);
    if (file_size <= 0 || fseek(f, 0, SEEK_SET) != 0)
        goto done;
    data = (uint8_t *)malloc((size_t)file_size);
    if (!data || fread(data, 1, (size_t)file_size, f) != (size_t)file_size)
        goto done;
    fclose(f);
    f = NULL;

    while (at + 8 <= (size_t)file_size) {
        uint64_t size = mp4_read_u32(data + at);
        uint32_t type = mp4_read_u32(data + at + 4);
        size_t header = 8;
        if (size == 1) {
            if (at + 16 > (size_t)file_size)
                goto done;
            size = mp4_read_u64(data + at + 8);
            header = 16;
        } else if (size == 0) {
            size = (uint64_t)file_size - at;
        }
        if (size < header || (uint64_t)((size_t)file_size - at) < size)
            goto done;
        if (type == 0x6d6f6f76u) { /* moov */
            if (have_moov)
                goto done;
            have_moov = 1;
            moov_at = at;
            moov_size = (size_t)size;
        } else if (type == 0x6d646174u) { /* mdat */
            if (have_mdat)
                goto done;
            have_mdat = 1;
            mdat_at = at;
            mdat_size = (size_t)size;
        }
        at += (size_t)size;
    }
    if (at != (size_t)file_size || !have_moov || !have_mdat)
        goto done;
    if (moov_at < mdat_at) {
        rc = 0; /* already faststart */
        goto done;
    }

    out = (uint8_t *)malloc((size_t)file_size);
    if (!out)
        goto done;

    /* Everything before mdat (ftyp, free, ...), then moov shifted by its own size, then
     * mdat, then any remaining boxes except moov. */
    for (at = 0; at < (size_t)file_size;) {
        uint32_t type = mp4_read_u32(data + at + 4);
        uint64_t size = mp4_read_u32(data + at);
        size_t header = 8;
        if (size == 1) {
            size = mp4_read_u64(data + at + 8);
            header = 16;
        } else if (size == 0) {
            size = (uint64_t)file_size - at;
        }
        if (type == 0x6d646174u || type == 0x6d6f6f76u) {
            at += (size_t)size;
            continue;
        }
        memcpy(out + out_at, data + at, (size_t)size);
        out_at += (size_t)size;
        at += (size_t)size;
    }
    memcpy(out + out_at, data + moov_at, moov_size);
    if (shift_chunk_offsets(out + out_at, moov_size, (uint64_t)moov_size) != 0)
        goto done;
    out_at += moov_size;
    memcpy(out + out_at, data + mdat_at, mdat_size);
    out_at += mdat_size;
    if (out_at != (size_t)file_size)
        goto done;

    f = fopen(tmp, "wb");
    if (!f)
        goto done;
    if (fwrite(out, 1, out_at, f) != out_at || fclose(f) != 0) {
        f = NULL;
        remove(tmp);
        goto done;
    }
    f = NULL;
#ifdef _WIN32
    remove(path);
#endif
    if (rename(tmp, path) != 0) {
        remove(tmp);
        goto done;
    }
    rc = 0;

done:
    if (f)
        fclose(f);
    free(data);
    free(out);
    return rc;
}

ClipMp4 *clipmp4_open(
    const char *path, int width, int height, int fps, int video_kbps,
    int audio_kbps, int sample_rate, int channels) {
    ClipMp4 *m;
    MP4E_track_t atr;
    uint8_t asc[2];
    size_t yuv_size;
    int sizeof_persist = 0, sizeof_scratch = 0, err;
    static const int sampling_rates[] = {
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350
    };
    int rate_index = -1, i;

    if (!path || width <= 0 || height <= 0 || (width % 16) != 0 || (height % 16) != 0) {
        return NULL;
    }
    if (fps != 15 && fps != 20 && fps != 30)
        return NULL;
    if (video_kbps <= 0)
        video_kbps = 3000;
    if (audio_kbps <= 0)
        audio_kbps = 128000;
    if (sample_rate != 48000 || (channels != 1 && channels != 2))
        return NULL;
    for (i = 0; i < (int)(sizeof(sampling_rates) / sizeof(sampling_rates[0])); i++) {
        if (sampling_rates[i] == sample_rate) {
            rate_index = i;
            break;
        }
    }
    if (rate_index < 0)
        return NULL;

    m = (ClipMp4 *)calloc(1, sizeof(*m));
    if (!m)
        return NULL;
    m->path = (char *)malloc(strlen(path) + 1);
    if (!m->path) {
        free(m);
        return NULL;
    }
    strcpy(m->path, path);
    m->width = width;
    m->height = height;
    m->fps = fps;
    m->video_kbps = video_kbps;
    m->audio_kbps = audio_kbps;
    m->sample_rate = sample_rate;
    m->channels = channels;
    m->error[0] = 0;

    m->file = fopen(path, "wb+");
    if (!m->file) {
        set_error(m, "could not open the output MP4");
        clipmp4_close(m);
        return NULL;
    }
    m->mux = MP4E_open(0, 0, m, write_callback);
    if (!m->mux) {
        set_error(m, "could not start the MP4 muxer");
        clipmp4_close(m);
        return NULL;
    }
    if (mp4_h26x_write_init(&m->writer, m->mux, width, height, 0) != MP4E_STATUS_OK) {
        set_error(m, "could not add the H.264 video track");
        clipmp4_close(m);
        return NULL;
    }
    m->video_track = 0;

    memset(&atr, 0, sizeof(atr));
    atr.track_media_kind = e_audio;
    atr.language[0] = 'u';
    atr.language[1] = 'n';
    atr.language[2] = 'd';
    atr.object_type_indication = MP4_OBJECT_TYPE_AUDIO_ISO_IEC_14496_3;
    atr.time_scale = CLIPMP4_TIMESCALE;
    atr.default_duration = 0;
    atr.u.a.channelcount = (unsigned)channels;
    atr.u.a.samplerate_hz = (unsigned)sample_rate;
    m->audio_track = MP4E_add_track(m->mux, &atr);
    if (m->audio_track < 0) {
        set_error(m, "could not add the AAC audio track");
        clipmp4_close(m);
        return NULL;
    }

    /* AudioSpecificConfig: AAC-LC (2), 48 kHz (index 3), channel configuration 1 or 2. */
    asc[0] = (uint8_t)((2 << 3) | (rate_index >> 1));
    asc[1] = (uint8_t)(((rate_index & 1) << 7) | ((channels & 7) << 3));
    if (MP4E_set_dsi(m->mux, m->audio_track, asc, sizeof(asc)) != MP4E_STATUS_OK) {
        set_error(m, "could not set the AAC configuration");
        clipmp4_close(m);
        return NULL;
    }

    memset(&m->create, 0, sizeof(m->create));
    m->create.width = width;
    m->create.height = height;
    m->create.gop = fps * 2;
    m->create.vbv_size_bytes = video_kbps * 1000 / 8 * 2;
    m->create.const_input_flag = 1;
    m->create.num_layers = 1;
    m->create.enableNEON = 1;
    err = H264E_sizeof(&m->create, &sizeof_persist, &sizeof_scratch);
    if (err != H264E_STATUS_SUCCESS || sizeof_persist <= 0 || sizeof_scratch <= 0) {
        set_error(m, "could not size the H.264 encoder (%d)", err);
        clipmp4_close(m);
        return NULL;
    }
    m->persist = (H264E_persist_t *)align_alloc((size_t)sizeof_persist, CLIPMP4_YUV_ALIGN);
    m->scratch = (H264E_scratch_t *)align_alloc((size_t)sizeof_scratch, CLIPMP4_YUV_ALIGN);
    yuv_size = (size_t)width * height * 3 / 2;
    m->yuv = (unsigned char *)align_alloc(yuv_size, CLIPMP4_YUV_ALIGN);
    if (!m->persist || !m->scratch || !m->yuv) {
        set_error(m, "not enough memory for the H.264 encoder");
        clipmp4_close(m);
        return NULL;
    }
    if (H264E_init(m->persist, &m->create) != H264E_STATUS_SUCCESS) {
        set_error(m, "could not initialize the H.264 encoder");
        clipmp4_close(m);
        return NULL;
    }
    memset(&m->run, 0, sizeof(m->run));
    m->run.encode_speed = 8;
    m->run.desired_frame_bytes = video_kbps * 1000 / 8 / fps;
    m->run.qp_min = 16;
    m->run.qp_max = 46;

    voGetAACEncAPI(&m->codec);
    memset(&m->mem, 0, sizeof(m->mem));
    m->mem.Alloc = cmnMemAlloc;
    m->mem.Copy = cmnMemCopy;
    m->mem.Free = cmnMemFree;
    m->mem.Set = cmnMemSet;
    m->mem.Check = cmnMemCheck;
    memset(&m->user, 0, sizeof(m->user));
    m->user.memflag = VO_IMF_USERMEMOPERATOR;
    m->user.memData = &m->mem;
    if (m->codec.Init(&m->aac, VO_AUDIO_CodingAAC, &m->user) != VO_ERR_NONE) {
        set_error(m, "could not initialize the AAC encoder");
        clipmp4_close(m);
        return NULL;
    }
    {
        AACENC_PARAM params;
        memset(&params, 0, sizeof(params));
        params.sampleRate = (VO_U32)sample_rate;
        params.bitRate = (VO_U32)audio_kbps;
        params.nChannels = (VO_U16)channels;
        params.adtsUsed = 0;
        if (m->codec.SetParam(m->aac, VO_PID_AAC_ENCPARAM, &params) != VO_ERR_NONE) {
            set_error(m, "could not configure the AAC encoder");
            clipmp4_close(m);
            return NULL;
        }
    }
    m->aac_pcm = (int16_t *)calloc((size_t)CLIPMP4_AAC_FRAMES * (size_t)channels, sizeof(int16_t));
    if (!m->aac_pcm) {
        set_error(m, "not enough memory for the AAC input");
        clipmp4_close(m);
        return NULL;
    }
    return m;
}

int clipmp4_add_frame(ClipMp4 *m, const uint8_t *rgba, int stride) {
    H264E_io_yuv_t yuv;
    unsigned char *coded = NULL;
    int coded_size = 0, err;

    if (!m)
        return -1;
    if (m->failed)
        return -1;
    if (m->finished) {
        set_error(m, "the MP4 is already finished");
        return -1;
    }
    if (!rgba || stride < m->width * 4) {
        set_error(m, "a video frame has no pixels");
        return -1;
    }
    rgba_to_yuv420(rgba, stride, m->width, m->height, m->yuv);
    memset(&yuv, 0, sizeof(yuv));
    yuv.yuv[0] = m->yuv;
    yuv.stride[0] = m->width;
    yuv.yuv[1] = m->yuv + (size_t)m->width * m->height;
    yuv.stride[1] = m->width / 2;
    yuv.yuv[2] = m->yuv + (size_t)m->width * m->height * 5 / 4;
    yuv.stride[2] = m->width / 2;

    err = H264E_encode(m->persist, m->scratch, &m->run, &yuv, &coded, &coded_size);
    if (err != H264E_STATUS_SUCCESS || !coded || coded_size <= 0) {
        set_error(m, "H.264 frame %d failed to encode (%d)", m->frame_index, err);
        return -1;
    }
    if (mp4_h26x_write_nal(&m->writer, coded, coded_size, CLIPMP4_TIMESCALE / m->fps) != MP4E_STATUS_OK) {
        set_error(m, "H.264 frame %d failed to mux", m->frame_index);
        return -1;
    }
    m->frame_index++;
    if (flush_full_audio_chunks(m) != 0)
        return -1;
    return 0;
}

int clipmp4_add_audio(ClipMp4 *m, const int16_t *pcm, int frames) {
    int done = 0;
    if (!m)
        return -1;
    if (m->failed)
        return -1;
    if (m->finished) {
        set_error(m, "the MP4 is already finished");
        return -1;
    }
    if (!pcm || frames < 0) {
        set_error(m, "invalid audio input");
        return -1;
    }
    if (m->frame_index <= 0 && m->aac_buffered + frames > CLIPMP4_AAC_FRAMES) {
        set_error(m, "add the first video frame before more than 1024 audio frames");
        return -1;
    }
    while (done < frames) {
        int room = CLIPMP4_AAC_FRAMES - m->aac_buffered;
        int take = frames - done;
        if (take > room)
            take = room;
        memcpy(m->aac_pcm + (size_t)m->aac_buffered * m->channels,
               pcm + (size_t)done * m->channels,
               (size_t)take * m->channels * sizeof(int16_t));
        m->aac_buffered += take;
        done += take;
        if (m->aac_buffered >= CLIPMP4_AAC_FRAMES) {
            if (flush_full_audio_chunks(m) != 0)
                return -1;
        }
    }
    return 0;
}

int clipmp4_finish(ClipMp4 *m) {
    int mux_err;
    const char *message;
    if (!m)
        return -1;
    if (m->finished)
        return m->failed ? -1 : 0;
    if (!m->failed) {
        if (m->frame_index <= 0) {
            set_error(m, "no video frames were encoded");
        } else if (m->aac_buffered > 0) {
            int pad = CLIPMP4_AAC_FRAMES - m->aac_buffered;
            memset(m->aac_pcm + (size_t)m->aac_buffered * m->channels, 0,
                   (size_t)pad * m->channels * sizeof(int16_t));
            m->aac_buffered += pad;
            if (flush_full_audio_chunks(m) != 0)
                ; /* set_error already ran */
        }
    }
    if (m->mux) {
        mux_err = MP4E_close(m->mux);
        m->mux = NULL;
        if (mux_err != MP4E_STATUS_OK && !m->failed)
            set_error(m, "closing the MP4 muxer failed (%d)", mux_err);
    }
    mp4_h26x_write_close(&m->writer);
    if (m->file) {
        if (fclose(m->file) != 0 && !m->failed)
            set_error(m, "closing the MP4 file failed");
        m->file = NULL;
    }
    if (!m->failed) {
        if (mp4_faststart(m->path) != 0)
            set_error(m, "could not move the MP4 index before the video");
    }
    m->finished = 1;
    message = m->failed ? m->error : "";
    (void)message;
    return m->failed ? -1 : 0;
}

void clipmp4_close(ClipMp4 *m) {
    if (!m)
        return;
    if (!m->finished) {
        if (m->mux) {
            MP4E_close(m->mux);
            m->mux = NULL;
        }
        mp4_h26x_write_close(&m->writer);
        if (m->aac)
            m->codec.Uninit(m->aac);
        m->aac = NULL;
        if (m->file) {
            fclose(m->file);
            m->file = NULL;
        }
    }
    align_free(m->persist);
    align_free(m->scratch);
    align_free(m->yuv);
    free(m->aac_pcm);
    free(m->path);
    free(m);
}

const char *clipmp4_error(const ClipMp4 *m) {
    return (m && m->failed) ? m->error : "";
}
