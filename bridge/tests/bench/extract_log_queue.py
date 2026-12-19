#!/usr/bin/env python3
"""Extract the bridge log-queue declarations from the combined bridge sources.

The combined bridge sources (bridge/main.swift, bridge/BridgePolicy.swift,
bridge/BridgeSelfTest.swift) include a program entry point, so the log queue
declarations are copied verbatim into a scratch Swift file compiled with the
log-queue benchmark. Only top-level declarations are considered, located on a
code view with comments and string literals blanked out. Every anchor must
match exactly one top-level declaration: a missing or duplicated anchor is an
error instead of a guess, so a change to the production log implementation
makes the benchmark fail loudly rather than test an older copy.

Usage: extract_log_queue.py <bridge-sources.swift> <out.swift>

Exit codes: 0 success, 2 usage error, missing/duplicate anchor or I/O error.
"""

import re
import sys

MODIFIERS = (
    r"(?:(?:private|fileprivate|internal|public|final|static|indirect|"
    r"@discardableResult)[ \t]+)*"
)

# (kind, name, regex matching the declaration at the start of a line)
ANCHORS = [
    (
        "struct",
        "LogBackpressure",
        re.compile(rf"^[ \t]*{MODIFIERS}struct[ \t]+LogBackpressure\b", re.MULTILINE),
    ),
    (
        "func",
        "writeStderrLine",
        re.compile(rf"^[ \t]*{MODIFIERS}func[ \t]+writeStderrLine\b", re.MULTILINE),
    ),
    (
        "let",
        "logQueue",
        re.compile(rf"^[ \t]*{MODIFIERS}let[ \t]+logQueue\b", re.MULTILINE),
    ),
    (
        "let",
        "logLock",
        re.compile(rf"^[ \t]*{MODIFIERS}let[ \t]+logLock\b", re.MULTILINE),
    ),
    (
        "var",
        "logBackpressure",
        re.compile(rf"^[ \t]*{MODIFIERS}var[ \t]+logBackpressure\b", re.MULTILINE),
    ),
    (
        "func",
        "writeLog",
        re.compile(rf"^[ \t]*{MODIFIERS}func[ \t]+writeLog\b", re.MULTILINE),
    ),
    (
        "func",
        "flushLogs",
        re.compile(rf"^[ \t]*{MODIFIERS}func[ \t]+flushLogs\b", re.MULTILINE),
    ),
]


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


def line_depths(view: str):
    """Brace depth at the start of every line in [view]."""
    depths = []
    depth = 0
    for line in view.split("\n"):
        depths.append(depth)
        depth += line.count("{") - line.count("}")
    return depths


def slice_braced(source: str, view: str, start: int):
    """Return source from [start] through its balanced closing brace."""
    open_index = view.find("{", start)
    if open_index < 0:
        return None
    depth = 0
    for i in range(open_index, len(view)):
        if view[i] == "{":
            depth += 1
        elif view[i] == "}":
            depth -= 1
            if depth == 0:
                return source[start : i + 1]
    return None


def slice_statement(source: str, view: str, start: int) -> str:
    """Return one declaration statement, continuing while parens are open."""
    parens = 0
    i = start
    n = len(view)
    while i < n:
        c = view[i]
        if c == "(":
            parens += 1
        elif c == ")":
            parens -= 1
        elif c == "\n" and parens <= 0:
            return source[start:i]
        i += 1
    return source[start:]


def main() -> int:
    if len(sys.argv) != 3:
        print(
            "usage: extract_log_queue.py <bridge/main.swift> <out.swift>",
            file=sys.stderr,
        )
        return 2
    source_path, out_path = sys.argv[1], sys.argv[2]
    try:
        with open(source_path, "r", encoding="utf-8") as handle:
            source = handle.read()
    except OSError as error:
        print(f"ERROR cannot read {source_path}: {error}", file=sys.stderr)
        return 2

    view = code_view(source)
    depths = line_depths(view)

    blocks = []
    errors = []
    for kind, name, pattern in ANCHORS:
        matches = []
        for match in pattern.finditer(view):
            line = view.count("\n", 0, match.start())
            if depths[line] != 0:
                continue
            matches.append(match)
        if not matches:
            errors.append(f"MISSING {kind} {name}")
            continue
        if len(matches) > 1:
            errors.append(f"DUP {kind} {name} ({len(matches)} matches)")
            continue
        match = matches[0]
        if kind in ("struct", "func"):
            block = slice_braced(source, view, match.start())
            if block is None:
                errors.append(f"UNBALANCED {kind} {name}")
                continue
        else:
            block = slice_statement(source, view, match.start())
        blocks.append(block.rstrip("\n"))

    if errors:
        for error in errors:
            print(error, file=sys.stderr)
        return 2

    output = (
        "// Generated from the combined bridge sources by extract_log_queue.py; "
        "do not edit.\n"
        "import Foundation\n\n" + "\n\n".join(blocks) + "\n"
    )
    try:
        with open(out_path, "w", encoding="utf-8") as handle:
            handle.write(output)
    except OSError as error:
        print(f"ERROR cannot write {out_path}: {error}", file=sys.stderr)
        return 2
    print(f"extracted {len(blocks)} declarations -> {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
