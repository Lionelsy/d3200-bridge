#!/bin/bash
# Static contract tests for .github/workflows/ci.yml.
#
# Parses the workflow with the system Ruby YAML parser and asserts:
#   * triggers, permissions, concurrency and the existing macos /
#     publish-snapshot jobs keep their key properties;
#   * the macos bridge step is a universal compile with arch + marker checks
#     and a separate bridge self-test step;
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
[ -f "$WORKFLOW" ] || { echo "missing workflow: $WORKFLOW" >&2; exit 2; }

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

path = ARGV.fetch(0)
failures = []

def check(failures, condition, desc)
  if condition
    puts "OK    #{desc}"
  else
    puts "BAD   #{desc}"
    failures << desc
  end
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

# --- macos job -------------------------------------------------------------
macos = jobs["macos"] || {}
check(failures, macos["runs-on"] == "macos-15", "macos job runs on macos-15")
check(failures, macos["timeout-minutes"] == 45, "macos job timeout stays 45 minutes")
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

bridge_step = macos_steps.find { |s| s["name"].to_s.include?("bridge universal compile") }
check(failures, !bridge_step.nil?, "macos job has the universal bridge compile step")
if bridge_step
  run = bridge_step["run"].to_s
  check(failures, bridge_step["working-directory"] == "bridge",
        "bridge compile step runs in bridge/")
  check(failures, run.include?("-target arm64-apple-macos12.0"), "bridge compiles an arm64 slice")
  check(failures, run.include?("-target x86_64-apple-macos12.0"), "bridge compiles an x86_64 slice")
  check(failures, run.include?("lipo -create"), "bridge slices are combined with lipo -create")
  check(failures, run.include?("codesign --force -s -"), "universal bridge is ad-hoc signed")
  check(failures, run.include?("packaging/ci/check-helper-arch.sh"),
        "bridge compile step runs check-helper-arch.sh")
  check(failures, run.include?("--parent-pid"), "bridge compile step checks the --parent-pid marker")
  check(failures, run.include?("engine restart succeeded"),
        "bridge compile step checks the engine restart marker")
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
  check(failures, p_run.include?("packaging/build-engine.sh --precompiled"),
        "pcm2text helper step builds the pinned precompiled lane")
  check(failures, p_run.include?("packaging/ci/check-helper-arch.sh dist/r4/pcm2text"),
        "pcm2text helper step runs check-helper-arch.sh on dist/r4/pcm2text")
  check(failures, p_run.include?("X-D3200-Token"),
        "pcm2text helper step checks the auth header marker")
  check(failures, p_run.include?('pcm2text listening {"port":'),
        "pcm2text helper step checks the listening marker")
  check(failures, p_run.include?('pcm2text ready {"port":'),
        "pcm2text helper step checks the ready marker")
  check(failures, p_run.include?("PCM2TEXT_STUB_"),
        "pcm2text helper step rejects the offline stub backend")
  check(failures, p_run.include?("dist/r4/pcm2text --help"),
        "pcm2text helper step smoke-tests the built binary")
  check(failures, p_run.include?("strings -a dist/r4/pcm2text"),
        "pcm2text helper step inspects the built binary markers")
end

# --- offline-checks job ----------------------------------------------------
offline = jobs["offline-checks"] || {}
check(failures, offline["runs-on"] == "macos-15", "offline-checks runs on macos-15")
check(failures, offline["timeout-minutes"] == 30, "offline-checks timeout is 30 minutes")
check(failures, !offline.key?("needs"), "offline-checks has no needs dependency")
offline_steps = offline["steps"] || []
offline_runs = offline_steps.map { |s| s["run"].to_s }.join("\n")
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
engine_test_step = offline_steps.find { |s| s["run"].to_s == "bash engine/tests/run.sh" }
check(failures, !engine_test_step.nil?,
      "offline-checks has a dedicated pcm2text engine offline test step")
check(failures, !offline_runs.include?("build-engine.sh"),
      "offline-checks stays offline and does not run the network build-engine step")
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
check(failures, pub["runs-on"] == "macos-15", "publish-snapshot runs on macos-15")
check(failures, pub["timeout-minutes"] == 120, "publish-snapshot timeout stays 120 minutes")
pub_steps = pub["steps"] || []
check(failures, pub_steps.map { |s| s["name"] } == [
  "Check out the repository",
  "Install Flutter 3.50.0",
  "verify-publish-snapshot.sh --head-only",
], "publish-snapshot steps unchanged")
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

# --- safety invariants across every step ----------------------------------
forbidden = [
  "RunnerTests",
  "xcodebuild test",
  "secrets.",
  "su" + "do",
  "kill" + "all",
]
raw = File.read(path)
forbidden.each do |pat|
  check(failures, !raw.include?(pat), "workflow does not contain forbidden token: #{pat}")
end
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

ci_pins = {
  "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1" => "v7.0.1",
  "subosito/flutter-action@65e5822761c45b7f5db6a348c78e39e77e3ff2dc" => "v2.24.0",
}
check(failures,
      all_uses.include?("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1") &&
        all_uses.include?("subosito/flutter-action@65e5822761c45b7f5db6a348c78e39e77e3ff2dc"),
      "CI workflow pins checkout and flutter-action to their approved commits")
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

if failures.empty?
  puts "OK    all workflow assertions passed"
  exit 0
else
  puts "BAD   #{failures.length} workflow assertion(s) failed"
  exit 1
end
RUBY

OUT="$("$RUBY" "$WORK/check.rb" "$WORKFLOW" 2>&1)"
RC=$?
printf '%s\n' "$OUT"

if [ "$RC" -ne 0 ]; then
  echo "CI WORKFLOW TESTS: FAILURES PRESENT"
  exit 1
fi
echo "CI WORKFLOW TESTS: ALL PASS"
exit 0
