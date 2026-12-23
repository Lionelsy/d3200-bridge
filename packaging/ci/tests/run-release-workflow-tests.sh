#!/bin/bash
# Contract tests for the unsigned release workflows and release-assets.sh.
#
# Part 1 parses .github/workflows/release-build.yml and release-upload.yml with
# the system Ruby YAML parser and asserts the frozen-source, read/write split,
# Draft-only, arm64/macOS 14 Swift MLX helper contract and no-signing/no-secrets
# properties, plus the parallel static-checks/build jobs, the needs-gated
# upload-candidate job (only it uploads release-candidate), the strict
# hygiene-only publish-snapshot check, numbered macos-26 runners and the
# read-only Xcode >= 26.4 / Swift >= 6.3 toolchain guards (thresholds are
# exercised with fake xcodebuild/swift shims). It also locks every action step
# to an approved full-SHA release with a matching version comment and rejects
# retired Node 20 pins.
#
# Part 2 copies the real staging script and helper into a throwaway git fixture
# and exercises stage/verify: success, exact checksum set, new MLX manifest
# fields and arm64/macOS 14 disclosures, legacy manifest/disclosure rejection,
# tamper/extra/missing rejection, source/tag mismatch and non-empty output
# refusal. It never touches the real repository's dist/, git refs or working
# tree.
#
# Final line: RELEASE WORKFLOW TESTS: ALL PASS | FAILURES PRESENT

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
BUILD_WF="$ROOT/.github/workflows/release-build.yml"
UPLOAD_WF="$ROOT/.github/workflows/release-upload.yml"
SCRIPT="$ROOT/packaging/ci/release-assets.sh"
TEMPLATE="$ROOT/packaging/ci/release-notes-template.md"
for f in "$BUILD_WF" "$UPLOAD_WF" "$SCRIPT" "$TEMPLATE"; do
  [ -f "$f" ] || { echo "missing required file: ${f#"$ROOT"/}" >&2; exit 2; }
done

if [ -x /usr/bin/ruby ]; then
  RUBY=/usr/bin/ruby
elif command -v ruby >/dev/null 2>&1; then
  RUBY="$(command -v ruby)"
else
  echo "missing required command: ruby" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/release-workflow-tests.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT

FAIL=0
CASES=0

if command -v shasum >/dev/null 2>&1; then
  CHECK_SHA256=(shasum -a 256)
elif command -v sha256sum >/dev/null 2>&1; then
  CHECK_SHA256=(sha256sum)
else
  echo "missing required command: shasum or sha256sum" >&2
  exit 2
fi

ok()  { printf 'OK    %s\n' "$*"; }
bad() { printf 'BAD   %s\n' "$*"; FAIL=1; }
case_ok() { CASES=$((CASES + 1)); ok "$*"; }
case_bad() { CASES=$((CASES + 1)); bad "$*"; }

refresh_sums() { # <assets-dir>
  local dir="$1" names=() name
  while IFS= read -r name; do
    [ -n "$name" ] && names+=("$name")
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -type f ! -name SHA256SUMS.txt -exec basename {} \; | LC_ALL=C sort)
  (cd "$dir" && "${CHECK_SHA256[@]}" "${names[@]}" > SHA256SUMS.txt)
}

# --- Part 1: workflow contract ---------------------------------------------
cat > "$WORK/check.rb" <<'RUBY'
require "yaml"

build_path, upload_path, guard_dir = ARGV
failures = []

def check(failures, cond, desc)
  if cond
    puts "OK    #{desc}"
  else
    puts "BAD   #{desc}"
    failures << desc
  end
end

def load_yaml(path)
  YAML.safe_load(File.read(path), aliases: true)
rescue StandardError => e
  raise "cannot parse #{File.basename(path)}: #{e.message}"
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
  build = load_yaml(build_path)
  upload = load_yaml(upload_path)
rescue StandardError => e
  puts "BAD   #{e.message}"
  exit 1
end

# --- release-build.yml -----------------------------------------------------
check(failures, build.is_a?(Hash), "release-build.yml parses as a mapping")
b_on = build["on"] || build[true]
check(failures, b_on.is_a?(Hash) && b_on.keys == ["workflow_dispatch"],
      "build workflow is manual workflow_dispatch only")
b_inputs = (b_on || {}).dig("workflow_dispatch", "inputs") || {}
check(failures, b_inputs.keys.sort == ["release_tag", "source_sha"],
      "build inputs are exactly source_sha and release_tag")
%w[source_sha release_tag].each do |key|
  i = b_inputs[key] || {}
  check(failures, i["required"] == true && i["type"] == "string",
        "build input #{key} is a required string")
end
check(failures, build["permissions"] == { "contents" => "read" },
      "build workflow permissions are contents: read")
b_conc = build["concurrency"] || {}
check(failures, b_conc["cancel-in-progress"] == false,
      "build concurrency does not cancel an in-flight candidate")
b_jobs = build["jobs"] || {}
check(failures, b_jobs.keys.sort == ["build", "static-checks", "upload-candidate"],
      "build workflow has static-checks, build and upload-candidate jobs")
static_job = b_jobs["static-checks"] || {}
build_job = b_jobs["build"] || {}
cand_job = b_jobs["upload-candidate"] || {}
check(failures, static_job["runs-on"] == "macos-26", "static-checks job runs on the numbered macos-26 runner")
check(failures, static_job["timeout-minutes"] == 60, "static-checks job timeout is 60 minutes")
check(failures, build_job["runs-on"] == "macos-26", "build job runs on the numbered macos-26 runner")
check(failures, build_job["timeout-minutes"] == 120, "build job timeout is 120 minutes")
check(failures, cand_job["runs-on"] == "ubuntu-24.04", "upload-candidate job runs on ubuntu-24.04")
check(failures, cand_job["timeout-minutes"] == 15, "upload-candidate job timeout is 15 minutes")
check(failures, !static_job.key?("needs") && !build_job.key?("needs"),
      "static-checks and build jobs run in parallel without needs")
check(failures, cand_job["needs"] == ["static-checks", "build"],
      "upload-candidate needs both static-checks and build to succeed")
s_steps = static_job["steps"] || []
b_steps = build_job["steps"] || []
c_steps = cand_job["steps"] || []
all_b_steps = s_steps + b_steps + c_steps
check(failures, [s_steps, b_steps, c_steps].all? { |steps| steps.all? { |s| s.is_a?(Hash) } },
      "build workflow steps are mappings")
check(failures,
      [static_job, build_job, cand_job].all? { |j| !(j["env"] || {}).key?("DEVELOPER_DIR") },
      "no release job sets DEVELOPER_DIR globally")
check(failures,
      all_b_steps.none? { |s| (s["env"] || {}).key?("DEVELOPER_DIR") },
      "every release step keeps the image default Xcode (no DEVELOPER_DIR)")
check(failures,
      all_b_steps.none? { |s| s["name"].to_s.start_with?("Verify Xcode and Swift toolchain") },
      "release jobs have no global toolchain guard step")

b_checkouts = all_b_steps.select { |s| s["uses"].to_s.start_with?("actions/checkout@") }
check(failures,
      b_checkouts.length == 3 &&
        b_checkouts.all? { |c| c.dig("with", "ref") == "${{ inputs.source_sha }}" &&
          c.dig("with", "persist-credentials") == false &&
          c.dig("with", "fetch-depth") == 0 &&
          c.dig("with", "fetch-tags") == true },
      "all three jobs pin source_sha with full tags and no persisted credentials")
b_checkout = b_steps.find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
check(failures,
      !b_checkout.nil? && b_checkout["uses"] == "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1",
      "build checkout uses the pinned actions/checkout release")

verify_steps = all_b_steps.select { |s| s["name"] == "Verify frozen source and release tag" }
check(failures, verify_steps.length == 3,
      "all three release jobs verify the frozen source and release tag")
verify_tokens = [
  "git rev-parse HEAD",
  "refs/tags/${RELEASE_TAG}^{commit}",
  'test "$SOURCE_SHA" = "$DISPATCH_SHA"',
  'test "$tag_commit" = "$SOURCE_SHA"',
  'test "v${version}" = "$RELEASE_TAG"',
  "inputs must be single-line",
  "soundcore-manager/pubspec.yaml",
]
verify_steps.each do |step|
  vrun = step["run"].to_s
  verify_tokens.each do |cmd|
    check(failures, vrun.include?(cmd), "frozen-source verification includes: #{cmd}")
  end
  check(failures,
        step.dig("env", "SOURCE_SHA") == "${{ inputs.source_sha }}" &&
          step.dig("env", "RELEASE_TAG") == "${{ inputs.release_tag }}" &&
          step.dig("env", "DISPATCH_SHA") == "${{ github.sha }}",
        "frozen-source verification receives the input and dispatch refs")
end

b_flutter_steps = all_b_steps.select { |s| s["uses"].to_s.include?("subosito/flutter-action") }
check(failures,
      b_flutter_steps.length == 1 && b_flutter_steps[0].dig("with", "flutter-version") == "3.50.0",
      "build uses Flutter 3.50.0 exactly once")
s_runs = s_steps.map { |s| s["run"].to_s }.join("\n")
b_runs = b_steps.map { |s| s["run"].to_s }.join("\n")
c_runs = c_steps.map { |s| s["run"].to_s }.join("\n")
all_b_runs = all_b_steps.map { |s| s["run"].to_s }.join("\n")
[
  ["static-checks", s_runs, "verify-license.sh"],
  ["static-checks", s_runs, "verify-r4.sh"],
  ["static-checks", s_runs, "check-deps-license.sh"],
  ["static-checks", s_runs, "run-packaging-tests.sh"],
  ["static-checks", s_runs, "bridge/tests/run-*.sh"],
  ["static-checks", s_runs, "blackhole-src/BlackHoleTests/run-host-tests.sh"],
  ["static-checks", s_runs, "run-shellcheck.sh --require"],
  ["static-checks", s_runs, "bash engine/tests/run.sh"],
  ["build", b_runs, "verify-license.sh"],
  ["build", b_runs, "verify-r4.sh"],
  ["build", b_runs, "check-deps-license.sh"],
  ["build", b_runs, "verify-publish-snapshot.sh --head-only --strict-hygiene --hygiene-only"],
  ["build", b_runs, "flutter pub get --enforce-lockfile"],
  ["build", b_runs, "flutter build macos --release"],
  ["build", b_runs, "bash packaging/build-engine.sh"],
  ["build", b_runs, "cmp engine/.build/spm/checkouts/swift-asn1/NOTICE.txt LICENSES/swift-asn1-NOTICE.txt"],
  ["build", b_runs, "cmp engine/.build/mlx-swift/ACKNOWLEDGMENTS.md LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt"],
  ["build", b_runs, "build-driver.sh"],
  ["build", b_runs, "./packaging/build-installer.sh"],
  ["build", b_runs, "git checkout HEAD -- soundcore-manager/macos/Podfile.lock"],
  ["build", b_runs, "verify-r4.sh --require-deployable"],
  ["build", b_runs, "release-assets.sh stage"],
  ["build", b_runs, "release-assets.sh verify"],
  ["upload-candidate", c_runs, 'release-assets.sh verify release-staging "$SOURCE_SHA" "$RELEASE_TAG"'],
].each do |job_name, runs, cmd|
  check(failures, runs.include?(cmd), "release #{job_name} job runs: #{cmd}")
end
check(failures, !all_b_runs.include?("flutter test") && !all_b_runs.include?("flutter build macos --debug"),
      "release build does not rerun the heavy snapshot test/debug path")
check(failures, !all_b_runs.include?("--skip-installer") && !all_b_runs.include?("--skip-heavy"),
      "release build uses the strict hygiene-only snapshot check (no skip-heavy/skip-installer heavy path)")
check(failures,
      all_b_runs.scan("bash packaging/build-engine.sh").length == 1 &&
        all_b_runs.scan("./packaging/build-driver.sh").length == 1 &&
        all_b_runs.scan("flutter build macos --release").length == 1,
      "release build compiles the Flutter Release app, Swift MLX helper and driver exactly once")
snapshot_step = b_steps.find { |s| s["name"] == "verify-publish-snapshot.sh --head-only --strict-hygiene --hygiene-only" }
check(failures,
      !snapshot_step.nil? &&
        snapshot_step["run"].to_s.strip == "./packaging/verify-publish-snapshot.sh --head-only --strict-hygiene --hygiene-only",
      "build job runs only the strict hygiene-only snapshot check")
check(failures, !s_steps.any? { |s| s["uses"].to_s.include?("flutter") || s["run"].to_s.include?("flutter ") },
      "static-checks job does not install or run Flutter")

s_names = s_steps.map { |s| s["name"].to_s }
s_order = ["Verify frozen source and release tag", "Offline static checks", "pcm2text engine offline tests"]
s_idx = s_order.map { |n| s_names.index(n) }
check(failures,
      s_idx.none?(&:nil?) && s_idx.each_cons(2).all? { |a, b| a < b },
      "static-checks runs identity -> offline gates -> engine tests in order")
b_names = b_steps.map { |s| s["name"].to_s }
b_order = [
  "Verify frozen source and release tag",
  "Install Flutter 3.50.0",
  "Static license and identity gates",
  "verify-publish-snapshot.sh --head-only --strict-hygiene --hygiene-only",
  "Cache SwiftPM repositories and Cmlx archive",
  "flutter pub get (release checkout)",
  "Build unsigned release app (Flutter default Xcode)",
  "Build Swift MLX helper, driver and installer",
  "Upload staged release assets",
]
b_idx = b_order.map { |n| b_names.index(n) }
check(failures,
      b_idx.none?(&:nil?) && b_idx.each_cons(2).all? { |a, b| a < b },
      "build runs identity -> gates -> hygiene-only snapshot -> cache -> Flutter app/helper/installer -> staged upload in order")
c_names = c_steps.map { |s| s["name"].to_s }
c_order = [
  "Verify frozen source and release tag",
  "Download staged release assets",
  "Verify staged release assets",
  "Upload release candidate artifact",
]
c_idx = c_order.map { |n| c_names.index(n) }
check(failures,
      c_idx.none?(&:nil?) && c_idx.each_cons(2).all? { |a, b| a < b },
      "upload-candidate runs identity -> download -> verify -> release-candidate upload in order")

b_engine_test = s_steps.find { |s| s["name"] == "pcm2text engine offline tests" }
b_engine_run = b_engine_test ? b_engine_test["run"].to_s : ""
check(failures, b_engine_test && !(b_engine_test["env"] || {}).key?("DEVELOPER_DIR"),
      "engine offline test step keeps the image default Xcode (no DEVELOPER_DIR)")
check_toolchain_guard_run(failures, b_engine_run, "release engine tests")
check(failures,
      b_engine_run.include?("swift --version") && b_engine_run.include?("bash engine/tests/run.sh") &&
        b_engine_run.index("swift --version") < b_engine_run.index("bash engine/tests/run.sh"),
      "engine offline test step verifies Swift >= 6.3 before running")
b_license = b_steps.find { |s| s["name"] == "Static license and identity gates" }
b_license_run = b_license ? b_license["run"].to_s : ""
check(failures,
      !b_license.nil? && b_license_run.include?("set -euo pipefail") &&
        b_license_run.include?("verify-license.sh") &&
        b_license_run.include?("verify-r4.sh") &&
        b_license_run.include?("check-deps-license.sh"),
      "build job runs the fast license/identity gates before building")
cache_step = b_steps.find { |s| s["uses"].to_s.start_with?("actions/cache@") }
check(failures, !cache_step.nil?, "build job restores the SwiftPM/Cmlx cache")
if cache_step
  check(failures, cache_step["uses"] == "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9",
        "build SwiftPM cache uses the pinned actions/cache release")
  cache_paths = cache_step.dig("with", "path").to_s
  check(failures,
        cache_paths.include?("~/Library/Caches/org.swift.swiftpm") &&
          cache_paths.include?("engine/.build/Cmlx.xcframework.zip"),
        "build cache covers the SwiftPM repository cache and the pinned Cmlx archive")
  cache_key = cache_step.dig("with", "key").to_s
  check(failures,
        cache_key.include?("hashFiles('engine/Package.resolved', 'engine/build-helper.sh')"),
        "build cache key is derived from engine/Package.resolved and engine/build-helper.sh")
  check(failures, cache_step.dig("with", "restore-keys").to_s.include?("swiftpm-"),
        "build cache has a SwiftPM restore-keys prefix")
end
b_app = b_steps.find { |s| s["name"] == "Build unsigned release app (Flutter default Xcode)" }
b_app_run = b_app ? b_app["run"].to_s : ""
check(failures, b_app_run.include?("flutter build macos --release") &&
  !(b_app["env"] || {}).key?("DEVELOPER_DIR"),
      "release app build uses Flutter on the default Xcode (no DEVELOPER_DIR)")
b_build = b_steps.find { |s| s["name"] == "Build Swift MLX helper, driver and installer" }
b_build_run = b_build ? b_build["run"].to_s : ""
b_build_lines = b_build_run.lines.map(&:strip)
plain_installer = "./packaging/build-installer.sh"
check(failures, b_build && !(b_build["env"] || {}).key?("DEVELOPER_DIR"),
      "helper build step keeps the image default Xcode (no DEVELOPER_DIR)")
check_toolchain_guard_run(failures, b_build_run, "release helper build")
check(failures,
      b_build_run.include?("swift --version") && b_build_run.include?("bash packaging/build-engine.sh") &&
        b_build_run.index("swift --version") < b_build_run.index("bash packaging/build-engine.sh"),
      "helper build verifies Swift >= 6.3 before build-engine.sh")
check(failures,
      b_build_run.include?("bash packaging/build-engine.sh") &&
        b_build_run.include?("./packaging/build-driver.sh") &&
        b_build_lines.include?(plain_installer) &&
        b_build_run.index("bash packaging/build-engine.sh") < b_build_run.index("./packaging/build-driver.sh") &&
        b_build_run.index("./packaging/build-driver.sh") < b_build_run.index(plain_installer),
      "build step builds the Swift MLX helper, then the driver, then the installer")
check(failures,
      !b_build_run.include?("--build-app") &&
        b_build_run.include?("cmp engine/.build/spm/checkouts/swift-asn1/NOTICE.txt LICENSES/swift-asn1-NOTICE.txt") &&
        b_build_run.include?("cmp engine/.build/mlx-swift/ACKNOWLEDGMENTS.md LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt"),
      "release installer reuses the default-Xcode Flutter app and verifies vendored licenses byte-for-byte")
check(failures,
      all_b_steps.select { |s| s["name"].to_s.include?("Flutter") ||
        s["run"].to_s.lines.any? { |l| l.strip.start_with?("flutter ") } }
        .all? { |s| !(s["env"] || {}).key?("DEVELOPER_DIR") },
      "all Flutter steps keep the default Xcode (no DEVELOPER_DIR)")
check(failures,
      all_b_steps.none? { |s| (s["env"] || {}).key?("DEVELOPER_DIR") },
      "every release step keeps the image default Xcode (no DEVELOPER_DIR)")
b_static = s_steps.find { |s| s["name"] == "Offline static checks" }
check(failures,
      !b_static.nil? && !(b_static["env"] || {}).key?("DEVELOPER_DIR"),
      "Offline static checks keeps the default Xcode (no DEVELOPER_DIR)")
check(failures,
      !b_build_run.include?("PCM2TEXT_ENGINE_MODE") &&
        !b_build_run.include?("--precompiled") &&
        !b_build_run.include?("--from-source") &&
        !b_build_run.include?("build-engine.sh --") &&
        !b_build_run.include?("bash engine/build-helper.sh") &&
        !b_build_run.include?("./engine/build-helper.sh"),
      "build step has no legacy precompiled/engine-mode build flags and uses packaging/build-engine.sh")
check(failures,
      !b_build_run.include?("x86_64") && !b_build_run.include?("lipo -create"),
      "build step has no x86_64 or universal lipo build")
check(failures,
      b_build_lines.include?("git checkout HEAD -- soundcore-manager/macos/Podfile.lock"),
      "build step still restores Podfile.lock before the frozen-tree check")
check(failures,
      b_build_run.include?("bash packaging/verify-r4.sh --require-deployable") &&
        b_build_run.include?("release-assets.sh stage") &&
        b_build_run.include?("release-assets.sh verify"),
      "build step verifies the deployable artifact and stages/verifies release assets")
unless [plain_installer, "bash packaging/verify-r4.sh --require-deployable",
        "release-assets.sh stage", "release-assets.sh verify"].any? { |s| b_build_run.index(s).nil? }
  order = [plain_installer, "bash packaging/verify-r4.sh --require-deployable",
           "release-assets.sh stage", "release-assets.sh verify"].map { |s| b_build_run.index(s) }
  check(failures, order.each_cons(2).all? { |a, b| a < b },
        "build step runs installer -> verify-r4 --require-deployable -> release-assets stage -> verify in order")
end
b_upload = b_steps.find { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
check(failures,
      !b_upload.nil? &&
        b_upload.dig("with", "name") == "release-staging" &&
        b_upload.dig("with", "path") == "release-staging/" &&
        b_upload.dig("with", "if-no-files-found") == "error" &&
        b_upload.dig("with", "overwrite") == true &&
        b_upload.dig("with", "retention-days") == 1,
      "build uploads only the intermediate release-staging artifact strictly with overwrite")
check(failures,
      !b_steps.any? { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") && s.dig("with", "name") == "release-candidate" },
      "build job itself never uploads release-candidate before static-checks passes")
c_download = c_steps.find { |s| s["uses"].to_s.start_with?("actions/download-artifact@") }
check(failures,
      !c_download.nil? &&
        c_download.dig("with", "name") == "release-staging" &&
        c_download.dig("with", "path") == "release-staging",
      "upload-candidate downloads release-staging from the build job")
c_verify = c_steps.find { |s| s["name"] == "Verify staged release assets" }
check(failures,
      !c_verify.nil? &&
        c_verify.dig("env", "SOURCE_SHA") == "${{ inputs.source_sha }}" &&
        c_verify.dig("env", "RELEASE_TAG") == "${{ inputs.release_tag }}" &&
        c_verify["run"].to_s.include?('release-assets.sh verify release-staging "$SOURCE_SHA" "$RELEASE_TAG"'),
      "upload-candidate re-verifies staged assets with release-assets.sh verify")
c_upload = c_steps.find { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") }
check(failures,
      !c_upload.nil? &&
        c_upload.dig("with", "name") == "release-candidate" &&
        c_upload.dig("with", "path") == "release-staging/" &&
        c_upload.dig("with", "if-no-files-found") == "error" &&
        c_upload.dig("with", "overwrite") == true &&
        c_upload.dig("with", "retention-days") == 30,
      "upload-candidate uploads the release-candidate artifact with overwrite and 30-day retention")
b_raw = File.read(build_path)
check(failures, b_raw.include?("runs-on: macos-26"),
      "build workflow uses the numbered macos-26 runner label")
[
  "secrets.",
  "gh release",
  "contents: write",
  "pull_request_target",
  "sudo",
  "killall",
  "macos-latest",
  "macos-15",
  "Xcode_26.3",
  "DEVELOPER_DIR",
  "x86_64",
  "xcode-select",
  "xcrun metal",
  "MetalToolchain",
  "xcodebuild -downloadComponent",
  "PCM2TEXT_ENGINE_MODE",
  "--precompiled",
].each do |tok|
  check(failures, !b_raw.include?(tok), "build workflow does not contain: #{tok}")
end

# --- release-upload.yml ----------------------------------------------------
check(failures, upload.is_a?(Hash), "release-upload.yml parses as a mapping")
u_on = upload["on"] || upload[true]
check(failures, u_on.is_a?(Hash) && u_on.keys == ["workflow_dispatch"],
      "upload workflow is manual workflow_dispatch only")
u_inputs = (u_on || {}).dig("workflow_dispatch", "inputs") || {}
check(failures, u_inputs.keys.sort == ["build_run_id", "release_tag", "source_sha"],
      "upload inputs are exactly release_tag, source_sha and build_run_id")
%w[build_run_id release_tag source_sha].each do |key|
  i = u_inputs[key] || {}
  check(failures, i["required"] == true && i["type"] == "string",
        "upload input #{key} is a required string")
end
check(failures,
      upload["permissions"] == { "actions" => "read", "contents" => "write" },
      "upload permissions are actions: read and contents: write only")
u_conc = upload["concurrency"] || {}
check(failures, u_conc["cancel-in-progress"] == false,
      "upload concurrency serializes work for one release tag")
u_jobs = upload["jobs"] || {}
check(failures, u_jobs.keys == ["upload"], "upload workflow has only the upload job")
u_job = u_jobs["upload"] || {}
check(failures, u_job["runs-on"] == "ubuntu-24.04", "upload job runs on ubuntu-24.04")
check(failures, u_job["timeout-minutes"] == 30, "upload job timeout is 30 minutes")
u_steps = u_job["steps"] || []
check(failures, u_steps.all? { |s| s.is_a?(Hash) }, "upload steps are mappings")
u_checkout = u_steps.find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
check(failures,
      !u_checkout.nil? &&
        u_checkout.dig("with", "ref") == "${{ inputs.source_sha }}" &&
        u_checkout.dig("with", "persist-credentials") == false,
      "upload checks out the frozen source scripts without persisted credentials")
u_runs = u_steps.map { |s| s["run"].to_s }.join("\n")
u_identity = u_steps.find { |s| s["name"] == "Verify build run and tag identity" }
id_run = u_identity ? u_identity["run"].to_s : ""
[
  %q{test "$(printf '%s' "$run_json" | jq -r '.status')" = "completed"},
  %q{test "$(printf '%s' "$run_json" | jq -r '.conclusion')" = "success"},
  %q{test "$(printf '%s' "$run_json" | jq -r '.headSha')" = "$SOURCE_SHA"},
  %q{test "$(printf '%s' "$run_json" | jq -r '.event')" = "workflow_dispatch"},
  %q{test "$(printf '%s' "$run_json" | jq -r '.workflowName')" = "Release build (unsigned macOS candidate)"},
  %q{gh api "repos/$GITHUB_REPOSITORY/commits/$RELEASE_TAG" --jq .sha},
  %q{test "$tag_sha" = "$SOURCE_SHA"},
].each do |line|
  check(failures, id_run.include?(line), "upload identity check present: #{line[0, 48]}...")
end
u_names = u_steps.map { |s| s["name"].to_s }
u_order = [
  "Validate inputs",
  "Check out frozen source scripts",
  "Verify frozen source checkout",
  "Verify build run and tag identity",
  "Download verified candidate artifact",
  "Verify candidate contents and checksums",
  "Require an existing Draft release",
  "Upload assets and notes to Draft release",
  "Verify uploaded Draft and write receipt",
  "Upload release receipt artifact",
  "Remind that the Draft is not published",
]
u_idx = u_order.map { |n| u_names.index(n) }
check(failures,
      u_idx.none?(&:nil?) && u_idx.each_cons(2).all? { |a, b| a < b },
      "upload steps keep validate -> verify -> Draft preflight -> write -> receipt order")
u_upload = u_steps.find { |s| s["name"] == "Upload assets and notes to Draft release" }
upload_run = u_upload ? u_upload["run"].to_s : ""
check(failures,
      upload_run.include?("draft_json=") &&
        upload_run.include?("jq -r '.isDraft'") &&
        upload_run.include?("jq -r '.tagName'") &&
        upload_run.index("draft_json=") < upload_run.index("gh release edit") &&
        upload_run.index("draft_json=") < upload_run.index("gh release upload"),
      "upload re-checks Draft state immediately before writing notes and assets")
[
  "gh run view",
  "workflowName",
  "gh api",
  "commits/$RELEASE_TAG",
  "gh run download",
  "--name release-candidate",
  "release-assets.sh verify",
  "gh release view",
  "isDraft",
  "expected_assets=",
  "unexpected existing asset in Draft",
  "gh release edit",
  "--notes-file candidate/RELEASE-NOTES.md",
  "gh release upload",
  "--clobber",
  "jq -r '.assets[] | select(.state != \"uploaded\") | .name'",
  "expected_sizes=",
  "actual_sizes=",
  %q{test "$actual_sizes" = "$expected_sizes"},
  "inputs must be single-line",
].each do |cmd|
  check(failures, u_runs.include?(cmd), "upload workflow runs/checks: #{cmd}")
end
u_receipt = u_steps.find do |s|
  s["uses"].to_s.start_with?("actions/upload-artifact@") &&
    s.dig("with", "name") == "release-upload-receipt"
end
check(failures,
      !u_receipt.nil? && u_receipt.dig("with", "overwrite") == true,
      "upload writes a release-upload-receipt artifact with overwrite")
all_uses = (all_b_steps + u_steps).map { |s| s["uses"] }.compact
check(failures,
      !all_uses.empty? && all_uses.all? { |u| u.match?(/@[0-9a-f]{40}\z/) },
      "all release workflow actions are pinned to full commit SHAs")
check(failures,
      all_uses.none? { |u| u.match?(/@(v\d|main|master|latest|HEAD)\z/) },
      "no release workflow action uses a mutable ref")
u_raw = File.read(upload_path)
[
  "gh release create",
  "--draft=false",
  "--latest",
  "git push",
  "gh pr ",
  "secrets.",
  "sudo",
  "killall",
].each do |tok|
  check(failures, !u_raw.include?(tok), "upload workflow does not contain: #{tok}")
end

release_pins = {
  "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1" => "v7.0.1",
  "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9" => "v7.0.2",
  "subosito/flutter-action@65e5822761c45b7f5db6a348c78e39e77e3ff2dc" => "v2.24.0",
  "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9" => "v6.1.0",
  "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333" => "v8.0.2",
}
check(failures,
      !b_checkout.nil? &&
        b_checkout["uses"] == "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1",
      "build checkout uses the pinned actions/checkout release")
check(failures,
      !b_upload.nil? &&
        b_upload["uses"] == "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
      "build staging upload uses the pinned actions/upload-artifact release")
check(failures,
      !c_upload.nil? &&
        c_upload["uses"] == "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
      "candidate upload uses the pinned actions/upload-artifact release")
check(failures,
      !c_download.nil? &&
        c_download["uses"] == "actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333",
      "candidate download uses the pinned actions/download-artifact release")
check(failures,
      !cache_step.nil? &&
        cache_step["uses"] == "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9",
      "build cache uses the pinned actions/cache release")
check(failures,
      !u_checkout.nil? &&
        u_checkout["uses"] == "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1",
      "upload checkout uses the pinned actions/checkout release")
check(failures,
      !u_receipt.nil? &&
        u_receipt["uses"] == "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9",
      "upload receipt uses the pinned actions/upload-artifact release")
all_uses.each do |u|
  check(failures, release_pins.key?(u), "release action uses an approved pinned version: #{u}")
end
[
  ["release-build.yml", b_raw, all_b_steps],
  ["release-upload.yml", u_raw, u_steps],
].each do |name, raw_text, steps|
  raw_uses = raw_text.lines.select { |l| l.match?(/^\s*-?\s*uses:\s*/) }
  check(failures, raw_uses.length == steps.count { |s| s["uses"] },
        "#{name} raw uses: lines map to the parsed steps")
  raw_uses.each do |line|
    m = line.match(/^\s*-?\s*uses:\s*(\S+)\s+#\s*(\S+)\s*$/)
    check(failures,
          !m.nil? && release_pins[m[1]] == m[2],
          "#{name} uses line carries the pinned version comment: #{line.strip}")
  end
  check(failures,
        raw_text.include?("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1") &&
          raw_text.include?("actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9"),
        "#{name} references the pinned checkout and upload-artifact commits")
  [
    "11d5960a326750d5838078e36cf38b85af677262",
    "ea165f8d65b6e75b540449e92b4886f43607fa02",
  ].each do |old|
    check(failures, !raw_text.include?(old),
          "#{name} no longer references a Node 20 action pin: #{old}")
  end
end

Dir.mkdir(guard_dir) unless Dir.exist?(guard_dir)
if b_engine_test
  save_guard(failures, guard_dir, "release-engine-tests", b_engine_run)
end
if b_build
  save_guard(failures, guard_dir, "release-helper-build", b_build_run)
end

if failures.empty?
  puts "OK    all release workflow assertions passed"
  exit 0
else
  puts "BAD   #{failures.length} release workflow assertion(s) failed"
  exit 1
end
RUBY

GUARD_DIR="$WORK/guards"
OUT="$( "$RUBY" "$WORK/check.rb" "$BUILD_WF" "$UPLOAD_WF" "$GUARD_DIR" 2>&1 )"
RC=$?
printf '%s\n' "$OUT"
if [ "$RC" -eq 0 ]; then
  case_ok "release workflow YAML contract"
else
  case_bad "release workflow YAML contract (rc=$RC)"
fi

# --- Part 1b: build-job toolchain guard behavior ---------------------------
# Every guard lifted out of release-build.yml runs against fake
# xcodebuild/swift shims. Swift 6.3 first ships in Xcode 26.4: the previous
# runner image stopped at Xcode 26.3 / Swift 6.2.4, which the old
# "Xcode >= 26.3" guard let through before the helper build failed on
# swift-tools-version 6.3. The guard must reject that pair up front and still
# accept Xcode 26.4+ with Swift 6.3+.
if ls "$GUARD_DIR"/guard-*.sh >/dev/null 2>&1; then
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
  for guard in "$GUARD_DIR"/guard-*.sh; do
    label="$(basename "$guard" .sh)"
    guard_fail=0
    while read -r expect xcode swift desc; do
      [ -n "$expect" ] || continue
      rc=0
      PATH="$WORK/fake-bin:$PATH" FAKE_XCODE="$xcode" FAKE_SWIFT="$swift" \
        /bin/bash "$guard" </dev/null >/dev/null 2>&1 || rc=$?
      if { [ "$expect" = accept ] && [ "$rc" -eq 0 ]; } || \
         { [ "$expect" = reject ] && [ "$rc" -ne 0 ]; }; then
        continue
      fi
      guard_fail=$((guard_fail + 1))
      if [ "$expect" = accept ]; then
        echo "      $label rejects $desc (rc=$rc)"
      else
        echo "      $label accepts $desc"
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
    if [ "$guard_fail" -eq 0 ]; then
      case_ok "$label enforces Xcode >= 26.4 / Swift >= 6.3 (12 version pairs)"
    else
      case_bad "$label toolchain guard threshold matrix ($guard_fail wrong decision(s))"
    fi
  done
fi

# --- Part 2: release-assets.sh stage/verify behavior -----------------------
FIX="$WORK/fixture"
OUT_DIR="$WORK/assets"
mkdir -p "$FIX/packaging/ci" "$FIX/soundcore-manager" "$FIX/LICENSES" \
  "$FIX/blackhole-src/BlackHole" "$FIX/dist"
cp "$SCRIPT" "$FIX/packaging/ci/release-assets.sh"
cp "$TEMPLATE" "$FIX/packaging/ci/release-notes-template.md"
cp "$ROOT/packaging/product.env" "$FIX/packaging/product.env"
cp "$ROOT/packaging/checksums.sh" "$FIX/packaging/checksums.sh"

# shellcheck disable=SC1090
. "$ROOT/packaging/product.env"

cat > "$FIX/soundcore-manager/pubspec.yaml" <<'EOF'
name: release_fixture
version: 1.2.3+4
EOF
printf 'fixture MIT license\n' > "$FIX/LICENSE"
printf 'fixture NOTICE\n' > "$FIX/NOTICE"
printf 'fixture THIRD-PARTY\n' > "$FIX/THIRD-PARTY.md"
printf 'fixture GPL text\n' > "$FIX/LICENSES/GPL-3.0.txt"
printf 'fixture license list\n' > "$FIX/LICENSES/SHA256SUMS"
printf 'fixture BlackHole GPL text\n' > "$FIX/blackhole-src/LICENSE"
printf 'fixture BlackHole NOTICE\n' > "$FIX/blackhole-src/NOTICE"
printf 'int main(void) { return 0; }\n' > "$FIX/blackhole-src/BlackHole/BlackHole.c"
printf '#!/bin/bash\n' > "$FIX/packaging/build-driver.sh"
"$RUBY" -e 'File.binwrite(ARGV[0], Random.new(1234).bytes(1048576))' \
  "$FIX/packaging/cache-fixture.bin"
mkdir -p "$FIX/packaging/driver-scripts"
printf '#!/bin/bash\n' > "$FIX/packaging/driver-scripts/preinstall"
printf '#!/bin/bash\n' > "$FIX/packaging/driver-scripts/postinstall"
printf 'dist/\n' > "$FIX/.gitignore"

for f in "$INSTALLER_NAME" "$DRIVER_PKG_NAME" "$NOTES_NAME"; do
  printf 'fixture %s\n' "$f" > "$FIX/dist/$f"
done
printf '#!/bin/bash\necho fixture uninstaller\n' > "$FIX/dist/uninstall.sh"
chmod +x "$FIX/dist/uninstall.sh"
cat > "$FIX/dist/build-manifest.txt" <<EOF
built_at=2026-12-17T00:00:00Z
driver_sha256=0000000000000000000000000000000000000000000000000000000000000000
driver_source=dist/r4/$DRIVER_NAME
pcm2text_sha256=1111111111111111111111111111111111111111111111111111111111111111
pcm2text_source=mlx-swift
pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2
app_aot_marker=helper args parent-pid
app_name=$APP_NAME
EOF
if ! bash "$FIX/packaging/checksums.sh" write "$FIX/dist" >/dev/null; then
  case_bad "fixture setup: dist/SHA256SUMS could not be written"
fi

if (
  cd "$FIX" || exit 1
  git init -q || exit 1
  git config user.name "Release fixture" || exit 1
  git config user.email "fixture@localhost" || exit 1
  git add -A || exit 1
  git commit -q --no-verify -m "fixture release tree" || exit 1
  git tag v1.2.3 || exit 1
); then
  SHA="$(git -C "$FIX" rev-parse HEAD)"
else
  SHA=""
fi

if [ -n "$SHA" ] && OUT_TEXT="$(bash "$FIX/packaging/ci/release-assets.sh" stage \
  "$FIX/dist" "$OUT_DIR" "$SHA" "v1.2.3" 2>&1)"; then
  if grep -qF 'RELEASE ASSETS: PASS' <<< "$OUT_TEXT" \
    && [ -f "$OUT_DIR/$INSTALLER_NAME" ] \
    && [ -f "$OUT_DIR/$DRIVER_PKG_NAME" ] \
    && [ -f "$OUT_DIR/$NOTES_NAME" ] \
    && [ -f "$OUT_DIR/uninstall.sh" ] \
    && [ -f "$OUT_DIR/build-manifest.txt" ] \
    && [ -f "$OUT_DIR/LICENSE" ] \
    && [ -f "$OUT_DIR/NOTICE" ] \
    && [ -f "$OUT_DIR/THIRD-PARTY.md" ] \
    && [ -f "$OUT_DIR/LICENSES.tar.gz" ] \
    && [ -f "$OUT_DIR/D3200Bridge-1.2.3-source.tar.gz" ] \
    && [ -f "$OUT_DIR/SOURCE-SHA.txt" ] \
    && [ -f "$OUT_DIR/RELEASE-INFO.txt" ] \
    && [ -f "$OUT_DIR/RELEASE-NOTES.md" ] \
    && [ -f "$OUT_DIR/SHA256SUMS.txt" ] \
    && [ "$(cat "$OUT_DIR/SOURCE-SHA.txt")" = "$SHA" ] \
    && grep -qF '未签名' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF '未公证' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'SHA256SUMS.txt' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'GPL-3.0-only' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'Corresponding Source' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF '全部软件依赖均采用 OSI 认可的开源许可' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'pcm2text' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'MLX' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'safetensors' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF '0.57–2.47 GB' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'arm64' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF 'macOS 14' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF '模型权重' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -qF '真机' "$OUT_DIR/RELEASE-NOTES.md" \
    && ! grep -qF '{{' "$OUT_DIR/RELEASE-NOTES.md" \
    && grep -Fxq 'D3200Bridge-1.2.3/soundcore-manager/pubspec.yaml' \
      < <(tar -tzf "$OUT_DIR/D3200Bridge-1.2.3-source.tar.gz") \
    && ! grep -qF 'D3200Bridge-1.2.3/dist/' \
      < <(tar -tzf "$OUT_DIR/D3200Bridge-1.2.3-source.tar.gz") \
    && grep -Fxq 'LICENSES/GPL-3.0.txt' \
      < <(tar -tzf "$OUT_DIR/LICENSES.tar.gz") \
    && (cd "$OUT_DIR" && "${CHECK_SHA256[@]}" -c SHA256SUMS.txt >/dev/null); then
    case_ok "stage builds the exact release asset set, source archive and checksum list"
  else
    case_bad "stage output contract"
    printf '%s\n' "$OUT_TEXT" | sed 's/^/      /'
  fi
else
  case_bad "stage command failed"
  printf '%s\n' "${OUT_TEXT:-}" | sed 's/^/      /'
fi

if [ -n "$SHA" ] && bash "$FIX/packaging/ci/release-assets.sh" verify \
  "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
  case_ok "verify accepts the staged release directory"
else
  case_bad "verify rejects its own staged release directory"
fi

if [ -n "$SHA" ] && (
  cd "$WORK" || exit 1
  bash "$FIX/packaging/ci/release-assets.sh" stage \
    "$FIX/dist" relative-assets "$SHA" "v1.2.3" >/dev/null 2>&1
) && [ -f "$WORK/relative-assets/SHA256SUMS.txt" ] \
  && [ ! -e "$FIX/relative-assets" ]; then
  case_ok "stage resolves a relative output directory from the caller cwd"
else
  case_bad "stage relative output directory handling"
fi

WRONG_SHA="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
if [ -n "$SHA" ] && ! bash "$FIX/packaging/ci/release-assets.sh" verify \
  "$OUT_DIR" "$WRONG_SHA" "v1.2.3" >/dev/null 2>&1; then
  case_ok "verify rejects a wrong source SHA"
else
  case_bad "verify accepted a wrong source SHA"
fi

if [ -n "$SHA" ] && ! bash "$FIX/packaging/ci/release-assets.sh" verify \
  "$OUT_DIR" "$SHA" "v9.9.9" >/dev/null 2>&1; then
  case_ok "verify rejects a release tag that does not match pubspec"
else
  case_bad "verify accepted a mismatched release tag"
fi

if [ -n "$SHA" ]; then
  printf 'unexpected\n' > "$OUT_DIR/EXTRA.txt"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects an unexpected extra file"
  else
    case_bad "verify accepted an unexpected extra file"
  fi
  rm -f "$OUT_DIR/EXTRA.txt"

  cp "$OUT_DIR/LICENSE" "$WORK/LICENSE.bak"
  printf 'tampered\n' >> "$OUT_DIR/LICENSE"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a checksum mismatch"
  else
    case_bad "verify accepted a checksum mismatch"
  fi
  mv "$WORK/LICENSE.bak" "$OUT_DIR/LICENSE"

  mv "$OUT_DIR/NOTICE" "$WORK/NOTICE.bak"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a missing required file"
  else
    case_bad "verify accepted a missing required file"
  fi
  mv "$WORK/NOTICE.bak" "$OUT_DIR/NOTICE"
fi

if [ -n "$SHA" ] && ! bash "$FIX/packaging/ci/release-assets.sh" stage \
  "$FIX/dist" "$WORK/assets-bad-tag" "$SHA" "v9.9.9" >/dev/null 2>&1; then
  case_ok "stage rejects a release tag that does not match pubspec"
else
  case_bad "stage accepted a mismatched release tag"
fi

if [ -n "$SHA" ]; then
  mkdir -p "$WORK/assets-nonempty"
  printf 'occupied\n' > "$WORK/assets-nonempty/keep.txt"
  if ! bash "$FIX/packaging/ci/release-assets.sh" stage \
    "$FIX/dist" "$WORK/assets-nonempty" "$SHA" "v1.2.3" >/dev/null 2>&1 \
    && [ "$(cat "$WORK/assets-nonempty/keep.txt")" = "occupied" ]; then
    case_ok "stage refuses a non-empty output directory without modifying it"
  else
    case_bad "stage non-empty output directory handling"
  fi
fi

if [ -n "$SHA" ] && bash "$FIX/packaging/ci/release-assets.sh" verify \
  "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
  case_ok "verify still accepts the restored release directory"
else
  case_bad "verify fails after restoring the release directory"
fi

if [ -n "$SHA" ]; then
  mv "$OUT_DIR/NOTICE" "$WORK/NOTICE.symlink.bak"
  ln -s LICENSE "$OUT_DIR/NOTICE"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a symlink asset"
  else
    case_bad "verify accepted a symlink asset"
  fi
  rm "$OUT_DIR/NOTICE"
  mv "$WORK/NOTICE.symlink.bak" "$OUT_DIR/NOTICE"

  cp "$OUT_DIR/SOURCE-SHA.txt" "$WORK/SOURCE-SHA.bak"
  printf '%s\n' "$WRONG_SHA" > "$OUT_DIR/SOURCE-SHA.txt"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a SOURCE-SHA.txt mismatch"
  else
    case_bad "verify accepted a SOURCE-SHA.txt mismatch"
  fi
  mv "$WORK/SOURCE-SHA.bak" "$OUT_DIR/SOURCE-SHA.txt"

  cp "$OUT_DIR/RELEASE-INFO.txt" "$WORK/RELEASE-INFO.bak"
  "$RUBY" -e 's=File.read(ARGV[0]); s=s.sub(/^version=.*$/, "version=0.0.0"); File.write(ARGV[0], s)' \
    "$OUT_DIR/RELEASE-INFO.txt"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a RELEASE-INFO.txt mismatch"
  else
    case_bad "verify accepted a RELEASE-INFO.txt mismatch"
  fi
  mv "$WORK/RELEASE-INFO.bak" "$OUT_DIR/RELEASE-INFO.txt"

  cp "$OUT_DIR/SHA256SUMS.txt" "$WORK/SHA256SUMS.bak"
  "$RUBY" -e 'lines=File.readlines(ARGV[0]); lines[0]=lines[0].sub(/^[0-9a-f]{64}/, "Z"*64); File.write(ARGV[0], lines.join)' \
    "$OUT_DIR/SHA256SUMS.txt"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$OUT_DIR" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a malformed SHA256SUMS.txt line"
  else
    case_bad "verify accepted a malformed SHA256SUMS.txt line"
  fi
  mv "$WORK/SHA256SUMS.bak" "$OUT_DIR/SHA256SUMS.txt"

  cp -R "$OUT_DIR" "$WORK/assets-bad-notes"
  "$RUBY" -e 's=File.read(ARGV[0]); s=s.gsub("未签名", "REDACTED"); File.write(ARGV[0], s)' \
    "$WORK/assets-bad-notes/RELEASE-NOTES.md"
  refresh_sums "$WORK/assets-bad-notes"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-bad-notes" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects release notes missing a required disclosure"
  else
    case_bad "verify accepted release notes missing a required disclosure"
  fi

  disclosure_index=0
  for disclosure in 'Corresponding Source' 'MLX' 'safetensors' '0.57–2.47 GB' 'arm64' 'macOS 14'; do
    disclosure_index=$((disclosure_index + 1))
    disclosure_dir="$WORK/assets-missing-disclosure-$disclosure_index"
    cp -R "$OUT_DIR" "$disclosure_dir"
    DISCLOSURE_TOKEN="$disclosure" "$RUBY" -e \
      'token=ENV.fetch("DISCLOSURE_TOKEN"); s=File.read(ARGV[0]); s=s.gsub(token, "REDACTED"); File.write(ARGV[0], s)' \
      "$disclosure_dir/RELEASE-NOTES.md"
    refresh_sums "$disclosure_dir"
    if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
      "$disclosure_dir" "$SHA" "v1.2.3" >/dev/null 2>&1; then
      case_ok "verify rejects release notes missing the required disclosure: $disclosure"
    else
      case_bad "verify accepted release notes missing the required disclosure: $disclosure"
    fi
  done

  cp -R "$OUT_DIR" "$WORK/assets-placeholder"
  printf '\n{{TAG}}\n' >> "$WORK/assets-placeholder/RELEASE-NOTES.md"
  refresh_sums "$WORK/assets-placeholder"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-placeholder" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects an unreplaced template placeholder"
  else
    case_bad "verify accepted an unreplaced template placeholder"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-bad-manifest"
  "$RUBY" -e 's=File.read(ARGV[0]); s=s.sub(/^built_at=.*$/, "built_at=not-a-time"); File.write(ARGV[0], s)' \
    "$WORK/assets-bad-manifest/build-manifest.txt"
  refresh_sums "$WORK/assets-bad-manifest"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-bad-manifest" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects an invalid build-manifest timestamp"
  else
    case_bad "verify accepted an invalid build-manifest timestamp"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-bad-pcm2text-sha"
  "$RUBY" -e 's=File.read(ARGV[0]); s=s.sub(/^pcm2text_sha256=.*$/, "pcm2text_sha256=short"); File.write(ARGV[0], s)' \
    "$WORK/assets-bad-pcm2text-sha/build-manifest.txt"
  refresh_sums "$WORK/assets-bad-pcm2text-sha"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-bad-pcm2text-sha" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects an invalid build-manifest pcm2text_sha256"
  else
    case_bad "verify accepted an invalid build-manifest pcm2text_sha256"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-legacy-backend-mode"
  printf 'pcm2text_backend_mode=prebuilt-dlopen\n' \
    >> "$WORK/assets-legacy-backend-mode/build-manifest.txt"
  refresh_sums "$WORK/assets-legacy-backend-mode"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-legacy-backend-mode" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects the removed pcm2text_backend_mode manifest field"
  else
    case_bad "verify accepted the removed pcm2text_backend_mode manifest field"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-bad-pcm2text-source"
  "$RUBY" -e 's=File.read(ARGV[0]); s=s.sub(/^pcm2text_source=.*$/, "pcm2text_source=transcribe.cpp"); File.write(ARGV[0], s)' \
    "$WORK/assets-bad-pcm2text-source/build-manifest.txt"
  refresh_sums "$WORK/assets-bad-pcm2text-source"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-bad-pcm2text-source" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a non-MLX pcm2text_source manifest field"
  else
    case_bad "verify accepted a non-MLX pcm2text_source manifest field"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-missing-pcm2text-mlx"
  "$RUBY" -e 'lines=File.readlines(ARGV[0]).reject { |l| l.start_with?("pcm2text_mlx=") }; File.write(ARGV[0], lines.join)' \
    "$WORK/assets-missing-pcm2text-mlx/build-manifest.txt"
  refresh_sums "$WORK/assets-missing-pcm2text-mlx"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-missing-pcm2text-mlx" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a missing pcm2text_mlx manifest field"
  else
    case_bad "verify accepted a missing pcm2text_mlx manifest field"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-bad-pcm2text-mlx"
  "$RUBY" -e 's=File.read(ARGV[0]); s=s.sub(/^pcm2text_mlx=.*$/, "pcm2text_mlx=mlx-swift 0.0.0 / mlx-audio-swift v0.0.0"); File.write(ARGV[0], s)' \
    "$WORK/assets-bad-pcm2text-mlx/build-manifest.txt"
  refresh_sums "$WORK/assets-bad-pcm2text-mlx"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-bad-pcm2text-mlx" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a wrong pcm2text_mlx manifest field"
  else
    case_bad "verify accepted a wrong pcm2text_mlx manifest field"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-bad-licenses"
  mkdir -p "$WORK/tar-evil"
  printf 'evil\n' > "$WORK/tar-evil/evil.txt"
  tar -czf "$WORK/assets-bad-licenses/LICENSES.tar.gz" -C "$WORK/tar-evil" evil.txt
  refresh_sums "$WORK/assets-bad-licenses"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-bad-licenses" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects LICENSES.tar.gz paths outside LICENSES/"
  else
    case_bad "verify accepted LICENSES.tar.gz paths outside LICENSES/"
  fi

  cp -R "$OUT_DIR" "$WORK/assets-no-commit-id"
  mkdir -p "$WORK/tar-commit"
  tar -xzf "$WORK/assets-no-commit-id/D3200Bridge-1.2.3-source.tar.gz" -C "$WORK/tar-commit"
  (
    cd "$WORK/tar-commit" || exit 1
    tar -czf "$WORK/assets-no-commit-id/D3200Bridge-1.2.3-source.tar.gz" D3200Bridge-1.2.3
  )
  refresh_sums "$WORK/assets-no-commit-id"
  if ! bash "$FIX/packaging/ci/release-assets.sh" verify \
    "$WORK/assets-no-commit-id" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "verify rejects a source archive without the frozen commit id"
  else
    case_bad "verify accepted a source archive without the frozen commit id"
  fi
fi

if [ -n "$SHA" ]; then
  cp "$FIX/packaging/product.env" "$WORK/product.env.bak"
  sed 's/^NOTES_NAME=.*/NOTES_NAME="bad-中文.txt"/' "$WORK/product.env.bak" \
    > "$FIX/packaging/product.env"
  if ! bash "$FIX/packaging/ci/release-assets.sh" stage \
    "$FIX/dist" "$WORK/assets-non-ascii" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "stage rejects a non-ASCII release asset name"
  else
    case_bad "stage accepted a non-ASCII release asset name"
  fi
  mv "$WORK/product.env.bak" "$FIX/packaging/product.env"
fi

if [ -n "$SHA" ]; then
  printf 'dirty\n' >> "$FIX/LICENSE"
  if ! bash "$FIX/packaging/ci/release-assets.sh" stage \
    "$FIX/dist" "$WORK/assets-dirty" "$SHA" "v1.2.3" >/dev/null 2>&1; then
    case_ok "stage refuses a dirty working tree"
  else
    case_bad "stage accepted a dirty working tree"
  fi
  git -C "$FIX" checkout -- LICENSE
fi

if [ -n "$SHA" ]; then
  mkdir -p "$FIX/workflows"
  printf 'private fixture\n' > "$FIX/workflows/secret.txt"
  if (
    cd "$FIX" || exit 1
    git add workflows/secret.txt || exit 1
    git commit -q --no-verify -m "fixture private path" || exit 1
  ); then
    PRIVATE_SHA="$(git -C "$FIX" rev-parse HEAD)"
    if ! bash "$FIX/packaging/ci/release-assets.sh" stage \
      "$FIX/dist" "$WORK/assets-private" "$PRIVATE_SHA" "v1.2.3" >/dev/null 2>&1; then
      case_ok "stage rejects a source archive containing a private path"
    else
      case_bad "stage accepted a source archive containing a private path"
    fi
    if ! bash "$FIX/packaging/ci/release-assets.sh" stage \
      "$FIX/dist" "$WORK/assets-head-mismatch" "$SHA" "v1.2.3" >/dev/null 2>&1; then
      case_ok "stage rejects a source SHA that is not HEAD"
    else
      case_bad "stage accepted a source SHA that is not HEAD"
    fi
  else
    case_bad "fixture setup: could not commit private-path archive case"
  fi
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "RELEASE WORKFLOW TESTS: FAILURES PRESENT"
  exit 1
fi
echo "RELEASE WORKFLOW TESTS: ALL PASS ($CASES cases)"
exit 0
