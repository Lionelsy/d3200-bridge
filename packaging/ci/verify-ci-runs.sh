#!/bin/bash
# Release gate: require one completed successful CI run on the frozen source
# commit whose every required job concluded "success". Only a run triggered by
# push or workflow_dispatch checks out exactly the frozen commit; a
# pull_request run checks out the merge with the base branch and never counts.
#
# Usage:
#   verify-ci-runs.sh <source-sha> <workflow-file> --require <job-name> [--require <job-name> ...]
#
# Environment:
#   GH_BIN       gh executable (default: gh)
#   PYTHON_BIN   JSON parser executable (default: python3)
#   GH_REPO      owner/repo; falls back to GITHUB_REPOSITORY
#   GH_TOKEN     token read by gh (never printed)
#
# List the workflow runs for the commit, then inspect each completed successful
# macOS CI run triggered by push or workflow_dispatch, in list order. The first
# run whose view still matches the commit and event and whose every required job
# occurs at least once with the exact conclusion "success" passes; a job skipped
# by the path filter never counts as passed. When no run qualifies, the
# diagnostics printed on stdout show the run state and one conclusion line per
# required job.
#
# Exit codes:
#   0  one run qualified; prints "CI GATE: PASS <sha> <workflow> run=<id>"
#   1  no run qualified (diagnostics on stdout) or a runtime or parse failure
#      (message on stderr)
#   2  usage error (message on stderr)

set -euo pipefail
umask 022

GH_BIN="${GH_BIN:-gh}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
REPO="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
HINT='hint: dispatch the "macOS CI" workflow via workflow_dispatch on the frozen commit so every job runs, then re-run the release workflow; only a pushed or a manually dispatched run counts'

usage() {
  echo "usage: verify-ci-runs.sh <source-sha> <workflow-file> --require <job-name> [--require <job-name> ...]" >&2
  exit 2
}

fail() {
  echo "verify-ci-runs: $*" >&2
  exit 1
}

positional=()
required=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --require)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        usage
      fi
      required+=("$2")
      shift 2
      ;;
    -*)
      usage
      ;;
    *)
      positional+=("$1")
      shift
      ;;
  esac
done

[ "${#positional[@]}" -eq 2 ] || usage
[ "${#required[@]}" -ge 1 ] || usage

SHA="${positional[0]}"
WORKFLOW_INPUT="${positional[1]}"

# Reject embedded line breaks before grep, which would treat them as line ends.
case "$SHA$WORKFLOW_INPUT" in
  *$'\n'*|*$'\r'*) usage ;;
esac
printf '%s' "$SHA" | LC_ALL=C grep -Eq '^[0-9a-f]{40}$' || usage
[ -n "$WORKFLOW_INPUT" ] || usage
WORKFLOW="$(basename -- "$WORKFLOW_INPUT")"
[ -n "$WORKFLOW" ] || usage
[ -n "$REPO" ] || fail "GH_REPO or GITHUB_REPOSITORY is required"

# Parses the `gh run list` JSON from stdin and prints one directive per line:
#   FIRST <id> <status> <conclusion>
#   CAND <id>    completed successful macOS CI runs on the commit triggered by
#                push or workflow_dispatch
#   DIAG <id>    fallback diagnostic run: first completed run on the commit
# A document that does not match the expected shape fails closed.
parse_list() {
  "$PYTHON_BIN" -c '
import json
import sys

sha = sys.argv[1]


def value(raw):
    if raw is None or raw == "":
        return "none"
    return str(raw)


def malformed():
    sys.stderr.write("verify-ci-runs: malformed run list JSON\n")
    sys.exit(1)


def is_integer(raw):
    return isinstance(raw, int) and not isinstance(raw, bool)


try:
    data = json.load(sys.stdin)
except ValueError:
    malformed()
if not isinstance(data, list):
    malformed()
for entry in data:
    if not isinstance(entry, dict):
        malformed()

if data:
    first = data[0]
    print("FIRST %s %s %s" % (
        value(first.get("databaseId")),
        value(first.get("status")),
        value(first.get("conclusion")),
    ))
else:
    print("FIRST none none none")

for entry in data:
    event = entry.get("event")
    if (
        entry.get("status") == "completed"
        and entry.get("conclusion") == "success"
        and entry.get("headSha") == sha
        and entry.get("workflowName") == "macOS CI"
        and isinstance(event, str)
        and event in ("push", "workflow_dispatch")
        and is_integer(entry.get("databaseId"))
    ):
        print("CAND %s" % entry["databaseId"])

for entry in data:
    if entry.get("status") == "completed" and entry.get("headSha") == sha:
        if not is_integer(entry.get("databaseId")):
            malformed()
        print("DIAG %s" % entry["databaseId"])
        break
' "$@"
}

# Reads a `gh run view` JSON document from stdin and prints QUALIFY when the
# run is completed and successful on the commit, was triggered by push or
# workflow_dispatch, and every required job occurs at least once with all
# occurrences concluded "success"; else NOQUALIFY.
qualify_view() {
  "$PYTHON_BIN" -c '
import json
import sys

sha = sys.argv[1]
required = sys.argv[2:]


def malformed():
    sys.stderr.write("verify-ci-runs: malformed run view JSON\n")
    sys.exit(1)


try:
    view = json.load(sys.stdin)
except ValueError:
    malformed()
if not isinstance(view, dict):
    malformed()
jobs = view.get("jobs")
if not isinstance(jobs, list):
    malformed()
for job in jobs:
    if not isinstance(job, dict):
        malformed()

event = view.get("event")
qualified = (
    view.get("headSha") == sha
    and view.get("status") == "completed"
    and view.get("conclusion") == "success"
    and isinstance(event, str)
    and event in ("push", "workflow_dispatch")
)
for name in required:
    matches = [job for job in jobs if job.get("name") == name]
    if not matches or any(job.get("conclusion") != "success" for job in matches):
        qualified = False

print("QUALIFY" if qualified else "NOQUALIFY")
' "$@"
}

# Reads a `gh run view` JSON document from stdin and prints the diagnostic
# run line followed by one conclusion line per required job in argument order.
diagnose_view() {
  "$PYTHON_BIN" -c '
import json
import sys

run_id = sys.argv[1]
required = sys.argv[2:]


def value(raw):
    if raw is None or raw == "":
        return "none"
    return str(raw)


def malformed():
    sys.stderr.write("verify-ci-runs: malformed run view JSON\n")
    sys.exit(1)


try:
    view = json.load(sys.stdin)
except ValueError:
    malformed()
if not isinstance(view, dict):
    malformed()
jobs = view.get("jobs")
if not isinstance(jobs, list):
    malformed()
for job in jobs:
    if not isinstance(job, dict):
        malformed()

print("run=%s status=%s conclusion=%s" % (
    run_id,
    value(view.get("status")),
    value(view.get("conclusion")),
))
for name in required:
    matches = [job for job in jobs if job.get("name") == name]
    if not matches:
        print("job=%s conclusion=missing" % name)
        continue
    failed = None
    for job in matches:
        if job.get("conclusion") != "success":
            failed = job
            break
    if failed is None:
        print("job=%s conclusion=success" % name)
    else:
        print("job=%s conclusion=%s" % (name, value(failed.get("conclusion"))))
' "$@"
}

list_json="$("$GH_BIN" run list --repo "$REPO" --workflow "$WORKFLOW" --commit "$SHA" --limit 100 --json databaseId,status,conclusion,headSha,workflowName,event)" \
  || fail "gh run list failed"

if ! parsed="$(printf '%s' "$list_json" | parse_list "$SHA")"; then
  fail "gh run list returned malformed JSON or its parser failed"
fi

first_id="none"
first_status="none"
first_conclusion="none"
candidates=()
diagnostic_id=""
while IFS= read -r line; do
  case "$line" in
    "")
      ;;
    "FIRST "*)
      first_rest="${line#FIRST }"
      first_id="${first_rest%% *}"
      first_rest="${first_rest#* }"
      first_status="${first_rest%% *}"
      first_conclusion="${first_rest#* }"
      ;;
    "CAND "*)
      candidates+=("${line#CAND }")
      ;;
    "DIAG "*)
      if [ -z "$diagnostic_id" ]; then
        diagnostic_id="${line#DIAG }"
      fi
      ;;
    *)
      fail "unexpected run list parser output"
      ;;
  esac
done <<< "$parsed"

qualifying_id=""
viewed_id=""
viewed_json=""
if [ "${#candidates[@]}" -gt 0 ]; then
  for candidate in "${candidates[@]}"; do
    view_json="$("$GH_BIN" run view "$candidate" --repo "$REPO" --json headSha,status,conclusion,jobs,event)" \
      || fail "gh run view $candidate failed"
    if ! verdict="$(printf '%s' "$view_json" | qualify_view "$SHA" "${required[@]}")"; then
      fail "gh run view $candidate returned malformed JSON or its parser failed"
    fi
    if [ "$verdict" = "QUALIFY" ]; then
      qualifying_id="$candidate"
      break
    fi
    if [ -z "$viewed_id" ]; then
      viewed_id="$candidate"
      viewed_json="$view_json"
    fi
  done
fi

if [ -n "$qualifying_id" ]; then
  echo "CI GATE: PASS $SHA $WORKFLOW run=$qualifying_id"
  exit 0
fi

if [ -n "$viewed_id" ]; then
  diagnostic_id="$viewed_id"
  diagnostic_json="$viewed_json"
elif [ -n "$diagnostic_id" ]; then
  diagnostic_json="$("$GH_BIN" run view "$diagnostic_id" --repo "$REPO" --json headSha,status,conclusion,jobs,event)" \
    || fail "gh run view $diagnostic_id failed"
else
  diagnostic_json=""
fi

if [ -n "$diagnostic_id" ]; then
  if ! printf '%s' "$diagnostic_json" | diagnose_view "$diagnostic_id" "${required[@]}"; then
    fail "gh run view $diagnostic_id returned malformed JSON or its parser failed"
  fi
else
  echo "run=$first_id status=$first_status conclusion=$first_conclusion"
  for name in "${required[@]}"; do
    echo "job=$name conclusion=missing"
  done
fi

echo "$HINT"
exit 1
