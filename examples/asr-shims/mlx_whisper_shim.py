#!/usr/bin/env python3
"""Minimal OpenAI-compatible HTTP shim for mlx-whisper.

Standard library only at startup. ``mlx_whisper`` is imported lazily on the
first ``POST /v1/audio/transcriptions`` request, so ``--help`` and the
``/health`` / ``/v1/models`` endpoints work without it installed.

This is an optional example, not a production ASR service: it bundles no
model, weights, or runtime, and it performs no authentication. Keep it bound
to loopback (the default is 127.0.0.1:8390) and never expose it to a network
you do not control.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
import threading
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Dict, Optional, Sequence, Tuple
from urllib.parse import urlsplit

DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 8390
DEFAULT_MODEL = "mlx-community/whisper-large-v3-turbo"
DEFAULT_MAX_UPLOAD_BYTES = 64 * 1024 * 1024

LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}
FORM_FIELDS = {"model", "language", "response_format"}


class BadRequest(ValueError):
    """A client request that cannot be parsed."""


class TranscribeUnavailable(RuntimeError):
    """The optional mlx_whisper dependency is not available."""


def error_payload(message: str, error_type: str = "invalid_request_error") -> Dict[str, object]:
    return {"error": {"message": message, "type": error_type}}


def parse_multipart(content_type: str, body: bytes) -> Tuple[Optional[bytes], Dict[str, str]]:
    """Parse a multipart/form-data body.

    Returns ``(file_bytes, fields)`` where ``fields`` contains the recognized
    text fields (``model``, ``language``, ``response_format``). Raises
    :class:`BadRequest` on malformed input; error messages never include body
    content or filesystem paths.
    """
    if not content_type:
        raise BadRequest("Content-Type must be multipart/form-data")
    if "\r" in content_type or "\n" in content_type:
        raise BadRequest("invalid Content-Type")
    ctype = content_type.strip()
    if not ctype.lower().startswith("multipart/form-data"):
        raise BadRequest("Content-Type must be multipart/form-data")
    header = ("Content-Type: " + ctype + "\r\nMIME-Version: 1.0\r\n\r\n").encode(
        "latin-1", "replace"
    )
    try:
        message = BytesParser(policy=policy.default).parsebytes(header + body)
    except Exception as exc:  # noqa: BLE001 - parsed from untrusted bytes
        raise BadRequest("malformed multipart body") from exc
    if not message.is_multipart() or message.defects:
        raise BadRequest("malformed multipart body")

    audio: Optional[bytes] = None
    fields: Dict[str, str] = {}
    for part in message.iter_parts():
        if part.get_content_disposition() != "form-data":
            continue
        name = part.get_param("name", header="content-disposition")
        if not isinstance(name, str):
            continue
        payload = part.get_payload(decode=True)
        if payload is None:
            continue
        if name == "file":
            if audio is None:
                audio = payload
            continue
        if name in FORM_FIELDS:
            charset = part.get_content_charset() or "utf-8"
            try:
                fields[name] = payload.decode(charset, errors="replace").strip()
            except LookupError:
                fields[name] = payload.decode("utf-8", errors="replace").strip()
    return audio, fields


def transcribe_audio(audio_path: str, model: str, language: Optional[str]) -> str:
    """Transcribe one WAV file with mlx_whisper.

    ``mlx_whisper`` is imported here, not at module import time. The model id
    is passed to mlx_whisper, which may download weights on first use.
    """
    try:
        import mlx_whisper  # type: ignore
    except ImportError as exc:
        raise TranscribeUnavailable("mlx_whisper is not installed on the server") from exc

    kwargs: Dict[str, object] = {"path_or_hf_repo": model}
    if language:
        kwargs["language"] = language
    result = mlx_whisper.transcribe(audio_path, **kwargs)
    if isinstance(result, dict):
        text = result.get("text", "")
    elif isinstance(result, str):
        text = result
    else:
        text = ""
    return text.strip() if isinstance(text, str) else str(text).strip()


def normalize_path(raw_path: str) -> str:
    try:
        path = urlsplit(raw_path).path
    except ValueError:
        return ""
    if path != "/":
        path = path.rstrip("/")
    return path


class ShimServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: Tuple[str, int], model: str, max_upload_bytes: int):
        self.model = model
        self.max_upload_bytes = max_upload_bytes
        # mlx-whisper loads a model per process; serialize transcriptions so
        # concurrent requests do not multiply memory use.
        self.audio_lock = threading.Lock()
        super().__init__(server_address, ShimHandler)


class ShimHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "mlx-whisper-shim"
    sys_version = ""

    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return

    def send_error(self, code: int, message: Optional[str] = None, explain: Optional[str] = None) -> None:
        # BaseHTTPRequestHandler emits HTML by default; keep every error clean
        # JSON without explanations or raw request lines that could leak
        # implementation details.
        text = {
            400: "bad request",
            404: "not found",
            405: "method not allowed",
            408: "request timeout",
            411: "length required",
            413: "request body too large",
            414: "URI too long",
            431: "request headers too large",
            501: "method not implemented",
            505: "HTTP version not supported",
        }.get(code, "request failed")
        try:
            self._send_json(code, error_payload(text, "http_error"))
        except Exception:  # noqa: BLE001 - connection may already be gone
            pass

    def _send_json(self, status: int, payload: Dict[str, object]) -> None:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(encoded)))
            self.send_header("Connection", "close")
            self.end_headers()
            if getattr(self, "command", None) != "HEAD":
                self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

    def _read_body(self) -> Optional[bytes]:
        raw_length = self.headers.get("Content-Length")
        if raw_length is None:
            self._send_json(
                411,
                error_payload("Content-Length header is required"),
            )
            return None
        try:
            length = int(raw_length.strip())
        except (TypeError, ValueError):
            self._send_json(400, error_payload("invalid Content-Length"))
            return None
        if length < 0:
            self._send_json(400, error_payload("invalid Content-Length"))
            return None
        if length > self.server.max_upload_bytes:
            self._send_json(413, error_payload("request body too large"))
            return None
        try:
            body = self.rfile.read(length)
        except OSError:
            self._send_json(400, error_payload("could not read request body"))
            return None
        if len(body) != length:
            self._send_json(400, error_payload("incomplete request body"))
            return None
        return body

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler naming
        path = normalize_path(self.path)
        if path == "/health":
            self._send_json(200, {"status": "ok"})
            return
        if path == "/v1/models":
            model = self.server.model
            self._send_json(
                200,
                {
                    "object": "list",
                    "data": [
                        {
                            "id": model,
                            "object": "model",
                            "owned_by": "local",
                        }
                    ],
                },
            )
            return
        self._send_json(404, error_payload("not found"))

    def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler naming
        path = normalize_path(self.path)
        if path != "/v1/audio/transcriptions":
            self._send_json(404, error_payload("not found"))
            return
        body = self._read_body()
        if body is None:
            return
        if not body:
            self._send_json(400, error_payload("request body is empty"))
            return
        try:
            audio, fields = parse_multipart(self.headers.get("Content-Type", ""), body)
        except BadRequest as exc:
            self._send_json(400, error_payload(str(exc)))
            return
        except Exception:  # noqa: BLE001 - untrusted input
            self._send_json(400, error_payload("malformed multipart body"))
            return
        if audio is None or len(audio) == 0:
            self._send_json(400, error_payload("missing multipart file field"))
            return

        model = fields.get("model", "").strip() or self.server.model
        language = fields.get("language", "").strip() or None
        # response_format is parsed and accepted; this minimal shim always
        # answers with the OpenAI-style {"text": ...} JSON object.

        try:
            text = self._transcribe(audio, model, language)
        except TranscribeUnavailable as exc:
            self._send_json(503, error_payload(str(exc), "service_unavailable"))
            return
        except Exception as exc:  # noqa: BLE001 - never return paths or stacks
            print(
                "mlx-whisper shim: transcription failed (%s)" % type(exc).__name__,
                file=sys.stderr,
                flush=True,
            )
            self._send_json(500, error_payload("transcription failed", "server_error"))
            return
        self._send_json(200, {"text": text})

    def _transcribe(self, audio: bytes, model: str, language: Optional[str]) -> str:
        with tempfile.TemporaryDirectory(prefix="mlx-whisper-shim-") as tmpdir:
            audio_path = os.path.join(tmpdir, "audio.wav")
            with open(audio_path, "wb") as handle:
                handle.write(audio)
            with self.server.audio_lock:
                return transcribe_audio(audio_path, model, language)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="mlx_whisper_shim.py",
        description=(
            "Minimal OpenAI-compatible HTTP shim for mlx-whisper. Uses only the "
            "Python standard library; mlx_whisper is imported lazily on the first "
            "transcription request. No model, weights, or runtime are bundled."
        ),
        epilog=(
            "Endpoints: GET /health, GET /v1/models, POST /v1/audio/transcriptions "
            "(multipart fields: file, model, language, response_format). "
            "Default bind address is http://127.0.0.1:8390 (loopback only)."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--host",
        default=DEFAULT_HOST,
        help="bind address (default: %s; keep it on loopback)" % DEFAULT_HOST,
    )
    parser.add_argument(
        "--port",
        type=int,
        default=DEFAULT_PORT,
        help="TCP port; 0 picks a free port (default: %d)" % DEFAULT_PORT,
    )
    parser.add_argument(
        "--model",
        default=DEFAULT_MODEL,
        help="default mlx-whisper model id when a request omits model (default: %s)"
        % DEFAULT_MODEL,
    )
    parser.add_argument(
        "--max-upload-bytes",
        type=int,
        default=DEFAULT_MAX_UPLOAD_BYTES,
        help="maximum request body size in bytes (default: %d)"
        % DEFAULT_MAX_UPLOAD_BYTES,
    )
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not 0 <= args.port <= 65535:
        parser.error("--port must be between 0 and 65535")
    if args.max_upload_bytes <= 0:
        parser.error("--max-upload-bytes must be positive")

    host = args.host.strip() or DEFAULT_HOST
    model = args.model.strip() or DEFAULT_MODEL
    try:
        server = ShimServer(
            (host, args.port),
            model=model,
            max_upload_bytes=args.max_upload_bytes,
        )
    except OSError as exc:
        print(
            "error: cannot bind %s:%d: %s" % (host, args.port, exc.strerror or exc),
            file=sys.stderr,
        )
        return 1

    bound_port = server.server_address[1]
    print(
        "mlx-whisper shim listening on http://%s:%d (model: %s)"
        % (host, bound_port, model),
        flush=True,
    )
    print(
        "Note: mlx_whisper is loaded lazily on the first transcription request; "
        "weights may be downloaded then.",
        flush=True,
    )
    if host not in LOOPBACK_HOSTS:
        print(
            "warning: non-loopback bind exposes an unauthenticated upload endpoint",
            file=sys.stderr,
            flush=True,
        )
    try:
        server.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
