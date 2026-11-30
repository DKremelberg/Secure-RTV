#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
SOURCE_DIR="$ROOT/secure_rtv"
BUILD_CACHE="$ROOT/.build-cache"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BUILD_CACHE/ffmpeg-repair-$STAMP"
PATCH_FILE="$BUILD_CACHE/recorder-0.1.2.py"

fail() {
  printf 'Secure RTV FFmpeg repair failed: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -ne 0 ]] || fail "do not run this script as root"
[[ -d "$ROOT" && ! -L "$ROOT" ]] || fail "invalid project root: $ROOT"
[[ -x "$GUI_PY" ]] || fail "GUI Python is missing: $GUI_PY"
[[ -x "$BACKEND_PY" ]] || fail "backend Python is missing: $BACKEND_PY"
[[ -d "$SOURCE_DIR" && ! -L "$SOURCE_DIR" ]] || fail "source package is missing: $SOURCE_DIR"
[[ -f "$ROOT/install.json" ]] || fail "installation manifest is missing"
[[ -x /usr/bin/ffmpeg ]] || fail "FFmpeg is missing at /usr/bin/ffmpeg"

mkdir -p "$BUILD_CACHE" "$BACKUP_DIR"
chmod 700 "$BUILD_CACHE" "$BACKUP_DIR" 2>/dev/null || true

cat > "$PATCH_FILE" <<'PY'
from __future__ import annotations

import os
import stat
import subprocess
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any


class RecorderError(RuntimeError):
    """Raised when the bounded FFmpeg recording subprocess fails."""


class FFmpegRecorder:
    """Bounded raw-RGB to MP4 recorder with in-sandbox encoder probing.

    Encoder probes execute under the same Bubblewrap/seccomp restrictions as the
    actual recording. H.264 is preferred; MPEG-4 Part 2 is a compatibility
    fallback. No shell, network service, or user-controlled executable is used.
    """

    _ENCODERS = ("libx264", "mpeg4")

    def __init__(self, path: Path, width: int, height: int, fps: int) -> None:
        self.path = path
        self.width = width
        self.height = height
        self.fps = fps
        self.frames_written = 0
        self._process: subprocess.Popen[bytes] | None = None
        self._stderr_tail: deque[bytes] = deque(maxlen=128)
        self._stderr_thread: threading.Thread | None = None
        self._encoder: str | None = None

    @staticmethod
    def _environment() -> dict[str, str]:
        return {
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "LC_ALL": "C.UTF-8",
            "HOME": os.environ.get("HOME", "/home/secure-rtv"),
        }

    @classmethod
    def _probe_encoder(cls, encoder: str) -> tuple[bool, str]:
        command = [
            "/usr/bin/ffmpeg",
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-f",
            "rawvideo",
            "-pixel_format",
            "rgb24",
            "-video_size",
            "16x16",
            "-framerate",
            "1",
            "-i",
            "pipe:0",
            "-frames:v",
            "1",
            "-an",
            "-c:v",
            encoder,
            "-pix_fmt",
            "yuv420p",
            "-f",
            "null",
            "/dev/null",
        ]
        try:
            completed = subprocess.run(
                command,
                input=bytes(16 * 16 * 3),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                timeout=15,
                check=False,
                close_fds=True,
                env=cls._environment(),
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            return False, f"{type(exc).__name__}: {exc}"
        error = completed.stderr.decode("utf-8", errors="replace").strip()
        return completed.returncode == 0, error[-8000:]

    def _select_encoder(self) -> str:
        failures: list[str] = []
        for encoder in self._ENCODERS:
            passed, detail = self._probe_encoder(encoder)
            if passed:
                return encoder
            failures.append(f"{encoder}: {detail or 'probe exited unsuccessfully'}")
        raise RecorderError("no usable FFmpeg video encoder inside sandbox; " + " | ".join(failures))

    def _command(self, encoder: str) -> list[str]:
        command = [
            "/usr/bin/ffmpeg",
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-n",
            "-f",
            "rawvideo",
            "-pixel_format",
            "rgb24",
            "-video_size",
            f"{self.width}x{self.height}",
            "-framerate",
            str(self.fps),
            "-i",
            "pipe:0",
            "-an",
            "-c:v",
            encoder,
        ]
        if encoder == "libx264":
            command.extend(["-preset", "veryfast", "-crf", "18"])
        else:
            command.extend(["-q:v", "3"])
        command.extend(
            [
                "-pix_fmt",
                "yuv420p",
                "-movflags",
                "+faststart",
                "-f",
                "mp4",
                str(self.path),
            ]
        )
        return command

    def start(self) -> None:
        if self._process is not None:
            raise RecorderError("recording has already started")
        if self.path.exists() or self.path.parent.resolve(strict=True) != self.path.parent:
            raise RecorderError("recording destination is invalid or already exists")
        self._encoder = self._select_encoder()
        try:
            self._process = subprocess.Popen(
                self._command(self._encoder),
                stdin=subprocess.PIPE,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                close_fds=True,
                start_new_session=False,
                bufsize=0,
                env=self._environment(),
            )
        except OSError as exc:
            raise RecorderError(f"FFmpeg could not start: {exc}") from exc
        self._stderr_thread = threading.Thread(
            target=self._drain_stderr,
            name="ffmpeg-stderr",
            daemon=True,
        )
        self._stderr_thread.start()
        time.sleep(0.05)
        if self._process.poll() is not None:
            raise RecorderError(self._failure_message("FFmpeg exited immediately"))

    def _drain_stderr(self) -> None:
        process = self._process
        if process is None or process.stderr is None:
            return
        try:
            while True:
                line = process.stderr.readline(4096)
                if not line:
                    break
                self._stderr_tail.append(line[:4096])
        except OSError:
            return

    def write(self, frame: Any) -> None:
        process = self._process
        if process is None or process.stdin is None:
            raise RecorderError("recording has not started")
        if process.poll() is not None:
            self._finish_stderr_capture()
            raise RecorderError(self._failure_message("FFmpeg exited during recording"))
        try:
            data = memoryview(frame).cast("B")
        except (TypeError, ValueError) as exc:
            raise RecorderError("recording frame is not a contiguous byte buffer") from exc
        expected = self.width * self.height * 3
        if len(data) != expected:
            raise RecorderError(f"recording frame has {len(data)} bytes; expected {expected}")
        try:
            while data:
                written = process.stdin.write(data)
                if written is None or written <= 0:
                    raise BrokenPipeError("short write to FFmpeg")
                data = data[written:]
        except (BrokenPipeError, OSError) as exc:
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            self._finish_stderr_capture()
            raise RecorderError(self._failure_message(f"FFmpeg input failed: {exc}")) from exc
        self.frames_written += 1

    def _finish_stderr_capture(self) -> None:
        if self._stderr_thread is not None:
            self._stderr_thread.join(timeout=2)

    def _failure_message(self, prefix: str) -> str:
        tail = b"".join(self._stderr_tail).decode("utf-8", errors="replace").strip()
        if len(tail) > 8000:
            tail = tail[-8000:]
        encoder = f" [encoder={self._encoder}]" if self._encoder else ""
        return f"{prefix}{encoder}: {tail}" if tail else f"{prefix}{encoder}"

    def stop(self) -> Path:
        process = self._process
        if process is None:
            raise RecorderError("recording has not started")
        self._process = None
        if process.stdin is not None:
            try:
                process.stdin.close()
            except OSError:
                pass
        try:
            return_code = process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)
            self._finish_stderr_capture()
            raise RecorderError("FFmpeg did not finish the recording within 30 seconds")
        self._finish_stderr_capture()
        if process.stderr is not None:
            try:
                process.stderr.close()
            except OSError:
                pass
        if return_code != 0:
            try:
                self.path.unlink(missing_ok=True)
            except OSError:
                pass
            raise RecorderError(self._failure_message(f"FFmpeg exited with code {return_code}"))
        try:
            info = self.path.lstat()
        except OSError as exc:
            raise RecorderError(f"FFmpeg did not create the recording: {exc}") from exc
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_size <= 0:
            raise RecorderError("FFmpeg produced an invalid recording file")
        return self.path
PY

chmod 600 "$PATCH_FILE"
"$GUI_PY" -m py_compile "$PATCH_FILE"
"$BACKEND_PY" -m py_compile "$PATCH_FILE"

GUI_PACKAGE="$($GUI_PY -I - <<'PY'
from pathlib import Path
import secure_rtv
print(Path(secure_rtv.__file__).resolve().parent)
PY
)"
BACKEND_PACKAGE="$($BACKEND_PY -I - <<'PY'
from pathlib import Path
import secure_rtv
print(Path(secure_rtv.__file__).resolve().parent)
PY
)"

for destination in \
  "$SOURCE_DIR/recorder.py" \
  "$GUI_PACKAGE/recorder.py" \
  "$BACKEND_PACKAGE/recorder.py"; do
  [[ -f "$destination" && ! -L "$destination" ]] || fail "unsafe or missing recorder module: $destination"
  cp -a "$destination" "$BACKUP_DIR/$(printf '%s' "$destination" | sed 's#/#_#g').bak"
  install -m 600 "$PATCH_FILE" "$destination"
done

printf '\n==> Recorder modules synchronized\n'
sha256sum \
  "$SOURCE_DIR/recorder.py" \
  "$GUI_PACKAGE/recorder.py" \
  "$BACKEND_PACKAGE/recorder.py"

printf '\n==> Confirming host FFmpeg encoders\n'
/usr/bin/ffmpeg -hide_banner -encoders 2>/dev/null | grep -E '(^| )libx264( |$)|(^| )mpeg4( |$)' || true

printf '\n==> Verifying the mandatory runtime sandbox\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.verify

printf '\n==> Retesting authenticated IPC, live prompting, and recording\n'
set +e
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.self_test
status=$?
set -e
if [[ $status -ne 0 ]]; then
  printf '\nThe repaired recorder produced a detailed FFmpeg error above.\n' >&2
  printf 'Backups are preserved in: %s\n' "$BACKUP_DIR" >&2
  exit "$status"
fi

printf '\nSecure RTV FFmpeg recording repair PASSED.\n'
printf 'Backups: %s\n' "$BACKUP_DIR"
printf 'Next command: %q\n' "$ROOT/scripts/run_mock.sh"
