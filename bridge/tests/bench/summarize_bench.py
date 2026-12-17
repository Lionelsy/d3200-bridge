#!/usr/bin/env python3
"""Validate, summarize and optionally persist benchmark JSONL results.

Usage:
  summarize_bench.py --expected FILE --jsonl FILE [--jsonl FILE ...]
                     [--work-dir DIR] [--out-dir DIR]

Each input JSONL line must be a JSON object with:
  name    non-empty string, unique across all inputs
  samples integer >= 1
  median  finite number
  p95     finite number
  unit    non-empty string

The set of names must match the expected list exactly (same count, no
missing or extra entries). When --work-dir is given, temporary leftovers are
rejected: <work>/tmp/AnkerRecorder, any d3200_bench_* directory, or any
log-queue-*.txt file. When --out-dir is given, results.jsonl and results.json
are written there after every check passes.

Exit codes: 0 pass, 1 validation/residue I/O failure, 2 usage error.
"""

import argparse
import json
import math
import os
import sys


def fail(message):
    print(f"BENCH FAIL: {message}", file=sys.stderr)


def load_expected(path):
    names = []
    with open(path, "r", encoding="utf-8") as handle:
        for line in handle:
            name = line.strip()
            if not name or name.startswith("#"):
                continue
            names.append(name)
    return names


def main():
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument("--expected", required=True)
    parser.add_argument("--jsonl", action="append", default=[])
    parser.add_argument("--work-dir", default="")
    parser.add_argument("--out-dir", default="")
    try:
        args = parser.parse_args()
    except SystemExit as error:
        return int(error.code) if isinstance(error.code, int) and error.code else 2
    if not args.jsonl:
        print("summarize_bench.py: at least one --jsonl is required", file=sys.stderr)
        return 2

    try:
        expected = load_expected(args.expected)
    except OSError as error:
        print(f"summarize_bench.py: cannot read {args.expected}: {error}", file=sys.stderr)
        return 2
    if not expected:
        print(f"summarize_bench.py: empty expected list {args.expected}", file=sys.stderr)
        return 2

    failures = []
    records = []
    seen = {}

    for path in args.jsonl:
        if not os.path.isfile(path):
            failures.append(f"missing JSONL input: {path}")
            continue
        try:
            with open(path, "r", encoding="utf-8") as handle:
                lines = handle.read().splitlines()
        except OSError as error:
            failures.append(f"cannot read {path}: {error}")
            continue
        if not lines:
            failures.append(f"empty JSONL input: {path}")
            continue
        for line_number, line in enumerate(lines, 1):
            if not line.strip():
                failures.append(f"{path}:{line_number}: blank line")
                continue
            try:
                record = json.loads(line)
            except ValueError as error:
                failures.append(f"{path}:{line_number}: invalid JSON: {error}")
                continue
            if not isinstance(record, dict):
                failures.append(f"{path}:{line_number}: JSON value is not an object")
                continue
            name = record.get("name")
            if not isinstance(name, str) or not name:
                failures.append(f"{path}:{line_number}: missing or invalid name")
                continue
            if name in seen:
                failures.append(f"{path}:{line_number}: duplicate benchmark name {name}")
                continue
            seen[name] = True
            samples = record.get("samples")
            if isinstance(samples, bool) or not isinstance(samples, int) or samples < 1:
                failures.append(f"{path}:{line_number}: {name}: invalid samples {samples!r}")
                continue
            for key in ("median", "p95"):
                value = record.get(key)
                if isinstance(value, bool) or not isinstance(value, (int, float)):
                    failures.append(f"{path}:{line_number}: {name}: invalid {key} {value!r}")
                    break
                if not math.isfinite(float(value)):
                    failures.append(f"{path}:{line_number}: {name}: non-finite {key} {value!r}")
                    break
            else:
                unit = record.get("unit")
                if not isinstance(unit, str) or not unit:
                    failures.append(f"{path}:{line_number}: {name}: invalid unit {unit!r}")
                    continue
                records.append(record)

    expected_set = set(expected)
    actual_set = set(record["name"] for record in records if "name" in record)
    missing = [name for name in expected if name not in actual_set]
    extra = sorted(actual_set - expected_set)
    if missing:
        failures.append("missing benchmarks: " + ", ".join(missing))
    if extra:
        failures.append("unexpected benchmarks: " + ", ".join(extra))
    if len(records) != len(expected):
        failures.append(
            f"expected {len(expected)} benchmarks, got {len(records)}"
        )

    if args.work_dir:
        work_dir = args.work_dir
        if os.path.lexists(os.path.join(work_dir, "tmp", "AnkerRecorder")):
            failures.append("shared temp root leftover: tmp/AnkerRecorder")
        if os.path.isdir(work_dir):
            for root, dirs, files in os.walk(work_dir):
                for name in dirs:
                    if name.startswith("d3200_bench_"):
                        failures.append(
                            "leftover Dart benchmark temp dir: "
                            + os.path.relpath(os.path.join(root, name), work_dir)
                        )
                for name in files:
                    if name.startswith("log-queue-") and name.endswith(".txt"):
                        failures.append(
                            "leftover log queue temp file: "
                            + os.path.relpath(os.path.join(root, name), work_dir)
                        )
        else:
            failures.append(f"work dir missing: {work_dir}")

    if failures:
        for failure in failures:
            fail(failure)
        print(f"BENCH: FAIL ({len(failures)} issues)")
        return 1

    order = {name: index for index, name in enumerate(expected)}
    records.sort(key=lambda record: order.get(record["name"], len(order)))

    if args.out_dir:
        try:
            os.makedirs(args.out_dir, exist_ok=True)
            jsonl_path = os.path.join(args.out_dir, "results.jsonl")
            json_path = os.path.join(args.out_dir, "results.json")
            with open(jsonl_path, "w", encoding="utf-8") as handle:
                for record in records:
                    handle.write(json.dumps(record, ensure_ascii=False) + "\n")
            with open(json_path, "w", encoding="utf-8") as handle:
                json.dump(records, handle, ensure_ascii=False, indent=2)
                handle.write("\n")
        except OSError as error:
            fail(f"cannot write results: {error}")
            print("BENCH: FAIL (1 issues)")
            return 1

    print(f"{'name':<38} {'samples':>7} {'median':>14} {'p95':>14}  unit")
    print("-" * 80)
    for record in records:
        print(
            f"{record['name']:<38} {record['samples']:>7d} "
            f"{float(record['median']):>14.4f} {float(record['p95']):>14.4f}  "
            f"{record['unit']}"
        )
    print(f"BENCH: PASS ({len(records)} benchmarks)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
