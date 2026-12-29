# clipmp4

The client's offline clip-video encoder, built as a static library and linked into the
game so a player installs no codec. It is a small C wrapper (`clipmp4.h`, `clipmp4.c`)
around three permissive, vendorable libraries:

| library | role | licence | upstream commit |
| --- | --- | --- | --- |
| [minih264](https://github.com/lieff/minih264) | H.264 Constrained Baseline encoder | CC0 1.0 | `5d2b0058143ae225a7eb9664bba1f7324ab4a098` |
| [minimp4](https://github.com/lieff/minimp4) | MP4 muxer | CC0 1.0 | `06f20cb7a5bb6efd3899eb7e1ff920782cb98392` |
| [vo-aacenc](https://github.com/mstorsjo/vo-aacenc) | AAC-LC encoder | Apache 2.0 | `a277487e051e92e99a532294eed3c673f4d879f2` |

The vendored files keep their upstream licence and notice files. They are compiled only
for the client (tests and local builds link the same library).

## API

`clipmp4_open` opens an output MP4 with one H.264 video track and one AAC-LC audio track;
`clipmp4_add_frame` takes RGBA frames (width and height multiples of 16); `clipmp4_add_audio`
takes interleaved 48 kHz s16le PCM; `clipmp4_finish` flushes the audio, writes the index
and moves `moov` before `mdat` for web playback; `clipmp4_close` frees the handle. Errors
are returned as a non-zero status and a message from `clipmp4_error`.

Video is rate-controlled (`video_kbps`, QP 16..46, two-second VBV) rather than a fixed QP,
so a clip's size stays bounded. `minimp4` writes `mdat` before `moov`; the wrapper's
finish step rewrites the file with `moov` first and adjusts every `stco`/`co64` chunk
offset. If that rewrite fails the encode is reported as failed.

## Building

```sh
cmake -S third_party/clipmp4 -B build/clipmp4 -DCMAKE_BUILD_TYPE=Release
cmake --build build/clipmp4 -j
# Linux/macOS: build/clipmp4/libclipmp4.a
# Windows:     build\clipmp4\Release\clipmp4.lib
```

CI's setup action builds it on every platform and puts it on the client's library path
(`ODIN_FLAGS`). For local Linux/macOS development, copy the archive to a directory whose
path is passed to Odin (for example `-extra-linker-flags:-L$PWD/build/clipmp4`), or put it
where the setup action would; `scripts/build-clipmp4.sh` does the build and prints the
flags.
