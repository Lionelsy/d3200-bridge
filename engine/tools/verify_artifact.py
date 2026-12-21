#!/usr/bin/env python3
"""Verification helpers for pcm2text build artifacts.

Subcommands:
  binary <path>
  sidecars <dir>
  precompiled-lane <dir> <arm64|x86_64>
  precompiled-contract <arm64.json> <x86_64.json>
  source-manifest <transcribe-link.json> <arm64|x86_64>
  source-link-args <transcribe-link.json> <arm64|x86_64>
"""

import json
import os
import re
import subprocess
import sys

LIPO = "/usr/bin/lipo"
VTOOL = "/usr/bin/vtool"
OTOOL = "/usr/bin/otool"
CODESIGN = "/usr/bin/codesign"
STRINGS = "/usr/bin/strings"

MAX_MINOS = (12, 0, 0)
EXPECTED_VERSION = "0.6.0"
EXPECTED_ABIHASH = "bbf5386cbd965136"

SIDECAR_DUALS = [
    "libtranscribe.dylib",
    "libggml.dylib",
    "libggml-base.dylib",
    "libggml-cpu.dylib",
]
SIDECAR_METAL = "libggml-metal.dylib"
SIDECAR_ALL = SIDECAR_DUALS + [SIDECAR_METAL]

REQUIRED_MARKERS = [
    "pcm2text starting",
    "pcm2text listening {\"port\":",
    "pcm2text model-loading",
    "pcm2text ready {\"port\":",
    "pcm2text inference {\"ms\":",
    "pcm2text idle-exit",
    "pcm2text failed {\"reason\":",
    "X-D3200-Token",
    "127.0.0.1",
    "/health",
    "/inference",
    "loading model",
]
FORBIDDEN_MARKERS = [
    "PCM2TEXT_STUB_",
    "stub[",
]


class Failure(Exception):
    pass


def run(command, check=True):
    proc = subprocess.run(
        command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    if check and proc.returncode != 0:
        raise Failure(
            "command failed (%d): %s\n%s"
            % (proc.returncode, " ".join(command), proc.stderr.strip())
        )
    return proc


def lipo_archs(path):
    if not os.path.isfile(path):
        raise Failure("missing file: %s" % path)
    output = run([LIPO, "-archs", path]).stdout.strip()
    if not output:
        raise Failure("lipo -archs returned nothing for %s" % path)
    return output.split()


def minos_by_arch(path):
    output = run([VTOOL, "-show-build", path]).stdout
    result = {}
    current = "default"
    for line in output.splitlines():
        match = re.search(r"\(architecture ([^)]+)\):", line)
        if match:
            current = match.group(1).strip()
            continue
        match = re.match(r"\s*minos\s+([0-9]+(?:\.[0-9]+)*)", line)
        if match:
            result[current] = match.group(1)
    if not result:
        raise Failure("could not parse vtool minos for %s" % path)
    return result


def parse_version(text):
    parts = []
    for piece in text.split("."):
        if not piece.isdigit():
            raise Failure("malformed minos version %r" % text)
        parts.append(int(piece))
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts)


def check_minos(path, expected_archs):
    versions = minos_by_arch(path)
    if "default" in versions:
        for arch in expected_archs:
            versions.setdefault(arch, versions["default"])
    for arch in expected_archs:
        if arch not in versions:
            raise Failure(
                "%s has no minos for %s (found %r)" % (path, arch, versions)
            )
        if parse_version(versions[arch]) > MAX_MINOS:
            raise Failure(
                "%s %s minos %s exceeds %d.%d"
                % (path, arch, versions[arch], MAX_MINOS[0], MAX_MINOS[1])
            )


def otool_dependencies(path):
    output = run([OTOOL, "-L", path]).stdout
    sections = {}
    current = "default"
    for line in output.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        match = re.match(r"^(.*) \(architecture ([^)]+)\):$", stripped)
        if match:
            current = match.group(2).strip()
            sections.setdefault(current, [])
            continue
        if stripped.endswith(":"):
            sections.setdefault(current, [])
            continue
        if line.startswith("\t") or line.startswith("    "):
            dependency = stripped.split(" (", 1)[0].strip()
            if dependency:
                sections.setdefault(current, []).append(dependency)
    return sections


def dependency_allowed(dependency, path, allow_self_rpath, allowed_loader_names):
    system_prefixes = (
        "/usr/lib/",
        "/System/Library/Frameworks/",
        "/System/Library/PrivateFrameworks/",
    )
    for prefix in system_prefixes:
        if dependency.startswith(prefix):
            return True
    if allow_self_rpath and dependency == "@rpath/" + os.path.basename(path):
        return True
    if allowed_loader_names is not None and dependency.startswith("@loader_path/"):
        relative = dependency[len("@loader_path/"):]
        if relative in allowed_loader_names:
            return True
    return False


def check_otool(path, expected_archs, allow_self_rpath, allowed_loader_names):
    sections = otool_dependencies(path)
    if not sections:
        raise Failure("otool -L listed no dependencies for %s" % path)
    if list(sections.keys()) == ["default"]:
        arch_lists = [("default", sections["default"]) for _ in expected_archs]
    else:
        arch_lists = []
        for arch in expected_archs:
            if arch not in sections:
                raise Failure(
                    "%s has no otool section for %s (found %r)"
                    % (path, arch, list(sections.keys()))
                )
            arch_lists.append((arch, sections[arch]))
    for arch, dependencies in arch_lists:
        if not dependencies:
            raise Failure("%s (%s) lists no linked libraries" % (path, arch))
        for dependency in dependencies:
            if not dependency_allowed(
                dependency, path, allow_self_rpath, allowed_loader_names
            ):
                raise Failure(
                    "%s (%s) links non-system dependency %s"
                    % (path, arch, dependency)
                )


def check_codesign(path):
    run([CODESIGN, "--verify", "--strict", "--verbose=2", path])
    info = run([CODESIGN, "-dv", "--verbose=2", path], check=False)
    combined = info.stdout + info.stderr
    if "Signature=adhoc" not in combined:
        raise Failure("%s is not ad-hoc signed" % path)


def binary_markers(path):
    output = run([STRINGS, "-a", path]).stdout
    for marker in REQUIRED_MARKERS:
        if marker not in output:
            raise Failure("%s is missing marker %r" % (path, marker))
    for marker in FORBIDDEN_MARKERS:
        if marker in output:
            raise Failure("%s contains forbidden marker %r" % (path, marker))


def cmd_binary(path):
    archs = lipo_archs(path)
    for arch in ("arm64", "x86_64"):
        if arch not in archs:
            raise Failure("binary %s lacks %s slice (archs=%r)" % (path, arch, archs))
    check_minos(path, ["arm64", "x86_64"])
    check_otool(path, ["arm64", "x86_64"], False, None)
    check_codesign(path)
    binary_markers(path)
    print("binary ok: %s (archs=%s, minos<=12.0, system-only deps, adhoc signed, markers present)"
          % (path, " ".join(archs)))


def cmd_sidecars(directory):
    if not os.path.isdir(directory):
        raise Failure("missing sidecar directory: %s" % directory)
    entries = sorted(
        name for name in os.listdir(directory) if name != ".DS_Store"
    )
    expected = sorted(SIDECAR_ALL)
    if entries != expected:
        raise Failure(
            "sidecar directory %s has unexpected entries %r (expected %r)"
            % (directory, entries, expected)
        )
    allowed_loader = set(SIDECAR_ALL)
    for name in SIDECAR_DUALS:
        path = os.path.join(directory, name)
        archs = lipo_archs(path)
        if "arm64" not in archs or "x86_64" not in archs:
            raise Failure("%s must be universal, got %r" % (path, archs))
        check_minos(path, ["arm64", "x86_64"])
        check_otool(path, ["arm64", "x86_64"], True, allowed_loader)
        check_codesign(path)
    metal = os.path.join(directory, SIDECAR_METAL)
    metal_archs = lipo_archs(metal)
    if metal_archs != ["arm64"]:
        raise Failure("%s must be arm64-only, got %r" % (metal, metal_archs))
    check_minos(metal, ["arm64"])
    check_otool(metal, ["arm64"], True, allowed_loader)
    check_codesign(metal)
    print("sidecars ok: %s (%d dylibs)" % (directory, len(SIDECAR_ALL)))


def cmd_precompiled_lane(directory, arch):
    if arch not in ("arm64", "x86_64"):
        raise Failure("unknown arch: %s" % arch)
    if not os.path.isdir(directory):
        raise Failure("missing lane directory: %s" % directory)
    expected = list(SIDECAR_DUALS)
    allowed_loader = set(SIDECAR_DUALS)
    if arch == "arm64":
        expected.append(SIDECAR_METAL)
        allowed_loader.add(SIDECAR_METAL)
    for name in expected:
        path = os.path.join(directory, name)
        if not os.path.isfile(path):
            raise Failure("missing lane dylib: %s" % path)
        archs = lipo_archs(path)
        if archs != [arch]:
            raise Failure(
                "%s lane dylib has archs %r, expected [%r]" % (path, archs, arch)
            )
        check_minos(path, [arch])
        check_otool(path, [arch], True, allowed_loader)
    for name in SIDECAR_ALL:
        if name not in expected and os.path.exists(os.path.join(directory, name)):
            raise Failure(
                "unexpected %s in %s lane package" % (name, arch)
            )
    print("lane ok: %s (%s, %d dylibs)" % (directory, arch, len(expected)))


def cmd_precompiled_contract(arm64_path, x86_path):
    with open(arm64_path, "r", encoding="utf-8") as handle:
        arm = json.load(handle)
    with open(x86_path, "r", encoding="utf-8") as handle:
        x86 = json.load(handle)
    for label, data, lane, required, forbidden in (
        ("arm64", arm, "metal", ("metal", "cpu"), ()),
        ("x86_64", x86, "cpu", ("cpu",), ("metal",)),
    ):
        if data.get("version") != EXPECTED_VERSION:
            raise Failure("%s contract version %r != %s"
                          % (label, data.get("version"), EXPECTED_VERSION))
        if data.get("header_hash") != EXPECTED_ABIHASH:
            raise Failure("%s contract header_hash %r != %s"
                          % (label, data.get("header_hash"), EXPECTED_ABIHASH))
        if data.get("lane") != lane:
            raise Failure("%s contract lane %r != %s"
                          % (label, data.get("lane"), lane))
        backends = data.get("backends")
        if not isinstance(backends, list):
            raise Failure("%s contract backends is not a list: %r" % (label, backends))
        for item in required:
            if item not in backends:
                raise Failure("%s contract backends %r missing %r"
                              % (label, backends, item))
        for item in forbidden:
            if item in backends:
                raise Failure("%s contract backends %r must not contain %r"
                              % (label, backends, item))
    print("contract ok: version=%s header_hash=%s lanes=metal/cpu"
          % (EXPECTED_VERSION, EXPECTED_ABIHASH))


def load_source_manifest(path, arch):
    if arch not in ("arm64", "x86_64"):
        raise Failure("unknown arch: %s" % arch)
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise Failure("manifest is not an object: %s" % path)
    if data.get("version") != EXPECTED_VERSION:
        raise Failure("transcribe-link.json version %r != %s"
                      % (data.get("version"), EXPECTED_VERSION))
    if data.get("shared") is not False:
        raise Failure("transcribe-link.json shared must be false, got %r"
                      % (data.get("shared"),))
    if data.get("backend_dl") is not False:
        raise Failure("transcribe-link.json backend_dl must be false, got %r"
                      % (data.get("backend_dl"),))
    backends = data.get("backends")
    if not isinstance(backends, list):
        raise Failure("transcribe-link.json backends is not a list")
    if arch == "arm64":
        if "metal" not in backends or "cpu" not in backends:
            raise Failure("arm64 manifest backends %r must include metal and cpu" % backends)
        if data.get("metal_embed") is not True:
            raise Failure("arm64 manifest metal_embed must be true")
    else:
        if "cpu" not in backends or "metal" in backends:
            raise Failure("x86_64 manifest backends %r must be cpu-only" % backends)
        if data.get("metal_embed") is True:
            raise Failure("x86_64 manifest metal_embed must be false")

    libraries = data.get("libraries")
    if not isinstance(libraries, list) or not libraries or not all(
        isinstance(item, str) and item for item in libraries
    ):
        raise Failure("transcribe-link.json libraries is missing or empty")
    lib_dir = os.path.dirname(os.path.abspath(path))
    for name in libraries:
        archive = os.path.join(lib_dir, "lib" + name + ".a")
        shared = os.path.join(lib_dir, "lib" + name + ".dylib")
        if not (os.path.isfile(archive) or os.path.isfile(shared)):
            raise Failure(
                "library %s listed in %s is missing under %s"
                % (name, path, lib_dir)
            )
    for key in ("system_libs", "frameworks", "link_flags"):
        value = data.get(key, [])
        if isinstance(value, str):
            value = value.split()
        if not isinstance(value, list) or not all(
            isinstance(item, str) for item in value
        ):
            raise Failure("transcribe-link.json %s has an unexpected shape" % key)
        data[key] = value
    data["libraries"] = libraries
    return data


def cmd_source_manifest(path, arch):
    data = load_source_manifest(path, arch)
    print(
        "manifest ok: %s (%s, libraries=%s, frameworks=%s)"
        % (path, arch, ",".join(data["libraries"]), ",".join(data["frameworks"]))
    )


def cmd_source_link_args(path, arch):
    data = load_source_manifest(path, arch)
    for name in data["libraries"]:
        print("-l" + name)
    for name in data["system_libs"]:
        print("-l" + name)
    for framework in data["frameworks"]:
        print("-framework")
        print(framework)
    for flag in data["link_flags"]:
        print(flag)


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("usage: verify_artifact.py <command> ...\n")
        return 2
    command = sys.argv[1]
    args = sys.argv[2:]
    try:
        if command == "binary" and len(args) == 1:
            cmd_binary(args[0])
        elif command == "sidecars" and len(args) == 1:
            cmd_sidecars(args[0])
        elif command == "precompiled-lane" and len(args) == 2:
            cmd_precompiled_lane(args[0], args[1])
        elif command == "precompiled-contract" and len(args) == 2:
            cmd_precompiled_contract(args[0], args[1])
        elif command == "source-manifest" and len(args) == 2:
            cmd_source_manifest(args[0], args[1])
        elif command == "source-link-args" and len(args) == 2:
            cmd_source_link_args(args[0], args[1])
        else:
            sys.stderr.write("unknown command or bad arguments: %s\n" % " ".join(args))
            return 2
    except Failure as exc:
        sys.stderr.write("verify_artifact: FAIL: %s\n" % exc)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
