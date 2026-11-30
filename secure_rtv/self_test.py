from __future__ import annotations

import argparse
import queue
import secrets
import subprocess
import threading
import time
from pathlib import Path

from . import PROTOCOL_VERSION
from .paths import InstallLayout, SessionLayout, export_recording
from .protocol import DecodedMessage, encode_message, read_message
from .sandbox import build_worker_plan
from .verify import run_probe


class _Reader(threading.Thread):
    def __init__(self, stream, output: queue.Queue[object]) -> None:  # noqa: ANN001
        super().__init__(daemon=True)
        self.stream = stream
        self.output = output

    def run(self) -> None:
        try:
            while True:
                self.output.put(read_message(self.stream))
        except BaseException as exc:
            self.output.put(exc)


def _send(process: subprocess.Popen[bytes], header: dict[str, object]) -> None:
    if process.stdin is None:
        raise RuntimeError("self-test worker stdin is unavailable")
    process.stdin.write(encode_message(header))
    process.stdin.flush()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Secure RTV sandboxed integration self-test")
    parser.parse_args(argv)
    layout = InstallLayout.load()
    session = SessionLayout.create()
    recovery = False
    process: subprocess.Popen[bytes] | None = None
    try:
        passed, checks = run_probe(layout, session)
        if not passed:
            failed = sorted(name for name, value in checks.items() if value is not True)
            raise RuntimeError(f"sandbox probe failed: {failed}")
        token = secrets.token_hex(32)
        plan = build_worker_plan(layout, session, mock=True, handshake_token=token)
        process = subprocess.Popen(
            plan.command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            close_fds=True,
            start_new_session=True,
            env={"PATH": "/usr/bin:/bin"},
        )
        if process.stdout is None:
            raise RuntimeError("self-test worker stdout is unavailable")
        messages: queue.Queue[object] = queue.Queue()
        _Reader(process.stdout, messages).start()
        stderr_chunks: list[bytes] = []

        def drain_stderr() -> None:
            if process is not None and process.stderr is not None:
                while True:
                    chunk = process.stderr.read(4096)
                    if not chunk:
                        break
                    if sum(map(len, stderr_chunks)) < 64 * 1024:
                        stderr_chunks.append(chunk)

        threading.Thread(target=drain_stderr, daemon=True).start()
        deadline = time.monotonic() + 90.0
        hello = ready = False
        started_recording = stopped_recording = False
        stopped_ready = False
        frames = 0
        recording_name = "self-test.mp4"
        prompt_sent = stop_sent = False
        while time.monotonic() < deadline:
            try:
                item = messages.get(timeout=1.0)
            except queue.Empty:
                if process.poll() is not None:
                    raise RuntimeError(f"self-test worker exited with code {process.returncode}")
                continue
            if isinstance(item, BaseException):
                raise RuntimeError(f"self-test protocol reader failed: {item}")
            assert isinstance(item, DecodedMessage)
            kind = item.header.get("type")
            if kind == "hello":
                if (
                    item.header.get("handshake") != token
                    or item.header.get("protocol") != PROTOCOL_VERSION
                    or item.header.get("sandboxed") is not True
                ):
                    raise RuntimeError("self-test worker handshake was invalid")
                hello = True
            elif kind == "status" and item.header.get("state") == "ready":
                if not ready:
                    ready = True
                    _send(
                        process,
                        {
                            "type": "start",
                            "mode": "text",
                            "prompt": "secure synthetic test stream",
                            "width": 832,
                            "height": 480,
                            "fps": 24,
                            "steps": 4,
                            "seed": 12345,
                            "duration_seconds": 5,
                            "kv_cache_frames": 3,
                            "record": True,
                            "record_filename": recording_name,
                        },
                    )
                elif stop_sent:
                    stopped_ready = True
            elif kind == "recording_started":
                started_recording = item.header.get("path") == recording_name
            elif kind == "frame":
                if item.header.get("width") != 832 or item.header.get("height") != 480:
                    raise RuntimeError("self-test received an invalid frame shape")
                if len(item.payload) != 832 * 480 * 3:
                    raise RuntimeError("self-test received an invalid frame payload")
                frames += 1
                if frames >= 6 and not prompt_sent:
                    _send(
                        process,
                        {
                            "type": "prompt",
                            "prompt": "changed live prompt",
                            "interpolation_blocks": 4,
                        },
                    )
                    prompt_sent = True
                if frames >= 16 and not stop_sent:
                    _send(process, {"type": "stop"})
                    stop_sent = True
            elif kind == "recording_stopped":
                stopped_recording = item.header.get("path") == recording_name
            elif kind == "fatal":
                raise RuntimeError(f"self-test worker reported: {item.header.get('message')}")
            if (
                hello
                and ready
                and started_recording
                and stopped_recording
                and stopped_ready
                and prompt_sent
                and frames >= 16
            ):
                break
        else:
            raise RuntimeError("self-test timed out")

        export_dir = session.root / "verified-export"
        export_dir.mkdir(mode=0o700)
        exported = export_recording(session.outputs, recording_name, export_dir)
        if exported.stat().st_size <= 1_000:
            raise RuntimeError("self-test recording is unexpectedly small")
        _send(process, {"type": "shutdown"})
        try:
            code = process.wait(timeout=15.0)
        except subprocess.TimeoutExpired:
            process.kill()
            raise RuntimeError("self-test worker did not shut down")
        if code != 0:
            detail = b"".join(stderr_chunks).decode("utf-8", errors="replace")
            raise RuntimeError(f"self-test worker exited with code {code}: {detail[:4000]}")
        print(
            "Secure RTV self-test PASSED: sandbox, authenticated IPC, live prompt, "
            f"{frames} frames, FFmpeg recording, and secure export"
        )
        return 0
    except BaseException:
        recovery = True
        raise
    finally:
        if process is not None and process.poll() is None:
            process.kill()
            try:
                process.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                pass
        if not recovery:
            session.cleanup()
        else:
            print(f"Self-test session preserved for diagnosis: {session.root}")


if __name__ == "__main__":
    raise SystemExit(main())
