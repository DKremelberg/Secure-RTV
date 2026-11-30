from __future__ import annotations

import argparse
import ctypes
import logging
import os
import queue
import resource
import sys
import threading
import time
import traceback
from datetime import datetime
from pathlib import Path
from typing import Any, BinaryIO

from . import PROTOCOL_VERSION, __version__
from .protocol import DecodedMessage, ProtocolError, encode_message, read_message
from .validation import ValidationError, bounded_int, prompt_text, safe_basename

log = logging.getLogger("secure_rtv.worker")

SUPPORTED_WIDTH = 832
SUPPORTED_HEIGHT = 480
SUPPORTED_FPS = 24
MAX_RECORDING_BYTES = 8 * 1024 * 1024 * 1024
_ALLOWED_IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".webp", ".bmp"}


class ProtocolWriter:
    def __init__(self, stream: BinaryIO) -> None:
        self.stream = stream
        self.lock = threading.Lock()

    def send(self, header: dict[str, Any], payload: bytes = b"") -> None:
        packet = encode_message(header, payload)
        with self.lock:
            view = memoryview(packet)
            while view:
                written = self.stream.write(view)
                if written is None:
                    written = 0
                if written <= 0:
                    raise BrokenPipeError("short write to trusted IPC controller")
                view = view[written:]
            self.stream.flush()


class CommandReader(threading.Thread):
    def __init__(self, stream: BinaryIO, commands: queue.Queue[DecodedMessage]) -> None:
        super().__init__(name="command-reader", daemon=True)
        self.stream = stream
        self.commands = commands

    def run(self) -> None:
        try:
            while True:
                self.commands.put(read_message(self.stream))
        except EOFError:
            self.commands.put(DecodedMessage({"type": "shutdown", "payload_length": 0}, b""))
        except BaseException as exc:
            self.commands.put(
                DecodedMessage(
                    {"type": "reader_error", "error": repr(exc), "payload_length": 0},
                    b"",
                )
            )


def install_process_hardening() -> None:
    """Apply Linux process controls inherited by model/FFmpeg subprocesses."""

    # PR_SET_DUMPABLE blocks same-UID ptrace/process-memory access to this
    # worker. PR_SET_NO_NEW_PRIVS prevents execve from acquiring privileges.
    libc = ctypes.CDLL(None, use_errno=True)
    for option, value, label in ((4, 0, "PR_SET_DUMPABLE"), (38, 1, "PR_SET_NO_NEW_PRIVS")):
        if libc.prctl(option, value, 0, 0, 0) != 0:
            error = ctypes.get_errno()
            raise OSError(error, f"{label} failed")


def install_resource_limits() -> None:
    """Apply conservative limits inherited by FFmpeg and model subprocesses."""

    os.umask(0o077)

    def lower_limit(kind: int, requested: int) -> None:
        soft, hard = resource.getrlimit(kind)
        target = requested if hard == resource.RLIM_INFINITY else min(requested, hard)
        resource.setrlimit(kind, (target, target))

    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    lower_limit(resource.RLIMIT_FSIZE, MAX_RECORDING_BYTES)
    lower_limit(resource.RLIMIT_NOFILE, 4096)
    if hasattr(resource, "RLIMIT_NPROC"):
        lower_limit(resource.RLIMIT_NPROC, 1024)


def install_network_audit_guard() -> None:
    """Deny Python-level network use in addition to the network namespace."""

    blocked_prefixes = (
        "socket.bind",
        "socket.connect",
        "socket.connect_ex",
        "socket.getaddrinfo",
    )

    def audit(event: str, args: tuple[object, ...]) -> None:
        del args
        if event.startswith(blocked_prefixes):
            raise PermissionError("network access is disabled in the inference worker")

    sys.addaudithook(audit)


def validate_start(raw: dict[str, Any]) -> dict[str, object]:
    mode = raw.get("mode", "text")
    if mode not in {"text", "image"}:
        raise ValidationError("mode must be 'text' or 'image'")

    width = bounded_int(raw.get("width", SUPPORTED_WIDTH), "width", 256, 1920)
    height = bounded_int(raw.get("height", SUPPORTED_HEIGHT), "height", 256, 1080)
    fps = bounded_int(raw.get("fps", SUPPORTED_FPS), "fps", 1, 60)
    if (width, height) != (SUPPORTED_WIDTH, SUPPORTED_HEIGHT):
        raise ValidationError(
            f"this release supports only {SUPPORTED_WIDTH}x{SUPPORTED_HEIGHT} output"
        )
    if fps != SUPPORTED_FPS:
        raise ValidationError(f"this release supports only a {SUPPORTED_FPS} fps timeline")

    result: dict[str, object] = {
        "mode": mode,
        "prompt": prompt_text(raw.get("prompt", "")),
        "width": width,
        "height": height,
        "fps": fps,
        "steps": bounded_int(raw.get("steps", 4), "steps", 1, 8),
        "seed": bounded_int(raw.get("seed", 0), "seed", 0, 2**31 - 1),
        "duration_seconds": bounded_int(
            raw.get("duration_seconds", 300), "duration_seconds", 5, 1800
        ),
        "kv_cache_frames": bounded_int(
            raw.get("kv_cache_frames", 3), "kv_cache_frames", 1, 8
        ),
    }
    if mode == "image":
        image_name = raw.get("image_name")
        if not isinstance(image_name, str) or Path(image_name).name != image_name:
            raise ValidationError("image mode requires a simple image file name")
        if Path(image_name).suffix.lower() not in _ALLOWED_IMAGE_SUFFIXES:
            raise ValidationError("image mode received an unsupported image type")
        result["image_name"] = image_name
    return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Secure RTV isolated inference worker")
    parser.add_argument("--backend-root", type=Path, required=True)
    parser.add_argument("--model-folder", type=Path, required=True)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--input-root", type=Path, required=True)
    parser.add_argument("--output-root", type=Path, required=True)
    parser.add_argument("--mock", action="store_true")
    args = parser.parse_args(argv)

    # Preserve the original stdout pipe exclusively for binary protocol data.
    protocol_stream = os.fdopen(os.dup(sys.stdout.fileno()), "wb", buffering=0)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    sys.stdout = sys.stderr
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    install_process_hardening()
    install_resource_limits()
    install_network_audit_guard()

    # Consume the one-launch token before importing any third-party backend
    # module so it cannot be recovered later from os.environ.
    handshake_token = os.environ.pop("SRTV_HANDSHAKE_TOKEN", "")
    if len(handshake_token) != 64:
        raise RuntimeError("worker launch handshake token is missing or malformed")

    # Third-party modules are deliberately imported only after namespaces,
    # no-new-privileges, dump protection, limits, and the network audit guard
    # are active. Bubblewrap already established the primary boundary.
    import numpy as np
    from .recorder import FFmpegRecorder, RecorderError

    writer = ProtocolWriter(protocol_stream)
    commands: queue.Queue[DecodedMessage] = queue.Queue(maxsize=256)
    CommandReader(sys.stdin.buffer, commands).start()

    output_root = args.output_root.resolve(strict=True)
    input_root = args.input_root.resolve(strict=True)
    if not output_root.is_dir() or not input_root.is_dir():
        raise RuntimeError("worker input/output roots must be directories")

    recorder: FFmpegRecorder | None = None
    backend = None
    active = False
    shutting_down = False
    active_width = SUPPORTED_WIDTH
    active_height = SUPPORTED_HEIGHT
    active_fps = SUPPORTED_FPS
    total_frame_count = 0
    interval_frame_count = 0
    metric_start = time.monotonic()

    def stop_recording() -> None:
        nonlocal recorder
        if recorder is None:
            return
        current = recorder
        try:
            path = current.stop()
            writer.send(
                {
                    "type": "recording_stopped",
                    "path": path.name,
                    "frames": current.frames_written,
                }
            )
        except RecorderError as exc:
            writer.send({"type": "error", "message": f"recording failed: {exc}"})
        finally:
            recorder = None

    def start_recording(raw_name: object) -> None:
        nonlocal recorder
        if recorder is not None:
            return
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        name = safe_basename(raw_name, f"secure_rtv_{stamp}.mp4")
        if not name.lower().endswith(".mp4"):
            name += ".mp4"
        path = output_root / name
        if path.parent != output_root or path.exists():
            raise ValidationError("recording filename is invalid or already exists")
        recorder = FFmpegRecorder(path, active_width, active_height, active_fps)
        recorder.start()
        writer.send({"type": "recording_started", "path": name})

    def on_frame(frame: np.ndarray) -> None:
        nonlocal total_frame_count, interval_frame_count, metric_start
        expected = (active_height, active_width, 3)
        if frame.dtype != np.uint8 or frame.shape != expected:
            raise RuntimeError(
                f"backend returned invalid frame: expected {expected} uint8, "
                f"got {frame.shape} {frame.dtype}"
            )
        contiguous = np.ascontiguousarray(frame)
        if recorder is not None:
            recorder.write(contiguous)
        payload = contiguous.tobytes(order="C")
        writer.send(
            {
                "type": "frame",
                "format": "rgb24",
                "width": active_width,
                "height": active_height,
                "stride": active_width * 3,
                "index": total_frame_count,
            },
            payload,
        )
        total_frame_count += 1
        interval_frame_count += 1
        elapsed = time.monotonic() - metric_start
        if elapsed >= 1.0:
            writer.send(
                {
                    "type": "metrics",
                    "generated_fps": interval_frame_count / elapsed,
                    "frames": total_frame_count,
                }
            )
            interval_frame_count = 0
            metric_start = time.monotonic()

    try:
        writer.send(
            {
                "type": "hello",
                "protocol": PROTOCOL_VERSION,
                "version": __version__,
                "sandboxed": os.environ.get("SRTV_SANDBOXED") == "1",
                "handshake": handshake_token,
            }
        )
        writer.send({"type": "status", "state": "loading", "message": "Loading model"})
        if args.mock:
            from .backend_mock import MockBackend

            backend = MockBackend(on_frame)
        else:
            from .backend_krea import KreaBackend

            backend = KreaBackend(
                args.backend_root,
                args.model_folder,
                args.config,
                on_frame,
            )
        backend.load()
        writer.send({"type": "status", "state": "ready", "message": "Model ready"})

        while not shutting_down:
            if active:
                while True:
                    try:
                        message = commands.get_nowait()
                    except queue.Empty:
                        break
                    kind = message.header.get("type")
                    if message.payload:
                        raise ProtocolError("commands may not contain binary payloads")
                    if kind == "prompt":
                        prompt = prompt_text(message.header.get("prompt", ""))
                        interpolation = bounded_int(
                            message.header.get("interpolation_blocks", 3),
                            "interpolation_blocks",
                            2,
                            12,
                        )
                        backend.update_prompt(prompt, interpolation)
                        writer.send({"type": "prompt_applied", "prompt": prompt})
                    elif kind == "record_start":
                        start_recording(message.header.get("filename"))
                    elif kind == "record_stop":
                        stop_recording()
                    elif kind in {"stop", "shutdown"}:
                        backend.stop()
                        active = False
                        stop_recording()
                        writer.send({"type": "status", "state": "ready", "message": "Stopped"})
                        if kind == "shutdown":
                            shutting_down = True
                    elif kind == "reader_error":
                        raise ProtocolError(str(message.header.get("error")))
                    else:
                        writer.send({"type": "error", "message": f"unsupported command: {kind!r}"})

                if active:
                    backend.generate_one()
                    if backend.finished:
                        active = False
                        stop_recording()
                        backend.stop()
                        writer.send(
                            {"type": "status", "state": "ready", "message": "Generation complete"}
                        )
                continue

            try:
                message = commands.get(timeout=0.1)
            except queue.Empty:
                continue
            kind = message.header.get("type")
            if message.payload:
                raise ProtocolError("commands may not contain binary payloads")
            if kind == "start":
                options = validate_start(message.header)
                active_width = int(options["width"])
                active_height = int(options["height"])
                active_fps = int(options["fps"])
                backend.start(options, input_root)
                active = True
                total_frame_count = 0
                interval_frame_count = 0
                metric_start = time.monotonic()
                writer.send(
                    {
                        "type": "status",
                        "state": "generating",
                        "message": "Generating",
                    }
                )
                if bool(message.header.get("record", False)):
                    start_recording(message.header.get("record_filename"))
            elif kind == "shutdown":
                shutting_down = True
            elif kind == "reader_error":
                raise ProtocolError(str(message.header.get("error")))
            else:
                writer.send({"type": "error", "message": f"unsupported command: {kind!r}"})

    except BaseException as exc:
        log.exception("worker failure")
        try:
            writer.send(
                {
                    "type": "fatal",
                    "message": str(exc),
                    "traceback": traceback.format_exc(limit=12),
                }
            )
        except BaseException:
            pass
        return 1
    finally:
        try:
            if backend is not None:
                backend.stop()
        except BaseException:
            pass
        try:
            stop_recording()
        except BaseException:
            pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
