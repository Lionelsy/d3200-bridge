# pcm2text

`pcm2text` is the local transcription helper for D3200 Bridge. It is a single
C++17 executable that serves a loopback-only HTTP API and calls the
`transcribe.cpp` `v0.6.0` C ABI to turn 16 kHz mono PCM16 WAV audio into text.

- Binds **127.0.0.1 only**; any `--host` other than `127.0.0.1` is rejected.
- **Zero outbound connections**: the process only creates a listening socket,
  accepts clients and reads/writes those sockets. It never dials out.
- Every request (including `/health`) requires `X-D3200-Token`.
- Never logs the token, the audio or the transcript text to stderr.
- No third-party HTTP library: the HTTP/1.1 parsing and server loop are part
  of this directory, so there is no additional license dependency beyond the
  project MIT license and the `transcribe.cpp` / `ggml` licenses that come
  with the backend libraries.

## Command line

```
pcm2text --token-stdin --model <path> [options]
  --parent-pid <pid>          exit when the parent process disappears
  --host <addr>               bind address; only 127.0.0.1 is accepted (default 127.0.0.1)
  --port <n|0>                TCP port; 0 asks the kernel for a free port (default 0)
  --token-stdin               read the X-D3200-Token value from one stdin line, then close stdin (recommended)
  --token <token>             compatibility only: pass the token in argv (prefer --token-stdin)
  --model <path>              required model file path
  --language <auto|zh|en|..>  default transcription language (default auto)
  --idle-timeout <seconds>    exit after this long with no requests; 0 disables (default 120)
  --threads <n>               backend CPU threads; 0 lets the backend choose (default 0)
  --lib-dir <dir>             optional library search directory for precompiled builds
  -h, --help                  show usage and exit 0
```

The token must be at least 32 printable ASCII bytes without whitespace. With
`--token-stdin` the helper reads one line from stdin (stripping CR/LF) and
then closes stdin; the token never appears in process arguments. `--token`
and `--token-stdin` are mutually exclusive. Invalid arguments print
`pcm2text failed {"reason":"..."}` on stderr and exit non-zero without ever
echoing the token.

## Endpoints

All responses are `application/json` with `Connection: close`.

| Method | Path | Result |
|---|---|---|
| `GET` | `/health` | `200 {"status":"ok"}` once the model is loaded; `503 {"status":"loading model"}` while loading |
| `POST` | `/inference` | multipart/form-data with `file` (16 kHz mono PCM16 WAV) and optional `language` / `response_format=json` -> `200 {"text":"..."}` |
| `POST` | `/v1/audio/transcriptions` | same semantics as `/inference` |

When the backend reports `TRANSCRIBE_ERR_OUTPUT_TRUNCATED` or
`TRANSCRIBE_ERR_OUTPUT_REPETITION`, the response keeps the partial text and
adds `"truncated":true` plus a short `"notice"` string so callers can mark
the transcript as incomplete; the `pcm2text inference` log line carries the
same `truncated`/`notice` fields.

Auth (`X-D3200-Token`) is checked before routing or reading the request body:

- missing or wrong token -> `401 {"error":"unauthorized"}` (on every path);
  the server discards only already-buffered bytes without waiting for a
  declared body, so an unauthenticated slow client cannot pin a worker
- unknown path -> `404 {"error":"not found"}`
- wrong method on a known path -> `405 {"error":"method not allowed"}`
- `POST /inference` while the model is still loading -> `503 {"error":"loading model"}`
- malformed multipart/WAV or unsupported format -> `400 {"error":"..."}`
- backend failure -> `500 {"error":"..."}`

The WAV reader accepts only RIFF/WAVE, PCM format 1, mono, 16 kHz, 16-bit
(no resampling is performed by the helper). Requests may use either
`Content-Length` or `Transfer-Encoding: chunked`; `Expect: 100-continue` is
supported. Bodies are capped at 256 MiB; processing holds the request body
plus the decoded float PCM in memory (`int16` -> `float` is roughly 2x the
WAV data size), so peak memory for a maximum-size request can exceed the cap.

The HTTP server accepts connections on the loopback listener and hands them
to a bounded worker pool (16 worker threads, queue of 64; when the queue is
full new connections are closed instead of stalling the accept loop).
Inference calls are serialized by a mutex so one model processes requests in
order while `/health` and auth checks can proceed. While the model loads on
a background thread, `/health` is answered with `503` and `POST /inference`
answers `503`.

All socket waits use short poll slices and are bounded by total phase
deadlines: request headers 1 s, request body 10 s, bounded early-error drain
1 s and response writes 10 s. Accepted sockets are non-blocking (`O_NONBLOCK`)
so sends cannot bypass the deadline. A trickling or stalled client cannot pin
the server indefinitely; a head or body timeout returns `408 Request Timeout`. Waits also
check the shutdown flag every slice so SIGTERM/SIGINT, `--parent-pid` loss and
`--idle-timeout` interrupt in-progress reads promptly. Only a completed
authenticated request resets the idle timer: unauthorized, timed-out or
cancelled connections do not extend the process lifetime. A slow drip
therefore cannot bypass `--idle-timeout` or delay parent/signal exit.

## Lifecycle and stderr markers

All logs are single-line records on stderr, prefixed with `pcm2text `:

| Marker | Meaning |
|---|---|
| `pcm2text starting` | process started parsing succeeded |
| `pcm2text listening {"port":N}` | diagnostic: loopback listener bound (before model loading) |
| `pcm2text model-loading` | model loading started; `/health` returns 503 until ready |
| `pcm2text model-loaded {...}` | diagnostic: load time, backend name, library version/commit, ABI check, `max_audio_ms` |
| `pcm2text ready {"port":N}` | model loaded and listening; supervisor reads the dynamic port |
| `pcm2text inference {"ms":M}` | a successful `/inference` request finished |
| `pcm2text inference-error {"ms":M,"reason":"..."}` | a request-level backend failure (process stays alive) |
| `pcm2text vad {...}` | diagnostic when long audio is split into chunks |
| `pcm2text idle-exit` | `--idle-timeout` elapsed; exit code 0 |
| `pcm2text parent-exit` | `--parent-pid` process disappeared; exit code 0 |
| `pcm2text signal-exit {"signal":N}` | SIGTERM/SIGINT received; exit code 0 |
| `pcm2text failed {"reason":"..."}` | startup or model load failure; exit code non-zero |

The stable lifecycle markers are `starting`, `model-loading`, `ready`,
`inference`, `idle-exit` and `failed`. No marker ever contains the token, the
audio bytes or the transcript. Library logging from `transcribe.cpp` is
routed to a discard callback so it cannot pollute the marker stream.

Exit codes: `0` for idle/parent/signal exits, `2` for invalid arguments, `1`
for listener or model-load failures.

## Long audio (> 10 min) VAD splitting

Input at or below 10 minutes (`duration_ms <= 600000`) is sent to the backend
as a single run. Input longer than 10 minutes is segmented on device before
decoding:

- 20 ms frames, RMS threshold `0.01` (-40 dBFS);
- inactive gaps <= 200 ms between active frames are filled; active islands
  shorter than 100 ms are dropped; active regions get 100 ms hangover;
- regions are grouped into chunks no longer than 180 s, cut at the midpoint
  of the silence between groups (clamped to the chunk limit);
- uninterrupted speech longer than 180 s is cut at the lowest-energy 20 ms
  frame inside a 2 s window just before the 180 s limit;
- each chunk is transcribed in order; each result is trimmed and joined with
  a single space. If no active audio exists in a > 10 min input the response
  is `{"text":""}`.
- If the backend reports a model `max_audio_ms` below 10 minutes, the chunk
  limit is lowered to 90% of it (minimum 1 s, capped at 180 s) and the split
  threshold is lowered to `min(600000, max_chunk_ms)` as well, so inputs up
  to 10 minutes cannot bypass VAD and exceed the model limit. A `max_audio_ms`
  of `0` (no published limit) or at least 10 minutes keeps the normal
  > 10 minute split rule. The `pcm2text vad {...}` diagnostic logs the
  effective `threshold_ms` and `max_chunk_ms`.

## Build modes

The engine has no dependency on `transcribe.cpp` outside
`src/backend_transcribe.cpp`; CLI parsing, HTTP, lifecycle, WAV parsing and
VAD talk to a `Backend` interface (`src/backend.h`).

### Offline stub backend (tests)

`src/backend_stub.cpp` links no libraries and reads no weights. It accepts any
existing non-directory `--model` path (a placeholder file or `/dev/null`) and
returns `stub[<sample_count>|<language>]` for each backend run call, which
makes chunk counts and effective language observable without a model. Missing
paths fail the load like the real backend does. Test-only environment
variables read by the stub:

- `PCM2TEXT_STUB_LOAD_DELAY_MS=<n>` - delay load to exercise the 503 window;
- `PCM2TEXT_STUB_LOAD_FAIL=1` - make load fail to exercise failure handling;
- `PCM2TEXT_STUB_TRANSCRIBE_DELAY_MS=<n>` - delay each transcribe call to
  exercise long in-flight requests against `--idle-timeout`;
- `PCM2TEXT_STUB_MAX_AUDIO_MS=<n>` - report `max_audio_ms` (0 = unlimited) to
  exercise the server-side VAD limit clamp.

Direct compiler build (no CMake required):

```bash
clang++ -std=c++17 -O2 -Wall -Wextra -Wpedantic \
  -DPCM2TEXT_BACKEND_STUB=1 -I engine/src \
  engine/src/args.cpp engine/src/log.cpp engine/src/wav.cpp engine/src/vad.cpp \
  engine/src/multipart.cpp engine/src/http.cpp engine/src/server.cpp \
  engine/src/backend_stub.cpp engine/src/main.cpp \
  -o pcm2text-stub
```

CMake equivalent:

```bash
cmake -S engine -B build/engine-stub -DPCM2TEXT_BACKEND=stub
cmake --build build/engine-stub
ctest --test-dir build/engine-stub --output-on-failure
```

Run the offline test suite (builds the stub and covers CLI, token 401/200,
`--parent-pid`, `--idle-timeout`, stalled/trickling connections, loading 503,
WAV rejection, model audio-limit clamping and > 10 min VAD splitting; all on
port 0 with no external network):

```bash
bash engine/tests/run.sh
```

### Real backend: transcribe.cpp v0.6.0

`src/backend_transcribe.cpp` uses the `transcribe.cpp` v0.6.0 C ABI
(`include/transcribe.h`, `abihash bbf5386cbd965136`). Two link modes are
supported by the same source:

1. **Static (source build)** - `-DPCM2TEXT_BACKEND_TRANSCRIBE=1`, include
   `transcribe.h`, link the static `libtranscribe`/`libggml*` libraries and
   system frameworks listed in `transcribe-link.json`. Use
   `packaging/build-engine.sh --from-source` (requires CMake and git) or
   `-DPCM2TEXT_BACKEND=transcribe-static -DTRANSCRIBE_LINK_JSON=...`.
2. **dlopen (pinned precompiled libraries)** - add
   `-DPCM2TEXT_TRANSCRIBE_DLOPEN=1`. The executable links only system
   libraries (`otool -L` is libc++/libSystem) and loads
   `libtranscribe.dylib` at runtime from `--lib-dir`, then
   `<exe_dir>/pcm2text-libs`, `<exe_dir>`, `<exe_dir>/../Resources/pcm2text-libs`
   and `<exe_dir>/../Resources`. The five sibling dylibs
   (`libtranscribe`, `libggml`, `libggml-base`, `libggml-cpu` and the
   arm64-only `libggml-metal`) must sit together because they resolve each
   other via `@loader_path`.

At startup the real backend verifies `transcribe_version()` equals the
header version and that the ABI struct sizes match, then installs an abort
callback so shutdown requests stop an in-flight decode.

`packaging/build-engine.sh` supports `--precompiled` (pinned v0.6.0
precompiled universal libraries, verified by SHA-256 and loaded through
`dlopen`), `--from-source` (`transcribe.cpp` v0.6.0 source built and linked
statically with CMake >= 3.19 and git) and `--auto` (source when a usable
CMake is found, otherwise precompiled). It runs `lipo`, verifies
`minos <= 12.0`, system-only dependencies in precompiled mode, ad-hoc
signatures and marker strings, writes the explicit `dist/r4/backend-mode`
marker (`prebuilt-dlopen` or `static`), and emits `dist/r4/pcm2text` (plus
`dist/r4/pcm2text-libs/` in precompiled mode). Neither output is committed.
The release workflow and `build-installer.sh` pin `PCM2TEXT_ENGINE_MODE` to
`--precompiled`; the static `--from-source` path has not been accepted in CI
or a Release build yet.

## Layout

```
engine/
  CMakeLists.txt
  README.md
  src/
    args.h/.cpp          CLI parsing and validation
    log.h/.cpp           single-line stderr logging and JSON escaping
    wav.h/.cpp           16 kHz mono PCM16 WAV parser
    vad.h/.cpp           energy VAD segmentation for > 10 min audio
    multipart.h/.cpp     multipart/form-data parser
    http.h/.cpp          minimal HTTP/1.1 server primitives (loopback only)
    server.h/.cpp        routes, auth, lifecycle, inference orchestration
    backend.h            backend boundary
    backend_stub.cpp     offline test backend
    backend_transcribe.cpp  transcribe.cpp v0.6.0 C ABI adapter
    main.cpp             entry point
  tools/
    verify_artifact.py   binary/sidecar/manifest verification helper
  tests/
    run.sh               offline build + test driver
    test_engine.py       protocol/lifecycle/VAD tests (Python stdlib)
```

## License notes

The `pcm2text` sources are part of the project's MIT-licensed code. The
transcribe.cpp v0.6.0 library is MIT-licensed; the pinned precompiled
archives also carry upstream license files for `ggml`, `miniz` and
`silero_vad` inside the extracted package. No other third-party library is
linked or vendored by this directory.
