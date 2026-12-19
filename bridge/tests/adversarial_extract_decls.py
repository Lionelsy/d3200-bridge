#!/usr/bin/env python3
"""Extract the pure decision declarations from the combined bridge sources.

The combined bridge sources (bridge/main.swift, bridge/BridgePolicy.swift,
bridge/BridgeSelfTest.swift) include a program entry point: a second executable
cannot link it, so the pure declarations (the idle-sleep state machine, the
pre-roll gate, the policy predicates, the buffer pool and the DSP facade) are
copied verbatim into a scratch file that is compiled with the adversarial
harness.

Only top-level declarations are considered (brace depth 0, computed on a view
with comments and string literals blanked out). Leading `private`/`fileprivate`
modifiers are dropped from the copied declaration line so the harness file can
see them; members keep their modifiers.

The scratch file imports Foundation and AVFoundation: the buffer-capacity
helper returns `AVAudioFrameCount`, and CoreAudio is never touched (the type
alias is the only AVFoundation dependency of the copied declarations).

An anchor that matches more than one top-level declaration is treated as a
failure, never resolved to the first match: the caller needs exactly one
authoritative declaration per name.

Usage: adversarial_extract_decls.py <bridge-sources.swift> <out.swift>

Prints one `MISSING <kind> <name>` line per required declaration that is not
present and one `DUPLICATE <kind> <name> (<n> matches)` line per ambiguous
anchor. Exit code 0 when everything required was found exactly once, 2
otherwise.
"""

import re
import sys

# Declarations the adversarial harness calls directly. A missing one is
# reported instead of guessed.
REQUIRED_TYPES = ["MonitorSleepState", "PrerollGate", "ReusablePool", "BridgeDsp"]
REQUIRED_FUNCS = [
    "shouldAcceptMonitorConfigChange",
    "shouldRunIdleSelfCheck",
    "shouldLogQueueLine",
    "bufferPoolCapacityFrames",
    # The reader the profile watch reloads with; a corrupt or missing file must
    # keep returning nil so the caller keeps the last applied profile.
    "readProfileFile",
]
REQUIRED_CONSTANTS = [
    "monitorIdleSleepSeconds",
    "monitorPrerollCapSeconds",
    "monitorPrerollCapBytes",
    "monitorPrerollPollSeconds",
    "monitorSelfCheckSeconds",
    "monitorSelfCheckPollSeconds",
    "monitorSelfCheckInterval",
    "monitorWakeTimeoutSeconds",
    "monitorConfigRebindDelay",
    "monitorConfigRebindCooldown",
    "idleQueueLogSilenceSeconds",
    "profileFallbackPollSeconds",
    "profileMissingDirectoryRetrySeconds",
    "profileEventDebounceSeconds",
]

# Any other top-level constant with one of these prefixes is copied too, so a
# helper constant that a declaration refers to (for example a minimum pool
# capacity) does not have to be listed above.
OPTIONAL_CONSTANT_PREFIXES = ("monitor", "idle", "profile", "buffer", "pool", "preroll")

MODIFIERS = r"(?:(?:private|fileprivate|internal|public|final|static|indirect|@discardableResult)[ \t]+)*"


def code_view(source: str) -> str:
    """Blank comments and string literals, preserving offsets and newlines."""
    out = []
    i = 0
    n = len(source)
    in_line = False
    block_depth = 0
    while i < n:
        c = source[i]
        if in_line:
            if c == "\n":
                in_line = False
                out.append("\n")
            else:
                out.append(" ")
            i += 1
            continue
        if block_depth > 0:
            if source.startswith("/*", i):
                block_depth += 1
                out.append("  ")
                i += 2
                continue
            if source.startswith("*/", i):
                block_depth -= 1
                out.append("  ")
                i += 2
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
            continue
        if c == "/" and source.startswith("//", i):
            in_line = True
            out.append("  ")
            i += 2
            continue
        if c == "/" and source.startswith("/*", i):
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        if source.startswith('"""', i):
            out.append("   ")
            i += 3
            while i < n:
                if source.startswith('"""', i):
                    out.append("   ")
                    i += 3
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        if c == '"':
            out.append(" ")
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if source[i] == '"':
                    out.append(" ")
                    i += 1
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def line_end_after(code: str, start: int) -> int:
    """End of a declaration's line, following trailing operators if needed."""
    limit = 12
    end = code.find("\n", start)
    if end < 0:
        end = len(code)
    while limit > 0:
        text = code[start:end].rstrip()
        if text.endswith(("=", "+", "-", "*", "/", ",", "(", "[")):
            nxt = code.find("\n", end + 1)
            if nxt < 0:
                return len(code)
            end = nxt
            limit -= 1
            continue
        break
    return end


class DuplicateDeclaration(Exception):
    """A required anchor matches more than one top-level declaration."""

    def __init__(self, name: str, count: int):
        super().__init__("%s (%d matches)" % (name, count))
        self.name = name
        self.count = count


def find_decl(code: str, depth_at, kind_pattern: str, name: str):
    pattern = re.compile(
        r"(?m)^[ \t]*" + MODIFIERS + kind_pattern + r"[ \t]+" + re.escape(name)
        + r"(?=[ \t<{(:=]|$)"
    )
    matches = [
        match.start()
        for match in pattern.finditer(code)
        if depth_at[match.start()] == 0
    ]
    if not matches:
        return None
    if len(matches) > 1:
        # Taking the first of several declarations would silently pin the
        # wrong one; the anchor has to be unique to be authoritative.
        raise DuplicateDeclaration(name, len(matches))
    return matches[0]


def block_end(code: str, start: int):
    brace = code.find("{", start)
    if brace < 0:
        return None
    depth = 0
    i = brace
    while i < len(code):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return None


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: adversarial_extract_decls.py <main.swift> <out.swift>", file=sys.stderr)
        return 64
    source_path, out_path = sys.argv[1], sys.argv[2]
    with open(source_path, "r", encoding="utf-8") as handle:
        source = handle.read()

    code = code_view(source)
    depth_at = [0] * (len(code) + 1)
    depth = 0
    for i, ch in enumerate(code):
        depth_at[i] = depth
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth = max(0, depth - 1)

    pieces = []
    seen = set()
    missing = []
    duplicates = []

    def emit(label: str, start: int, end: int) -> None:
        lines = source[start:end].split("\n")
        lines[0] = re.sub(r"^([ \t]*)(?:private|fileprivate)[ \t]+", r"\1", lines[0])
        pieces.append("// extracted from bridge sources: " + label)
        pieces.append("\n".join(lines))

    def take(kind: str, kind_pattern: str, name: str, required: bool) -> None:
        key = (kind, name)
        if key in seen:
            return
        try:
            start = find_decl(code, depth_at, kind_pattern, name)
        except DuplicateDeclaration as error:
            duplicates.append("%s %s (%d matches)" % (kind, name, error.count))
            return
        if start is None:
            if required:
                missing.append("%s %s" % (kind, name))
            return
        if kind == "let":
            end = line_end_after(code, start)
        else:
            end = block_end(code, start)
            if end is None:
                if required:
                    missing.append("%s %s (unterminated)" % (kind, name))
                return
        emit("%s %s" % (kind, name), start, end)
        seen.add(key)
        print("EXTRACTED %s %s" % (kind, name))

    for name in REQUIRED_TYPES:
        take("type", r"(?:struct|enum|class|actor)", name, True)
    for name in REQUIRED_TYPES:
        take("extension", r"extension", name, False)
    for name in REQUIRED_FUNCS:
        take("func", r"func", name, True)

    constant_names = list(REQUIRED_CONSTANTS)
    prefixed = re.compile(
        r"(?m)^[ \t]*" + MODIFIERS + r"let[ \t]+(("
        + "|".join(OPTIONAL_CONSTANT_PREFIXES) + r")[A-Za-z0-9_]+)[ \t]*[:=]"
    )
    for match in prefixed.finditer(code):
        if depth_at[match.start()] != 0:
            continue
        name = match.group(1)
        # Only numeric scalars: `let monitor = AVAudioEngine()` is runtime
        # state, not a decision constant, and must never be copied.
        numeric = re.compile(
            r"^[ \t]*" + MODIFIERS + r"let[ \t]+" + re.escape(name)
            + r"[ \t]*(?::[ \t]*(?:TimeInterval|Double|Float|Int|CGFloat|CInt|UInt32)[ \t]*)?"
            + r"=[ \t]*[-+]?[0-9]"
        )
        line_end = code.find("\n", match.start())
        if line_end < 0:
            line_end = len(code)
        if not numeric.match(code[match.start():line_end]):
            continue
        constant_names.append(name)
    for name in constant_names:
        take("let", r"let", name, name in REQUIRED_CONSTANTS)

    header = [
        "// Generated by bridge/tests/adversarial_extract_decls.py.",
        "// Do not edit: the authoritative declarations live in bridge/main.swift,",
        "// bridge/BridgePolicy.swift and bridge/BridgeSelfTest.swift.",
        "import Foundation",
        "// `bufferPoolCapacityFrames` returns AVAudioFrameCount; no CoreAudio",
        "// API is called by any copied declaration.",
        "import AVFoundation",
        "",
    ]
    with open(out_path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(header))
        handle.write("\n\n".join(pieces))
        handle.write("\n")

    for item in missing:
        print("MISSING " + item)
    for item in duplicates:
        print("DUPLICATE " + item)
    print("EXTRACTED %d declarations into %s" % (len(seen), out_path))
    if missing or duplicates:
        print(
            "SUMMARY %d required declarations are missing, %d anchors are duplicated"
            % (len(missing), len(duplicates))
        )
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
