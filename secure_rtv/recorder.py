from __future__ import annotations

import queue
import shutil
import stat
import subprocess
import threading
from pathlib import Path

import numpy as np

_MAX_STDERR_BYTES = 64 * 1024


class RecorderError(RuntimeError):
    """Raised when the sandboxed FFmpeg encoder fails."""


class FFmpegRecorder:
    def __init__(self, path: Path, width: int, height: int, fps: int) -> None:
        self.path = Path(path)
        self.width = width
        self.height = height
        self.fps = fps
        self.frames_written = 0
        self._process: subprocess.Popen[bytes] | None = None
        self._queue: queue.Queue[bytes | None] = queue.Queue(maxsize=48)
        self._writer_thread: threading.Thread | None = None
        self._stderr_thread: threading.Thread | None = None
        self._stderr = bytearray()
        self._stderr_lock = threading.Lock()
        self._error: BaseException | None = None

    def start(self) -> None:
        if self._process is not None:
            raise RecorderError("recorder is already running")
        ffmpeg = shutil.which("ffmpeg")
        if ffmpeg is None:
            raise RecorderError("ffmpeg is not installed inside the runtime sandbox")
        if not self.path.is_absolute():
            raise RecorderError("recording destination must be an absolute path")
        parent_raw = self.path.parent
        try:
            parent_info = parent_raw.lstat()
        except OSError as exc:
            raise RecorderError("recording destination directory is missing") from exc
        if parent_raw.is_symlink() or not stat.S_ISDIR(parent_info.st_mode):
            raise RecorderError("recording destination directory is not a real directory")
        if self.path.exists() or self.path.is_symlink():
            raise RecorderError("recording destination already exists")
        command = [
            ffmpeg,
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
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
            "libx264",
            "-preset",
            "veryfast",
            "-crf",
            "18",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            "-n",
            str(self.path),
        ]
        try:
            self._process = subprocess.Popen(
                command,
                stdin=subprocess.PIPE,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                close_fds=True,
            )
        except OSError as exc:
            raise RecorderError(f"could not start ffmpeg: {exc}") from exc
        self._stderr_thread = threading.Thread(
            target=self._drain_stderr,
            name="ffmpeg-stderr",
            daemon=True,
        )
        self._writer_thread = threading.Thread(
            target=self._writer,
            name="ffmpeg-writer",
            daemon=True,
        )
        # Drain stderr before feeding frames so a verbose early failure can
        # never block FFmpeg on a full pipe.
        self._stderr_thread.start()
        self._writer_thread.start()

    def write(self, frame: np.ndarray) -> None:
        if self._process is None or self._writer_thread is None:
            raise RecorderError("recorder is not running")
        if self._error is not None:
            raise RecorderError(f"ffmpeg writer failed: {self._error}")
        if frame.dtype != np.uint8 or frame.shape != (self.height, self.width, 3):
            raise RecorderError("recorder received an invalid frame")
        try:
            self._queue.put(frame.tobytes(order="C"), timeout=3.0)
        except queue.Full as exc:
            raise RecorderError("recording encoder could not keep up with generation") from exc
        self.frames_written += 1

    def stop(self) -> Path:
        process = self._process
        writer = self._writer_thread
        stderr_thread = self._stderr_thread
        if process is None or writer is None or stderr_thread is None:
            raise RecorderError("recorder is not running")
        try:
            self._queue.put(None, timeout=3.0)
        except queue.Full as exc:
            process.kill()
            self._finish_process(process, stderr_thread)
            raise RecorderError("recording queue did not drain") from exc
        writer.join(timeout=30.0)
        if writer.is_alive():
            process.kill()
            self._finish_process(process, stderr_thread)
            raise RecorderError("ffmpeg writer did not stop")
        try:
            return_code = process.wait(timeout=30.0)
        except subprocess.TimeoutExpired as exc:
            process.kill()
            self._finish_process(process, stderr_thread)
            raise RecorderError("ffmpeg did not exit") from exc
        stderr_thread.join(timeout=3.0)
        if process.stderr is not None:
            try:
                process.stderr.close()
            except OSError:
                pass
        self._process = None
        self._writer_thread = None
        self._stderr_thread = None
        if self._error is not None:
            raise RecorderError(f"ffmpeg writer failed: {self._error}")
        if return_code != 0:
            detail = self._stderr_text()
            raise RecorderError(f"ffmpeg exited with code {return_code}: {detail[:2000]}")
        try:
            info = self.path.lstat()
        except OSError as exc:
            raise RecorderError("ffmpeg did not create the recording") from exc
        if self.path.is_symlink() or not stat.S_ISREG(info.st_mode) or info.st_size <= 0:
            raise RecorderError("ffmpeg created an invalid recording")
        return self.path

    def _finish_process(
        self,
        process: subprocess.Popen[bytes],
        stderr_thread: threading.Thread,
    ) -> None:
        try:
            process.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        stderr_thread.join(timeout=3.0)
        if process.stderr is not None:
            try:
                process.stderr.close()
            except OSError:
                pass
        self._process = None
        self._writer_thread = None
        self._stderr_thread = None

    def _writer(self) -> None:
        process = self._process
        if process is None or process.stdin is None:
            self._error = RecorderError("ffmpeg stdin is unavailable")
            return
        try:
            while True:
                item = self._queue.get()
                if item is None:
                    break
                process.stdin.write(item)
            process.stdin.close()
        except BaseException as exc:
            self._error = exc
            try:
                process.stdin.close()
            except OSError:
                pass

    def _drain_stderr(self) -> None:
        process = self._process
        if process is None or process.stderr is None:
            return
        try:
            while True:
                chunk = process.stderr.read(4096)
                if not chunk:
                    return
                with self._stderr_lock:
                    remaining = _MAX_STDERR_BYTES - len(self._stderr)
                    if remaining > 0:
                        self._stderr.extend(chunk[:remaining])
        except OSError:
            return

    def _stderr_text(self) -> str:
        with self._stderr_lock:
            data = bytes(self._stderr)
        return data.decode("utf-8", errors="replace").strip()
