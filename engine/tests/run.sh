#!/bin/bash
# Offline test driver for the Swift MLX pcm2text helper.
#
# No model weights, no MLX runtime libraries, and no external network are used.
# The pure Swift core sources are compiled with the system swiftc together with
# the weight-free FakeBackend test seam in engine/tests. Every spawned helper
# listens only on 127.0.0.1:0.
#
# Coverage mapping from the removed C++/Python suites:
#   engine/tests/test_vad.cpp -> PureCoreTests.swift (testVAD) and
#       LifecycleTests.swift (testVADEndToEnd)
#   engine/tests/test_backend.cpp -> TestSupport.swift (FakeBackend)
#   engine/tests/test_engine.py -> PureCoreTests.swift (argument parsing,
#       token stdin, WAV, VAD, multipart, model config, language, punctuation,
#       IdleState + ActiveRequestGuard, protocol helpers, source contract),
#       ProtocolTests.swift (CLI, token stdin, model load failures, startup
#       markers, loading/warmup 503, health/auth/routing, language/context,
#       removed model-family rejection, normalize_punctuation, malformed multipart/WAV,
#       raw HTTP/256 MiB limits, backend 500, partial notices, concurrency,
#       max-seconds, no-leak/no-files), LifecycleTests.swift (parent PID,
#       signals, idle timeout, body timeout 408, slow drips, stalled
#       connections, VAD end to end, runtime network isolation)
#   engine/tests/test_contract.py -> the same Swift suites, plus source
#       contract checks for the Swift MLX package and build script
#   the old verify_artifact helper test is replaced by packaging/ci/check-helper-arch.sh
#       and the deployable checks in packaging/verify.sh --deployable
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

fail() { echo "ENGINE TESTS: FAIL: $*" >&2; exit 1; }

SWIFTC="${SWIFTC:-}"
if [ -z "$SWIFTC" ]; then
  if command -v swiftc >/dev/null 2>&1; then
    SWIFTC="$(command -v swiftc)"
  elif [ -x /usr/bin/swiftc ]; then
    SWIFTC=/usr/bin/swiftc
  else
    fail "swiftc not found (required for engine tests)"
  fi
fi

# 1. The helper never dials out: reject outbound network primitives.
if grep -rnE '\b(connect|getaddrinfo|gethostbyname|gethostbyaddr|sendto|recvfrom|inet_addr)\s*\(' \
    engine/Sources/pcm2text; then
  fail "engine/Sources/pcm2text contains an outbound network primitive"
fi

# 2. Naming hygiene: keep reserved tokens out of engine sources, tests, build
#    scripts, and documentation.
RESERVED_PATTERN='speech_|stt|moss|soniox|applespeech|ApiKey|package:http/'
hits="$(grep -rnE "$RESERVED_PATTERN" \
  engine/Sources engine/Package.swift engine/Package.resolved engine/README.md \
  engine/build-helper.sh engine/patches engine/tests \
  packaging/build-engine.sh \
  | grep -v '^engine/tests/run.sh:.*RESERVED_PATTERN=' || true)"
if [ -n "$hits" ]; then
  printf '%s\n' "$hits" >&2
  fail "reserved token found in engine files"
fi

# 3. All engine source and test files stay ASCII (public tree hygiene).
if LC_ALL=C grep -rn '[^ -~	]' \
    engine/Sources engine/Package.swift engine/Package.resolved engine/README.md \
    engine/build-helper.sh engine/patches engine/tests \
    packaging/build-engine.sh; then
  fail "non-ASCII byte found in engine files"
fi

# 4. Documentation hygiene: the README must document the stdin token and the
#    new helper contract without advertising argv token usage or stale flags.
grep -q -- '--token-stdin' engine/README.md \
  || fail "engine/README.md must document --token-stdin"
grep -q -- '--max-seconds' engine/README.md \
  || fail "engine/README.md must document --max-seconds"
grep -q -- 'model-loaded' engine/README.md \
  || fail "engine/README.md must document model-loaded"
grep -q -- 'X-D3200-Token' engine/README.md \
  || fail "engine/README.md must document X-D3200-Token"
if grep -nE 'pcm2text[[:space:]]+--token[[:space:]]+<token>|--token[[:space:]]+<token>[[:space:]]+required' engine/README.md; then
  fail "engine/README.md still documents argv --token as the usage"
fi
if LC_ALL=C grep -nE 'libtranscribe|libggml|silero_vad|transcribe\.cpp|prebuilt-dlopen' engine/README.md; then
  fail "engine/README.md still references removed C++ backend components"
fi

BUILD_DIR="$ROOT/build-packaging/engine-tests"
mkdir -p "$BUILD_DIR"

PURE_SOURCES=(
  "$ROOT/engine/Sources/pcm2text/Log.swift"
  "$ROOT/engine/Sources/pcm2text/Args.swift"
  "$ROOT/engine/Sources/pcm2text/WAV.swift"
  "$ROOT/engine/Sources/pcm2text/VAD.swift"
  "$ROOT/engine/Sources/pcm2text/Multipart.swift"
  "$ROOT/engine/Sources/pcm2text/Language.swift"
  "$ROOT/engine/Sources/pcm2text/Punctuation.swift"
  "$ROOT/engine/Sources/pcm2text/Backend.swift"
  "$ROOT/engine/Sources/pcm2text/ModelConfig.swift"
  "$ROOT/engine/Sources/pcm2text/ProcessState.swift"
  "$ROOT/engine/Sources/pcm2text/IdleState.swift"
  "$ROOT/engine/Sources/pcm2text/HTTP.swift"
  "$ROOT/engine/Sources/pcm2text/Server.swift"
  "$ROOT/engine/Sources/pcm2text/CLI.swift"
)

TEST_SOURCES=(
  "$ROOT/engine/tests/TestSupport.swift"
  "$ROOT/engine/tests/PureCoreTests.swift"
  "$ROOT/engine/tests/ProtocolTests.swift"
  "$ROOT/engine/tests/LifecycleTests.swift"
  "$ROOT/engine/tests/TestMain.swift"
)

OUT="$BUILD_DIR/pcm2text-tests"
LOG="$BUILD_DIR/pcm2text-tests.build.log"
echo "Building pcm2text Swift test harness with $SWIFTC"
"$SWIFTC" -swift-version 6 -O -warnings-as-errors \
  "${PURE_SOURCES[@]}" "${TEST_SOURCES[@]}" -o "$OUT" >"$LOG" 2>&1 || {
    cat "$LOG" >&2
    fail "pcm2text test harness compile failed"
  }
if [ -s "$LOG" ]; then
  cat "$LOG" >&2
  fail "pcm2text test harness compile produced warnings"
fi
echo "Built ${OUT#"$ROOT"/}"

echo "Running Swift offline suites"
PCM2TEXT_ENGINE_ROOT="$ROOT/engine" "$OUT" "$@"

echo "Running checkout validation tests"
bash "$ROOT/engine/tests/build-helper-checkout-tests.sh"

echo "All engine offline tests passed"
