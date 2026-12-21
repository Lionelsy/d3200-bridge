#!/usr/bin/env python3
"""Independent offline contract tests for pcm2text.

Usage: python3 test_contract.py <path-to-pcm2text-harness-binary>

The harness binary links engine/src with engine/tests/test_backend.cpp, a
weight-free deterministic backend. Every server binds 127.0.0.1:0; no
external network or model weights are used.
"""

import base64
import http.client
import json
import os
import re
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
    sys.stderr.write("usage: test_contract.py <pcm2text-harness-binary>\n")
    sys.exit(2)

TMP = tempfile.TemporaryDirectory(prefix="pcm2text-contract-")
MODEL = os.path.join(TMP.name, "model.placeholder")
with open(MODEL, "wb") as _handle:
    _handle.write(b"placeholder model file\n")

TOKEN = "tok_" + os.urandom(24).hex()
DEFAULT_BOUNDARY = "contract-boundary-7c19e2"
TONE_SAMPLE = struct.pack("<h", int(round(32767 * 0.2)))


def base_env(extra=None, home_dir=None):
    env = {}
    for key, value in os.environ.items():
        if key.startswith("PCM2TEXT_"):
            continue
        env[key] = value
    if home_dir is not None:
        env["HOME"] = home_dir
        env["TMPDIR"] = home_dir
    if extra:
        env.update(extra)
    return env


def run_cli(args, timeout=5.0, env_extra=None, stdin_text=""):
    proc = subprocess.run(
        [BINARY] + list(args),
        input=stdin_text.encode("ascii"),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=base_env(env_extra),
        timeout=timeout,
    )
    return proc.returncode, proc.stdout, proc.stderr


class ServerProc:
    def __init__(self, extra_args=None, env_extra=None, token=TOKEN,
                 model=MODEL, cwd=None, token_stdin=False):
        self.token = token
        if token_stdin:
            args = [
                "--token-stdin",
                "--model", model,
                "--port", "0",
                "--idle-timeout", "0",
            ]
        else:
            args = [
                "--token", token,
                "--model", model,
                "--port", "0",
                "--idle-timeout", "0",
            ]
        if extra_args:
            args.extend(list(extra_args))
        self._stderr_lines = []
        self._stdout_chunks = []
        self._lock = threading.Lock()
        env = base_env(env_extra, cwd)
        self.proc = subprocess.Popen(
            [BINARY] + args,
            stdin=subprocess.PIPE if token_stdin else subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            cwd=cwd,
        )
        if token_stdin:
            try:
                self.proc.stdin.write((token + "\n").encode("ascii"))
                self.proc.stdin.close()
            except OSError:
                pass
        self._stderr_reader = threading.Thread(
            target=self._pump, args=(self.proc.stderr, True), daemon=True
        )
        self._stdout_reader = threading.Thread(
            target=self._pump, args=(self.proc.stdout, False), daemon=True
        )
        self._stderr_reader.start()
        self._stdout_reader.start()

    def _pump(self, stream, is_stderr):
        if stream is None:
            return
        for raw in iter(stream.readline, b""):
            if is_stderr:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                with self._lock:
                    self._stderr_lines.append(line)
            else:
                with self._lock:
                    self._stdout_chunks.append(raw)
        try:
            stream.close()
        except OSError:
            pass

    def snapshot(self):
        with self._lock:
            return list(self._stderr_lines)

    def stdout_bytes(self):
        with self._lock:
            return b"".join(self._stdout_chunks)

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
        assert line is not None, (
            "server did not become ready; rc=%r stderr=%r"
            % (self.proc.poll(), self.snapshot())
        )
        payload = json.loads(line[len("pcm2text ready "):])
        port = payload.get("port")
        assert isinstance(port, int) and 0 < port <= 65535, line
        assert port != 17890, "server must not use the real bridge port"
        return port

    def wait_exit(self, timeout=5.0):
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise AssertionError(
                "process did not exit within %.1fs; stderr=%r"
                % (timeout, self.snapshot())
            )
        self._stderr_reader.join(timeout=2.0)
        self._stdout_reader.join(timeout=2.0)
        return rc

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()
            try:
                self.proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                pass
        self._stderr_reader.join(timeout=2.0)
        self._stdout_reader.join(timeout=2.0)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.kill()
        return False


def auth(token=TOKEN, extra=None):
    headers = {}
    if token is not None:
        headers["X-D3200-Token"] = token
    if extra:
        headers.update(extra)
    return headers


def http_request(port, method, path, headers=None, body=None, timeout=20.0):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        data = response.read()
        header_map = {}
        for key, value in response.getheaders():
            header_map[key.lower()] = value
        return response.status, header_map, data
    finally:
        connection.close()


def raw_exchange(port, payload, timeout=10.0, half_close=True):
    connection = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    try:
        connection.sendall(payload)
        if half_close:
            connection.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            piece = connection.recv(65536)
            if not piece:
                break
            chunks.append(piece)
        return b"".join(chunks)
    finally:
        connection.close()


def parse_http(raw):
    assert b"\r\n\r\n" in raw, "malformed HTTP response: %r" % raw[:300]
    head, body = raw.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    fields = lines[0].split(" ", 2)
    assert len(fields) >= 2 and fields[0].startswith("HTTP/1."), lines[0]
    status = int(fields[1])
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            key, value = line.split(":", 1)
            headers[key.strip().lower()] = value.strip()
    return status, headers, body


def parse_json(body, label="response"):
    try:
        return json.loads(body.decode("utf-8"))
    except Exception as exc:
        raise AssertionError("invalid JSON %s: %r (%s)" % (label, body[:300], exc))


def build_wav(pcm_bytes, sample_rate=16000, channels=1, bits=16,
              audio_format=1, declared_data_size=None, extra_chunks=b"",
              fmt_extra=b""):
    block_align = channels * bits // 8
    byte_rate = sample_rate * block_align
    fmt = struct.pack(
        "<HHIIHH", audio_format, channels, sample_rate, byte_rate,
        block_align, bits
    ) + fmt_extra
    data_size = (
        len(pcm_bytes) if declared_data_size is None else declared_data_size
    )
    body = (
        b"fmt " + struct.pack("<I", len(fmt)) + fmt
        + extra_chunks
        + b"data" + struct.pack("<I", data_size) + pcm_bytes
    )
    return b"RIFF" + struct.pack("<I", 4 + len(body)) + b"WAVE" + body


def tone_pcm(seconds):
    return TONE_SAMPLE * int(round(seconds * 16000))


def silence_pcm(seconds):
    return b"\x00\x00" * int(round(seconds * 16000))


def periodic_pcm(seconds):
    cycle = TONE_SAMPLE * 32000 + b"\x00\x00" * 24000
    total_bytes = int(round(seconds * 16000)) * 2
    repeats = (total_bytes + len(cycle) - 1) // len(cycle)
    return (cycle * repeats)[:total_bytes]


def short_wav(seconds):
    return build_wav(tone_pcm(seconds))


def build_multipart(wav_bytes, fields=None, boundary=DEFAULT_BOUNDARY,
                    include_file=True, filename="clip.wav", part_name="file",
                    file_content_type="audio/wav"):
    out = bytearray()
    if include_file:
        out.extend(("--" + boundary + "\r\n").encode("ascii"))
        out.extend(
            (
                'Content-Disposition: form-data; name="%s"; filename="%s"\r\n'
                % (part_name, filename)
            ).encode("ascii")
        )
        out.extend(("Content-Type: %s\r\n\r\n" % file_content_type).encode("ascii"))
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


def post_inference(port, wav_bytes=None, fields=None, token=TOKEN,
                   path="/inference", timeout=30.0):
    if wav_bytes is None:
        wav_bytes = short_wav(1.0)
    body, content_type = build_multipart(wav_bytes, fields)
    headers = auth(token, {"Content-Type": content_type})
    return http_request(
        port, "POST", path, headers=headers, body=body, timeout=timeout
    )


def inference_text(response):
    status, headers, body = response
    assert status == 200, "expected 200, got %s body=%r" % (status, body[:300])
    assert headers.get("content-type", "").startswith("application/json"), headers
    payload = parse_json(body)
    assert isinstance(payload, dict), payload
    text = payload.get("text")
    assert isinstance(text, str), "missing text field: %r" % (payload,)
    return text


SEGMENT_PATTERN = re.compile(r"seg(\d+)_(\d+)_([A-Za-z0-9_-]+)")


def parse_segments(text):
    matches = list(SEGMENT_PATTERN.finditer(text))
    pieces = [match.group(0) for match in matches]
    assert pieces, "no backend markers in %r" % text[:200]
    assert text == " ".join(pieces), (
        "text is not trimmed single-space joined segments: %r" % text[:300]
    )
    return [
        (int(match.group(1)), int(match.group(2)), match.group(3))
        for match in matches
    ]


def assert_clean_stderr(lines, forbidden=()):
    for line in lines:
        assert line.startswith("pcm2text "), (
            "stderr line lacks pcm2text prefix: %r" % line[:200]
        )
        assert "\r" not in line and "\n" not in line, repr(line[:200])
    joined = "\n".join(lines)
    for item in forbidden:
        assert item not in joined, "leaked %r in stderr" % item


def failed_reason(stderr_text):
    lines = [line for line in stderr_text.splitlines() if line.strip()]
    failed = [line for line in lines if line.startswith("pcm2text failed ")]
    assert failed, "missing failed marker in %r" % stderr_text
    payload = parse_json(failed[-1][len("pcm2text failed "):].encode("utf-8"))
    reason = payload.get("reason")
    assert isinstance(reason, str) and reason, payload
    return reason


def assert_loopback_listener(port):
    lsof = shutil.which("lsof")
    if not lsof and os.path.exists("/usr/sbin/lsof"):
        lsof = "/usr/sbin/lsof"
    if not lsof:
        return
    listing = subprocess.run(
        [lsof, "-nP", "-iTCP:%d" % port, "-sTCP:LISTEN"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        timeout=10,
    ).stdout.decode("utf-8", "replace")
    assert ("127.0.0.1:%d" % port) in listing, listing
    assert ("*:%d" % port) not in listing, listing
    assert ("0.0.0.0:%d" % port) not in listing, listing


# --------------------------------------------------------------------------- #
# Tests
# --------------------------------------------------------------------------- #


def test_cli_help_and_rejections():
    rc, out, err = run_cli(["--help"])
    assert rc == 0, rc
    out_text = out.decode("utf-8", "replace")
    for flag in (
        "--parent-pid", "--host", "--port", "--token", "--model",
        "--language", "--idle-timeout", "--threads",
    ):
        assert flag in out_text, "help missing %s" % flag
    assert "127.0.0.1" in out_text and "/health" in out_text
    assert err == b"", err
    rc, out, err = run_cli(["-h"])
    assert rc == 0 and b"Usage" in out and err == b""

    secret = "CLI_SECRET_SENTINEL_" + os.urandom(8).hex()
    base = ["--token", secret, "--model", MODEL]
    cases = [
        ("no_args", []),
        ("missing_token", ["--model", MODEL]),
        ("missing_model", ["--token", secret]),
        ("empty_token", ["--token", "", "--model", MODEL]),
        ("short_token", ["--token", "a" * 31, "--model", MODEL]),
        ("token_space", ["--token", "two words", "--model", MODEL]),
        ("token_tab", ["--token", "a\tb", "--model", MODEL]),
        ("token_missing_value", ["--model", MODEL, "--token"]),
        ("model_missing_value", ["--token", secret, "--model"]),
        ("model_empty", ["--token", secret, "--model", ""]),
        ("host_zero", base + ["--host", "0.0.0.0"]),
        ("host_localhost", base + ["--host", "localhost"]),
        ("host_ipv6", base + ["--host", "::1"]),
        ("host_other_loopback", base + ["--host", "127.0.0.2"]),
        ("host_lan", base + ["--host", "192.168.1.10"]),
        ("host_empty", base + ["--host", ""]),
        ("host_port_suffix", base + ["--host", "127.0.0.1:8080"]),
        ("host_trailing_space", base + ["--host", "127.0.0.1 "]),
        ("host_missing_value", base + ["--host"]),
        ("port_negative", base + ["--port", "-1"]),
        ("port_too_large", base + ["--port", "65536"]),
        ("port_huge", base + ["--port", "999999"]),
        ("port_text", base + ["--port", "abc"]),
        ("port_fraction", base + ["--port", "0.5"]),
        ("port_empty", base + ["--port", ""]),
        ("port_missing_value", base + ["--port"]),
        ("parent_pid_zero", base + ["--parent-pid", "0"]),
        ("parent_pid_negative", base + ["--parent-pid", "-5"]),
        ("parent_pid_text", base + ["--parent-pid", "abc"]),
        ("parent_pid_fraction", base + ["--parent-pid", "1.5"]),
        ("parent_pid_overflow", base + ["--parent-pid", "2147483648"]),
        ("parent_pid_missing_value", base + ["--parent-pid"]),
        ("idle_negative", base + ["--idle-timeout", "-1"]),
        ("idle_text", base + ["--idle-timeout", "abc"]),
        ("idle_fraction", base + ["--idle-timeout", "1.5"]),
        ("idle_too_large", base + ["--idle-timeout", "86401"]),
        ("idle_missing_value", base + ["--idle-timeout"]),
        ("threads_negative", base + ["--threads", "-1"]),
        ("threads_text", base + ["--threads", "abc"]),
        ("threads_too_large", base + ["--threads", "1025"]),
        ("threads_missing_value", base + ["--threads"]),
        ("language_empty", base + ["--language", ""]),
        ("language_space", base + ["--language", "bad lang"]),
        ("language_symbol", base + ["--language", "zh!"]),
        ("language_too_long", base + ["--language", "x" * 40]),
        ("language_missing_value", base + ["--language"]),
        ("unknown_option", base + ["--no-such-option"]),
        ("positional", base + ["extra"]),
    ]
    for label, args in cases:
        rc, out, err = run_cli(args)
        assert rc != 0, "%s unexpectedly succeeded" % label
        assert out == b"", "%s wrote stdout: %r" % (label, out[:200])
        text = err.decode("utf-8", "replace")
        assert "pcm2text failed " in text, "%s stderr=%r" % (label, text[:200])
        assert "pcm2text starting" not in text, label
        assert "pcm2text ready" not in text, label
        reason = failed_reason(text)
        assert reason
        assert secret not in text, "%s leaked token" % label
        assert "two words" not in text, label
        assert_clean_stderr(text.splitlines(), forbidden=[secret])

    stdin_cases = [
        ("stdin_empty", ["--token-stdin", "--model", MODEL], ""),
        ("stdin_short", ["--token-stdin", "--model", MODEL], "a" * 31 + "\n"),
        ("stdin_space", ["--token-stdin", "--model", MODEL], "a" * 30 + " b\n"),
        ("stdin_too_long", ["--token-stdin", "--model", MODEL], "a" * 4097 + "\n"),
        ("token_both", ["--token", TOKEN, "--token-stdin", "--model", MODEL], TOKEN + "\n"),
        ("token_stdin_inline", ["--token-stdin=" + TOKEN, "--model", MODEL], ""),
    ]
    for label, args, stdin_text in stdin_cases:
        rc, out, err = run_cli(args, stdin_text=stdin_text)
        assert rc != 0, "%s unexpectedly succeeded" % label
        text = err.decode("utf-8", "replace")
        assert "pcm2text failed " in text, (label, text)
        assert "pcm2text starting" not in text, label
        assert "pcm2text ready" not in text, label
        assert failed_reason(text), label


def test_valid_cli_and_loopback_listener():
    parent = subprocess.Popen(["/bin/sleep", "60"])
    try:
        with ServerProc(
            extra_args=[
                "--host", "127.0.0.1",
                "--threads", "1",
                "--language", "en-US",
                "--idle-timeout", "0",
                "--parent-pid", str(parent.pid),
            ],
            token=TOKEN,
        ) as server:
            port = server.wait_ready()
            assert port > 0 and port != 17890
            assert parent.poll() is None
            lines = server.snapshot()
            assert lines[0] == "pcm2text starting", lines
            assert "pcm2text model-loading" in lines, lines
            for line in lines:
                if line.startswith("pcm2text listening "):
                    payload = json.loads(line[len("pcm2text listening "):])
                    assert payload.get("port") == port, line
            assert_clean_stderr(lines, forbidden=[TOKEN])

            status, headers, body = http_request(
                port, "GET", "/health", headers=auth()
            )
            assert status == 200, (status, body)
            assert parse_json(body).get("status") == "ok", body
            assert headers.get("content-type", "").startswith("application/json")
            assert headers.get("connection", "").lower() == "close"

            text = inference_text(post_inference(port, short_wav(1.0)))
            segs = parse_segments(text)
            assert segs == [(1, 16000, "en-US")], segs

            assert_loopback_listener(port)
            assert server.stdout_bytes() == b""
            assert server.proc.poll() is None

        with ServerProc(token=TOKEN, token_stdin=True) as stdin_server:
            stdin_port = stdin_server.wait_ready()
            status, _headers, body = http_request(
                stdin_port, "GET", "/health", headers=auth()
            )
            assert status == 200, (status, body)
            assert parse_segments(inference_text(
                post_inference(stdin_port, short_wav(0.5))
            )) == [(1, 8000, "auto")]
            assert_clean_stderr(
                stdin_server.snapshot(), forbidden=[TOKEN]
            )
            assert stdin_server.stdout_bytes() == b""
    finally:
        if parent.poll() is None:
            parent.kill()
        try:
            parent.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass


def test_model_load_failures():
    secret = "LOAD_SECRET_SENTINEL_" + os.urandom(8).hex()
    cases = [
        (
            "missing_file",
            ["--token", secret, "--model", os.path.join(TMP.name, "missing.gguf")],
            None,
        ),
        ("directory", ["--token", secret, "--model", TMP.name], None),
        (
            "backend_fail",
            ["--token", secret, "--model", MODEL],
            {"PCM2TEXT_TEST_LOAD_FAIL": "1"},
        ),
    ]
    for label, args, env_extra in cases:
        rc, out, err = run_cli(
            args + ["--port", "0", "--idle-timeout", "0"],
            timeout=8.0,
            env_extra=env_extra,
        )
        assert rc != 0, label
        assert out == b"", (label, out[:200])
        text = err.decode("utf-8", "replace")
        assert "pcm2text starting" in text, (label, text)
        assert "pcm2text model-loading" in text, (label, text)
        assert "pcm2text ready" not in text, (label, text)
        assert failed_reason(text)
        assert secret not in text, label
        assert_clean_stderr(text.splitlines(), forbidden=[secret])


def test_health_and_auth():
    secret = TOKEN
    wrong_sentinel = "WRONG_TOKEN_SENTINEL_" + os.urandom(8).hex()
    with ServerProc(token=secret) as server:
        port = server.wait_ready()
        status, _headers, body = http_request(
            port, "GET", "/health", headers=auth(secret)
        )
        assert status == 200, (status, body)
        assert parse_json(body).get("status") == "ok", body
        assert secret.encode() not in body

        variants = [
            ("missing", None),
            ("empty", ""),
            ("wrong", "wrong"),
            ("prefix", secret[:-1]),
            ("suffix", secret + "x"),
            ("prefixed", "x" + secret),
            ("changed_case", secret.swapcase()),
            ("wrong_sentinel", wrong_sentinel),
        ]
        for label, token_value in variants:
            headers = auth(token_value) if token_value is not None else {}
            status, _headers, body = http_request(
                port, "GET", "/health", headers=headers
            )
            assert status == 401, (label, status, body)
            payload = parse_json(body)
            assert isinstance(payload.get("error"), str), (label, payload)
            assert wrong_sentinel.encode() not in body, label
            assert secret.encode() not in body, label

        status, _headers, _body = http_request(
            port, "GET", "/health",
            headers={"Authorization": "Bearer " + secret},
        )
        assert status == 401, status
        status, _headers, _body = http_request(
            port, "GET", "/health?token=" + secret
        )
        assert status == 401, status

        status, _headers, body = http_request(
            port, "GET", "/unknown", headers=auth(secret)
        )
        assert status == 404, (status, body)
        status, _headers, _body = http_request(port, "GET", "/unknown")
        assert status == 401, status
        status, _headers, _body = http_request(
            port, "GET", "/unknown", headers=auth(wrong_sentinel)
        )
        assert status == 401, status

        status, _headers, _body = http_request(
            port, "POST", "/health",
            headers=auth(secret, {"Content-Length": "0"}), body=b"",
        )
        assert status == 405, status
        status, _headers, _body = http_request(
            port, "GET", "/inference", headers=auth(secret)
        )
        assert status == 405, status

        # Unauthorized inference with a malformed body must fail auth first.
        status, _headers, _body = http_request(
            port, "POST", "/inference",
            headers=auth(wrong_sentinel, {"Content-Type": "text/plain"}),
            body=b"garbage",
        )
        assert status == 401, status

        # Duplicate token header is rejected without reaching the handler.
        duplicate = (
            "GET /health HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "X-D3200-Token: %s\r\n"
            "\r\n" % (secret, secret)
        ).encode("latin-1")
        status, _headers, _body = parse_http(raw_exchange(port, duplicate))
        assert 400 <= status < 500, status

        # Auth is checked before the request body is read: a huge declared
        # body without bytes still yields an immediate 401.
        head = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "Content-Type: multipart/form-data; boundary=x\r\n"
            "Content-Length: 2000000\r\n\r\n" % wrong_sentinel
        ).encode("latin-1")
        started = time.monotonic()
        status, headers, _body = parse_http(
            raw_exchange(port, head, timeout=3.0, half_close=False)
        )
        elapsed = time.monotonic() - started
        assert status == 401, status
        assert headers.get("connection") == "close", headers
        # The write side stayed open and no body byte was sent: a fast 401
        # proves the server answered without waiting for/reading the declared
        # 2 MB request body.
        assert elapsed < 0.5, "401 waited for request body (%.2fs)" % elapsed

        text = inference_text(post_inference(port, short_wav(0.5)))
        segs = parse_segments(text)
        assert segs == [(1, 8000, "auto")], segs

        lines = server.snapshot()
        assert any(line.startswith("pcm2text inference ") for line in lines)
        for line in lines:
            if line.startswith("pcm2text inference "):
                payload = json.loads(line[len("pcm2text inference "):])
                assert isinstance(payload.get("ms"), int) and payload["ms"] >= 0
        assert_clean_stderr(lines, forbidden=[secret, wrong_sentinel, "seg1_"])
        assert server.stdout_bytes() == b""
        assert server.proc.poll() is None
        assert_loopback_listener(port)


def test_loading_state_503():
    with ServerProc(
        extra_args=["--idle-timeout", "30"],
        env_extra={"PCM2TEXT_TEST_LOAD_DELAY_MS": "2500"},
    ) as server:
        listening = server.wait_for_line(
            lambda line: line.startswith("pcm2text listening "), timeout=5.0
        )
        assert listening is not None, server.snapshot()
        port = json.loads(listening[len("pcm2text listening "):])["port"]
        assert 0 < port <= 65535 and port != 17890
        assert server.wait_for_line(
            lambda line: line == "pcm2text model-loading", timeout=2.0
        ) is not None, server.snapshot()
        assert not any(
            line.startswith("pcm2text ready ") for line in server.snapshot()
        )

        status, _headers, _body = http_request(port, "GET", "/health")
        assert status == 401, status
        status, _headers, _body = http_request(
            port, "GET", "/health", headers=auth("wrong")
        )
        assert status == 401, status

        status, _headers, body = http_request(
            port, "GET", "/health", headers=auth()
        )
        assert status == 503, (status, body)
        assert parse_json(body).get("status") == "loading model", body

        status, _headers, _body = post_inference(
            port, short_wav(0.2), token=None
        )
        assert status == 401, status
        status, _headers, body = post_inference(port, short_wav(0.3))
        assert status == 503, (status, body)
        assert not any(
            line.startswith("pcm2text ready ") for line in server.snapshot()
        )

        ready_port = server.wait_ready(timeout=10.0)
        assert ready_port == port, (ready_port, port)
        status, _headers, body = http_request(
            port, "GET", "/health", headers=auth()
        )
        assert status == 200 and parse_json(body).get("status") == "ok", body
        text = inference_text(post_inference(port, short_wav(0.5)))
        segs = parse_segments(text)
        assert segs == [(1, 8000, "auto")], segs
        lines = server.snapshot()
        assert lines[0] == "pcm2text starting", lines
        loading_index = lines.index("pcm2text model-loading")
        ready_index = next(
            i for i, line in enumerate(lines)
            if line.startswith("pcm2text ready ")
        )
        assert loading_index < ready_index, lines
        assert_clean_stderr(lines, forbidden=[TOKEN, "seg1_"])
        assert server.stdout_bytes() == b""


def test_inference_multipart_and_language():
    with ServerProc(extra_args=["--language", "zh"]) as server:
        port = server.wait_ready()
        text = inference_text(
            post_inference(
                port, short_wav(1.0), fields={"response_format": "json"}
            )
        )
        assert parse_segments(text) == [(1, 16000, "zh")], text
        text = inference_text(
            post_inference(port, short_wav(2.5), fields={"language": "en"})
        )
        assert parse_segments(text) == [(2, 40000, "en")], text
        text = inference_text(
            post_inference(
                port, short_wav(0.5),
                fields={"language": "auto", "response_format": "json"},
            )
        )
        assert parse_segments(text) == [(3, 8000, "auto")], text

        status, _headers, _body = post_inference(
            port, short_wav(0.5), fields={"response_format": "text"}
        )
        assert 400 <= status < 500, status
        status, _headers, _body = post_inference(
            port, short_wav(0.5), fields={"language": "bad lang!"}
        )
        assert 400 <= status < 500, status

        extra = b"JUNK" + struct.pack("<I", 3) + b"abc\x00"
        wav = build_wav(
            tone_pcm(1.0), fmt_extra=b"\x00\x00", extra_chunks=extra
        )
        text = inference_text(post_inference(port, wav))
        segs = parse_segments(text)
        assert len(segs) == 1 and segs[0][1] == 16000 and segs[0][2] == "zh", segs

        text = inference_text(
            post_inference(port, short_wav(0.5), fields={"language": "  "})
        )
        assert parse_segments(text)[0][2] == "zh", text

        lines = server.snapshot()
        inference_lines = [
            line for line in lines if line.startswith("pcm2text inference ")
        ]
        assert inference_lines, lines
        for line in inference_lines:
            payload = json.loads(line[len("pcm2text inference "):])
            assert isinstance(payload.get("ms"), int) and payload["ms"] >= 0
        assert_clean_stderr(lines, forbidden=[TOKEN, "seg1_", "seg2_"])
        assert server.stdout_bytes() == b""


def test_malformed_multipart_wav_and_http_4xx():
    with ServerProc(token=TOKEN) as server:
        port = server.wait_ready()

        fmt = struct.pack("<HHIIHH", 1, 1, 16000, 32000, 2, 16)
        fmt_only = (
            b"RIFF" + struct.pack("<I", 4 + 8 + len(fmt)) + b"WAVE"
            + b"fmt " + struct.pack("<I", len(fmt)) + fmt
        )
        data_only = (
            b"RIFF" + struct.pack("<I", 4 + 12 + 2) + b"WAVE"
            + b"data" + struct.pack("<I", 2) + b"\x00\x00"
        )
        bad_wavs = [
            ("not_riff", b"not a wav file at all"),
            ("short_header", b"RIFF" + struct.pack("<I", 10) + b"WAV"),
            ("wrong_form", b"RIFF" + struct.pack("<I", 8) + b"AVI "),
            ("missing_fmt", data_only),
            ("missing_data", fmt_only),
            ("sample_rate_44100", build_wav(tone_pcm(0.2), sample_rate=44100)),
            ("sample_rate_8000", build_wav(tone_pcm(0.2), sample_rate=8000)),
            ("sample_rate_48000", build_wav(tone_pcm(0.2), sample_rate=48000)),
            ("stereo", build_wav(tone_pcm(0.2), channels=2)),
            ("bits_8", build_wav(tone_pcm(0.2), bits=8)),
            ("bits_24", build_wav(tone_pcm(0.2), bits=24)),
            ("float_format", build_wav(tone_pcm(0.2), audio_format=3)),
            ("empty_data", build_wav(b"")),
            ("odd_data_size", build_wav(b"abc")),
            (
                "declared_too_large",
                build_wav(tone_pcm(0.2), declared_data_size=10 ** 6),
            ),
        ]
        for label, wav in bad_wavs:
            status, _headers, body = post_inference(port, wav)
            assert 400 <= status < 500, (label, status, body[:200])
            assert isinstance(parse_json(body).get("error"), str), label

        wav_ok = short_wav(0.2)
        multipart_cases = [
            (
                "wrong_content_type",
                auth(TOKEN, {"Content-Type": "application/json"}),
                b'{"file":"none"}',
            ),
            (
                "no_boundary",
                auth(TOKEN, {"Content-Type": "multipart/form-data"}),
                b"--x--\r\n",
            ),
            (
                "missing_file_field",
                auth(TOKEN, {
                    "Content-Type": build_multipart(
                        wav_ok, {"language": "en"}, include_file=False
                    )[1]
                }),
                build_multipart(
                    wav_ok, {"language": "en"}, include_file=False
                )[0],
            ),
            (
                "wrong_part_name",
                auth(TOKEN, {
                    "Content-Type": build_multipart(
                        wav_ok, part_name="audio"
                    )[1]
                }),
                build_multipart(wav_ok, part_name="audio")[0],
            ),
            (
                "empty_file_part",
                auth(TOKEN, {"Content-Type": build_multipart(b"")[1]}),
                build_multipart(b"")[0],
            ),
            (
                "missing_closing_boundary",
                auth(TOKEN, {
                    "Content-Type": "multipart/form-data; boundary="
                    + DEFAULT_BOUNDARY
                }),
                ("--" + DEFAULT_BOUNDARY + "\r\n"
                 'Content-Disposition: form-data; name="file"\r\n\r\n').encode(
                    "ascii"
                ) + wav_ok,
            ),
            (
                "boundary_mismatch",
                auth(TOKEN, {
                    "Content-Type": "multipart/form-data; boundary=other"
                }),
                build_multipart(wav_ok)[0],
            ),
            (
                "truncated_part_headers",
                auth(TOKEN, {
                    "Content-Type": "multipart/form-data; boundary="
                    + DEFAULT_BOUNDARY
                }),
                ("--" + DEFAULT_BOUNDARY + "\r\n"
                 'Content-Disposition: form-data; name="file"').encode("ascii"),
            ),
            (
                "empty_body_with_multipart_type",
                auth(TOKEN, {
                    "Content-Type": "multipart/form-data; boundary="
                    + DEFAULT_BOUNDARY
                }),
                b"",
            ),
            ("no_content_type", auth(TOKEN), b"some bytes"),
        ]
        for label, headers, body in multipart_cases:
            status, _headers, response = http_request(
                port, "POST", "/inference", headers=headers, body=body
            )
            assert 400 <= status < 500, (label, status, response[:200])
            assert isinstance(parse_json(response).get("error"), str), label

        # Raw protocol edge cases.
        raw_cases = [
            (
                "bad_request_line",
                b"NOT-HTTP\r\n\r\n",
                400,
            ),
            (
                "post_without_framing_headers",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "\r\n" % TOKEN
                ).encode("latin-1"),
                400,
            ),
            (
                "duplicate_content_length",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Length: 1\r\n"
                    "Content-Length: 1\r\n\r\nA" % TOKEN
                ).encode("latin-1"),
                400,
            ),
            (
                "content_length_and_encoding",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Length: 1\r\n"
                    "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n" % TOKEN
                ).encode("latin-1"),
                400,
            ),
            (
                "oversized_content_length",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "Content-Length: 300000000\r\n\r\n" % TOKEN
                ).encode("latin-1"),
                413,
            ),
            (
                "oversized_headers",
                (
                    "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: "
                    + "a" * 40000 + "\r\n\r\n"
                ).encode("latin-1"),
                431,
            ),
            (
                "bad_chunk_size",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "Transfer-Encoding: chunked\r\n\r\nzz\r\n" % TOKEN
                ).encode("latin-1"),
                400,
            ),
            (
                "truncated_chunked_body",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "Transfer-Encoding: chunked\r\n\r\n16\r\nabc" % TOKEN
                ).encode("latin-1"),
                400,
            ),
            (
                "truncated_content_length_body",
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: %s\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "Content-Length: 100\r\n\r\nabcde" % TOKEN
                ).encode("latin-1"),
                400,
            ),
        ]
        for label, payload, expected in raw_cases:
            raw = raw_exchange(port, payload)
            status, _headers, body = parse_http(raw)
            assert status == expected, (label, status, body[:200])

        # Client closes without sending anything.
        empty = socket.create_connection(("127.0.0.1", port), timeout=5)
        empty.close()

        # Client resets the connection right after sending a valid request.
        reset_body, reset_type = build_multipart(short_wav(0.2))
        reset_payload = (
            "POST /inference HTTP/1.1\r\n"
            "Host: 127.0.0.1\r\n"
            "X-D3200-Token: %s\r\n"
            "Content-Type: %s\r\n"
            "Content-Length: %d\r\n\r\n"
            % (TOKEN, reset_type, len(reset_body))
        ).encode("latin-1") + reset_body
        reset_sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        try:
            reset_sock.sendall(reset_payload)
            reset_sock.setsockopt(
                socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
            )
        finally:
            reset_sock.close()
        time.sleep(0.1)

        status, _headers, body = http_request(
            port, "GET", "/health", headers=auth()
        )
        assert status == 200 and parse_json(body).get("status") == "ok", body
        text = inference_text(post_inference(port, short_wav(0.5)))
        segs = parse_segments(text)
        assert len(segs) == 1 and segs[0][1] == 8000, segs
        assert server.proc.poll() is None
        lines = server.snapshot()
        assert_clean_stderr(lines, forbidden=[TOKEN, "seg1_"])
        assert server.stdout_bytes() == b""


def test_partial_results_are_returned_and_annotated():
    for partial, notice in (("truncated", "output-truncated"),
                            ("repetition", "output-repetition")):
        with ServerProc(
            env_extra={
                "PCM2TEXT_TEST_TRANSCRIBE_PARTIAL": partial,
                "PCM2TEXT_TEST_TRANSCRIPT_TEXT": "partial prefix",
            }
        ) as server:
            port = server.wait_ready()
            status, _headers, body = post_inference(port, short_wav(0.5))
            assert status == 200, (status, body)
            payload = parse_json(body)
            assert payload.get("text") == "partial prefix", payload
            assert payload.get("truncated") is True, payload
            assert payload.get("notice") == notice, payload
            lines = server.snapshot()
            inf = [line for line in lines if line.startswith("pcm2text inference ")]
            assert inf, lines
            logged = parse_json(inf[-1][len("pcm2text inference "):].encode())
            assert logged.get("truncated") is True, logged
            assert logged.get("notice") == notice, logged
            assert_clean_stderr(lines, forbidden=[TOKEN, "partial prefix"])
            assert server.stdout_bytes() == b""


def test_queue_starvation_and_large_response():
    with ServerProc() as server:
        port = server.wait_ready()
        slow_sockets = []
        try:
            for _ in range(12):
                slow_sockets.append(
                    socket.create_connection(("127.0.0.1", port), timeout=5)
                )
            # An unauthenticated request with a declared body that never
            # arrives must get 401 immediately and not block other clients.
            raw = socket.create_connection(("127.0.0.1", port), timeout=5)
            slow_sockets.append(raw)
            raw.sendall(
                (
                    "POST /inference HTTP/1.1\r\n"
                    "Host: 127.0.0.1\r\n"
                    "X-D3200-Token: wrong\r\n"
                    "Content-Type: multipart/form-data; boundary=x\r\n"
                    "Content-Length: 2000000\r\n\r\n"
                ).encode("latin-1")
            )
            started = time.monotonic()
            status, headers_401, _body = parse_http(raw.recv(65536))
            elapsed_401 = time.monotonic() - started
            assert status == 401, status
            assert headers_401.get("connection") == "close", headers_401
            # Zero request-body bytes were sent and the socket was never
            # half-closed: responding in well under the 1 s drain deadline
            # proves the server did not read/wait for the declared 2 MB body.
            assert elapsed_401 < 0.5, "401 blocked %.2fs" % elapsed_401
            raw.settimeout(1.0)
            assert raw.recv(1) == b"", "server kept the unauthorized connection open"

            started = time.monotonic()
            status, _headers, body = http_request(
                port, "GET", "/health", headers=auth(), timeout=3.0
            )
            elapsed_health = time.monotonic() - started
            assert status == 200 and parse_json(body).get("status") == "ok", (status, body)
            assert elapsed_health < 1.5, "legitimate request starved %.2fs" % elapsed_health
        finally:
            for sock in slow_sockets:
                try:
                    sock.close()
                except OSError:
                    pass

    # A large response to a client that never reads must not block idle exit
    # or SIGTERM handling.
    huge = "a" * 600000
    with ServerProc(
        extra_args=["--idle-timeout", "1"],
        env_extra={"PCM2TEXT_TEST_TRANSCRIPT_TEXT": huge},
    ) as server:
        port = server.wait_ready()
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        try:
            body, content_type = build_multipart(short_wav(0.5))
            head = (
                "POST /inference HTTP/1.1\r\n"
                "Host: 127.0.0.1\r\n"
                "X-D3200-Token: %s\r\n"
                "Content-Type: %s\r\n"
                "Content-Length: %d\r\n\r\n"
                % (TOKEN, content_type, len(body))
            ).encode("latin-1")
            sock.sendall(head + body)
            time.sleep(0.3)
            started = time.monotonic()
            rc = server.wait_exit(timeout=4.0)
            elapsed = time.monotonic() - started
            assert rc == 0, rc
            assert elapsed < 3.5, "large unread response delayed idle exit %.2fs" % elapsed
            assert "pcm2text idle-exit" in server.snapshot(), server.snapshot()
        finally:
            sock.close()

    with ServerProc(
        env_extra={"PCM2TEXT_TEST_TRANSCRIPT_TEXT": huge},
    ) as server:
        port = server.wait_ready()
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        try:
            body, content_type = build_multipart(short_wav(0.5))
            head = (
                "POST /inference HTTP/1.1\r\n"
                "Host: 127.0.0.1\r\n"
                "X-D3200-Token: %s\r\n"
                "Content-Type: %s\r\n"
                "Content-Length: %d\r\n\r\n"
                % (TOKEN, content_type, len(body))
            ).encode("latin-1")
            sock.sendall(head + body)
            time.sleep(0.3)
            started = time.monotonic()
            server.proc.send_signal(signal.SIGTERM)
            rc = server.wait_exit(timeout=3.0)
            elapsed = time.monotonic() - started
            assert rc == 0, rc
            assert elapsed < 2.0, "SIGTERM blocked %.2fs" % elapsed
        finally:
            sock.close()


def test_backend_failure_returns_500_and_survives():
    with ServerProc(
        env_extra={"PCM2TEXT_TEST_TRANSCRIBE_FAIL": "1"}
    ) as server:
        port = server.wait_ready()
        status, _headers, body = post_inference(port, short_wav(0.5))
        assert status == 500, (status, body)
        assert isinstance(parse_json(body).get("error"), str), body
        status, _headers, body = http_request(
            port, "GET", "/health", headers=auth()
        )
        assert status == 200 and parse_json(body).get("status") == "ok", body
        status, _headers, _body = post_inference(port, short_wav(0.5))
        assert status == 500, status
        assert server.proc.poll() is None
        lines = server.snapshot()
        assert_clean_stderr(lines, forbidden=[TOKEN, "seg1_"])
        assert server.stdout_bytes() == b""


def test_parent_pid_exits_when_parent_dies():
    parent = subprocess.Popen(["/bin/sleep", "60"])
    try:
        with ServerProc(
            extra_args=[
                "--idle-timeout", "0",
                "--parent-pid", str(parent.pid),
            ]
        ) as server:
            port = server.wait_ready()
            status, _headers, _body = http_request(
                port, "GET", "/health", headers=auth()
            )
            assert status == 200, status
            time.sleep(0.3)
            assert server.proc.poll() is None, "helper exited while parent lived"
            parent.kill()
            parent.wait(timeout=5)
            started = time.monotonic()
            rc = server.wait_exit(timeout=4.0)
            elapsed = time.monotonic() - started
            assert rc == 0, rc
            assert elapsed < 4.0, elapsed
            lines = server.snapshot()
            assert "pcm2text parent-exit" in lines, lines
            assert "pcm2text idle-exit" not in lines, lines
            assert not any(
                line.startswith("pcm2text failed ") for line in lines
            ), lines
            assert_clean_stderr(lines, forbidden=[TOKEN])
            assert server.stdout_bytes() == b""
    finally:
        if parent.poll() is None:
            parent.kill()
        try:
            parent.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass

    dead = subprocess.Popen([shutil.which("true") or "/usr/bin/true"])
    dead.wait(timeout=5)
    started = time.monotonic()
    rc, out, err = run_cli(
        [
            "--token", TOKEN,
            "--model", MODEL,
            "--port", "0",
            "--idle-timeout", "0",
            "--parent-pid", str(dead.pid),
        ],
        timeout=4.0,
    )
    elapsed = time.monotonic() - started
    assert rc == 0, rc
    assert elapsed < 4.0, elapsed
    text = err.decode("utf-8", "replace")
    assert out == b"", out[:200]
    assert "pcm2text ready" not in text, text
    assert "pcm2text failed" not in text, text
    assert "pcm2text parent-exit" in text, text
    assert TOKEN not in text
    assert_clean_stderr(text.splitlines(), forbidden=[TOKEN])


def test_idle_timeout_exit_and_reset_and_disable():
    started = time.monotonic()
    with ServerProc(extra_args=["--idle-timeout", "1"]) as server:
        server.wait_ready()
        rc = server.wait_exit(timeout=5.0)
        elapsed = time.monotonic() - started
        assert rc == 0, rc
        assert elapsed < 5.0, elapsed
        assert elapsed >= 0.7, "idle timeout exited too early: %.2fs" % elapsed
        lines = server.snapshot()
        assert "pcm2text idle-exit" in lines, lines
        assert not any(line.startswith("pcm2text failed ") for line in lines)
        assert_clean_stderr(lines, forbidden=[TOKEN])
        assert server.stdout_bytes() == b""

    with ServerProc(extra_args=["--idle-timeout", "2"]) as server:
        port = server.wait_ready()
        time.sleep(0.7)
        status, _headers, _body = http_request(
            port, "GET", "/health", headers=auth()
        )
        assert status == 200, status
        time.sleep(1.0)
        assert server.proc.poll() is None, "activity did not reset idle timer"
        rc = server.wait_exit(timeout=5.0)
        assert rc == 0, rc
        assert "pcm2text idle-exit" in server.snapshot(), server.snapshot()

    with ServerProc(extra_args=["--idle-timeout", "0"]) as server:
        port = server.wait_ready()
        time.sleep(1.2)
        assert server.proc.poll() is None, "idle timeout 0 must disable exit"
        server.proc.send_signal(signal.SIGTERM)
        rc = server.wait_exit(timeout=4.0)
        assert rc == 0, rc
        lines = server.snapshot()
        assert any(
            line.startswith("pcm2text signal-exit ") for line in lines
        ), lines
        assert_clean_stderr(lines, forbidden=[TOKEN])


def test_vad_long_audio_end_to_end():
    with ServerProc(extra_args=["--idle-timeout", "60"]) as server:
        port = server.wait_ready()

        text = inference_text(
            post_inference(
                port, build_wav(periodic_pcm(5)), fields={"language": "en"}
            )
        )
        assert parse_segments(text) == [(1, 80000, "en")], text

        ten_minutes = build_wav(tone_pcm(600))
        text = inference_text(
            post_inference(port, ten_minutes, timeout=60.0)
        )
        del ten_minutes
        assert parse_segments(text) == [(2, 9600000, "auto")], text

        long_wav = build_wav(periodic_pcm(665))
        text = inference_text(
            post_inference(
                port, long_wav, fields={"language": "en"}, timeout=60.0
            )
        )
        del long_wav
        segs = parse_segments(text)
        assert len(segs) >= 2, "expected multiple VAD segments, got %r" % (segs,)
        assert all(lang == "en" for _idx, _samples, lang in segs), segs
        n_chunks = len(segs)
        assert [idx for idx, _s, _l in segs] == list(range(3, 3 + n_chunks)), segs
        total_samples = 665 * 16000
        for _idx, samples, _lang in segs:
            assert 0 < samples <= total_samples, segs
        first_end = segs[0][1]
        phase = first_end % 56000
        assert 32000 <= phase < 56000, (
            "first cut does not land in silence: phase=%d segs=%r"
            % (phase, segs)
        )
        covered = sum(samples for _idx, samples, _lang in segs)
        assert covered < total_samples, (covered, total_samples)
        assert covered > total_samples // 2, (covered, total_samples)

        silent_wav = build_wav(b"\x00\x00" * (620 * 16000))
        text = inference_text(post_inference(port, silent_wav, timeout=60.0))
        del silent_wav
        assert text == "", "expected empty text for silence, got %r" % text[:100]

        follow_up = inference_text(
            post_inference(port, short_wav(1.0), fields={"language": "en"})
        )
        assert parse_segments(follow_up) == [(3 + n_chunks, 16000, "en")], follow_up

        lines = server.snapshot()
        assert any(line.startswith("pcm2text inference ") for line in lines)
        assert not any(line.startswith("pcm2text failed ") for line in lines)
        assert_clean_stderr(lines, forbidden=[TOKEN, "seg1_", "seg2_", "seg3_"])
        assert server.proc.poll() is None
        assert server.stdout_bytes() == b""


def test_no_leak_of_token_audio_and_transcript():
    nonce = os.urandom(12).hex()
    token = "TOKEN_SENTINEL_" + nonce
    transcript = "TRANSCRIPT_SENTINEL_" + nonce + "_END"
    audio_marker = ("AUDIO_SENTINEL_" + nonce).encode("ascii")
    if len(audio_marker) % 2:
        audio_marker += b"_"
    workdir = tempfile.mkdtemp(prefix="pcm2text-isolated-", dir=TMP.name)
    pcm = audio_marker + b"\x00\x00" * 8000
    wav = build_wav(pcm)
    with ServerProc(
        token=token,
        env_extra={"PCM2TEXT_TEST_TRANSCRIPT_TEXT": transcript},
        cwd=workdir,
    ) as server:
        port = server.wait_ready()
        body, content_type = build_multipart(wav)
        status, _headers, response = http_request(
            port, "POST", "/inference",
            headers=auth(token, {"Content-Type": content_type}),
            body=body,
        )
        assert status == 200, (status, response[:200])
        assert parse_json(response).get("text") == transcript
        wrong = "WRONG_SENTINEL_" + nonce
        status, _headers, _body = post_inference(
            port, short_wav(0.2), token=wrong
        )
        assert status == 401, status
        status, _headers, _body = http_request(
            port, "GET", "/health", headers=auth(token)
        )
        assert status == 200, status
        lines = server.snapshot()
        stderr_text = "\n".join(lines)
        forbidden = [
            token,
            transcript,
            audio_marker.decode("ascii"),
            wrong,
            audio_marker.hex(),
            base64.b64encode(audio_marker).decode("ascii"),
            base64.b64encode(transcript.encode("utf-8")).decode("ascii"),
        ]
        for item in forbidden:
            assert item not in stderr_text, "leaked %r on stderr" % item
        assert_clean_stderr(lines)
        assert server.stdout_bytes() == b""
        assert server.proc.poll() is None
    leftovers = []
    for root, dirs, files in os.walk(workdir):
        for name in dirs + files:
            leftovers.append(os.path.join(root, name))
    assert leftovers == [], "helper created files: %r" % leftovers

    decorated = (
        '  pad "quote" back\\slash\nsecond-line\ttab caf\u00e9 tail  '
    )
    expected = decorated.strip(" \t\r\n")
    escaped_token = "ESCAPE_TOKEN_" + nonce
    with ServerProc(
        token=escaped_token,
        env_extra={"PCM2TEXT_TEST_TRANSCRIPT_TEXT": decorated},
    ) as server:
        port = server.wait_ready()
        status, _headers, response = post_inference(
            port, short_wav(0.5), token=escaped_token
        )
        assert status == 200, (status, response[:200])
        assert parse_json(response).get("text") == expected
        assert b'\\"' in response and b"\\n" in response and b"\\\\" in response
        assert b"\n" not in response and b"\r" not in response
        lines = server.snapshot()
        stderr_text = "\n".join(lines)
        for item in (
            escaped_token,
            "pad",
            "quote",
            "backslash",
            "second-line",
            "caf",
        ):
            assert item not in stderr_text, "leaked %r on stderr" % item
        assert_clean_stderr(lines)
        assert server.stdout_bytes() == b""


def test_concurrent_and_duplicate_requests():
    with ServerProc(extra_args=["--idle-timeout", "30"]) as server:
        port = server.wait_ready()

        status_a, _headers, body_a = post_inference(port, short_wav(0.5))
        status_b, _headers, body_b = post_inference(port, short_wav(0.5))
        assert status_a == 200 and status_b == 200, (status_a, status_b)
        segs_a = parse_segments(parse_json(body_a)["text"])
        segs_b = parse_segments(parse_json(body_b)["text"])
        assert segs_a[0][1] == 8000 and segs_b[0][1] == 8000, (segs_a, segs_b)

        jobs = [
            ("inference", 0, 0.2),
            ("inference", 1, 0.4),
            ("inference", 2, 0.6),
            ("inference", 3, 0.8),
            ("health", 4, None),
            ("bad_wav", 5, None),
            ("unauthorized", 6, None),
            ("inference", 7, 0.3),
        ]
        barrier = threading.Barrier(len(jobs))
        results = []
        errors = []
        results_lock = threading.Lock()

        def worker(kind, idx, seconds):
            try:
                barrier.wait(timeout=10)
                if kind == "inference":
                    status, _headers, body = post_inference(
                        port, short_wav(seconds), timeout=40.0
                    )
                    segs = None
                    if status == 200:
                        segs = parse_segments(parse_json(body)["text"])
                    record = (kind, idx, status, segs, seconds)
                elif kind == "health":
                    status, _headers, _body = http_request(
                        port, "GET", "/health", headers=auth(), timeout=40.0
                    )
                    record = (kind, idx, status, None, None)
                elif kind == "bad_wav":
                    status, _headers, _body = post_inference(
                        port, b"not-a-wav", timeout=40.0
                    )
                    record = (kind, idx, status, None, None)
                else:
                    status, _headers, _body = post_inference(
                        port, short_wav(0.2), token="wrong-concurrent",
                        timeout=40.0,
                    )
                    record = (kind, idx, status, None, None)
                with results_lock:
                    results.append(record)
            except Exception as exc:
                with results_lock:
                    errors.append((kind, idx, repr(exc)))

        threads = [
            threading.Thread(target=worker, args=job, daemon=True)
            for job in jobs
        ]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=50.0)
        assert not any(thread.is_alive() for thread in threads), "worker hung"
        assert not errors, errors
        assert len(results) == len(jobs), results

        concurrent_calls = []
        for kind, idx, status, segs, seconds in results:
            if kind == "inference":
                assert status == 200, (kind, idx, status)
                expected_samples = int(round(seconds * 16000))
                assert (
                    segs is not None
                    and len(segs) == 1
                    and segs[0][1] == expected_samples
                ), (idx, segs, expected_samples)
                concurrent_calls.append(segs[0])
            elif kind == "health":
                assert status == 200, (kind, idx, status)
            elif kind == "bad_wav":
                assert 400 <= status < 500, (kind, idx, status)
            else:
                assert status == 401, (kind, idx, status)

        all_calls = concurrent_calls + [segs_a[0], segs_b[0]]
        call_indexes = sorted(call[0] for call in all_calls)
        assert call_indexes == list(range(1, len(all_calls) + 1)), call_indexes

        status, _headers, body = http_request(
            port, "GET", "/health", headers=auth()
        )
        assert status == 200 and parse_json(body).get("status") == "ok", body
        assert server.proc.poll() is None
        lines = server.snapshot()
        assert_clean_stderr(lines, forbidden=[TOKEN, "seg1_", "seg2_"])
        assert server.stdout_bytes() == b""


TESTS = [
    test_cli_help_and_rejections,
    test_valid_cli_and_loopback_listener,
    test_model_load_failures,
    test_health_and_auth,
    test_loading_state_503,
    test_inference_multipart_and_language,
    test_malformed_multipart_wav_and_http_4xx,
    test_partial_results_are_returned_and_annotated,
    test_queue_starvation_and_large_response,
    test_backend_failure_returns_500_and_survives,
    test_parent_pid_exits_when_parent_dies,
    test_idle_timeout_exit_and_reset_and_disable,
    test_vad_long_audio_end_to_end,
    test_no_leak_of_token_audio_and_transcript,
    test_concurrent_and_duplicate_requests,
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
            sys.stdout.flush()
    TMP.cleanup()
    if failures:
        print("%d/%d contract tests failed" % (len(failures), len(TESTS)))
        return 1
    print("All %d independent contract tests passed" % len(TESTS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
