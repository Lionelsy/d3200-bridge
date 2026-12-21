#!/bin/bash
# Offline test driver for pcm2text (no libraries, no weights, no external network).
# Builds the shipped stub backend plus independent test harnesses with the
# system clang++ and runs all offline suites. Every server binds 127.0.0.1:0.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

fail() { echo "ENGINE TESTS: FAIL: $*" >&2; exit 1; }

PYTHON="${PYTHON:-}"
if [ -z "$PYTHON" ]; then
  if command -v python3 >/dev/null 2>&1; then
    PYTHON="$(command -v python3)"
  elif [ -x /usr/bin/python3 ]; then
    PYTHON=/usr/bin/python3
  else
    fail "python3 not found (required for engine tests)"
  fi
fi

CXX="${CXX:-}"
if [ -z "$CXX" ]; then
  if [ -x /usr/bin/clang++ ]; then
    CXX=/usr/bin/clang++
  elif command -v clang++ >/dev/null 2>&1; then
    CXX="$(command -v clang++)"
  else
    fail "clang++ not found (required for engine tests)"
  fi
fi

# 1. The helper never dials out: reject outbound network primitives in sources.
if grep -rnE '\b(connect|getaddrinfo|gethostbyname|gethostbyaddr|sendto|recvfrom|inet_addr)\s*\(' engine/src; then
  fail "engine/src contains an outbound network primitive"
fi

# 2. Naming hygiene: keep the reserved tokens out of engine sources and build script.
RESERVED_PATTERN='speech_|stt|moss|soniox|applespeech|ApiKey|package:http/'
hits="$(grep -rnE "$RESERVED_PATTERN" \
  engine/src engine/CMakeLists.txt engine/README.md \
  engine/tests/run.sh engine/tests/test_engine.py engine/tools/verify_artifact.py \
  engine/tests/test_contract.py engine/tests/test_backend.cpp engine/tests/test_vad.cpp \
  packaging/build-engine.sh \
  | grep -v '^engine/tests/run.sh:.*RESERVED_PATTERN=' || true)"
if [ -n "$hits" ]; then
  printf '%s\n' "$hits" >&2
  fail "reserved token found in engine files"
fi

# 3. All source files stay ASCII (public tree hygiene).
if LC_ALL=C grep -rn '[^ -~	]' \
  engine/src engine/CMakeLists.txt engine/README.md \
  engine/tests/run.sh engine/tests/test_engine.py engine/tools/verify_artifact.py \
  engine/tests/test_contract.py engine/tests/test_backend.cpp engine/tests/test_vad.cpp \
  packaging/build-engine.sh; then
  fail "non-ASCII byte found in engine files"
fi

# 4. Documentation hygiene: the helper README must document --token-stdin and
#    must not advertise the argv token form as the usage line.
grep -q -- '--token-stdin' engine/README.md \
  || fail "engine/README.md must document --token-stdin"
if grep -nE 'pcm2text[[:space:]]+--token[[:space:]]+<token>|--token[[:space:]]+<token>[[:space:]]+required' engine/README.md; then
  fail "engine/README.md still documents argv --token as the usage"
fi

BUILD_DIR="$ROOT/build-packaging/engine-tests"
mkdir -p "$BUILD_DIR"

COMMON_SOURCES=(
  "$ROOT/engine/src/args.cpp"
  "$ROOT/engine/src/log.cpp"
  "$ROOT/engine/src/wav.cpp"
  "$ROOT/engine/src/vad.cpp"
  "$ROOT/engine/src/multipart.cpp"
  "$ROOT/engine/src/http.cpp"
  "$ROOT/engine/src/server.cpp"
  "$ROOT/engine/src/main.cpp"
)

build_binary() {
  local name="$1"
  shift
  local out="$BUILD_DIR/$name"
  local log="$BUILD_DIR/$name.build.log"
  echo "Building $name with $CXX"
  "$CXX" -std=c++17 -O2 -Wall -Wextra -Wpedantic \
    -I "$ROOT/engine/src" "$@" -o "$out" >"$log" 2>&1 || {
      cat "$log" >&2
      fail "$name compile failed"
    }
  if [ -s "$log" ]; then
    cat "$log" >&2
    fail "$name compile produced warnings"
  fi
  echo "Built ${out#"$ROOT"/}"
}

build_binary pcm2text-stub \
  -DPCM2TEXT_BACKEND_STUB=1 \
  "${COMMON_SOURCES[@]}" "$ROOT/engine/src/backend_stub.cpp"

build_binary pcm2text-harness \
  "${COMMON_SOURCES[@]}" "$ROOT/engine/tests/test_backend.cpp"

build_binary vad-unit-tests \
  "$ROOT/engine/src/vad.cpp" "$ROOT/engine/tests/test_vad.cpp"

echo "Running shipped stub backend suite"
"$PYTHON" -I "$ROOT/engine/tests/test_engine.py" "$BUILD_DIR/pcm2text-stub"

echo "Running VAD unit tests"
"$BUILD_DIR/vad-unit-tests"

echo "Running independent contract suite"
"$PYTHON" -I "$ROOT/engine/tests/test_contract.py" "$BUILD_DIR/pcm2text-harness"

echo "All engine offline tests passed"
