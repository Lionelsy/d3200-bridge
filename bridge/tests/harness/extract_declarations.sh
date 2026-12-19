#!/bin/bash
# Extract declaration-form anchors from a Swift source file into a small
# scratch file, so the pure bridge harnesses can compile them without linking
# the program entry point or any audio framework.
#
# The extractor is deliberately strict. Every anchor must match exactly one
# declaration-form occurrence in a code view where comments and string
# literals are blanked out; the match must sit at the first non-whitespace
# token of its line. A single-line let/var declaration must really end on that
# line (balanced parentheses/brackets, no trailing comma or equals sign), and
# a struct/func block is brace-balanced from the first opening brace in its
# signature, with only whitespace/comments left after the closing brace.
# Missing, duplicated or unsupported shapes fail hard instead of guessing a
# slice. Raw string literals (#"...") are rejected as unsupported.
#
# Usage:
#   extract_declarations.sh extract <source.swift> <out.swift>
#   extract_declarations.sh --block <anchor> [<source.swift>]
#   extract_declarations.sh --self-test
#
# --block defaults the source to ../../main.swift relative to this script.
# Exit codes: 0 success; 2 missing/duplicate/unsupported; 3 forbidden audio
# API token in the output; 4 usage or I/O error.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SELF="$SCRIPT_DIR/$(basename "$0")"
DEFAULT_SOURCE="$SCRIPT_DIR/../../main.swift"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/extract-declarations.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

AWK_PROGRAM=$(cat <<'AWK'
function single_line_shape_ok(line,   k, ch, p, b, len, t) {
    p = 0
    b = 0
    len = length(line)
    for (k = 1; k <= len; k++) {
        ch = substr(line, k, 1)
        if (ch == "(") {
            p++
        } else if (ch == ")") {
            p--
            if (p < 0) return 0
        } else if (ch == "[") {
            b++
        } else if (ch == "]") {
            b--
            if (b < 0) return 0
        }
    }
    if (p != 0 || b != 0) return 0
    t = line
    sub(/[ \t]+$/, "", t)
    if (t ~ /[=,]$/) return 0
    return 1
}

function scan_anchor(anchor,   i, line, len, lead, ch, rest, offset, pos, abs_pos, lc, last_ch, next_ch) {
    match_count = 0
    match_line = 0
    lc = length(anchor)
    last_ch = substr(anchor, lc, 1)
    for (i = 1; i <= nlines; i++) {
        line = code[i]
        len = length(line)
        lead = 0
        while (lead < len) {
            ch = substr(line, lead + 1, 1)
            if (ch == " " || ch == "\t") {
                lead++
            } else {
                break
            }
        }
        offset = 0
        while (1) {
            pos = index(substr(line, offset + 1), anchor)
            if (pos == 0) break
            abs_pos = offset + pos
            next_ch = substr(line, abs_pos + lc, 1)
            if (last_ch ~ /[A-Za-z0-9_]/ && next_ch ~ /[A-Za-z0-9_]/) {
                # A longer identifier that merely starts with the anchor text.
            } else if (abs_pos != lead + 1) {
                if (!scan_error) {
                    scan_error = 1
                    scan_error_msg = "UNSUPPORTED declaration shape (anchor not at line start): " anchor " at line " i
                }
            } else {
                match_count++
                if (match_count == 1) match_line = i
            }
            offset = abs_pos
        }
    }
}

function extract_block(start_line, anchor,   i, line, len, k, ch, bpos, start_at, depth, close_line, close_pos, tail) {
    block_end_line = 0
    bpos = 0
    start_at = 0
    for (i = start_line; i <= nlines && bpos == 0; i++) {
        line = code[i]
        len = length(line)
        for (k = 1; k <= len; k++) {
            if (substr(line, k, 1) == "{") {
                bpos = k
                start_at = i
                break
            }
        }
    }
    if (bpos == 0) return 0
    depth = 1
    close_line = 0
    close_pos = 0
    for (i = start_at; i <= nlines; i++) {
        line = code[i]
        len = length(line)
        k = (i == start_at) ? bpos + 1 : 1
        for (; k <= len; k++) {
            ch = substr(line, k, 1)
            if (ch == "{") {
                depth++
            } else if (ch == "}") {
                depth--
                if (depth == 0) {
                    close_line = i
                    close_pos = k
                    break
                }
                if (depth < 0) return 0
            }
        }
        if (close_line > 0) break
    }
    if (close_line == 0) return 0
    tail = substr(code[close_line], close_pos + 1)
    if (tail !~ /^[ \t]*$/) return 0
    block_end_line = close_line
    return 1
}

BEGIN {
    MODE = ENVIRON["MODE"]
    sp = 0
    ctx[0] = "code"
    block_depth = 0
    raw_error = 0
    raw_error_msg = ""
    na = 0
    if (MODE == "block") {
        anchors[1] = ENVIRON["BLOCK_ANCHOR"]
        na = 1
    } else if (MODE == "extract") {
        af = ENVIRON["ANCHORS_FILE"]
        line = ""
        while ((getline line < af) > 0) {
            if (line != "") {
                na++
                anchors[na] = line
            }
        }
        close(af)
    }
}

{
    raw[NR] = $0
    s = $0
    len = length(s)
    out = ""
    i = 1
    while (i <= len) {
        if (block_depth > 0) {
            if (substr(s, i, 2) == "/*") {
                block_depth++
                out = out "  "
                i += 2
                continue
            }
            if (substr(s, i, 2) == "*/") {
                block_depth--
                out = out "  "
                i += 2
                continue
            }
            out = out " "
            i++
            continue
        }
        top = ctx[sp]
        c = substr(s, i, 1)
        if (top == "string") {
            if (c == "\\") {
                if (substr(s, i, 2) == "\\(") {
                    out = out "  "
                    i += 2
                    sp++
                    ctx[sp] = "interp"
                    paren[sp] = 1
                    continue
                }
                if (i < len) {
                    out = out "  "
                    i += 2
                } else {
                    out = out " "
                    i++
                }
                continue
            }
            if (c == "\"") {
                out = out " "
                i++
                sp--
                continue
            }
            out = out " "
            i++
            continue
        }
        if (top == "mstring") {
            if (c == "\\") {
                if (substr(s, i, 2) == "\\(") {
                    out = out "  "
                    i += 2
                    sp++
                    ctx[sp] = "interp"
                    paren[sp] = 1
                    continue
                }
                if (i < len) {
                    out = out "  "
                    i += 2
                } else {
                    out = out " "
                    i++
                }
                continue
            }
            if (substr(s, i, 3) == "\"\"\"") {
                out = out "   "
                i += 3
                sp--
                continue
            }
            out = out " "
            i++
            continue
        }
        # code or interpolation context
        if (substr(s, i, 2) == "//") {
            while (i <= len) {
                out = out " "
                i++
            }
            break
        }
        if (substr(s, i, 2) == "/*") {
            block_depth = 1
            out = out "  "
            i += 2
            continue
        }
        if (substr(s, i, 3) == "\"\"\"") {
            sp++
            ctx[sp] = "mstring"
            out = out "   "
            i += 3
            continue
        }
        if (c == "\"") {
            sp++
            ctx[sp] = "string"
            out = out " "
            i++
            continue
        }
        if (c == "#") {
            j = i
            while (j <= len && substr(s, j, 1) == "#") j++
            if (j <= len && substr(s, j, 1) == "\"") {
                if (!raw_error) {
                    raw_error = 1
                    raw_error_msg = "UNSUPPORTED raw string literal (#\"...) at line " NR
                }
            }
        }
        if (top == "interp") {
            if (c == "(") {
                paren[sp]++
            } else if (c == ")") {
                paren[sp]--
                if (paren[sp] <= 0 && sp > 0) {
                    out = out " "
                    i++
                    sp--
                    continue
                }
            }
            out = out " "
            i++
            continue
        }
        out = out c
        i++
    }
    if (sp > 0 && ctx[sp] == "string") {
        # A single-line string cannot span lines; recover to the enclosing
        # context instead of letting a malformed line blank the whole file.
        while (sp > 0 && ctx[sp] == "string") sp--
    }
    code[NR] = out
}

END {
    if (raw_error) {
        print raw_error_msg > "/dev/stderr"
        exit 2
    }
    if (na == 0) {
        print "extract_declarations: no anchors loaded" > "/dev/stderr"
        exit 2
    }
    nlines = NR
    failed = 0
    for (a = 1; a <= na; a++) {
        anchor = anchors[a]
        scan_error = 0
        scan_error_msg = ""
        scan_anchor(anchor)
        if (scan_error) {
            print scan_error_msg > "/dev/stderr"
            failed = 1
            continue
        }
        if (match_count == 0) {
            print "MISSING " anchor > "/dev/stderr"
            failed = 1
            continue
        }
        if (match_count > 1) {
            print "DUPLICATE " anchor " (" match_count " matches)" > "/dev/stderr"
            failed = 1
            continue
        }
        sl = match_line
        is_single = (substr(anchor, 1, 4) == "let " || substr(anchor, 1, 4) == "var ")
        if (is_single) {
            if (!single_line_shape_ok(code[sl])) {
                print "UNSUPPORTED multi-line or malformed declaration: " anchor " at line " sl > "/dev/stderr"
                failed = 1
                continue
            }
            sn_start[a] = sl
            sn_end[a] = sl
        } else {
            if (!extract_block(sl, anchor)) {
                print "UNSUPPORTED block shape: " anchor " at line " sl > "/dev/stderr"
                failed = 1
                continue
            }
            sn_start[a] = sl
            sn_end[a] = block_end_line
        }
    }
    if (failed) exit 2
    if (MODE == "extract") {
        print "// Generated by bridge/tests/harness/extract_declarations.sh."
        print "// Do not edit: the authoritative declarations live in bridge/main.swift,"
        print "// bridge/BridgePolicy.swift and bridge/BridgeSelfTest.swift."
        print "import Foundation"
        print "import Darwin"
        for (a = 1; a <= na; a++) order[a] = a
        for (a = 1; a <= na; a++) {
            for (b = a + 1; b <= na; b++) {
                if (sn_start[order[b]] < sn_start[order[a]]) {
                    t = order[a]
                    order[a] = order[b]
                    order[b] = t
                }
            }
        }
        for (idx = 1; idx <= na; idx++) {
            a = order[idx]
            print ""
            print "// extracted declaration: " anchors[a]
            for (l = sn_start[a]; l <= sn_end[a]; l++) print raw[l]
        }
    } else {
        a = 1
        for (l = sn_start[a]; l <= sn_end[a]; l++) print raw[l]
    }
}
AWK
)

extract_all() {
    local source="$1"
    local out="$2"
    if [ ! -f "$source" ]; then
        echo "extract_declarations: missing source file: $source" >&2
        return 4
    fi
    local anchors_file="$TMP_ROOT/anchors.txt"
    cat > "$anchors_file" <<'ANCHORS'
let monitorIdleSleepSeconds:
let monitorPrerollCapSeconds:
let monitorPrerollCapBytes
let monitorWakeTimeoutSeconds:
let monitorSelfCheckSeconds:
let monitorSelfCheckPollSeconds:
let monitorSelfCheckInterval:
let monitorConfigRebindCooldown:
let idleQueueLogSilenceSeconds:
let logQueue
let logLock
var logBackpressure
struct MonitorSleepState {
struct PrerollGate {
struct LogBackpressure {
func shouldAcceptMonitorConfigChange(
func shouldRunIdleSelfCheck(
func shouldLogQueueLine(
func writeStderrLine(
func writeLog(
func flushLogs(
ANCHORS
    local staged="$TMP_ROOT/extracted.swift"
    local errlog="$TMP_ROOT/extract.err"
    local rc=0
    if MODE=extract ANCHORS_FILE="$anchors_file" awk "$AWK_PROGRAM" "$source" \
        > "$staged" 2> "$errlog"; then
        rc=0
    else
        rc=$?
    fi
    if [ -s "$errlog" ]; then
        cat "$errlog" >&2
    fi
    if [ "$rc" -ne 0 ]; then
        rm -f "$staged"
        return "$rc"
    fi
    if ! forbidden_check "$staged"; then
        rm -f "$staged"
        return 3
    fi
    if ! mv -f "$staged" "$out"; then
        return 4
    fi
    return 0
}

extract_block_cli() {
    local anchor="$1"
    local source="$2"
    if [ -z "$anchor" ]; then
        echo "extract_declarations: empty --block anchor" >&2
        return 4
    fi
    if [ ! -f "$source" ]; then
        echo "extract_declarations: missing source file: $source" >&2
        return 4
    fi
    local staged="$TMP_ROOT/block.swift"
    local errlog="$TMP_ROOT/block.err"
    local rc=0
    if MODE=block BLOCK_ANCHOR="$anchor" awk "$AWK_PROGRAM" "$source" \
        > "$staged" 2> "$errlog"; then
        rc=0
    else
        rc=$?
    fi
    if [ -s "$errlog" ]; then
        cat "$errlog" >&2
    fi
    if [ "$rc" -ne 0 ]; then
        rm -f "$staged"
        return "$rc"
    fi
    if ! forbidden_check "$staged"; then
        rm -f "$staged"
        return 3
    fi
    cat "$staged"
    return 0
}

forbidden_check() {
    local path="$1"
    local hits="$TMP_ROOT/forbidden.txt"
    if grep -nE 'AVAudio|AudioObject|import CoreAudio|import AVFoundation' "$path" > "$hits" 2>&1; then
        {
            echo "extract_declarations: extracted output contains forbidden audio API tokens:"
            cat "$hits"
        } >&2
        return 1
    fi
    return 0
}

SELFTEST_FAILURES=0
st_ok() { printf 'PASS  %s\n' "$*"; }
st_bad() { printf 'FAIL  %s\n' "$*"; SELFTEST_FAILURES=$((SELFTEST_FAILURES + 1)); }

run_case() { # label expected(0|nonzero) pattern command...
    local label="$1"
    local want="$2"
    local pattern="$3"
    shift 3
    local out=""
    local rc=0
    if out=$("$@" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    local rc_ok=0
    if [ "$want" = "0" ]; then
        if [ "$rc" -eq 0 ]; then rc_ok=1; fi
    else
        if [ "$rc" -ne 0 ]; then rc_ok=1; fi
    fi
    local pattern_ok=1
    if [ -n "$pattern" ]; then
        if ! grep -Fq -- "$pattern" <<< "$out"; then pattern_ok=0; fi
    fi
    if [ "$rc_ok" -eq 1 ] && [ "$pattern_ok" -eq 1 ]; then
        st_ok "$label"
    else
        st_bad "$label (rc=$rc, expected=$want, pattern='$pattern')"
        if [ -n "$out" ]; then
            printf '%s\n' "$out" | sed 's/^/      /'
        fi
    fi
}

run_self_test() {
    local dir="$TMP_ROOT/self-test"
    mkdir -p "$dir"

    cat > "$dir/all.swift" <<'SWIFT'
import Foundation
import Darwin

// struct MonitorSleepState { // comment-only declaration must not count
/* func writeLog(_ s: String) { } */

let monitorIdleSleepSeconds: TimeInterval = 20
let monitorPrerollCapSeconds: TimeInterval = 0.3
let monitorPrerollCapBytes = 28_800
let monitorWakeTimeoutSeconds: TimeInterval = 2.0
let monitorSelfCheckSeconds: TimeInterval = 1.0
let monitorSelfCheckPollSeconds: TimeInterval = 0.05
let monitorSelfCheckInterval: TimeInterval = 5.0
let monitorConfigRebindCooldown: TimeInterval = 1.0
let idleQueueLogSilenceSeconds: TimeInterval = 10.0
let logQueue = DispatchQueue(label: "fixture.log")
let logLock = NSLock()
var logBackpressure = LogBackpressure()
let bareMention = MonitorSleepState(enabled: false)

func bareCaller() {
    _ = MonitorSleepState(enabled: true)
    _ = PrerollGate()
    _ = LogBackpressure()
    _ = shouldAcceptMonitorConfigChange(
        now: 1, lastArmedAt: 0, engineHealthy: true, mode: .awake, pending: false
    )
    _ = shouldRunIdleSelfCheck(
        now: 1, lastCheckAt: 0, mode: .sleeping, pending: false, healthy: true
    )
    _ = shouldLogQueueLine(idleSeconds: 1, queueMs: 0)
    writeStderrLine("fixture } { \("nested }")")
    writeLog("fixture } {")
    flushLogs()
    _ = logQueue
    _ = logLock
    _ = logBackpressure
}

struct MonitorSleepState {
    enum Mode: Equatable {
        case awake
        case sleeping
    }
    enum WakeRequest: Equatable {
        case none
        case startMonitor
    }
    private(set) var mode: Mode = .awake
    // brace in a comment: { { {
    /* outer comment /* inner { */ still comment } */
    let closing = "closing string \" } { "
    let multi = """
    multiline { } and \"\"\" quoted text
    """
    mutating func shouldSleep(now: TimeInterval) -> Bool {
        let table = ["a": 1]
        if table.isEmpty { return false }
        return mode == .awake && now > 0
    }
}
let afterSleepStateMarker = 1

struct PrerollGate {
    enum Release: Equatable {
        case tapDelivered
        case timeout
        case cap
    }
    private(set) var isArmed = false
    mutating func arm(now: TimeInterval) {
        isArmed = true
    }
}
let afterPrerollGateMarker = 2

struct LogBackpressure {
    static let maxPending = 1024
    private(set) var pending = 0
    mutating func admit() -> Bool {
        if pending >= Self.maxPending { return false }
        pending += 1
        return true
    }
}
let afterLogBackpressureMarker = 3

func shouldAcceptMonitorConfigChange(
    now: TimeInterval,
    lastArmedAt: TimeInterval,
    engineHealthy: Bool,
    mode: MonitorSleepState.Mode,
    pending: Bool,
    cooldown: TimeInterval = monitorConfigRebindCooldown
) -> Bool {
    !pending && engineHealthy && mode == .awake && now - lastArmedAt >= cooldown
}
let afterConfigMarker = 4

func shouldRunIdleSelfCheck(
    now: TimeInterval,
    lastCheckAt: TimeInterval,
    mode: MonitorSleepState.Mode,
    pending: Bool,
    healthy: Bool,
    interval: TimeInterval = monitorSelfCheckInterval
) -> Bool {
    !pending && healthy && mode == .sleeping && now - lastCheckAt >= interval
}
let afterSelfCheckMarker = 5

func shouldLogQueueLine(
    idleSeconds: TimeInterval,
    queueMs: Double,
    silenceAfter: TimeInterval = idleQueueLogSilenceSeconds
) -> Bool {
    if idleSeconds <= silenceAfter { return true }
    return Int(queueMs) != 0
}
let afterQueueLogMarker = 6

func writeStderrLine(_ s: String) {
    let bytes = Array((s + "\n").utf8)
    bytes.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        _ = Darwin.write(STDERR_FILENO, base, buffer.count)
    }
}
let afterStderrMarker = 7

func writeLog(_ s: String) {
    logLock.lock()
    let admitted = logBackpressure.admit()
    logLock.unlock()
    guard admitted else { return }
    logQueue.async {
        writeStderrLine(s)
        logLock.lock()
        logBackpressure.finish()
        logLock.unlock()
    }
}
let afterWriteLogMarker = 8

func flushLogs(timeout: TimeInterval = 2.0) {
    let drained = DispatchSemaphore(value: 0)
    logQueue.async { drained.signal() }
    _ = drained.wait(timeout: .now() + timeout)
}
let afterFlushMarker = 9
SWIFT

    local out="$dir/all.out"
    local rc=0
    local diag=""
    if diag=$("$SELF" extract "$dir/all.swift" "$out" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        st_bad "all-anchor fixture extracts cleanly (rc=$rc)"
        if [ -n "$diag" ]; then printf '%s\n' "$diag" | sed 's/^/      /'; fi
        printf 'EXTRACTOR SELF-TEST FAILURES: %d\n' "$SELFTEST_FAILURES" >&2
        return 1
    fi

    local markers=0
    markers=$(grep -c '^// extracted declaration: ' "$out" || true)
    if [ "$markers" = "21" ]; then
        st_ok "all-anchor fixture emits 21 declaration markers"
    else
        st_bad "all-anchor fixture emits 21 declaration markers (got $markers)"
    fi

    local src_imports=0
    src_imports=$(grep -c '^import ' "$out" || true)
    if [ "$src_imports" = "2" ] \
       && grep -Fq 'import Foundation' "$out" \
       && grep -Fq 'import Darwin' "$out"; then
        st_ok "output header imports only Foundation and Darwin"
    else
        st_bad "output header imports only Foundation and Darwin (got $src_imports imports)"
    fi

    if grep -Fq '// brace in a comment: { { {' "$out" \
       && grep -Fq 'let multi = """' "$out" \
       && grep -Fq 'func shouldAcceptMonitorConfigChange(' "$out" \
       && grep -Fq ') -> Bool {' "$out"; then
        st_ok "raw comments and multi-line signatures survive extraction"
    else
        st_bad "raw comments and multi-line signatures survive extraction"
    fi

    local leaked=""
    local marker
    for marker in bareCaller afterSleepStateMarker afterPrerollGateMarker \
                  afterLogBackpressureMarker afterConfigMarker afterSelfCheckMarker \
                  afterQueueLogMarker afterStderrMarker afterWriteLogMarker afterFlushMarker; do
        if grep -Fq "$marker" "$out"; then
            leaked="$leaked $marker"
        fi
    done
    if [ -z "$leaked" ]; then
        st_ok "bare-name callers and post-declaration markers are not sliced"
    else
        st_bad "bare-name callers and post-declaration markers are not sliced (leaked:$leaked)"
    fi

    if forbidden_check "$out"; then
        st_ok "all-anchor output has no forbidden audio API tokens"
    else
        st_bad "all-anchor output has no forbidden audio API tokens"
    fi

    # --block on a nested block: comments, strings and nested enums must not
    # unbalance the brace count, and the marker after the block must stay out.
    local nested=""
    rc=0
    if nested=$("$SELF" --block 'struct MonitorSleepState {' "$dir/all.swift" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ] \
       && grep -Fq 'enum Mode: Equatable {' <<< "$nested" \
       && grep -Fq 'let multi = """' <<< "$nested" \
       && grep -Fq '// brace in a comment: { { {' <<< "$nested" \
       && ! grep -Fq 'afterSleepStateMarker' <<< "$nested"; then
        st_ok "nested braces, string braces and comments keep the block balanced"
    else
        st_bad "nested braces, string braces and comments keep the block balanced (rc=$rc)"
    fi

    # Missing anchor: drop one declaration from the all-anchor fixture.
    local missing_fixture="$dir/missing.swift"
    awk '!/^let logLock = /' "$dir/all.swift" > "$missing_fixture"
    run_case "missing anchor reports MISSING and fails" nonzero "MISSING let logLock" \
        "$SELF" extract "$missing_fixture" "$dir/missing.out"

    # Duplicate anchor: append a second declaration of the same form.
    local dup_fixture="$dir/duplicate.swift"
    {
        cat "$dir/all.swift"
        printf '%s\n' 'let logLock = NSLock()'
    } > "$dup_fixture"
    run_case "duplicate anchor reports DUPLICATE and fails" nonzero "DUPLICATE let logLock" \
        "$SELF" extract "$dup_fixture" "$dir/duplicate.out"

    # Commented-out declarations must never be extracted.
    cat > "$dir/commented.swift" <<'SWIFT'
// func writeLog(_ s: String) {
// }
/* struct PrerollGate { } */
let logQueue = DispatchQueue(label: "only-let")
SWIFT
    run_case "a commented function declaration is ignored" nonzero "MISSING func writeLog(" \
        "$SELF" --block 'func writeLog(' "$dir/commented.swift"
    run_case "a commented block declaration is ignored" nonzero "MISSING struct PrerollGate {" \
        "$SELF" --block 'struct PrerollGate {' "$dir/commented.swift"

    # Single-line let: exactly one line, never the following closing brace.
    cat > "$dir/single.swift" <<'SWIFT'
var logBackpressure = LogBackpressure()
}
let afterSingleLineMarker = 2
SWIFT
    local single=""
    rc=0
    if single=$("$SELF" --block 'var logBackpressure' "$dir/single.swift" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ] && [ "$single" = 'var logBackpressure = LogBackpressure()' ]; then
        st_ok "single-line let extracts only its own line"
    else
        st_bad "single-line let extracts only its own line (rc=$rc, got '$single')"
    fi

    # Bare-name mentions before the declaration are not matches.
    cat > "$dir/bare.swift" <<'SWIFT'
func caller() {
    _ = logQueue
    _ = logLock
}
let logQueue = DispatchQueue(label: "bare")
let logLock = NSLock()
SWIFT
    local bare=""
    rc=0
    if bare=$("$SELF" --block 'let logQueue' "$dir/bare.swift" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ] && [ "$bare" = 'let logQueue = DispatchQueue(label: "bare")' ]; then
        st_ok "bare-name uses do not count as a declaration match"
    else
        st_bad "bare-name uses do not count as a declaration match (rc=$rc, got '$bare')"
    fi

    # A longer identifier starting with the anchor text is not a match.
    cat > "$dir/prefix.swift" <<'SWIFT'
let logQueueExtra = 1
let logQueue = DispatchQueue(label: "exact")
SWIFT
    local prefix=""
    rc=0
    if prefix=$("$SELF" --block 'let logQueue' "$dir/prefix.swift" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ] && [ "$prefix" = 'let logQueue = DispatchQueue(label: "exact")' ]; then
        st_ok "identifier suffix does not make a partial match"
    else
        st_bad "identifier suffix does not make a partial match (rc=$rc, got '$prefix')"
    fi

    # A match that is not the first non-whitespace token of its line is
    # unsupported, never sliced from the middle of a line.
    cat > "$dir/inline.swift" <<'SWIFT'
if true { let logQueue = DispatchQueue(label: "inline") }
SWIFT
    run_case "a mid-line declaration is rejected" nonzero "UNSUPPORTED" \
        "$SELF" --block 'let logQueue' "$dir/inline.swift"

    # Multi-line single-line let declarations are rejected, never guessed.
    cat > "$dir/open-paren.swift" <<'SWIFT'
let logQueue = DispatchQueue(
    label: "multi-line"
)
SWIFT
    run_case "a let spanning lines (open parenthesis) is rejected" nonzero "UNSUPPORTED" \
        "$SELF" --block 'let logQueue' "$dir/open-paren.swift"

    cat > "$dir/trailing-equals.swift" <<'SWIFT'
let monitorPrerollCapBytes =
    28_800
SWIFT
    run_case "a let ending in an equals sign is rejected" nonzero "UNSUPPORTED" \
        "$SELF" --block 'let monitorPrerollCapBytes' "$dir/trailing-equals.swift"

    cat > "$dir/trailing-comma.swift" <<'SWIFT'
let monitorPrerollCapBytes = 28_800,
    other = 1
SWIFT
    run_case "a let ending in a comma is rejected" nonzero "UNSUPPORTED" \
        "$SELF" --block 'let monitorPrerollCapBytes' "$dir/trailing-comma.swift"

    # Multi-line function signature: starts at the signature, balances from
    # the first opening brace and stops before the next marker.
    cat > "$dir/multiline-func.swift" <<'SWIFT'
func shouldRunIdleSelfCheck(
    now: TimeInterval,
    lastCheckAt: TimeInterval,
    mode: MonitorSleepState.Mode,
    pending: Bool,
    healthy: Bool,
    interval: TimeInterval = monitorSelfCheckInterval
) -> Bool {
    !pending && healthy && mode == .sleeping && now - lastCheckAt >= interval
}
let afterSignatureMarker = 1
SWIFT
    local fn_out=""
    rc=0
    if fn_out=$("$SELF" --block 'func shouldRunIdleSelfCheck(' "$dir/multiline-func.swift" 2>&1); then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -eq 0 ] \
       && grep -Fq 'func shouldRunIdleSelfCheck(' <<< "$fn_out" \
       && grep -Fq ') -> Bool {' <<< "$fn_out" \
       && grep -Fq '!pending && healthy' <<< "$fn_out" \
       && ! grep -Fq 'afterSignatureMarker' <<< "$fn_out"; then
        st_ok "multi-line function signature is balanced from its opening brace"
    else
        st_bad "multi-line function signature is balanced from its opening brace (rc=$rc)"
    fi

    # Code after the closing brace on the same line is an unsupported shape.
    cat > "$dir/trailing-code.swift" <<'SWIFT'
func writeLog(_ s: String) { _ = s } let tail = 1
SWIFT
    run_case "code after the closing brace is rejected" nonzero "UNSUPPORTED" \
        "$SELF" --block 'func writeLog(' "$dir/trailing-code.swift"

    # Unterminated block is rejected.
    cat > "$dir/unterminated.swift" <<'SWIFT'
func writeLog(_ s: String) {
    _ = s
SWIFT
    run_case "an unterminated block is rejected" nonzero "UNSUPPORTED" \
        "$SELF" --block 'func writeLog(' "$dir/unterminated.swift"

    # Raw string literals are explicitly unsupported.
    cat > "$dir/raw-string.swift" <<'SWIFT'
func writeLog(_ s: String) {
    let raw = #"raw { }"#
    _ = raw
}
SWIFT
    run_case "a raw string literal is rejected as unsupported" nonzero "UNSUPPORTED raw string" \
        "$SELF" --block 'func writeLog(' "$dir/raw-string.swift"

    # Forbidden audio API tokens never leave the extractor.
    cat > "$dir/forbidden.swift" <<'SWIFT'
func writeLog(_ s: String) {
    let engine = AVAudioEngine()
    _ = engine
}
SWIFT
    local forbid_out=""
    local forbid_err=""
    rc=0
    if forbid_out=$("$SELF" --block 'func writeLog(' "$dir/forbidden.swift" 2> "$dir/forbidden.err"); then
        rc=0
    else
        rc=$?
    fi
    forbid_err=$(cat "$dir/forbidden.err")
    if [ "$rc" -ne 0 ] && [ -z "$forbid_out" ] \
       && grep -Fq 'forbidden audio API' <<< "$forbid_err"; then
        st_ok "forbidden audio API tokens are rejected before any output"
    else
        st_bad "forbidden audio API tokens are rejected before any output (rc=$rc, out='$forbid_out')"
    fi

    cat > "$dir/forbidden-coreaudio.swift" <<'SWIFT'
func writeLog(_ s: String) {
    _ = AudioObjectID(kAudioObjectSystemObject)
}
SWIFT
    run_case "forbidden CoreAudio symbols are rejected" nonzero "forbidden audio API" \
        "$SELF" --block 'func writeLog(' "$dir/forbidden-coreaudio.swift"

    # In extract mode the forbidden token must stop the output file from being
    # written at all, not leave a partial slice behind.
    local forbidden_extract="$dir/forbidden-extract.swift"
    awk '{ print; if ($0 == "struct MonitorSleepState {") print "    let bad = AVAudioEngine()" }' \
        "$dir/all.swift" > "$forbidden_extract"
    run_case "forbidden token in extract mode rejects the whole slice" nonzero "forbidden audio API" \
        "$SELF" extract "$forbidden_extract" "$dir/forbidden-extract.out"
    if [ ! -e "$dir/forbidden-extract.out" ]; then
        st_ok "a rejected extract leaves no output file behind"
    else
        st_bad "a rejected extract left an output file behind"
    fi

    # Nested block comments hide declarations just like line comments.
    cat > "$dir/nested-comment.swift" <<'SWIFT'
/* outer
   /* inner func writeLog(_ s: String) { */
   still inside the outer comment
*/
let logQueue = DispatchQueue(label: "after-comment")
SWIFT
    run_case "a declaration inside a nested block comment is ignored" nonzero "MISSING func writeLog(" \
        "$SELF" --block 'func writeLog(' "$dir/nested-comment.swift"

    if [ "$SELFTEST_FAILURES" -eq 0 ]; then
        echo "EXTRACTOR SELF-TEST PASS"
        return 0
    fi
    printf 'EXTRACTOR SELF-TEST FAILURES: %d\n' "$SELFTEST_FAILURES" >&2
    return 1
}

main() {
    if [ "$#" -eq 0 ]; then
        echo "usage: extract_declarations.sh extract <source.swift> <out.swift>" >&2
        echo "       extract_declarations.sh --block <anchor> [<source.swift>]" >&2
        echo "       extract_declarations.sh --self-test" >&2
        return 4
    fi
    case "$1" in
        --self-test)
            if [ "$#" -ne 1 ]; then
                echo "extract_declarations: --self-test takes no arguments" >&2
                return 4
            fi
            run_self_test
            ;;
        --block)
            if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
                echo "usage: extract_declarations.sh --block <anchor> [<source.swift>]" >&2
                return 4
            fi
            extract_block_cli "$2" "${3:-$DEFAULT_SOURCE}"
            ;;
        extract)
            if [ "$#" -ne 3 ]; then
                echo "usage: extract_declarations.sh extract <source.swift> <out.swift>" >&2
                return 4
            fi
            extract_all "$2" "$3"
            ;;
        *)
            echo "extract_declarations: unknown mode: $1" >&2
            return 4
            ;;
    esac
}

main "$@"
