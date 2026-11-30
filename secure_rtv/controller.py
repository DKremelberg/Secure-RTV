from __future__ import annotations

import hmac
import math
import os
import secrets
import signal
import subprocess
import threading
from collections import deque
from typing import Any

from PySide6.QtCore import QObject, Qt, Signal

from . import PROTOCOL_VERSION
from .paths import InstallLayout, SessionLayout
from .protocol import ProtocolError, encode_message, read_message
from .sandbox import SandboxError, build_worker_plan
from .validation import ValidationError, safe_basename

_FRAME_WIDTH = 832
_FRAME_HEIGHT = 480
_FRAME_STRIDE = _FRAME_WIDTH * 3
_FRAME_BYTES = _FRAME_STRIDE * _FRAME_HEIGHT
_MAX_PENDING_MESSAGES = 64
_MAX_PENDING_LOGS = 128


class WorkerController(QObject):
    message_received = Signal(object, bytes)
    log_received = Signal(str)
    process_started = Signal()
    process_stopped = Signal(int, str)
    fatal_error = Signal(str)
    _dispatch_requested = Signal()

    def __init__(self, parent: QObject | None = None) -> None:
        super().__init__(parent)
        self._process: subprocess.Popen[bytes] | None = None
        self._token: str | None = None
        self._write_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._dispatch_lock = threading.Lock()
        self._messages: deque[tuple[dict[str, Any], bytes]] = deque()
        self._pending_frame: tuple[dict[str, Any], bytes] | None = None
        self._logs: deque[str] = deque()
        self._dropped_log_lines = 0
        self._dispatch_scheduled = False
        self._authenticated = False
        self._stopping = False
        self._fatal_reported = False
        self._dispatch_requested.connect(
            self._deliver_one,
            Qt.ConnectionType.QueuedConnection,
        )

    def launch(
        self,
        layout: InstallLayout,
        session: SessionLayout,
        *,
        mock: bool = False,
    ) -> None:
        with self._state_lock:
            if self._process is not None and self._process.poll() is None:
                raise RuntimeError("worker is already running")
            token = secrets.token_hex(32)
            try:
                plan = build_worker_plan(
                    layout,
                    session,
                    mock=mock,
                    handshake_token=token,
                )
            except (OSError, SandboxError) as exc:
                raise RuntimeError(f"could not construct mandatory worker sandbox: {exc}") from exc
            try:
                process = subprocess.Popen(
                    plan.command,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    bufsize=0,
                    close_fds=True,
                    start_new_session=True,
                    env={"PATH": os.environ.get("PATH", "/usr/bin:/bin")},
                )
            except OSError as exc:
                raise RuntimeError(f"could not launch isolated worker: {exc}") from exc
            self._process = process
            self._token = token
            self._authenticated = False
            self._stopping = False
            self._fatal_reported = False
            with self._dispatch_lock:
                self._messages.clear()
                self._pending_frame = None
                self._logs.clear()
                self._dropped_log_lines = 0
                self._dispatch_scheduled = False
        self.process_started.emit()
        threading.Thread(target=self._read_protocol, name="worker-protocol", daemon=True).start()
        threading.Thread(target=self._read_stderr, name="worker-stderr", daemon=True).start()
        threading.Thread(target=self._waiter, name="worker-waiter", daemon=True).start()

    def send(self, header: dict[str, Any]) -> None:
        process = self._running_process()
        if process.stdin is None:
            raise RuntimeError("worker command pipe is unavailable")
        packet = encode_message(header)
        with self._write_lock:
            try:
                process.stdin.write(packet)
                process.stdin.flush()
            except (BrokenPipeError, OSError) as exc:
                raise RuntimeError("worker command pipe is closed") from exc

    def request_stop(self) -> None:
        self.send({"type": "stop"})

    def abort(self, reason: str) -> None:
        self._report_fatal(reason)
        self._terminate(force=True)

    def shutdown_blocking(self) -> None:
        process = self._process
        if process is None or process.poll() is not None:
            return
        self._stopping = True
        try:
            self.send({"type": "shutdown"})
        except RuntimeError:
            pass
        try:
            process.wait(timeout=12.0)
            return
        except subprocess.TimeoutExpired:
            pass
        self._terminate(force=False)
        try:
            process.wait(timeout=5.0)
            return
        except subprocess.TimeoutExpired:
            self._terminate(force=True)
            try:
                process.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                pass

    def _running_process(self) -> subprocess.Popen[bytes]:
        process = self._process
        if process is None or process.poll() is not None:
            raise RuntimeError("worker is not running")
        return process

    def _read_protocol(self) -> None:
        process = self._process
        token = self._token
        if process is None or process.stdout is None or token is None:
            return
        try:
            while True:
                message = read_message(process.stdout)
                header = message.header
                if not self._authenticated:
                    safe_header = self._validate_hello(header, message.payload, token)
                    self._authenticated = True
                    self._enqueue(safe_header, b"")
                    continue
                safe_header, safe_payload = self._validate_worker_message(
                    header,
                    message.payload,
                )
                self._enqueue(safe_header, safe_payload)
        except EOFError:
            return
        except BaseException as exc:
            if not self._stopping:
                self._report_fatal(f"worker protocol failure: {exc}")
                self._terminate(force=True)

    def _enqueue(self, header: dict[str, Any], payload: bytes) -> None:
        should_signal = False
        with self._dispatch_lock:
            if header.get("type") == "frame":
                # Keep only the newest preview frame. Recording remains inside
                # the worker and is therefore not affected by UI frame drops.
                self._pending_frame = (header, payload)
            else:
                if len(self._messages) >= _MAX_PENDING_MESSAGES:
                    raise ProtocolError("worker flooded the bounded GUI message queue")
                self._messages.append((header, payload))
            if not self._dispatch_scheduled:
                self._dispatch_scheduled = True
                should_signal = True
        if should_signal:
            self._dispatch_requested.emit()

    def _enqueue_log(self, text: str) -> None:
        should_signal = False
        with self._dispatch_lock:
            if len(self._logs) >= _MAX_PENDING_LOGS:
                self._logs.popleft()
                self._dropped_log_lines += 1
            self._logs.append(text)
            if not self._dispatch_scheduled:
                self._dispatch_scheduled = True
                should_signal = True
        if should_signal:
            self._dispatch_requested.emit()

    def _deliver_one(self) -> None:
        message_item: tuple[dict[str, Any], bytes] | None = None
        log_item: str | None = None
        with self._dispatch_lock:
            if self._messages:
                message_item = self._messages.popleft()
            elif self._pending_frame is not None:
                # Prefer a current frame over diagnostics so log flooding cannot
                # indefinitely starve the live preview.
                message_item = self._pending_frame
                self._pending_frame = None
            elif self._logs:
                log_item = self._logs.popleft()
                if self._dropped_log_lines:
                    log_item = (
                        f"[dropped {self._dropped_log_lines} excess worker log lines]\n"
                        + log_item
                    )
                    self._dropped_log_lines = 0
            else:
                self._dispatch_scheduled = False
                return
        if message_item is not None:
            self.message_received.emit(message_item[0], message_item[1])
        elif log_item is not None:
            self.log_received.emit(log_item)
        should_signal = False
        with self._dispatch_lock:
            if self._messages or self._pending_frame is not None or self._logs:
                should_signal = True
            else:
                self._dispatch_scheduled = False
        if should_signal:
            self._dispatch_requested.emit()

    @staticmethod
    def _validate_hello(
        header: dict[str, Any],
        payload: bytes,
        token: str,
    ) -> dict[str, Any]:
        if payload or header.get("type") != "hello":
            raise ProtocolError("worker sent data before the authenticated hello")
        received = header.get("handshake")
        if not isinstance(received, str) or not hmac.compare_digest(received, token):
            raise ProtocolError("worker handshake token did not match")
        if header.get("protocol") != PROTOCOL_VERSION:
            raise ProtocolError("worker protocol version is incompatible")
        if header.get("sandboxed") is not True:
            raise ProtocolError("worker did not confirm the mandatory sandbox")
        version = header.get("version")
        if not isinstance(version, str) or len(version) > 64:
            raise ProtocolError("worker version field is invalid")
        return {
            "type": "hello",
            "protocol": PROTOCOL_VERSION,
            "version": version,
            "sandboxed": True,
            "payload_length": 0,
        }

    @staticmethod
    def _validate_worker_message(
        header: dict[str, Any], payload: bytes
    ) -> tuple[dict[str, Any], bytes]:
        kind = header.get("type")
        if kind == "frame":
            index = header.get("index")
            if (
                header.get("format") != "rgb24"
                or header.get("width") != _FRAME_WIDTH
                or header.get("height") != _FRAME_HEIGHT
                or header.get("stride") != _FRAME_STRIDE
                or isinstance(index, bool)
                or not isinstance(index, int)
                or index < 0
                or len(payload) != _FRAME_BYTES
            ):
                raise ProtocolError("worker violated the fixed RGB24 frame contract")
            return (
                {
                    "type": "frame",
                    "format": "rgb24",
                    "width": _FRAME_WIDTH,
                    "height": _FRAME_HEIGHT,
                    "stride": _FRAME_STRIDE,
                    "index": index,
                    "payload_length": _FRAME_BYTES,
                },
                payload,
            )
        if payload:
            raise ProtocolError("non-frame worker messages may not contain payloads")
        if kind == "status":
            state = header.get("state")
            message = header.get("message")
            if state not in {"loading", "ready", "generating"}:
                raise ProtocolError("worker status state is invalid")
            if not isinstance(message, str) or len(message) > 2_000:
                raise ProtocolError("worker status message is invalid")
            return ({"type": "status", "state": state, "message": message}, b"")
        if kind == "metrics":
            fps = header.get("generated_fps")
            frames = header.get("frames")
            if (
                isinstance(fps, bool)
                or not isinstance(fps, (int, float))
                or not math.isfinite(float(fps))
                or float(fps) < 0
                or float(fps) > 10_000
                or isinstance(frames, bool)
                or not isinstance(frames, int)
                or frames < 0
                or frames > 10**12
            ):
                raise ProtocolError("worker metrics are invalid")
            return (
                {"type": "metrics", "generated_fps": float(fps), "frames": frames},
                b"",
            )
        if kind == "prompt_applied":
            prompt = header.get("prompt")
            if not isinstance(prompt, str) or len(prompt) > 4_000 or "\x00" in prompt:
                raise ProtocolError("worker prompt acknowledgement is invalid")
            return ({"type": "prompt_applied", "prompt": prompt}, b"")
        if kind in {"recording_started", "recording_stopped"}:
            try:
                path = safe_basename(header.get("path"))
            except ValidationError as exc:
                raise ProtocolError("worker recording path is invalid") from exc
            if not path.lower().endswith(".mp4"):
                raise ProtocolError("worker recording path is not an MP4")
            safe: dict[str, Any] = {"type": kind, "path": path}
            if kind == "recording_stopped":
                frames = header.get("frames")
                if isinstance(frames, bool) or not isinstance(frames, int) or frames < 0:
                    raise ProtocolError("worker recording frame count is invalid")
                safe["frames"] = frames
            return (safe, b"")
        if kind == "error":
            message = header.get("message")
            if not isinstance(message, str) or len(message) > 16_000:
                raise ProtocolError("worker error message is invalid")
            return ({"type": "error", "message": message}, b"")
        if kind == "fatal":
            message = header.get("message")
            trace = header.get("traceback", "")
            if (
                not isinstance(message, str)
                or len(message) > 16_000
                or not isinstance(trace, str)
                or len(trace) > 64_000
            ):
                raise ProtocolError("worker fatal diagnostic is invalid")
            return ({"type": "fatal", "message": message, "traceback": trace}, b"")
        raise ProtocolError(f"worker sent an unsupported message type: {kind!r}")

    def _read_stderr(self) -> None:
        process = self._process
        if process is None or process.stderr is None:
            return
        buffered = bytearray()
        try:
            while True:
                chunk = process.stderr.read(4096)
                if not chunk:
                    break
                buffered.extend(chunk)
                while b"\n" in buffered:
                    raw, _, remainder = buffered.partition(b"\n")
                    buffered = bytearray(remainder)
                    self._enqueue_log(raw[:16_000].decode("utf-8", errors="replace"))
                if len(buffered) > 16_000:
                    self._enqueue_log(
                        buffered[:16_000].decode("utf-8", errors="replace") + " …[truncated]"
                    )
                    buffered.clear()
            if buffered:
                self._enqueue_log(buffered[:16_000].decode("utf-8", errors="replace"))
        except OSError:
            return

    def _waiter(self) -> None:
        process = self._process
        if process is None:
            return
        code = process.wait()
        status = "normal" if code == 0 else "crashed"
        self.process_stopped.emit(code, status)
        if code != 0 and not self._stopping and not self._fatal_reported:
            self._report_fatal(f"isolated worker exited unexpectedly with code {code}")

    def _report_fatal(self, message: str) -> None:
        with self._state_lock:
            if self._fatal_reported:
                return
            self._fatal_reported = True
        self.fatal_error.emit(message)

    def _terminate(self, *, force: bool) -> None:
        process = self._process
        if process is None or process.poll() is not None:
            return
        try:
            os.killpg(process.pid, signal.SIGKILL if force else signal.SIGTERM)
        except (ProcessLookupError, PermissionError):
            try:
                process.kill() if force else process.terminate()
            except OSError:
                pass
