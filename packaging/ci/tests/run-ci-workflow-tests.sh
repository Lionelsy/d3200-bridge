#!/bin/bash
# Static contract tests for .github/workflows/ci.yml.
#
# Parses the workflow with the system Ruby YAML parser and asserts:
#   * triggers, permissions, concurrency and the existing macos /
#     publish-snapshot jobs keep their key properties;
#   * every job uses the numbered macos-26 runner, whose image default Xcode
#     carries Swift >= 6.3; no job or step overrides the active Xcode (no
#     DEVELOPER_DIR, no xcode-select) and the older macos-15 label and its
#     Xcode 26.3 toolchain never come back;
#   * the Swift MLX helper build/test steps carry a read-only
#     Xcode >= 26.4 / Swift >= 6.3 toolchain guard, whose threshold behavior
#     is also exercised with fake xcodebuild/swift shims;
#   * flutter test passes --concurrency=3 (the 3-core runner defaults to 1)
#     and the helper build restores a pinned actions/cache for the SwiftPM
#     repository cache and the Cmlx archive;
#   * .github/dependabot.yml schedules only monthly grouped github-actions
#     updates (no scheduled pub updates);
#   * the macos bridge step is an arm64-only macOS 14 compile with arch,
#     minos and marker checks plus a separate bridge self-test step;
#   * the pcm2text helper step builds the Swift MLX helper via
#     packaging/build-engine.sh, runs check-helper-arch.sh on dist/r4/pcm2text,
#     checks the Swift MLX CLI/HTTP markers and rejects legacy stub/transcribe
#     tokens without ever invoking Metal or a Metal Toolchain;
#   * the offline-checks job runs every required offline gate without Flutter,
#     GUI tests, credentials or privilege escalation;
#   * no job step invokes the GUI-only native XCTest suite or embeds secrets;
#   * every action step is pinned to an approved full-SHA release with a
#     matching version comment and no retired Node 20 pins remain.
#
# Final line: CI WORKFLOW TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
WORKFLOW="$ROOT/.github/workflows/ci.yml"
DEPENDABOT="$ROOT/.github/dependabot.yml"
[ -f "$WORKFLOW" ] || { echo "missing workflow: $WORKFLOW" >&2; exit 2; }
[ -f "$DEPENDABOT" ] || { echo "missing dependabot config: $DEPENDABOT" >&2; exit 2; }

if [ -x /usr/bin/ruby ]; then
  RUBY=/usr/bin/ruby
elif command -v ruby >/dev/null 2>&1; then
  RUBY="$(command -v ruby)"
else
  echo "missing required command: ruby" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ci-workflow-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

cat > "$WORK/check.rb" <<'RUBY'
require "yaml"

path, guard_dir, dependabot_path = ARGV
failures = []

def check(failures, condition, desc)
  if condition
    puts "OK    #{desc}"
  else
    puts "BAD   #{desc}"
    failures << desc
  end
end

# Last line every toolchain guard prints before it hands over to the real work.
GUARD_END_LINE =
  'echo "toolchain ok: Xcode ${xcode_major}.${xcode_minor}, Swift ${swift_major}.${swift_minor}"'

def check_toolchain_guard_run(failures, run, label)
  check(failures, run.include?("set -euo pipefail"), "#{label} toolchain guard fails closed")
  check(failures, run.include?("xcodebuild -version"), "#{label} toolchain guard reads the Xcode version")
  check(failures, run.include?("swift --version"), "#{label} toolchain guard reads the Swift version")
  check(failures, run.include?("sed -n -E"), "#{label} toolchain guard parses version output fail-closed")
  check(failures, run.include?("unable to parse Xcode version"),
        "#{label} toolchain guard fails on unparseable Xcode output")
  check(failures, run.include?("unable to parse Swift version"),
        "#{label} toolchain guard fails on unparseable Swift output")
  check(failures,
        run.include?("Xcode >= 26.4 is required") &&
          run.include?('[ "$xcode_major" -lt 26 ]') &&
          run.include?('[ "$xcode_minor" -lt 4 ]'),
        "#{label} toolchain guard enforces Xcode >= 26.4")
  check(failures,
        run.include?("Swift >= 6.3 is required") &&
          run.include?('[ "$swift_major" -lt 6 ]') &&
          run.include?('[ "$swift_minor" -lt 3 ]'),
        "#{label} toolchain guard enforces Swift >= 6.3")
  check(failures, !run.include?("xcode-select"),
        "#{label} toolchain guard never switches the active Xcode")
end

# Lines of a step's run block up to and including the guard's last line, or
# nil when that line is missing (so a broken anchor can never hand the real
# build commands to the fake-toolchain run below).
def guard_prefix(run, end_marker)
  lines = []
  run.each_line do |line|
    lines << line
    return lines.join if line.strip == end_marker
  end
  nil
end

# Saves a lifted guard for the fake xcodebuild/swift threshold matrix.
def save_guard(failures, guard_dir, name, run)
  source = guard_prefix(run, GUARD_END_LINE)
  check(failures, !source.nil?, "#{name} toolchain guard ends with the 'toolchain ok' line")
  return unless source
  File.write(File.join(guard_dir, "guard-#{name}.sh"), source)
end

begin
  doc = YAML.safe_load(File.read(path), aliases: true)
rescue StandardError => e
  puts "BAD   ci.yml parses as YAML (#{e.message})"
  exit 1
end
check(failures, doc.is_a?(Hash), "ci.yml parses as a YAML mapping")
exit 1 unless doc.is_a?(Hash)

check(failures, doc["name"] == "macOS CI", "workflow name unchanged")

on_block = doc["on"] || doc[true]
check(failures, on_block.is_a?(Hash), "triggers parse as a mapping")
on_block ||= {}
push = on_block["push"] || {}
check(failures, push.is_a?(Hash) && push["branches"] == ["main"], "push trigger stays main-only")
check(failures, on_block.key?("pull_request"), "pull_request trigger present")
wd = on_block["workflow_dispatch"] || {}
inputs = wd["inputs"] || {}
bi = inputs["build_installer"] || {}
check(failures, bi["type"] == "boolean" && bi["default"] == false,
      "workflow_dispatch keeps the build_installer boolean input")
check(failures, !on_block.key?("pull_request_target"), "no pull_request_target trigger added")

perms = doc["permissions"] || {}
check(failures, perms == { "contents" => "read" }, "permissions stay contents: read")

conc = doc["concurrency"] || {}
check(failures,
      conc["group"] == "macos-ci-${{ github.workflow }}-${{ github.ref }}" &&
        conc["cancel-in-progress"] == true,
      "concurrency group and cancel-in-progress unchanged")

jobs = doc["jobs"] || {}
check(failures, jobs.keys.sort == ["macos", "offline-checks", "publish-snapshot"],
      "jobs are exactly macos, offline-checks and publish-snapshot")
check(failures,
      jobs.values.all? { |j| j.is_a?(Hash) && j["runs-on"] == "macos-26" },
      "every job uses the numbered macos-26 runner")
check(failures,
      jobs.values.all? { |j| j.is_a?(Hash) && j["runs-on"].is_a?(String) },
      "every runs-on is a literal runner label, not a dynamic expression")
raw = File.read(path)
check(failures, !raw.match?(/runs-on:\s*["']?macos-latest/), "workflow never uses macos-latest")
check(failures, !raw.include?("macos-15"), "workflow never uses the older macos-15 runner label (max Xcode 26.3 / Swift 6.2.4)")
check(failures, raw.include?("runs-on: macos-26"), "workflow uses the macos-26 runner label")
check(failures, !raw.include?("Xcode_26.3"), "workflow never selects the Xcode 26.3 toolchain")
check(failures, !raw.include?("xcode-select"), "workflow never changes the active Xcode")
step_envs = jobs.values.flat_map do |job|
  job.is_a?(Hash) ? (job["steps"] || []).map { |s| s.is_a?(Hash) ? (s["env"] || {}) : {} } : []
end
check(failures,
      jobs.values.all? { |j| j.is_a?(Hash) && !(j["env"] || {}).key?("DEVELOPER_DIR") } &&
        step_envs.none? { |env| env.key?("DEVELOPER_DIR") },
      "no job or step overrides the active Xcode through DEVELOPER_DIR")

# --- macos job -------------------------------------------------------------
macos = jobs["macos"] || {}
check(failures, macos["runs-on"] == "macos-26", "macos job runs on macos-26")
check(failures, macos["timeout-minutes"] == 60, "macos job timeout is 60 minutes")
macos_steps = macos["steps"] || []
check(failures, macos_steps.all? { |s| s.is_a?(Hash) },
      "macos job steps are mappings")
macos_runs = macos_steps.map { |s| s["run"].to_s }.join("\n")
%w[
  flutter\ --version
  flutter\ pub\ get
  flutter\ analyze
  flutter\ test
  flutter\ build\ macos\ --debug
].each do |cmd|
  check(failures, macos_runs.include?(cmd), "macos job still runs: #{cmd}")
end
check(failures, macos_runs.include?("flutter test --concurrency=3"),
      "macos job runs flutter test with explicit --concurrency=3 (3-core runner default is 1)")
check(failures, macos_runs.scan("flutter test --concurrency").length == 1,
      "macos job runs flutter test with --concurrency exactly once")
flutter_test_step = macos_steps.find { |s| s["name"].to_s == "flutter test (fresh TMPDIR, D13 assertion)" }
check(failures,
      !flutter_test_step.nil? &&
        flutter_test_step["run"].to_s.include?('if [ -e "$TMPDIR/AnkerRecorder" ]'),
      "flutter test step keeps the fresh-TMPDIR D13 assertion")

check(failures,
      macos_steps.none? { |s| s["name"].to_s.start_with?("Verify Xcode and Swift toolchain") },
      "macos job has no global toolchain guard step")
check(failures,
      macos_steps.none? { |s| (s["env"] || {}).key?("DEVELOPER_DIR") },
      "macos job never overrides the active Xcode (every step keeps the image default)")
check(failures,
      macos_steps.select { |s| s["uses"].to_s.include?("flutter") ||
        s["run"].to_s.lines.any? { |l| l.strip.start_with?("flutter ") } }
        .none? { |s| (s["env"] || {}).key?("DEVELOPER_DIR") },
      "macos Flutter steps keep the default Xcode (no DEVELOPER_DIR)")

gen_step = macos_steps.find { |s| s["name"].to_s == "flutter gen-l10n freshness" }
check(failures, !gen_step.nil?, "macos job has the flutter gen-l10n freshness step")
if gen_step
  gen_run = gen_step["run"].to_s
  generate_index = macos_steps.index(gen_step)
  analyze_index = macos_steps.index { |s| s["name"].to_s == "flutter analyze" }
  check(failures, gen_run.include?("flutter gen-l10n"),
        "gen-l10n freshness reruns flutter gen-l10n")
  check(failures,
        gen_run.include?("shasum -a 256") &&
          gen_run.include?("LC_ALL=C sort -z") &&
          gen_run.include?("before=") &&
          gen_run.include?("after="),
        "gen-l10n freshness compares sorted SHA-256 lists before and after generation")
  check(failures,
        gen_run.include?('git status --porcelain --untracked-files=all -- "$generated"'),
        "gen-l10n freshness rejects untracked or uncommitted generated files")
  check(failures,
        !analyze_index.nil? && generate_index < analyze_index,
        "gen-l10n freshness runs before flutter analyze")
end

bridge_step = macos_steps.find { |s| s["name"].to_s.include?("bridge arm64 compile") }
check(failures, !bridge_step.nil?, "macos job has the arm64-only bridge compile step")
if bridge_step
  run = bridge_step["run"].to_s
  check(failures, bridge_step["working-directory"] == "bridge",
        "bridge compile step runs in bridge/")
  check(failures, run.include?("-target arm64-apple-macos14.0"),
        "bridge compiles a single arm64 macOS 14 target")
  check(failures,
        !run.include?("-target x86_64") && !run.include?("lipo -create") &&
          !run.include?("lipo -thin"),
        "bridge step has no x86_64 slice or lipo merge")
  check(failures, run.include?("codesign --force -s -"), "arm64 bridge is ad-hoc signed")
  check(failures,
        run.include?("lipo -archs") && run.include?('if [ "$archs" != "arm64" ]'),
        "bridge compile step enforces lipo -archs == arm64")
  check(failures,
        run.include?("vtool -show-build") && run.include?('minos[[:space:]]+14\.0'),
        "bridge compile step enforces a macOS 14.0 minimum deployment target")
  check(failures, !run.include?("check-helper-arch.sh"),
        "bridge step does not call the pcm2text-specific check-helper-arch.sh")
  check(failures, run.include?("--parent-pid"), "bridge compile step checks the --parent-pid marker")
  check(failures, run.include?("engine restart succeeded"),
        "bridge compile step checks the engine restart marker")
  check(failures, run.include?("--monitor-idle-sleep"),
        "bridge compile step checks the monitor idle sleep marker")
end

self_test_step = macos_steps.find do |s|
  s["name"].to_s == "bridge self-test" || s["run"].to_s.include?("--self-test")
end
check(failures, !self_test_step.nil?, "macos job has a bridge self-test step")
if self_test_step
  st_run = self_test_step["run"].to_s
  check(failures, st_run.include?("pcm2blackhole") && st_run.include?("--self-test"),
        "bridge self-test runs the compiled helper with --self-test")
end

pcm2text_step = macos_steps.find { |s| s["name"].to_s.include?("pcm2text helper build") }
check(failures, !pcm2text_step.nil?, "macos job has the pcm2text helper build step")
if pcm2text_step
  p_run = pcm2text_step["run"].to_s
  check(failures, !(pcm2text_step["env"] || {}).key?("DEVELOPER_DIR"),
        "pcm2text helper build step keeps the image default Xcode (no DEVELOPER_DIR)")
  check_toolchain_guard_run(failures, p_run, "pcm2text helper build")
  check(failures,
        p_run.include?("swift --version") && p_run.include?("bash packaging/build-engine.sh") &&
          p_run.index("swift --version") < p_run.index("bash packaging/build-engine.sh"),
        "pcm2text helper build verifies Swift >= 6.3 before building")
  check(failures,
        p_run.include?("cmp engine/.build/spm/checkouts/swift-asn1/NOTICE.txt LICENSES/swift-asn1-NOTICE.txt") &&
          p_run.include?("cmp engine/.build/mlx-swift/ACKNOWLEDGMENTS.md LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt"),
        "pcm2text helper build compares vendored NOTICE/ACKNOWLEDGMENTS byte-for-byte with pinned checkouts")
  check(failures, p_run.include?("bash packaging/build-engine.sh"),
        "pcm2text helper step builds the Swift MLX helper via packaging/build-engine.sh")
  check(failures,
        !p_run.include?("--precompiled") && !p_run.include?("PCM2TEXT_ENGINE_MODE"),
        "pcm2text helper step has no legacy precompiled/engine-mode flags")
  check(failures, p_run.include?("packaging/ci/check-helper-arch.sh dist/r4/pcm2text"),
        "pcm2text helper step runs check-helper-arch.sh on dist/r4/pcm2text")
  check(failures,
        !p_run.include?("packaging/build-engine.sh --"),
        "pcm2text helper step invokes build-engine.sh with no mode flags")
  [
    "X-D3200-Token",
    "pcm2text starting",
    "pcm2text listening",
    "pcm2text model-loading",
    "pcm2text failed",
    "pcm2text parent-exit",
    "model-loaded",
    "idle-exit",
    "inference-error",
    "signal-exit",
  ].each do |marker|
    check(failures, p_run.include?(marker), "pcm2text helper step checks marker: #{marker}")
  end
  check(failures, p_run.include?("--token-stdin") && p_run.include?("--max-seconds") &&
    p_run.include?("unsupported-model-type"),
        "pcm2text helper step runs the runtime startup marker smoke check")
  check(failures,
        p_run.include?("'--model <dir>'") && p_run.include?("'/health'") &&
          p_run.include?("'/inference'") && p_run.include?("'/v1/audio/transcriptions'") &&
          p_run.include?("'127.0.0.1'"),
        "pcm2text helper step checks the Swift MLX CLI/HTTP surface markers")
  check(failures,
        p_run.include?("for old_opt in '--threads' '--lib-dir'") &&
          p_run.include?("still advertises the removed option"),
        "pcm2text helper step rejects the removed --threads/--lib-dir options")
  check(failures, !p_run.include?("bash engine/build-helper.sh") &&
    !p_run.include?("./engine/build-helper.sh"),
        "pcm2text helper step builds only through packaging/build-engine.sh")
  check(failures, p_run.include?("PCM2TEXT_STUB_") && p_run.include?("contains forbidden stub/legacy token"),
        "pcm2text helper step rejects the legacy offline stub marker")
  check(failures,
        p_run.include?("transcribe.cpp") && p_run.include?("libtranscribe.dylib") &&
          p_run.include?("libggml") && p_run.include?("silero_vad"),
        "pcm2text helper step rejects legacy transcribe.cpp/sidecar tokens")
  check(failures, p_run.include?('"$helper" --help'),
        "pcm2text helper step smoke-tests the helper --help output")
  check(failures, p_run.include?("strings -a"),
        "pcm2text helper step inspects the built binary markers")
end

cache_step = macos_steps.find { |s| s["uses"].to_s.start_with?("actions/cache@") }
check(failures, !cache_step.nil?, "macos job restores the SwiftPM/Cmlx cache")
if cache_step
  check(failures, cache_step["uses"] == "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9",
        "SwiftPM cache uses the pinned actions/cache release")
  cache_paths = cache_step.dig("with", "path").to_s
  check(failures,
        cache_paths.include?("~/Library/Caches/org.swift.swiftpm") &&
          cache_paths.include?("engine/.build/Cmlx.xcframework.zip"),
        "cache covers the SwiftPM repository cache and the pinned Cmlx archive")
  cache_key = cache_step.dig("with", "key").to_s
  check(failures,
        cache_key.include?("hashFiles('engine/Package.resolved', 'engine/build-helper.sh')"),
        "cache key is derived from engine/Package.resolved and engine/build-helper.sh")
  check(failures, cache_step.dig("with", "restore-keys").to_s.include?("swiftpm-"),
        "cache has a SwiftPM restore-keys prefix")
  pcm_idx = macos_steps.index(pcm2text_step)
  check(failures, !pcm_idx.nil? && macos_steps.index(cache_step) < pcm_idx,
        "cache step runs before the pcm2text helper build")
end

# --- offline-checks job ----------------------------------------------------
offline = jobs["offline-checks"] || {}
check(failures, offline["runs-on"] == "macos-26", "offline-checks runs on macos-26")
check(failures, offline["timeout-minutes"] == 30, "offline-checks timeout is 30 minutes")
check(failures, !offline.key?("needs"), "offline-checks has no needs dependency")
offline_steps = offline["steps"] || []
offline_runs = offline_steps.map { |s| s["run"].to_s }.join("\n")
check(failures,
      offline_steps.none? { |s| s["name"].to_s.start_with?("Verify Xcode and Swift toolchain") },
      "offline-checks has no global toolchain guard step")
checkout = offline_steps.find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
check(failures, !checkout.nil? && checkout.dig("with", "persist-credentials") == false,
      "offline-checks checks out with persist-credentials: false")
[
  "packaging/verify-license.sh",
  "packaging/verify-r4.sh",
  "packaging/ci/check-deps-license.sh",
  "packaging/ci/run-packaging-tests.sh",
  "engine/tests/run.sh",
  "bridge/tests/run-*.sh",
  "blackhole-src/BlackHoleTests/run-host-tests.sh",
  "run-shellcheck.sh --require",
].each do |cmd|
  check(failures, offline_runs.include?(cmd), "offline-checks runs: #{cmd}")
end
engine_test_step = offline_steps.find { |s| s["name"].to_s == "pcm2text engine offline tests" }
check(failures, !engine_test_step.nil?,
      "offline-checks has a dedicated pcm2text engine offline test step")
check(failures, !offline_runs.include?("build-engine.sh"),
      "offline-checks stays offline and does not run the network build-engine step")
check(failures, !offline_runs.include?("build-helper.sh"),
      "offline-checks stays offline and does not run engine/build-helper.sh")
if engine_test_step
  check(failures, !(engine_test_step["env"] || {}).key?("DEVELOPER_DIR"),
        "engine offline test step keeps the image default Xcode (no DEVELOPER_DIR)")
  engine_run = engine_test_step["run"].to_s
  check_toolchain_guard_run(failures, engine_run, "offline-checks engine tests")
  check(failures,
        engine_run.include?("swift --version") && engine_run.include?("bash engine/tests/run.sh") &&
          engine_run.index("swift --version") < engine_run.index("bash engine/tests/run.sh"),
        "offline-checks engine tests verify Swift >= 6.3 before running")
end
check(failures,
      offline_steps.none? { |s| (s["env"] || {}).key?("DEVELOPER_DIR") },
      "offline-checks never overrides the active Xcode (every step keeps the image default)")
check(failures, offline_runs.include?("status=1") && offline_runs.include?('exit "$status"'),
      "bridge runner loop accumulates failures and exits with the status")
check(failures, offline_runs.include?("brew install shellcheck"),
      "offline-checks installs shellcheck when missing")
check(failures, offline_runs.include?("command -v shellcheck"),
      "offline-checks only installs shellcheck when it is absent")
check(failures, offline_steps.none? { |s| s["uses"].to_s.include?("flutter") },
      "offline-checks does not install Flutter")

# --- publish-snapshot job --------------------------------------------------
pub = jobs["publish-snapshot"] || {}
check(failures, pub["if"] == "github.event_name == 'workflow_dispatch'",
      "publish-snapshot stays manual workflow_dispatch only")
check(failures, pub["runs-on"] == "macos-26", "publish-snapshot runs on macos-26")
check(failures, pub["timeout-minutes"] == 120, "publish-snapshot timeout stays 120 minutes")
pub_steps = pub["steps"] || []
check(failures,
      pub_steps.none? { |s| s["name"].to_s.start_with?("Verify Xcode and Swift toolchain") },
      "publish-snapshot has no global toolchain guard step")
check(failures,
      pub_steps.none? { |s| (s["env"] || {}).key?("DEVELOPER_DIR") },
      "publish-snapshot sets no DEVELOPER_DIR (every step keeps the image default Xcode)")
check(failures, pub_steps.map { |s| s["name"] } == [
  "Check out the repository",
  "Install Flutter 3.50.0",
  "verify-publish-snapshot.sh --head-only",
], "publish-snapshot steps are checkout, Flutter and snapshot verification")
pub_last = pub_steps.last || {}
pub_checkout = pub_steps.find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
check(failures, !pub_checkout.nil? && pub_checkout.dig("with", "persist-credentials") == false,
      "publish-snapshot checkout keeps persist-credentials: false")
check(failures, pub_last.dig("env", "BUILD_INSTALLER") == "${{ inputs.build_installer }}",
      "publish-snapshot still wires BUILD_INSTALLER input")
pub_run = pub_last["run"].to_s
check(failures,
      pub_run.include?("./packaging/verify-publish-snapshot.sh") &&
        pub_run.include?("--skip-installer"),
      "publish-snapshot still runs verify-publish-snapshot.sh with --skip-installer handling")
check(failures, !pub_last.dig("env", "PCM2TEXT_HELPER_TOOLCHAIN"),
      "publish-snapshot passes no helper-only toolchain override (the image default Xcode builds the helper)")

# --- safety invariants across every step ----------------------------------
forbidden = [
  "RunnerTests",
  "xcodebuild test",
  "secrets.",
  "su" + "do",
  "kill" + "all",
  "macos-latest",
  "macos-15",
  "Xcode_26.3",
  "DEVELOPER_DIR",
  "PCM2TEXT_HELPER_TOOLCHAIN",
  "x86_64",
  "lipo -create",
  "xcode-select",
  "xcrun metal",
  "MetalToolchain",
  "xcodebuild -downloadComponent",
  "--precompiled",
  "PCM2TEXT_ENGINE_MODE",
]
forbidden.each do |pat|
  check(failures, !raw.include?(pat), "workflow does not contain forbidden token: #{pat}")
end
check(failures, !raw.include?("build-engine.sh --"),
      "workflow never invokes build-engine.sh with legacy mode flags")
all_runs = jobs.values.flat_map { |j| (j["steps"] || []).map { |s| s["run"].to_s } }
check(failures, all_runs.any? { |r| r.include?("--self-test") },
      "workflow runs the bridge self-test")
check(failures, all_runs.none? { |r| r.include?("--require-deployable") || r.include?("build-installer.sh") },
      "workflow never builds or requires deployable artifacts")
check(failures, all_runs.any? { |r| r.include?("flutter pub get --enforce-lockfile") },
      "workflow resolves pub dependencies with --enforce-lockfile")
all_uses = jobs.values.flat_map { |j| (j["steps"] || []).map { |s| s["uses"] }.compact }
check(failures,
      !all_uses.empty? && all_uses.all? { |u| u.match?(/@[0-9a-f]{40}\z/) },
      "all CI workflow actions are pinned to full commit SHAs")
check(failures,
      all_uses.none? { |u| u.match?(/@(v\d|main|master|latest|HEAD)\z/) },
      "no CI workflow action uses a mutable ref")

ci_pins = {
  "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1" => "v7.0.1",
  "subosito/flutter-action@65e5822761c45b7f5db6a348c78e39e77e3ff2dc" => "v2.24.0",
  "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9" => "v6.1.0",
}
check(failures,
      all_uses.include?("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1") &&
        all_uses.include?("subosito/flutter-action@65e5822761c45b7f5db6a348c78e39e77e3ff2dc") &&
        all_uses.include?("actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9"),
      "CI workflow pins checkout, flutter-action and cache to their approved commits")
all_uses.each do |u|
  check(failures, ci_pins.key?(u), "CI action uses an approved pinned version: #{u}")
end
raw_uses = raw.lines.select { |l| l.match?(/^\s*-?\s*uses:\s*/) }
check(failures, raw_uses.length == all_uses.length,
      "every raw uses: line in ci.yml maps to a parsed step")
raw_uses.each do |line|
  m = line.match(/^\s*-?\s*uses:\s*(\S+)\s+#\s*(\S+)\s*$/)
  check(failures,
        !m.nil? && ci_pins[m[1]] == m[2],
        "ci.yml uses line carries the pinned version comment: #{line.strip}")
end
[
  "11d5960a326750d5838078e36cf38b85af677262",
  "ea165f8d65b6e75b540449e92b4886f43607fa02",
].each do |old|
  check(failures, !raw.include?(old),
        "ci.yml no longer references a Node 20 action pin: #{old}")
end

dep_raw = File.read(dependabot_path)
begin
  dep_doc = YAML.safe_load(dep_raw, aliases: true)
rescue StandardError => e
  dep_doc = nil
  puts "BAD   dependabot.yml parses as YAML (#{e.message})"
  failures << "dependabot.yml parses as YAML"
end
check(failures, dep_doc.is_a?(Hash) && dep_doc["version"] == 2,
      "dependabot.yml parses as version 2")
dep_updates = dep_doc.is_a?(Hash) ? (dep_doc["updates"] || []) : []
check(failures, dep_updates.is_a?(Array) && dep_updates.length == 1,
      "dependabot schedules exactly one ecosystem")
dep_update = dep_updates.is_a?(Array) ? (dep_updates[0] || {}) : {}
check(failures, dep_update["package-ecosystem"] == "github-actions",
      "dependabot schedules only github-actions (scheduled pub updates removed)")
check(failures,
      !dep_updates.is_a?(Array) || dep_updates.none? { |u| u.is_a?(Hash) && u["package-ecosystem"] == "pub" },
      "dependabot has no scheduled pub ecosystem")
check(failures, dep_update["directory"] == "/", "dependabot github-actions directory is /")
check(failures, (dep_update["schedule"] || {})["interval"] == "monthly",
      "dependabot github-actions schedule is monthly")
check(failures, dep_update["open-pull-requests-limit"] == 5,
      "dependabot github-actions open-pull-requests-limit stays 5")
dep_group = (dep_update["groups"] || {})["actions-minor-patch"] || {}
check(failures,
      dep_group["patterns"] == ["*"] && dep_group["update-types"] == ["minor", "patch"],
      "dependabot groups github-actions minor/patch updates")
check(failures, !dep_raw.include?("secrets."), "dependabot config carries no secrets")

Dir.mkdir(guard_dir) unless Dir.exist?(guard_dir)
if pcm2text_step
  save_guard(failures, guard_dir, "ci-macos-helper-build", pcm2text_step["run"].to_s)
end
if engine_test_step
  save_guard(failures, guard_dir, "ci-offline-engine-tests", engine_test_step["run"].to_s)
end

if failures.empty?
  puts "OK    all workflow assertions passed"
  exit 0
else
  puts "BAD   #{failures.length} workflow assertion(s) failed"
  exit 1
end
RUBY

GUARD_DIR="$WORK/guards"
OUT="$("$RUBY" "$WORK/check.rb" "$WORKFLOW" "$GUARD_DIR" "$DEPENDABOT" 2>&1)"
RC=$?
printf '%s\n' "$OUT"

STATUS=0
if [ "$RC" -ne 0 ]; then
  STATUS=1
fi

# --- toolchain guard behavior (fake read-only shims) -----------------------
# Every guard lifted out of the workflow runs against fake xcodebuild/swift.
# Swift 6.3 first ships in Xcode 26.4: the previous runner image stopped at
# Xcode 26.3 / Swift 6.2.4, which the old "Xcode >= 26.3" guard let through and
# the helper build then failed on swift-tools-version 6.3. The guard must
# reject that pair up front and still accept Xcode 26.4+ with Swift 6.3+.
if ls "$WORK"/guards/guard-*.sh >/dev/null 2>&1; then
  mkdir -p "$WORK/fake-bin"
  cat > "$WORK/fake-bin/xcodebuild" <<'SHIM'
#!/bin/bash
printf 'Xcode %s\nBuild version FAKE\n' "${FAKE_XCODE:-26.6}"
SHIM
  cat > "$WORK/fake-bin/swift" <<'SHIM'
#!/bin/bash
printf 'swift-driver version: 1.0 Apple Swift version %s (swiftlang-fake clang-fake)\nTarget: arm64-apple-macosx26.0\n' "${FAKE_SWIFT:-6.4.4}"
SHIM
  chmod +x "$WORK/fake-bin/xcodebuild" "$WORK/fake-bin/swift"

  GUARD_FAIL=0
  for guard in "$WORK"/guards/guard-*.sh; do
    label="$(basename "$guard" .sh)"
    while read -r expect xcode swift desc; do
      [ -n "$expect" ] || continue
      rc=0
      PATH="$WORK/fake-bin:$PATH" FAKE_XCODE="$xcode" FAKE_SWIFT="$swift" \
        /bin/bash "$guard" </dev/null >/dev/null 2>&1 || rc=$?
      if [ "$expect" = accept ] && [ "$rc" -eq 0 ]; then
        echo "OK    $label accepts $desc"
      elif [ "$expect" = reject ] && [ "$rc" -ne 0 ]; then
        echo "OK    $label rejects $desc"
      elif [ "$expect" = accept ]; then
        echo "BAD   $label rejects $desc (rc=$rc)"
        GUARD_FAIL=1
      else
        echo "BAD   $label accepts $desc"
        GUARD_FAIL=1
      fi
    done <<'MATRIX'
accept 26.4 6.3 the minimum Xcode 26.4 / Swift 6.3
accept 26.6 6.3 Xcode 26.6 / Swift 6.3
accept 26.6 6.4.4 Xcode 26.6 / Swift 6.4.4
accept 27.3 6.5 a newer Xcode 27.3 / Swift 6.5
reject 26.3 6.3 Xcode 26.3 even with Swift 6.3 (Xcode too old)
reject 26.3 6.2 Xcode 26.3 / Swift 6.2 (the previous runner image toolchain)
reject 26.2 6.3 Xcode 26.2
reject 25.4 6.4.4 Xcode 25.4
reject 26.4 6.2 Swift 6.2 on Xcode 26.4
reject 26.4 5.10 Swift 5.10 on Xcode 26.4
reject unknown 6.3 unparseable Xcode output
reject 26.4 unknown unparseable Swift output
MATRIX
  done
  if [ "$GUARD_FAIL" -ne 0 ]; then
    STATUS=1
  fi
fi

if [ "$STATUS" -ne 0 ]; then
  echo "CI WORKFLOW TESTS: FAILURES PRESENT"
  exit 1
fi
echo "CI WORKFLOW TESTS: ALL PASS"
exit 0
