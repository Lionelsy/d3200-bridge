#!/usr/bin/env python3
"""Offline protocol, lifecycle and VAD tests for pcm2text (stub backend).

Usage: python3 test_engine.py <path-to-stub-binary>

Every server binds 127.0.0.1:0 (kernel-assigned port). No external network is
used and no real model weights are read.
"""

import array
import http.client
import json
import math
import os
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

BINARY = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else ""
if not BINARY or not os.path.isfile(BINARY):
    sys.stderr.write("usage: test_engine.py <pcm2text-stub-binary>\n")
    sys.exit(2)

TMP = tempfile.TemporaryDirectory(prefix="pcm2text-test-")
MODEL = os.path.join(TMP.name, "model.stub")
with open(MODEL, "w", encoding="utf-8") as _handle:
    _handle.write("stub model placeholder\n")

TOKEN = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def base_env(extra=None):
    env = os.environ.copy()
    for key in list(env):
        if key.startswith("PCM2TEXT_STUB_"):
            del env[key]
    if extra:
        env.update(extra)
    return env


class ServerProc:
    def __init__(self, extra_args=None, env_extra=None, token=TOKEN, model=MODEL,
                 token_stdin=False):
        if token_stdin:
            args = ["--token-stdin", "--model", model, "--port", "0"]
        else:
            args = ["--token", token, "--model", model, "--port", "0"]
        if extra_args:
            args = args + list(extra_args)
        self.lines = []
        self._lock = threading.Lock()
        self.proc = subprocess.Popen(
            [BINARY] + args,
            stdin=subprocess.PIPE if token_stdin else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env=base_env(env_extra),
        )
        if token_stdin:
            try:
                self.proc.stdin.write((token + "\n").encode("ascii"))
                self.proc.stdin.close()
            except OSError:
                pass
        self._reader = threading.Thread(target=self._read_stderr, daemon=True)
        self._reader.start()

    def _read_stderr(self):
        stream = self.proc.stderr
        if stream is None:
            return
        for raw in iter(stream.readline, b""):
            line = raw.decode("utf-8", "replace").rstrip("\r\n")
            with self._lock:
                self.lines.append(line)

    def snapshot(self):
        with self._lock:
            return list(self.lines)

    def wait_for_line(self, predicate, timeout=10.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for line in self.snapshot():
                if predicate(line):
                    return line
            if self.proc.poll() is not None:
                time.sleep(0.05)
                for line in self.snapshot():
                    if predicate(line):
                        return line
                return None
            time.sleep(0.02)
        return None

    def wait_ready(self, timeout=10.0):
        line = self.wait_for_line(
            lambda item: item.startswith("pcm2text ready "), timeout
        )
        if line is None:
            raise AssertionError(
                "server did not become ready; rc=%r stderr=%r"
                % (self.proc.poll(), self.snapshot())
            )
        payload = json.loads(line[len("pcm2text ready ") :])
        port = payload.get("port")
        if not isinstance(port, int) or port <= 0:
            raise AssertionError("bad ready port payload: %r" % line)
        if port == 17890:
            raise AssertionError("server picked the forbidden real bridge port 17890")
        return port

    def wait_exit(self, timeout=5.0):
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise AssertionError(
                "process did not exit within %.1fs; stderr=%r"
                % (timeout, self.snapshot())
            )
        self._reader.join(timeout=2.0)
        return rc

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()
            try:
                self.proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                pass
        self._reader.join(timeout=2.0)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.kill()
        return False


def launch(extra_args=None, env_extra=None, token=TOKEN, model=MODEL):
    return ServerProc(extra_args=extra_args, env_extra=env_extra, token=token, model=model)


def http_call(port, method, path, headers=None, body=None, timeout=30.0):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        data = response.read()
        return (
            response.status,
            dict((key.lower(), value) for key, value in response.getheaders()),
            data,
        )
    finally:
        connection.close()


def auth_headers(token=TOKEN, extra=None):
    headers = {"X-D3200-Token": token} if token is not None else {}
    if extra:
        headers.update(extra)
    return headers


def parse_response(raw):
    if b"\r\n\r\n" not in raw:
        raise AssertionError("malformed HTTP response: %r" % raw[:300])
    head, body = raw.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split(" ", 2)[1])
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            key, value = line.split(":", 1)
            headers[key.strip().lower()] = value.strip()
    return status, headers, body


def read_all(port, payload, timeout=10.0):
    connection = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    try:
        connection.sendall(payload)
        connection.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            data = connection.recv(65536)
            if not data:
                break
            chunks.append(data)
        return b"".join(chunks)
    finally:
        connection.close()


def raw_http(port, method, path, headers=None, body=b"", timeout=10.0):
    lines = ["%s %s HTTP/1.1" % (method, path), "Host: 127.0.0.1"]
    for key, value in (headers or {}).items():
        lines.append("%s: %s" % (key, value))
    if "Content-Length" not in (headers or {}):
        lines.append("Content-Length: %d" % len(body))
    payload = ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1") + body
    return parse_response(read_all(port, payload, timeout=timeout))


def build_wav(
    pcm_bytes,
    sample_rate=16000,
    channels=1,
    bits=16,
    audio_format=1,
    declared_data_size=None,
):
    block_align = channels * bits // 8
    byte_rate = sample_rate * block_align
    fmt = struct.pack(
        "<HHIIHH", audio_format, channels, sample_rate, byte_rate, block_align, bits
    )
    data_size = (
        len(pcm_bytes) if declared_data_size is None else declared_data_size
    )
    return (
        b"RIFF"
        + struct.pack("<I", 36 + len(pcm_bytes))
        + b"WAVE"
        + b"fmt "
        + struct.pack("<I", len(fmt))
        + fmt
        + b"data"
        + struct.pack("<I", data_size)
        + pcm_bytes
    )


_TONE_CYCLE = None


def tone_pcm16(seconds, freq=500.0, amp=0.2):
    # 16000 / 500 = 32 samples per cycle; repeating one cycle stays in phase.
    global _TONE_CYCLE
    cycle_samples = int(round(16000.0 / freq))
    if _TONE_CYCLE is None or len(_TONE_CYCLE) != cycle_samples:
        samples = array.array(
            "h",
            [
                int(round(32767.0 * amp * math.sin(2.0 * math.pi * i / cycle_samples)))
                for i in range(cycle_samples)
            ],
        )
        _TONE_CYCLE = samples.tobytes()
    total_samples = int(round(seconds * 16000))
    cycles, remainder = divmod(total_samples, cycle_samples)
    if remainder:
        raise AssertionError("tone duration must align to the cycle length")
    return _TONE_CYCLE * cycles


def silence_pcm16(seconds):
    total_samples = int(round(seconds * 16000))
    return bytes(total_samples * 2)


def short_wav(seconds=1.0):
    return build_wav(tone_pcm16(seconds))


DEFAULT_BOUNDARY = "----pcm2text-test-boundary-8f3a"


def build_multipart(wav_bytes, fields=None, boundary=DEFAULT_BOUNDARY, include_file=True):
    out = bytearray()
    if include_file:
        out.extend(("--" + boundary + "\r\n").encode("ascii"))
        out.extend(
            (
                'Content-Disposition: form-data; name="file"; filename="chunk.wav"\r\n'
                "Content-Type: audio/wav\r\n\r\n"
            ).encode("ascii")
        )
        out.extend(wav_bytes)
        out.extend(b"\r\n")
    for key, value in (fields or {}).items():
        out.extend(("--" + boundary + "\r\n").encode("ascii"))
        out.extend(
            ('Content-Disposition: form-data; name="%s"\r\n\r\n' % key).encode(
                "ascii"
            )
        )
        out.extend(str(value).encode("utf-8"))
        out.extend(b"\r\n")
    out.extend(("--" + boundary + "--\r\n").encode("ascii"))
    return bytes(out), "multipart/form-data; boundary=" + boundary


def post_inference(port, wav_bytes=None, fields=None, token=TOKEN, path="/inference", timeout=60.0):
    if wav_bytes is None:
        wav_bytes = short_wav()
    body, content_type = build_multipart(wav_bytes, fields)
    headers = auth_headers(token, {"Content-Type": content_type})
    return http_call(port, "POST", path, headers=headers, body=body, timeout=timeout)


def parse_json_body(body, label="response"):
    try:
        return json.loads(body.decode("utf-8"))
    except Exception as exc:  # pragma: no cover - diagnostic path
        raise AssertionError("invalid JSON %s %r: %s" % (label, body[:200], exc))


def inference_text(response):
    status, _headers, body = response
    assert status == 200, "expected 200, got %s body=%r" % (status, body[:300])
    payload = parse_json_body(body)
    assert isinstance(payload.get("text"), str), "missing text field: %r" % (payload,)
    return payload["text"]


def find_line(lines, prefix):
    for line in lines:
        if line.startswith(prefix):
            return line
    return None


def run_expecting_exit(args, timeout=5.0, env_extra=None, stdin_text=None):
    proc = subprocess.Popen(
        [BINARY] + list(args),
        stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=base_env(env_extra),
    )
    try:
        out, err = proc.communicate(
            input=None if stdin_text is None else stdin_text.encode("ascii"),
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        proc.kill()
        out, err = proc.communicate()
        raise AssertionError("process did not exit: %r" % (args,))
    return proc.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def assert_all_log_lines_prefixed(lines, context=""):
    for line in lines:
        assert line.startswith("pcm2text "), "unexpected stderr line (%s): %r" % (
            context,
            line,
        )


def failed_reason(stderr_text):
    lines = [line for line in stderr_text.splitlines() if line.strip()]
    failed = [line for line in lines if line.startswith("pcm2text failed ")]
    assert failed, "missing failed marker in %r" % stderr_text
    payload = json.loads(failed[-1][len("pcm2text failed ") :])
    reason = payload.get("reason")
    assert isinstance(reason, str) and reason, "empty failure reason: %r" % payload
    return reason


# --------------------------------------------------------------------------- #
# Tests
# --------------------------------------------------------------------------- #


def test_help():
    rc, out, err = run_expecting_exit(["--help"])
    assert rc == 0, "help exit code %r" % rc
    for flag in (
        "--parent-pid",
        "--host",
        "--port",
        "--token",
        "--model",
        "--language",
        "--idle-timeout",
        "--threads",
    ):
        assert flag in out, "help output missing %s" % flag
    assert "127.0.0.1" in out and "/health" in out and "/inference" in out
    assert "pcm2text starting" not in err
    rc, out, err = run_expecting_exit(["-h", "--token", "x"])
    assert rc == 0 and "Usage:" in out


def test_cli_validation():
    cases = [
        [],
        ["--token", "abc"],
        ["--token", "", "--model", MODEL],
        ["--token", "abc", "--model", MODEL, "--host", "0.0.0.0"],
        ["--token", "abc", "--model", MODEL, "--host", "localhost"],
        ["--token", "abc", "--model", MODEL, "--host", "::1"],
        ["--token", "abc", "--model", MODEL, "--port", "70000"],
        ["--token", "abc", "--model", MODEL, "--port", "-1"],
        ["--token", "abc", "--model", MODEL, "--port", "notaport"],
        ["--token", "abc", "--model", MODEL, "--parent-pid", "0"],
        ["--token", "abc", "--model", MODEL, "--parent-pid", "abc"],
        ["--token", "abc", "--model", MODEL, "--threads", "-1"],
        ["--token", "abc", "--model", MODEL, "--language", "bad lang"],
        ["--token", "abc", "--model", MODEL, "--language", "x" * 40],
        ["--token", "abc", "--model", MODEL, "--idle-timeout", "abc"],
        ["--token", "abc", "--model", MODEL, "--idle-timeout", "999999"],
        ["--token", "abc", "--model", "", "--port", "0"],
        ["--token", "abc", "--model", MODEL, "--unknown"],
        ["--token", "abc", "--model", MODEL, "positional"],
        ["--token", "abc\tdef", "--model", MODEL],
    ]
    for args in cases:
        rc, _out, err = run_expecting_exit(args)
        assert rc != 0, "args %r unexpectedly succeeded" % (args,)
        assert "pcm2text ready" not in err, "args %r printed ready" % (args,)
        reason = failed_reason(err)
        assert reason
        if "abc" in args:
            assert "abc" not in reason, "argument error leaked token text"
            assert "abc" not in err, "argument error leaked token text"
    # The token itself must never appear in an argument error.
    rc, _out, err = run_expecting_exit(
        ["--token", "supersecrettoken", "--model", MODEL, "--host", "0.0.0.0"]
    )
    assert rc != 0 and "supersecrettoken" not in err
    # --token-stdin validation and --token/--token-stdin exclusivity.
    stdin_cases = [
        ("stdin_empty", ["--token-stdin", "--model", MODEL], ""),
        ("stdin_short", ["--token-stdin", "--model", MODEL], "a" * 31 + "\n"),
        ("stdin_whitespace", ["--token-stdin", "--model", MODEL], "a" * 30 + " b\n"),
        ("stdin_too_long", ["--token-stdin", "--model", MODEL], "a" * 4097 + "\n"),
        ("both_tokens", ["--token", TOKEN, "--token-stdin", "--model", MODEL], TOKEN + "\n"),
        ("stdin_inline", ["--token-stdin=" + TOKEN, "--model", MODEL], ""),
    ]
    for label, args, stdin_text in stdin_cases:
        rc, _out, err = run_expecting_exit(args, stdin_text=stdin_text)
        assert rc != 0, "%s unexpectedly succeeded" % label
        assert "pcm2text ready" not in err, label
        assert failed_reason(err), label


def test_token_stdin_startup():
    with ServerProc(token=TOKEN, token_stdin=True) as server:
        port = server.wait_ready()
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers()
        )
        assert status == 200 and body == b'{"status":"ok"}', (status, body)
        text = inference_text(post_inference(port))
        assert text.startswith("stub["), text
        lines = server.snapshot()
        assert token_leak_absent(TOKEN, lines)
        assert_all_log_lines_prefixed(lines)


def token_leak_absent(token, lines):
    return token not in "\n".join(lines)


def test_startup_health_and_auth():
    token = "tok_" + os.urandom(16).hex()
    with launch(extra_args=["--idle-timeout", "30"], token=token) as server:
        port = server.wait_ready()
        lines = server.snapshot()
        assert lines[0] == "pcm2text starting", "first marker was %r" % lines[0]
        loading_index = next(
            i for i, line in enumerate(lines) if line == "pcm2text model-loading"
        )
        ready_index = next(
            i
            for i, line in enumerate(lines)
            if line.startswith("pcm2text ready ")
        )
        assert loading_index < ready_index
        assert any(
            line.startswith("pcm2text model-loaded ") for line in lines
        ), "missing model-loaded diagnostic: %r" % lines
        assert_all_log_lines_prefixed(lines)
        assert token not in "\n".join(lines)

        # Listener must be bound to loopback only (lsof is available on macOS).
        lsof = shutil.which("lsof")
        if lsof:
            listing = subprocess.run(
                [lsof, "-nP", "-iTCP:%d" % port, "-sTCP:LISTEN"],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=5,
            ).stdout.decode("utf-8", "replace")
            assert ("127.0.0.1:%d" % port) in listing, "lsof output: %r" % listing
            assert ("*:%d" % port) not in listing
            assert ("0.0.0.0:%d" % port) not in listing

        status, headers, body = http_call(
            port, "GET", "/health", headers=auth_headers(token)
        )
        assert status == 200 and body == b'{"status":"ok"}', (status, body)
        assert headers.get("content-type") == "application/json"
        assert headers.get("content-length") == str(len(body))
        assert headers.get("connection") == "close"

        status, _headers, body = http_call(port, "GET", "/health")
        assert status == 401 and body == b'{"error":"unauthorized"}', (status, body)
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers("wrong-token")
        )
        assert status == 401 and body == b'{"error":"unauthorized"}'
        status, _headers, body = http_call(
            port, "GET", "/health", headers={"x-d3200-token": token}
        )
        assert status == 200
        status, _headers, body = http_call(
            port, "GET", "/health?probe=1", headers=auth_headers(token)
        )
        assert status == 200
        status, _headers, body = http_call(
            port, "GET", "/unknown", headers=auth_headers(token)
        )
        assert status == 404
        status, _headers, body = http_call(port, "GET", "/unknown")
        assert status == 401
        status, headers, body = http_call(
            port, "POST", "/health", headers=auth_headers(token, {"Content-Length": "0"})
        )
        assert status == 405 and headers.get("allow") == "GET"
        status, headers, body = http_call(
            port, "GET", "/inference", headers=auth_headers(token)
        )
        assert status == 405 and headers.get("allow") == "POST"
        status, _headers, body = raw_http(port, "GET", "/health", {"X-D3200-Token": token})
        assert status == 200
        raw = read_all(port, b"BAD REQUEST LINE\r\n\r\n")
        status, _headers, body = parse_response(raw)
        assert status == 400, (status, body)


def test_inference_and_language():
    token = TOKEN
    with launch(extra_args=["--idle-timeout", "30", "--threads", "2"], token=token) as server:
        port = server.wait_ready()
        text = inference_text(post_inference(port))
        assert text == "stub[16000|auto]", text

        text = inference_text(post_inference(port, fields={"language": "en", "response_format": "json"}))
        assert text == "stub[16000|en]", text

        text = inference_text(
            post_inference(port, fields={"language": "zh"}, path="/v1/audio/transcriptions")
        )
        assert text == "stub[16000|zh]", text

        text = inference_text(post_inference(port, short_wav(2.5), fields={"response_format": "json"}))
        assert text == "stub[40000|auto]", text

        response = post_inference(port, fields={"response_format": "text"})
        assert response[0] == 400, response
        payload = parse_json_body(response[2])
        assert "error" in payload

        response = post_inference(port, fields={"language": "bad lang!"})
        assert response[0] == 400
        response = post_inference(port, fields={"language": "auto"})
        assert response[0] == 200 and parse_json_body(response[2])["text"] == "stub[16000|auto]"

        # No /health or /auth leakage in inference lines.
        lines = server.snapshot()
        inference_lines = [line for line in lines if line.startswith("pcm2text inference ")]
        assert inference_lines, "missing inference markers: %r" % lines
        for line in inference_lines:
            payload = json.loads(line[len("pcm2text inference ") :])
            assert isinstance(payload.get("ms"), int) and payload["ms"] >= 0
        joined = "\n".join(lines)
        assert token not in joined
        assert "stub[" not in joined
        assert_all_log_lines_prefixed(lines)
        assert not any(line.startswith("pcm2text vad ") for line in lines)

    with launch(extra_args=["--idle-timeout", "30", "--language", "zh"]) as server:
        port = server.wait_ready()
        text = inference_text(post_inference(port))
        assert text == "stub[16000|zh]", text
        text = inference_text(post_inference(port, fields={"language": "en"}))
        assert text == "stub[16000|en]", text


def test_chunked_and_expect_continue():
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        wav = short_wav(1.0)
        body, content_type = build_multipart(wav, {"language": "en"})
        head = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "Content-Type: %s\r\n"
            "Transfer-Encoding: chunked\r\n\r\n" % (TOKEN, content_type)
        ).encode("latin-1")
        chunked = bytearray()
        sizes = [1, 7, 512, 4096]
        offset = 0
        index = 0
        while offset < len(body):
            size = sizes[index % len(sizes)]
            index += 1
            piece = body[offset : offset + size]
            offset += len(piece)
            chunked.extend(("%x\r\n" % len(piece)).encode("ascii"))
            chunked.extend(piece)
            chunked.extend(b"\r\n")
        chunked.extend(b"0\r\n\r\n")
        status, _headers, response_body = parse_response(
            read_all(port, head + bytes(chunked))
        )
        assert status == 200, (status, response_body[:200])
        assert parse_json_body(response_body)["text"] == "stub[16000|en]"

        # Expect: 100-continue on an authorized request.
        head = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "Content-Type: %s\r\n"
            "Content-Length: %d\r\n"
            "Expect: 100-continue\r\n\r\n" % (TOKEN, content_type, len(body))
        ).encode("latin-1")
        connection = socket.create_connection(("127.0.0.1", port), timeout=10)
        try:
            connection.sendall(head)
            buffer = b""
            while b"\r\n\r\n" not in buffer:
                buffer += connection.recv(4096)
            interim, rest = buffer.split(b"\r\n\r\n", 1)
            assert interim.startswith(b"HTTP/1.1 100 Continue"), interim
            connection.sendall(body)
            while True:
                data = connection.recv(65536)
                if not data:
                    break
                rest += data
        finally:
            connection.close()
        status, _headers, response_body = parse_response(rest)
        assert status == 200
        assert parse_json_body(response_body)["text"] == "stub[16000|en]"

        # Unauthorized Expect request gets a final 401 and no 100 Continue.
        head_no_auth = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "Content-Type: %s\r\n"
            "Content-Length: %d\r\n"
            "Expect: 100-continue\r\n\r\n" % (content_type, len(body))
        ).encode("latin-1")
        raw = read_all(port, head_no_auth)
        assert raw.startswith(b"HTTP/1.1 401 "), raw[:120]
        assert b"100 Continue" not in raw


def test_auth_rejection_for_inference():
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        body, content_type = build_multipart(short_wav())
        headers = {"Content-Type": content_type}
        status, _headers, response = http_call(
            port, "POST", "/inference", headers=headers, body=body
        )
        assert status == 401 and response == b'{"error":"unauthorized"}'
        status, _headers, response = http_call(
            port,
            "POST",
            "/inference",
            headers=auth_headers("wrong", {"Content-Type": content_type}),
            body=body,
        )
        assert status == 401 and response == b'{"error":"unauthorized"}'
        status, _headers, response = http_call(
            port,
            "POST",
            "/inference",
            headers=auth_headers("", {"Content-Type": content_type}),
            body=body,
        )
        assert status == 401
        status, _headers, response = http_call(
            port,
            "POST",
            "/v1/audio/transcriptions",
            headers=headers,
            body=body,
        )
        assert status == 401


def test_malformed_inputs():
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        bad_wavs = [
            build_wav(tone_pcm16(0.5), sample_rate=44100),
            build_wav(tone_pcm16(0.5), channels=2),
            build_wav(tone_pcm16(0.5), bits=8),
            build_wav(tone_pcm16(0.5), audio_format=3),
            b"not a riff file at all",
            b"RIFF" + struct.pack("<I", 100) + b"WAVE",
            build_wav(tone_pcm16(0.5), declared_data_size=10 ** 6),
            build_wav(b""),
        ]
        for index, wav in enumerate(bad_wavs):
            response = post_inference(port, wav)
            assert response[0] == 400, "bad wav %d -> %r" % (index, response)
            payload = parse_json_body(response[2])
            assert isinstance(payload.get("error"), str)

        # Missing file field and wrong content type.
        body, content_type = build_multipart(b"", include_file=False, fields={"language": "en"})
        status, _headers, _body = http_call(
            port,
            "POST",
            "/inference",
            headers=auth_headers(extra={"Content-Type": content_type}),
            body=body,
        )
        assert status == 400
        status, _headers, _body = http_call(
            port,
            "POST",
            "/inference",
            headers=auth_headers(extra={"Content-Type": "application/octet-stream"}),
            body=b"abc",
        )
        assert status == 400

        # Multipart without a closing boundary.
        boundary = "broken-boundary"
        body = (
            "--%s\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\n" % boundary
        ).encode("ascii") + short_wav()
        status, _headers, _body = http_call(
            port,
            "POST",
            "/inference",
            headers=auth_headers(
                extra={"Content-Type": "multipart/form-data; boundary=" + boundary}
            ),
            body=body,
        )
        assert status == 400

        # Oversized Content-Length is rejected before reading any body.
        payload = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "Content-Type: multipart/form-data; boundary=x\r\n"
            "Content-Length: 300000000\r\n\r\n" % TOKEN
        ).encode("latin-1")
        raw = read_all(port, payload)
        assert raw.startswith(b"HTTP/1.1 413 "), raw[:120]

        # Both framing headers present.
        payload = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "Content-Length: 1\r\n"
            "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n" % TOKEN
        ).encode("latin-1")
        raw = read_all(port, payload)
        assert raw.startswith(b"HTTP/1.1 400 "), raw[:120]

        # Oversized headers.
        payload = (
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: "
            + "a" * 40000
            + "\r\n\r\n"
        ).encode("latin-1")
        raw = read_all(port, payload)
        assert raw.startswith(b"HTTP/1.1 431 "), raw[:120]

        # Server is still healthy and still serves valid requests.
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers()
        )
        assert status == 200 and body == b'{"status":"ok"}'
        assert inference_text(post_inference(port, short_wav(0.5))) == "stub[8000|auto]"


def test_loading_state_503():
    with launch(
        extra_args=["--idle-timeout", "30"],
        env_extra={"PCM2TEXT_STUB_LOAD_DELAY_MS": "2000"},
    ) as server:
        listening = server.wait_for_line(
            lambda line: line.startswith("pcm2text listening "), timeout=5.0
        )
        assert listening is not None, server.snapshot()
        port = json.loads(listening[len("pcm2text listening ") :])["port"]
        assert not any(
            line.startswith("pcm2text ready ") for line in server.snapshot()
        ), "ready arrived before the delayed load finished"

        saw_503_health = False
        saw_503_inference = False
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if not saw_503_health:
                status, _headers, body = http_call(
                    port, "GET", "/health", headers=auth_headers()
                )
                if status == 503:
                    saw_503_health = True
                    assert body == b'{"status":"loading model"}', body
            if not saw_503_inference:
                status2, _headers2, body2 = post_inference(port, short_wav(0.2))
                if status2 == 503:
                    saw_503_inference = True
                    assert parse_json_body(body2).get("error") == "loading model"
            if saw_503_health and saw_503_inference:
                break
            if any(line.startswith("pcm2text ready ") for line in server.snapshot()):
                break
            time.sleep(0.02)

        ready_port = server.wait_ready(timeout=8.0)
        assert ready_port == port, "ready port %r != listening port %r" % (
            ready_port,
            port,
        )
        assert saw_503_health, "never observed 503 loading model on /health"
        assert saw_503_inference, "never observed 503 loading model on /inference"
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers()
        )
        assert status == 200 and body == b'{"status":"ok"}'
        assert inference_text(post_inference(port, short_wav(0.2))) == "stub[3200|auto]"


def test_load_failure():
    rc, _out, err = run_expecting_exit(
        ["--token", TOKEN, "--model", os.path.join(TMP.name, "missing-model.gguf"), "--port", "0"]
    )
    assert rc != 0, "missing model must fail"
    assert "pcm2text starting" in err
    assert "pcm2text model-loading" in err
    assert "pcm2text ready" not in err
    reason = failed_reason(err)
    assert TOKEN not in err
    assert reason

    rc, _out, err = run_expecting_exit(
        ["--token", TOKEN, "--model", MODEL, "--port", "0"],
        env_extra={"PCM2TEXT_STUB_LOAD_FAIL": "1"},
    )
    assert rc != 0
    assert "pcm2text ready" not in err
    assert "stub load failure requested" in failed_reason(err)

    # Binding a port that is already in use must fail cleanly.
    with launch(extra_args=["--idle-timeout", "30"]) as first:
        port = first.wait_ready()
        rc, _out, err = run_expecting_exit(
            ["--token", TOKEN, "--model", MODEL, "--port", str(port)], timeout=5.0
        )
        assert rc != 0
        assert "listener setup failed" in failed_reason(err)
        assert TOKEN not in err


def test_parent_pid():
    parent = subprocess.Popen(["/bin/sleep", "120"])
    try:
        with launch(
            extra_args=["--idle-timeout", "0", "--parent-pid", str(parent.pid)]
        ) as server:
            server.wait_ready()
            parent.kill()
            parent.wait(timeout=5)
            rc = server.wait_exit(timeout=4.0)
            assert rc == 0, "parent-exit code %r" % rc
            lines = server.snapshot()
            assert "pcm2text parent-exit" in lines, lines
            assert "pcm2text idle-exit" not in lines
            assert TOKEN not in "\n".join(lines)
    finally:
        if parent.poll() is None:
            parent.kill()
            parent.wait(timeout=5)

    dead = subprocess.Popen([shutil.which("true") or "/usr/bin/true"])
    dead.wait(timeout=5)
    rc, _out, err = run_expecting_exit(
        ["--token", TOKEN, "--model", MODEL, "--port", "0", "--parent-pid", str(dead.pid)],
        timeout=5.0,
    )
    assert rc == 0, "dead parent at startup must exit 0, got %r" % rc
    assert "pcm2text parent-exit" in err
    assert "pcm2text ready" not in err
    assert TOKEN not in err


def test_idle_timeout():
    started = time.monotonic()
    with launch(extra_args=["--idle-timeout", "1"]) as server:
        server.wait_ready()
        rc = server.wait_exit(timeout=5.0)
        elapsed = time.monotonic() - started
        assert rc == 0, "idle-exit code %r" % rc
        lines = server.snapshot()
        assert "pcm2text idle-exit" in lines, lines
        assert elapsed < 4.5, "idle exit took %.2fs" % elapsed

    with launch(extra_args=["--idle-timeout", "2"]) as server:
        port = server.wait_ready()
        time.sleep(1.0)
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers()
        )
        assert status == 200
        time.sleep(1.0)
        assert server.proc.poll() is None, "activity did not reset the idle timer"
        rc = server.wait_exit(timeout=4.0)
        assert rc == 0
        assert "pcm2text idle-exit" in server.snapshot()

    # --idle-timeout 0 disables the timer.
    with launch(extra_args=["--idle-timeout", "0"]) as server:
        port = server.wait_ready()
        time.sleep(1.2)
        assert server.proc.poll() is None, "idle timeout 0 must disable idle exit"
        server.proc.send_signal(signal.SIGTERM)
        rc = server.wait_exit(timeout=4.0)
        assert rc == 0
        assert any(
            line.startswith("pcm2text signal-exit ") for line in server.snapshot()
        )


def test_idle_timeout_in_flight_transcription():
    # A transcription that crosses --idle-timeout must finish with a normal
    # response; the server may only idle-exit after the timeout elapses again
    # following request completion.
    delay_ms = 1500
    with launch(
        extra_args=["--idle-timeout", "1"],
        env_extra={"PCM2TEXT_STUB_TRANSCRIBE_DELAY_MS": str(delay_ms)},
    ) as server:
        port = server.wait_ready()
        started = time.monotonic()
        response = post_inference(port, short_wav(0.2), timeout=10.0)
        finished = time.monotonic()
        assert response[0] == 200, response
        assert parse_json_body(response[2])["text"] == "stub[3200|auto]"
        assert finished - started >= 1.4, (
            "request did not cross the idle timeout: %.2fs" % (finished - started)
        )
        assert server.proc.poll() is None, (
            "server exited while the request was in flight"
        )
        assert "pcm2text idle-exit" not in server.snapshot(), server.snapshot()
        rc = server.wait_exit(timeout=4.0)
        exited = time.monotonic()
        assert rc == 0, "idle-exit code %r" % rc
        assert "pcm2text idle-exit" in server.snapshot(), server.snapshot()
        idle_after = exited - finished
        assert 0.6 <= idle_after <= 3.0, (
            "server did not wait an idle timeout after completion: %.2fs"
            % idle_after
        )


def build_long_periodic():
    # 190 cycles of 2 s tone + 1.5 s silence = 665 s (> 10 min).
    cycle = tone_pcm16(2.0) + silence_pcm16(1.5)
    return build_wav(cycle * 190), 665.0


def test_vad_long_audio():
    wav, duration = build_long_periodic()
    assert len(wav) > 20 * 1024 * 1024
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        response = post_inference(port, wav, timeout=90.0)
        text = inference_text(response)
        pieces = re.findall(r"stub\[(\d+)\|auto\]", text)
        assert pieces, "no stub pieces in %r" % text[:200]
        assert " ".join("stub[%s|auto]" % count for count in pieces) == text
        lines = server.snapshot()
        vad_line = find_line(lines, "pcm2text vad ")
        assert vad_line is not None, "missing vad diagnostic: %r" % lines
        vad = json.loads(vad_line[len("pcm2text vad ") :])
        assert vad["chunks"] >= 4, "expected multi-segment split, got %r" % vad
        assert vad["chunks"] == len(pieces) == len(vad["chunk_ms"]), (vad, pieces)
        assert vad["threshold_ms"] == 600000
        assert vad["max_chunk_ms"] == 180000
        assert vad["duration_ms"] == int(duration * 1000), vad["duration_ms"]
        for chunk_ms in vad["chunk_ms"]:
            assert 0 < chunk_ms <= 180000, vad["chunk_ms"]
            assert chunk_ms != 180000, "chunk looks like a hard cut: %r" % vad["chunk_ms"]
        for piece_count, chunk_ms in zip(pieces, vad["chunk_ms"]):
            assert int(piece_count) == int(chunk_ms) * 16, (piece_count, chunk_ms)
        # The first chunk starts at sample 0, so its end offset must fall in a
        # silence gap of the 2 s tone + 1.5 s silence period (56000 samples).
        first_end = int(pieces[0])
        offset = first_end % 56000
        assert 32000 <= offset <= 56000, (
            "first cut does not land in silence: end=%d offset=%d" % (first_end, offset)
        )
        # Trimming removes only edge silence; most of the audio is covered.
        total_samples = sum(int(count) for count in pieces)
        assert 0.9 * duration * 16000 < total_samples < duration * 16000, total_samples
        assert TOKEN not in "\n".join(lines)
        assert_all_log_lines_prefixed(lines)
        assert not any(line.startswith("pcm2text inference-error") for line in lines)

    # Continuous speech with no silence still splits below 180 s.
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        continuous_samples = 650 * 16000
        wav = build_wav(tone_pcm16(650.0))
        text = inference_text(post_inference(port, wav, timeout=90.0))
        pieces = re.findall(r"stub\[(\d+)\|auto\]", text)
        vad_line = find_line(server.snapshot(), "pcm2text vad ")
        assert vad_line is not None
        vad = json.loads(vad_line[len("pcm2text vad ") :])
        assert vad["chunks"] >= 4, vad
        assert vad["chunks"] == len(pieces) == len(vad["chunk_ms"])
        for chunk_ms in vad["chunk_ms"]:
            assert 0 < chunk_ms <= 180000, vad["chunk_ms"]
        assert sum(int(count) for count in pieces) == continuous_samples
        assert sum(vad["chunk_ms"]) * 16 == continuous_samples

    # Long all-silence input yields empty text without invoking the backend.
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        wav = build_wav(silence_pcm16(620.0))
        text = inference_text(post_inference(port, wav, timeout=90.0))
        assert text == "", "expected empty text, got %r" % text
        vad_line = find_line(server.snapshot(), "pcm2text vad ")
        assert vad_line is not None
        vad = json.loads(vad_line[len("pcm2text vad ") :])
        assert vad["chunks"] == 0 and vad["chunk_ms"] == [], vad

    # Below the threshold the whole clip is sent as one chunk (no VAD line).
    with launch(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()
        text = inference_text(
            post_inference(port, build_wav(tone_pcm16(5.0) + silence_pcm16(1.0)))
        )
        assert text == "stub[96000|auto]", text
        assert not any(
            line.startswith("pcm2text vad ") for line in server.snapshot()
        ), "short audio must not be VAD-split"


def test_stalled_connection_lifecycle():
    partial_header = b"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    body = short_wav(0.2)
    partial_body = (
        "POST /inference HTTP/1.1\r\n"
        "Host: 127.0.0.1\r\n"
        "X-D3200-Token: %s\r\n"
        "Content-Type: multipart/form-data; boundary=x\r\n"
        "Content-Length: %d\r\n\r\n" % (TOKEN, len(body))
    ).encode("latin-1") + b"partial-body"
    unauth_partial_body = (
        "POST /inference HTTP/1.1\r\n"
        "Host: 127.0.0.1\r\n"
        "Content-Type: multipart/form-data; boundary=x\r\n"
        "Content-Length: %d\r\n\r\n" % len(body)
    ).encode("latin-1") + b"partial-body"

    def parent_death_while_stalled(payload, label):
        parent = subprocess.Popen(["/bin/sleep", "120"])
        try:
            with launch(
                extra_args=["--idle-timeout", "0", "--parent-pid", str(parent.pid)]
            ) as server:
                port = server.wait_ready()
                sock = socket.create_connection(("127.0.0.1", port), timeout=5)
                try:
                    sock.sendall(payload)
                    time.sleep(0.2)
                    assert server.proc.poll() is None, "%s: server exited early" % label
                    parent.kill()
                    parent.wait(timeout=5)
                    started = time.monotonic()
                    rc = server.wait_exit(timeout=2.0)
                    elapsed = time.monotonic() - started
                    assert rc == 0, "%s: rc=%r" % (label, rc)
                    assert elapsed < 2.0, "%s: exit took %.2fs" % (label, elapsed)
                    lines = server.snapshot()
                    assert "pcm2text parent-exit" in lines, (label, lines)
                    assert not any(
                        line.startswith("pcm2text signal-exit ") for line in lines
                    ), (label, lines)
                finally:
                    sock.close()
        finally:
            if parent.poll() is None:
                parent.kill()
                parent.wait(timeout=5)

    def signal_while_stalled(payload, label):
        with launch(extra_args=["--idle-timeout", "0"]) as server:
            port = server.wait_ready()
            sock = socket.create_connection(("127.0.0.1", port), timeout=5)
            try:
                sock.sendall(payload)
                time.sleep(0.2)
                assert server.proc.poll() is None, "%s: server exited early" % label
                started = time.monotonic()
                server.proc.send_signal(signal.SIGTERM)
                rc = server.wait_exit(timeout=2.0)
                elapsed = time.monotonic() - started
                assert rc == 0, "%s: rc=%r" % (label, rc)
                assert elapsed < 2.0, "%s: exit took %.2fs" % (label, elapsed)
                lines = server.snapshot()
                assert any(
                    line.startswith("pcm2text signal-exit ") for line in lines
                ), (label, lines)
                assert "pcm2text parent-exit" not in lines, (label, lines)
                assert "pcm2text idle-exit" not in lines, (label, lines)
            finally:
                sock.close()

    parent_death_while_stalled(partial_header, "parent half-header")
    parent_death_while_stalled(partial_body, "parent half-body")
    signal_while_stalled(partial_header, "sigterm half-header")
    signal_while_stalled(partial_body, "sigterm half-body")
    signal_while_stalled(unauth_partial_body, "sigterm unauth half-body")


def test_slow_drip_and_idle():
    # A header drip is cut by the request-head total timeout even with the
    # idle timeout disabled, and the server keeps serving afterwards.
    with launch(extra_args=["--idle-timeout", "0"]) as server:
        port = server.wait_ready()
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        started = time.monotonic()
        data = b""
        try:
            sock.sendall(b"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
            deadline = started + 8.0
            while time.monotonic() < deadline:
                readable, _, _ = select.select([sock], [], [], 0.25)
                if readable:
                    piece = sock.recv(65536)
                    if not piece:
                        break
                    data += piece
                    continue
                try:
                    sock.sendall(b"X")
                except OSError:
                    # The peer may have closed after sending the response.
                    pass
        finally:
            sock.close()
        elapsed = time.monotonic() - started
        status, _headers, body = parse_response(data)
        assert status == 408, (status, body)
        assert 0.5 <= elapsed <= 2.5, "header timeout took %.2fs" % elapsed
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers()
        )
        assert status == 200 and body == b'{"status":"ok"}', (status, body)

    # An authenticated partial body drip is cut by the request-body total
    # timeout even with idle timeout disabled; the server remains healthy.
    with launch(extra_args=["--idle-timeout", "0"]) as server:
        port = server.wait_ready()
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        started = time.monotonic()
        data = b""
        try:
            sock.sendall(
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "Content-Length: 100000\r\n\r\n" % TOKEN
                ).encode("latin-1")
            )
            deadline = started + 14.0
            while time.monotonic() < deadline:
                readable, _, _ = select.select([sock], [], [], 0.25)
                if readable:
                    piece = sock.recv(65536)
                    if not piece:
                        break
                    data += piece
                    continue
                try:
                    sock.sendall(b"z")
                except OSError:
                    pass
        finally:
            sock.close()
        elapsed = time.monotonic() - started
        status, _headers, body = parse_response(data)
        assert status == 408, (status, body)
        assert 9.5 <= elapsed <= 13.0, "body timeout took %.2fs" % elapsed
        status, _headers, body = http_call(
            port, "GET", "/health", headers=auth_headers()
        )
        assert status == 200 and body == b'{"status":"ok"}', (status, body)

    def assert_idle_drip(payload, extra_args, label):
        with launch(extra_args=extra_args) as server:
            port = server.wait_ready()
            sock = socket.create_connection(("127.0.0.1", port), timeout=5)
            started = time.monotonic()
            try:
                sock.sendall(payload)
                while (
                    server.proc.poll() is None
                    and time.monotonic() - started < 4.0
                ):
                    try:
                        sock.sendall(b"X")
                    except OSError:
                        break
                    time.sleep(0.2)
                elapsed = time.monotonic() - started
                rc = server.wait_exit(timeout=1.5)
                assert rc == 0, "%s: rc=%r" % (label, rc)
                assert elapsed < 2.0, "%s: exit took %.2fs" % (label, elapsed)
                lines = server.snapshot()
                assert "pcm2text idle-exit" in lines, (label, lines)
            finally:
                sock.close()

    # Slow drips (partial header, then authenticated partial body) must not
    # bypass --idle-timeout.
    assert_idle_drip(b"G", ["--idle-timeout", "1"], "idle header drip")
    auth_partial_body = (
        "POST /inference HTTP/1.1\r\n"
        "Host: 127.0.0.1\r\n"
        "X-D3200-Token: %s\r\n"
        "Content-Type: multipart/form-data; boundary=x\r\n"
        "Content-Length: 100000\r\n\r\n" % TOKEN
    ).encode("latin-1") + b"a"
    assert_idle_drip(auth_partial_body, ["--idle-timeout", "1"], "idle body drip")

    # The original stalled-drip + dead-parent + idle-timeout combination.
    parent = subprocess.Popen(["/bin/sleep", "120"])
    try:
        with launch(
            extra_args=["--idle-timeout", "1", "--parent-pid", str(parent.pid)]
        ) as server:
            port = server.wait_ready()
            sock = socket.create_connection(("127.0.0.1", port), timeout=5)
            started = time.monotonic()
            try:
                sock.sendall(b"G")
                parent.kill()
                parent.wait(timeout=5)
                while (
                    server.proc.poll() is None
                    and time.monotonic() - started < 3.0
                ):
                    try:
                        sock.sendall(b"X")
                    except OSError:
                        break
                    time.sleep(0.2)
                elapsed = time.monotonic() - started
                rc = server.wait_exit(timeout=1.5)
                assert rc == 0, rc
                assert elapsed < 2.0, "parent-exit took %.2fs" % elapsed
                lines = server.snapshot()
                assert "pcm2text parent-exit" in lines, lines
                assert "pcm2text idle-exit" not in lines, lines
            finally:
                sock.close()
    finally:
        if parent.poll() is None:
            parent.kill()
            parent.wait(timeout=5)


def test_model_max_audio_clamp():
    with launch(
        extra_args=["--idle-timeout", "30"],
        env_extra={"PCM2TEXT_STUB_MAX_AUDIO_MS": "30000"},
    ) as server:
        port = server.wait_ready()
        loaded = find_line(server.snapshot(), "pcm2text model-loaded ")
        assert loaded is not None, server.snapshot()
        info = json.loads(loaded[len("pcm2text model-loaded ") :])
        assert info["caps_ok"] is True, info
        assert info["max_audio_ms"] == 30000, info

        # Model limit 30 s -> 90% chunk cap 27 s and split threshold 27 s, so
        # a 45 s clip must be VAD-split rather than sent as one 45 s run.
        wav = build_wav(tone_pcm16(45.0))
        text = inference_text(post_inference(port, wav, timeout=30.0))
        pieces = re.findall(r"stub\[(\d+)\|auto\]", text)
        assert pieces, "no stub pieces in %r" % text[:200]
        assert " ".join("stub[%s|auto]" % count for count in pieces) == text
        vad_line = find_line(server.snapshot(), "pcm2text vad ")
        assert vad_line is not None, "45 s clip was not VAD-split: %r" % server.snapshot()
        vad = json.loads(vad_line[len("pcm2text vad ") :])
        assert vad["threshold_ms"] == 27000, vad
        assert vad["max_chunk_ms"] == 27000, vad
        assert vad["chunks"] == len(pieces) >= 2, (vad, pieces)
        for chunk_ms in vad["chunk_ms"]:
            assert 0 < chunk_ms <= 27000, vad
        assert sum(int(count) for count in pieces) == 45 * 16000

        # A clip below the effective threshold stays a single run.
        before = len(
            [line for line in server.snapshot() if line.startswith("pcm2text vad ")]
        )
        short_text = inference_text(
            post_inference(port, build_wav(tone_pcm16(10.0)), timeout=30.0)
        )
        assert short_text == "stub[160000|auto]", short_text
        after = len(
            [line for line in server.snapshot() if line.startswith("pcm2text vad ")]
        )
        assert after == before, "10 s clip must not be VAD-split below 27 s threshold"


def test_no_leak_and_single_line_markers():
    token = "leakcheck-" + os.urandom(12).hex()
    with launch(extra_args=["--idle-timeout", "30"], token=token) as server:
        port = server.wait_ready()
        text = inference_text(
            post_inference(port, fields={"language": "en"}, token=token)
        )
        assert text == "stub[16000|en]"
        lines = server.snapshot()
        combined = "\n".join(lines)
        assert token not in combined
        assert "stub[" not in combined
        assert "en]" not in combined
        for line in lines:
            assert "\r" not in line and "\n" not in line
            assert line.startswith("pcm2text "), "unprefixed stderr: %r" % line
        status, _headers, body = http_call(port, "GET", "/health", headers=auth_headers(token))
        assert status == 200
        assert token.encode() not in body


def test_partial_result_annotations():
    for partial, notice in (("truncated", "output-truncated"),
                            ("repetition", "output-repetition")):
        with launch(extra_args=["--idle-timeout", "30"],
                    env_extra={"PCM2TEXT_STUB_PARTIAL": partial}) as server:
            port = server.wait_ready()
            status, _headers, body = post_inference(port)
            assert status == 200, (status, body)
            payload = parse_json_body(body)
            assert payload["text"].startswith("stub["), payload
            assert payload.get("truncated") is True, payload
            assert payload.get("notice") == notice, payload
            line = find_line(server.snapshot(), "pcm2text inference ")
            assert line is not None, server.snapshot()
            logged = json.loads(line[len("pcm2text inference "):])
            assert logged.get("truncated") is True, logged
            assert logged.get("notice") == notice, logged


def test_verify_artifact_helper():
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    tool = os.path.join(root, "engine", "tools", "verify_artifact.py")
    assert os.path.isfile(tool), "missing %s" % tool
    fixture = tempfile.mkdtemp(prefix="verify-fixture-", dir=TMP.name)

    def run_tool(*args):
        return subprocess.run(
            [sys.executable, "-I", tool] + list(args),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    for name in ("libtranscribe.a", "libggml-base.a"):
        with open(os.path.join(fixture, name), "wb") as handle:
            handle.write(b"stub archive")
    base_manifest = {
        "version": "0.6.0",
        "shared": False,
        "backend_dl": False,
        "backends": ["metal", "cpu"],
        "metal_embed": True,
        "libraries": ["transcribe", "ggml-base"],
        "system_libs": ["c++", "m"],
        "frameworks": ["Foundation", "Metal"],
        "link_flags": [],
    }
    arm_path = os.path.join(fixture, "arm64.json")
    with open(arm_path, "w", encoding="utf-8") as handle:
        json.dump(base_manifest, handle)
    x86_path = os.path.join(fixture, "x86_64.json")
    x86_manifest = dict(base_manifest)
    x86_manifest.update(
        {"backends": ["cpu"], "metal_embed": False, "frameworks": ["Accelerate"]}
    )
    with open(x86_path, "w", encoding="utf-8") as handle:
        json.dump(x86_manifest, handle)
    bad_x86_path = os.path.join(fixture, "bad-x86_64.json")
    bad_x86_manifest = dict(x86_manifest)
    bad_x86_manifest["backends"] = ["metal", "cpu"]
    with open(bad_x86_path, "w", encoding="utf-8") as handle:
        json.dump(bad_x86_manifest, handle)
    bad_shared_path = os.path.join(fixture, "bad-shared.json")
    bad_shared_manifest = dict(base_manifest)
    bad_shared_manifest["shared"] = True
    with open(bad_shared_path, "w", encoding="utf-8") as handle:
        json.dump(bad_shared_manifest, handle)

    result = run_tool("source-manifest", arm_path, "arm64")
    assert result.returncode == 0, result.stderr
    result = run_tool("source-manifest", x86_path, "x86_64")
    assert result.returncode == 0, result.stderr
    assert run_tool("source-manifest", arm_path, "x86_64").returncode != 0
    assert run_tool("source-manifest", bad_x86_path, "x86_64").returncode != 0
    assert run_tool("source-manifest", bad_shared_path, "arm64").returncode != 0
    result = run_tool("source-link-args", arm_path, "arm64")
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == [
        "-ltranscribe",
        "-lggml-base",
        "-lc++",
        "-lm",
        "-framework",
        "Foundation",
        "-framework",
        "Metal",
    ], result.stdout

    arm_contract = os.path.join(fixture, "arm-contract.json")
    with open(arm_contract, "w", encoding="utf-8") as handle:
        json.dump(
            {
                "version": "0.6.0",
                "header_hash": "bbf5386cbd965136",
                "backends": ["metal", "cpu"],
                "lane": "metal",
            },
            handle,
        )
    x86_contract = os.path.join(fixture, "x86-contract.json")
    with open(x86_contract, "w", encoding="utf-8") as handle:
        json.dump(
            {
                "version": "0.6.0",
                "header_hash": "bbf5386cbd965136",
                "backends": ["cpu"],
                "lane": "cpu",
            },
            handle,
        )
    bad_contract = os.path.join(fixture, "bad-contract.json")
    with open(bad_contract, "w", encoding="utf-8") as handle:
        json.dump(
            {
                "version": "0.6.0",
                "header_hash": "bbf5386cbd965136",
                "backends": ["cpu"],
                "lane": "cpu",
            },
            handle,
        )
    assert run_tool("precompiled-contract", arm_contract, x86_contract).returncode == 0
    assert run_tool("precompiled-contract", bad_contract, x86_contract).returncode != 0


TESTS = [
    test_help,
    test_cli_validation,
    test_token_stdin_startup,
    test_startup_health_and_auth,
    test_inference_and_language,
    test_chunked_and_expect_continue,
    test_auth_rejection_for_inference,
    test_malformed_inputs,
    test_loading_state_503,
    test_load_failure,
    test_parent_pid,
    test_idle_timeout,
    test_idle_timeout_in_flight_transcription,
    test_stalled_connection_lifecycle,
    test_slow_drip_and_idle,
    test_model_max_audio_clamp,
    test_vad_long_audio,
    test_partial_result_annotations,
    test_no_leak_and_single_line_markers,
    test_verify_artifact_helper,
]


def main():
    failures = []
    for test in TESTS:
        started = time.monotonic()
        try:
            test()
        except Exception as exc:  # noqa: BLE001 - report every failure
            failures.append((test.__name__, exc))
            print("FAIL  %s: %s" % (test.__name__, exc))
            sys.stdout.flush()
        else:
            print("PASS  %s (%.2fs)" % (test.__name__, time.monotonic() - started))
    TMP.cleanup()
    if failures:
        print("%d/%d tests failed" % (len(failures), len(TESTS)))
        return 1
    print("All %d engine tests passed" % len(TESTS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
