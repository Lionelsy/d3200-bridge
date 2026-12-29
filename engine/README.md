# pcm2text - local Swift MLX transcription helper

`pcm2text` is the local transcription helper used by D3200 Bridge. It is a
standalone macOS command-line executable that:

- reads a bearer token from stdin (`--token-stdin`);
- loads one local model directory (`--model`) using MLX Swift;
- serves a loopback-only HTTP API on `127.0.0.1`;
- its own source performs no outbound network calls; transitive SwiftPM
  dependencies still link `Network.framework` / HubApi, and the three curated
  model directories are restricted to local folder loaders by static
  inspection and offline preflight (an offline network-isolated real-weight
  test has not been run yet);
- exits on idle timeout, parent exit, or signal.

The helper is a SwiftPM package (Swift tools 6.3, macOS 14 minimum). It is a
single Swift MLX implementation using local SwiftPM dependencies.

## Layout and pinned dependencies

- `Package.swift`: SwiftPM manifest; executable product `pcm2text`, target
  `pcm2text` at `Sources/pcm2text`.
- `Package.resolved`: SwiftPM v3 lockfile pinning the 10 remote packages:
  - `swift-transformers` 1.4.0 (`402a8a1105f52038b0949d9596981fc9e32bed17`)
  - `swift-huggingface` 1.0.2 (`4937896c2202083ddeb7af4396ab6be909c5b572`)
  - `swift-jinja` 3.4.0 (`6221a38fbf4719ef1b5cfe406eedf38d035edfde`)
  - `swift-crypto` 4.5.2 (`da9d28d69ebe3894b18376c8f2395c2f37b8448f`)
  - `swift-asn1` 1.8.1 (`298eca20ac3bff311aea140d21ee221f1cc04460`)
  - `swift-collections` 1.7.8 (`c423e344e9d88520855da70b8e51c38624895e8b`)
  - `swift-numerics` 1.1.1 (`0c0290ff6b24942dadb83a929ffaaa1481df04a2`)
  - `EventSource` 1.6.1 (`c3c9534a38895f13a6fd929ea18619c97f889631`)
  - `yyjson` 0.13.0 (`6447536015f3d600f3d65323b10976103b337ca7`)
  - `zstd` 1.6.0 (`916e8e70b33317d469a41ee837e47317807815c8`)
- Local package dependencies expected under the package build directory:
  - `.build/mlx-swift` at tag `0.33.1`
    (`4838dd67987ffb10bfa75005cdf5f8766171d3e8`)
  - `.build/mlx-audio-swift` at tag `v0.2.2`
    (`ea001a1087a813abd1d73d7267fb9f807bddb319`)

The lockfile records only remote source-control pins (10 packages). The two local
path packages and the local binary artifact are not represented as pins in
`Package.resolved`; their revisions and checksum are enforced by the
preparation/build helper and by the patches below.

### Local prebuilt MLX artifact

The official prebuilt `Cmlx.xcframework` is used instead of compiling Metal
shaders from source. The official archive is identified by:

- mlx-swift version: `0.33.1`
- archive SHA-256:
  `096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d`

Before running SwiftPM, prepare the cache in `engine/.build`:

1. Create local checkouts at the pinned tags:
   `.build/mlx-swift` and `.build/mlx-audio-swift`.
2. Apply the patches in `patches/` to those checkouts.
3. Fetch the official `Cmlx.xcframework.zip` directly (for example with
   `curl --noproxy '*'`), verify its SHA-256, and extract it so that
   `engine/.build/Cmlx.xcframework` exists next to the two local checkouts.

Patch files:

- `patches/mlx-swift-0.33.1-prebuilt-cmlx.patch`: replaces the `Cmlx` source
  target (which would compile Metal kernels) with a local binary target using
  `path: "../Cmlx.xcframework"`, relative to the patched `mlx-swift` checkout.
  No URL download or Metal toolchain invocation is performed by SwiftPM.
- `patches/mlx-audio-swift-v0.2.2-local-mlx-swift.patch`: makes
  `mlx-audio-swift` depend on the local `../mlx-swift` checkout instead of
  fetching it from a remote URL.

Both patches are plain unified diffs and apply with `git apply` or
`patch -p1` from the respective package root.

## Build and runtime deployment

With the checkouts, patches, lockfile, and local `Cmlx.xcframework` in place,
the release build command is:

```sh
swift build -c release \
  --package-path engine \
  --scratch-path engine/.build/spm \
  --force-resolved-versions
```

Notes:

- Use the resolved lockfile (`--force-resolved-versions`); upstream manifests
  contain floating version ranges.
- The executable is dynamically linked against `Cmlx.framework` and Swift
  runtime components. Production deployment must ship `Cmlx.framework`
  (arm64) and `libswiftCompatibilitySpan.dylib` with the helper, remove any
  build-machine absolute `LC_RPATH`, and add the runtime sidecar rpath used by
  the application bundle (for example `@executable_path/pcm2text-libs` or the
  App Frameworks rpath). The executable itself has no embedded rpath
  assumption beyond standard SwiftPM output.
- Model weights are not part of this repository or the executable. Model
  directories are supplied at runtime via `--model`.

### Checkout validation and drift handling

`engine/build-helper.sh` does not trust cached checkouts under `engine/.build`.
Before building it computes the expected tree for each local package from the
pinned commit plus its patch (`patches/mlx-swift-0.33.1-prebuilt-cmlx.patch`,
`patches/mlx-audio-swift-v0.2.2-local-mlx-swift.patch`) with an isolated Git
environment (`GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`,
`GIT_INDEX_FILE`, `GIT_OPTIONAL_LOCKS=0`), then compares each checkout exactly
(`checkout_is_exact`): the directory must be its own Git worktree root, `HEAD`
must equal the pinned commit, `git diff --quiet --no-ext-diff --no-textconv
<expected-tree>` must be clean, and `git ls-files --others` must be empty
(untracked and ignored files both count). The cases are:

- missing checkout: clone the pinned tag/commit, apply the patch, and require
  the exact tree afterwards;
- exact checkout: reuse the cache silently;
- pristine checkout at the pinned commit without the patch: apply the patch in
  place, verify the patch marker, and require the exact tree afterwards;
- anything else (drift): leave the developer directory byte-for-byte untouched
  (never deleted, never patched), clone a fresh exact checkout under
  `engine/.build/clean/pkg/.build/<name>`, print a message naming both
  directories, and continue with the clean checkout.

When either checkout drifted, the helper builds through a clean package mirror
prepared at `engine/.build/clean/pkg`: it reuses an exact clean checkout or
replaces a stale one, copies only from an exact checkout (failing closed
otherwise), copies `Package.swift`, `Package.resolved`, and `Sources/` from
`engine/`, and links `.build/Cmlx.xcframework` relatively to
`../../../Cmlx.xcframework`. The release build then runs `swift build -c release
--package-path engine/.build/clean/pkg --scratch-path engine/.build/spm
--force-resolved-versions` instead of the source package directory; with no
drift it builds `--package-path engine` as before. The offline cases are in
`engine/tests/build-helper-checkout-tests.sh` (run by `engine/tests/run.sh`):
exact reuse, missing clone, pristine patch in place, every drift class keeping
the developer directory unchanged, clean mirror reuse and stale replacement,
and source-anchor checks on `main()`.

## Command line

```text
pcm2text --token-stdin --model <dir> [options]

  --token-stdin               read token as one line from stdin (required)
  --model <dir>               local model directory (required)
  --parent-pid <pid>          exit when parent process disappears
  --host <addr>               only 127.0.0.1 is accepted (default 127.0.0.1)
  --port <n|0>                TCP port; 0 picks a free port (default 0)
  --language <auto|zh|en|..>  default transcription language (default auto)
  --idle-timeout <seconds>    idle exit timeout; 0 disables (default 120)
  --context <text>            default context for Qwen3-ASR only
  --max-seconds <n>           per-request audio limit; 0 disables
                              (default 8388, derived from the 256 MiB cap)
  -h, --help                  print usage to stdout and exit 0
```

Security and validation rules:

- A token is accepted only through stdin via `--token-stdin`; command-line token
  options are rejected. The helper reads one line (stripping trailing CR/LF),
  validates 32..4096 printable ASCII bytes (`0x21..0x7E`, no whitespace), and
  closes stdin.
- The token, audio, and transcript text are never written to logs or stdout.
- `--host` accepts only the literal loopback address `127.0.0.1`. The listener
  binds `AF_INET` `127.0.0.1` only.
- `--threads` and `--lib-dir` are not part of this helper and are rejected as
  unknown options.
- `--language` accepts `auto` or a non-empty UTF-8 token up to 32 bytes of
  ASCII letters/digits/`_`/`-` or Unicode alphabetic characters (for names such
  as the Chinese word for Chinese).
- Numeric validation: port `0..65535`, parent pid `1..2147483647`,
  idle timeout `0..86400`, max seconds `0..86400`.
- Argument errors and token-stdin errors log `pcm2text failed {"reason":...}`
  to stderr and exit `2`; help exits `0`. Failed startup or model loading exits
  `1`.
- `--max-seconds 0` disables the duration check; the 256 MiB request body limit
  still applies. The default `8388` is `(256 * 1024 * 1024 / 2) / 16000`
  (integer seconds of 16 kHz mono 16-bit PCM).

## Model families and loading

`--model` must be a directory containing a readable `config.json`. The helper
reads `model_type`:

| `model_type` | `family` in logs | Context support | Default Chinese punctuation | Language handling |
|---|---|---:|---:|---|
| `qwen3_asr` | `qwen3_asr` | yes | off | full names (`Chinese`, `English`, ...); `auto` -> nil |
| `whisper` | `whisper` | no | on | full names; `auto` -> nil |

Unknown or missing `model_type` logs
`pcm2text failed {"reason":"unsupported-model-type"}` and exits `1`.
Missing/invalid directories or config files fail with a `model load failed: ...`
reason.

Quantization is read from `config.json` keys `quantization_config.bits` or
`quantization.bits` (falling back to a `-<n>bit` directory suffix, then
`none`). The reported `quant` is `"8bit"`, `"4bit"`, or `"none"`.

Offline loading rules:

- Model loading uses family-specific local directory loaders; the helper's own
  source never calls a remote model factory. Transitive SwiftPM dependencies
  still link `Network.framework` / HubApi, so the zero-outbound claim is limited
  to the helper source and the three curated local-folder loading paths
  (static inspection and offline preflight; a network-isolated real-weight run
  is still pending).
- Whisper requires a local `tokenizer.json` in the model directory. If it is
  missing, the helper fails at load time instead of entering the loader's hub
  fallback.
- Qwen3-ASR may create a derived `tokenizer.json` inside the model directory;
  the directory must be writable.

### Warmup

After the model loads, the loader logs `model-loaded` and runs one warmup
inference on 1 second of silence before logging `ready` and accepting requests.
`/health` remains `503 {"status":"loading model"}` through warmup. Warmup
failure logs `pcm2text failed {"reason":"warmup-failed"}` and exits `1`.

## HTTP API

Every connection is a single HTTP/1.1 request with `Connection: close`. All
requests, including `/health` and unknown paths, require header
`X-D3200-Token` with the stdin-provided token. Missing, empty, or wrong tokens
return `401 {"error":"unauthorized"}`; duplicate single-value headers (including
`x-d3200-token`, `content-length`, `transfer-encoding`, `content-type`,
`expect`, `host`) return `400`.

Endpoints:

- `GET /health` (query ignored): `200 {"status":"ok"}` when ready, or
  `503 {"status":"loading model"}` until model load and warmup complete.
  Other methods return `405` with `Allow: GET`.
- `POST /inference` and `POST /v1/audio/transcriptions`: multipart/form-data
  transcription. Other methods return `405` with `Allow: POST`. Requests before
  readiness return `503 {"error":"loading model"}`.

Multipart fields:

- `file` (required, first part named `file`): non-empty 16 kHz mono PCM16 WAV.
  The WAV parser requires `RIFF`/`WAVE`, PCM format 1, mono, 16 kHz, 16-bit,
  block align 2, even non-zero data size, and valid chunk boundaries. Errors
  are returned as HTTP 400 with the parser message (for example
  `expected 16 kHz WAV`, `expected mono WAV`, `missing WAV data chunk`).
- `language`: optional; trimmed non-empty value overrides `--language`.
  Valid token syntax is checked first (`invalid language`). Mapping:
  - Qwen/Whisper: `zh`, `Chinese`, and the Chinese word for Chinese map to
    `Chinese`; common ISO codes/names map to full language names (`en` ->
    `English`, etc.); unknown names pass through; `auto` maps to nil.
  - Unknown/fake families (test seam only) pass the trimmed value through.
- `context`: optional, Qwen3-ASR only (when the backend reports context
  support). Trimmed non-empty value overrides `--context`; otherwise the CLI
  default is used. Ignored for models with `"context":false`. Both the CLI
  flag and the multipart field are capped at 2048 UTF-8 bytes; a larger value
  returns HTTP 400 `context too long` (the CLI rejects it at startup).
- `response_format`: optional; empty or `json` accepted; anything else returns
  HTTP 400 `unsupported response_format`.
- `normalize_punctuation`: optional post-processing control:
  - absent or empty: enabled by default for `whisper`, disabled for the other
    families;
  - `zh` (also `on`, `true`, `1`): enable;
  - `none`, `off`, `false`, `0`, `no`: disable;
  - `default`, `auto`: use the family default;
  - other values: HTTP 400 `invalid normalize_punctuation`.
  When enabled, half-width punctuation inside Chinese sentences is converted
  only when its surrounding non-whitespace context is CJK or full-width:
  `,` -> U+FF0C, `.` -> U+3002, `?` -> U+FF1F, `!` -> U+FF01,
  `:` -> U+FF1A, `;` -> U+FF1B. ASCII numeric/ITN punctuation such as
  `2.5%`, `1,000`, `10:30`; punctuation inside ASCII tokens (for example
  `e.g.` or URLs); abbreviations such as `Dr. Smith`, `Fig. 3`, and
  `Mr. Jones`; scope operators such as `std::vector`; spaced operators such
  as `a ? b : c`; leading decimal points such as `.5`; and trailing URL
  query marks such as `https://a.b/path?` are left unchanged. Lines or
  sentences without CJK characters are unchanged.

- `timestamps`: optional (`1` / `true` enables pause-based offline VAD
  segmentation with ~700 ms pause splits and <= 30 s segments; omitted or `0`
  keeps single-chunk/default VAD behavior for low-latency live/draft requests).
- `X-D3200-Priority` header: optional request priority (`live` > `draft` >
  `offline`, default `offline`). Offline multi-chunk requests yield between
  chunks when a `live` request arrives; `draft` requests fail fast (`503`) when
  busy so they never block live speech.

Responses:

- Success: `{"text":"..."}` (when `timestamps=1` is requested, also includes
  `"segments":[{"start_ms":...,"end_ms":...,"text":"..."}]`).
- Partial backend notice: `{"text":"...","truncated":true,"notice":"..."}`
  and the `inference` log line includes the same `truncated`/`notice` fields.
- Failure: JSON `{"error":"..."}` with status 400, 401, 404, 405, 408, 413,
  431, 500, or 503.
- `/health` success/loading bodies use `{"status":...}`.

### Limits, timeouts, and concurrency

- Maximum request body: 256 MiB (`268435456` bytes), enforced for both
  `Content-Length` and chunked bodies (`413 Payload Too Large`).
- Request headers: 32768 bytes total, 8192 bytes per header line, at most 128
  headers (`431` when the head is too large, `400` on malformed lines).
- Multipart parser: at most 64 parts, 16384 bytes of part headers per part.
- Phase deadlines: request head 1000 ms, body 10000 ms, response send 10000 ms,
  early-response drain 1000 ms. Timeouts return `408` when a response can be
  sent. All socket waits use non-blocking sockets and 100 ms `poll` slices and
  stop on shutdown/idle deadlines.
- `Expect: 100-continue` is honored only for HTTP/1.1 after token
  authentication, route validation, readiness, and only on POST inference
  paths. Early responses skip `100 Continue`.
- After `401`, only already-available bytes are discarded without blocking.
  After 404/405/503/health early responses, a small unread body (<= 4 MiB, no
  `Expect`/`Transfer-Encoding`) is drained for up to 1000 ms.
- Worker pool: 4 worker threads with a 64-connection accept queue; overflow
  connections are closed. Network I/O is concurrent across connections while
  model inference is scheduled by priority (`live` > `draft` > `offline`).
- Token comparison is constant-time over UTF-8 bytes.

### Audio chunking (VAD)

Long inputs use the same default energy VAD configuration: 16 kHz, 20 ms
frames, RMS threshold 0.01, min gap 200 ms, min island 100 ms, hangover 100 ms,
split threshold 600000 ms, max chunk 180000 ms, lowest-energy split window
2000 ms. If a backend reports a smaller `maxAudioMs` (< 600000 ms), the max
chunk and split threshold are clamped to 90% of that limit (minimum 1000 ms).
Chunk outputs are trimmed, joined with single spaces, and an applied VAD logs:

```text
pcm2text vad {"chunks":N,"duration_ms":D,"threshold_ms":T,"max_chunk_ms":M,"chunk_ms":[...]}
```

If audio exceeds `--max-seconds`, the request returns HTTP 400
`{"error":"audio too long"}` before VAD/inference.

## Lifecycle and stderr markers

All stderr lines are single lines prefixed with `pcm2text `. Markers:

- `pcm2text starting` - after signal handlers are installed and before
  listener/model startup.
- `pcm2text listening {"port":N}` - after binding `127.0.0.1:<port>`.
- `pcm2text model-loading` - loader thread starting.
- `pcm2text model-loaded {"load_ms":M,"family":"...","quant":"...","source":"mlx","context":true|false}`
  - after model load, before warmup.
- `pcm2text ready {"port":N}` - after warmup; `/health` returns 200 from this
  point.
- `pcm2text inference {"ms":M}` or
  `pcm2text inference {"ms":M,"truncated":true,"notice":"..."}`.
- `pcm2text inference-error {"ms":M,"reason":"..."}` - backend failure.
- `pcm2text vad {...}` - when long-audio splitting is applied.
- `pcm2text idle-exit` - idle timeout reached with zero active requests; exit 0.
- `pcm2text parent-exit` - parent PID disappeared; exit 0.
- `pcm2text signal-exit {"signal":N}` - SIGTERM/SIGINT caught; exit 0.
- `pcm2text failed {"reason":"..."}` - argument/token error (exit 2), listener
  failure, unsupported model type, model load failure, or warmup failure
  (exit 1).

Process behavior:

- SIGTERM, SIGINT, and SIGPIPE handling: SIGTERM/SIGINT set flags in an
  async-signal-safe flag-only handler without `SA_RESTART`; SIGPIPE is ignored.
- `--parent-pid`: checked before binding (`ESRCH` logs `parent-exit` and exits
  0), then polled every 100 ms on a watchdog thread.
- While the model loader thread is still running, a parent-exit or signal logs
  its marker and exits immediately with code 0 (`_exit(0)`) so a loading
  process cannot be left stuck.
- Idle timeout is armed at ready time and refreshed when authenticated
  requests start/finish. `IdleState` tracks active requests; idle expiry only
  fires when active requests are zero, so an in-flight request is never
  interrupted by idle exit. `--idle-timeout 0` disables idle exit.
- On shutdown after ready, queued connections are closed, workers are joined,
  listeners are closed, and the process returns the lifecycle exit code.
- Model switching is process-level: send SIGTERM and start a new helper with a
  new `--model`. There is no `/v1/stream` endpoint in this helper.

## Offline test seam

The source tree separates pure core code from MLX-bound code so tests can
exercise the full CLI/HTTP/lifecycle contract without model weights, MLX
libraries, or external network access.

Pure core files (no MLX imports, compile together with a test harness):

```text
Log.swift Args.swift WAV.swift VAD.swift Multipart.swift Language.swift
Punctuation.swift Backend.swift ModelConfig.swift ProcessState.swift
IdleState.swift HTTP.swift Server.swift CLI.swift
```

MLX-bound files (only needed by the real executable):

```text
MLXBackend.swift Main.swift
```

Key seam types and entry points:

- `TranscriptionBackend` protocol (`Backend.swift`):
  - `var info: BackendInfo { get }`
  - `func load(modelPath: String) throws`
  - `func warmup() throws` (default no-op extension provided; MLX overrides)
  - `func transcribe(samples: [Float], language: String?, context: String) throws -> BackendTranscription`
- `BackendInfo` fields: `family`, `quant`, `source`, `contextSupported`,
  `maxAudioMs`.
- `BackendError` reasons: `.unsupportedModelType` ->
  `"unsupported-model-type"`, `.loadFailed(String)`, `.warmupFailed`,
  `.transcriptionFailed(String)`.
- `PCM2TextCLI.run(arguments:stdinFD:stdoutFD:backendFactory:) -> Int32` runs
  the same argument parsing, token stdin handling, signal installation,
  marker logging, listener, loader, idle/parent/signal lifecycle, and HTTP
  server with any injected backend. `Main.swift` supplies `MLXBackend`.
- `runServer(options:token:backend:) -> Int32` is the lower-level server entry
  point for in-process harnesses; callers are responsible for
  `resetProcessState()`, `installSignalHandlers()`, and logging `starting`
  before calling it (as `PCM2TextCLI.run` does).
- A test harness can compile the pure core files plus its own `main.swift`
  that defines a fake `TranscriptionBackend` and calls `PCM2TextCLI.run`.
  No test stub or environment-controlled fake backend is compiled into the
  release target.
- Pure helpers available to Swift tests: `parseArguments`, `readTokenLine`,
  `parseWav16kMonoPCM16`, `splitAudio`, `parseMultipartBoundary`,
  `parseMultipartBody`, `inspectModelDirectory`, `LanguageMapper.resolve`,
  `PunctuationNormalizer.normalizeChinese`,
  `PunctuationNormalizer.resolveOption`, `IdleState`, `constantTimeEquals`,
  `expect100Continue`, `createLoopbackListener`, `processInference`.
- `IdleState` exposes `arm(readyTimeNs:timeoutSeconds:)`,
  `requestStarted(timeoutSeconds:)`, `requestFinished(timeoutSeconds:completed:)`,
  `expireIfIdle(timeoutSeconds:)`, `pollTimeoutMs(timeoutSeconds:fallbackMs:)`,
  and `snapshot()`. `ActiveRequestGuard` calls `requestStarted` plus the idle
  deadline refresh at creation and `requestFinished` on `finish()`/`deinit`.
- Tests must bind port `0` (ephemeral loopback port), never a fixed bridge port
  or external network address, and must not use real model weights.

## Known limits and verification boundaries

- Model weights are not included; the helper requires a complete local model
  directory prepared with matching tokenizer/config/weight files.
- Real-model accuracy, performance, memory footprint, and macOS 14/15 device
  behavior have not been verified by this package alone. Real D3200 audio
  end-to-end verification on macOS 14/15 remains unverified for this helper;
  verify on a target machine with real audio and models before claiming support.
- Qwen3-ASR is the only family that uses `--context`/multipart `context`.
- The helper is built for arm64 macOS 14+. Production use is as an App child
  process; it can be run from a terminal for debugging with a local model and
  an ephemeral loopback port.
- Licensing: the engine sources are part of the repository's MIT-licensed
  code; third-party dependency and binary notices are recorded in the root
  `LICENSE`, `NOTICE`, and `THIRD-PARTY.md` files.
