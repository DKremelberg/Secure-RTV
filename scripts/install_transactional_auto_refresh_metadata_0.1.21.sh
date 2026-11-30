#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE_PACKAGE="$ROOT/secure_rtv"
GUI_PACKAGE="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv"
BACKEND_PACKAGE="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-auto-refresh-metadata-$STAMP"
WORK="$ROOT/.build-cache/auto-refresh-metadata-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
EXPECTED_BACKEND_KREA_SHA="d2c3f35497c345a8fda19e456f1f142934dcbe902a5249f2c587e83831ff359b"
EXPECTED_RECORDER_SHA="c0e813e813d246aca6c92c6b354d36af96a820ef992f563463dc99c3ad524c81"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional auto-refresh/metadata install failed: %s\n' "$*" >&2
  exit 1
}

declare -a RELATIVE_FILES=(
  "app.py"
  "worker.py"
  "backend_krea.py"
  "recorder.py"
)

declare -a PACKAGES=(
  "$SOURCE_PACKAGE"
  "$GUI_PACKAGE"
  "$BACKEND_PACKAGE"
)

declare -a TARGETS=()
declare -a BACKUP_NAMES=()
for package_index in "${!PACKAGES[@]}"; do
  package="${PACKAGES[$package_index]}"
  case "$package_index" in
    0) label="source" ;;
    1) label="gui" ;;
    2) label="backend" ;;
    *) fail "internal package-index error" ;;
  esac
  for relative in "${RELATIVE_FILES[@]}"; do
    TARGETS+=("$package/$relative")
    BACKUP_NAMES+=("$label-$relative")
  done
done

atomic_copy() {
  local source="$1"
  local destination="$2"
  /usr/bin/python3 - "$source" "$destination" <<'PY'
from __future__ import annotations

import os
from pathlib import Path
import shutil
import stat
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
if not source.is_file() or source.is_symlink():
    raise SystemExit(f"unsafe source file: {source}")
if not destination.is_file() or destination.is_symlink():
    raise SystemExit(f"unsafe destination file: {destination}")

mode = stat.S_IMODE(destination.stat().st_mode)
temporary = destination.with_name(
    f".{destination.name}.secure-rtv-new-{os.getpid()}"
)
try:
    with source.open("rb") as input_stream, temporary.open("xb") as output_stream:
        shutil.copyfileobj(input_stream, output_stream, length=1024 * 1024)
        output_stream.flush()
        os.fsync(output_stream.fileno())
    os.chmod(temporary, mode)
    os.replace(temporary, destination)
    directory_fd = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
PY
}

restore_checkpoint() {
  printf '\n==> Restoring the previous known-good Secure RTV files\n' >&2
  local index
  for index in "${!TARGETS[@]}"; do
    atomic_copy "$CHECKPOINT/${BACKUP_NAMES[$index]}" "${TARGETS[$index]}"
    printf 'RESTORE  %s\n' "${TARGETS[$index]}" >&2
  done
  printf 'Known-good restoration completed from:\n  %s\n' "$CHECKPOINT" >&2
}

on_exit() {
  local code=$?
  if (( code != 0 && ROLLBACK_ARMED == 1 && INSTALL_COMMITTED == 0 )); then
    set +e
    restore_checkpoint
    local rollback_code=$?
    set -e
    if (( rollback_code != 0 )); then
      printf '\nAUTOMATIC ROLLBACK ALSO FAILED.\n' >&2
      printf 'Preserve this checkpoint and do not make further changes:\n  %s\n' "$CHECKPOINT" >&2
    else
      printf '\nThe update failed, so the previous working Secure RTV files were restored automatically.\n' >&2
    fi
  fi
  exit "$code"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\n==> Confirming Secure RTV is closed\n'
RUNNING="$(
  ps -eo pid=,args= |
    awk -v root="$ROOT" '
      index($0, root) &&
      ($0 ~ /secure_rtv[.]app/ || $0 ~ /secure_rtv[.]worker/) {
        print
      }
    '
)"
if [[ -n "$RUNNING" ]]; then
  printf '%s\n' "$RUNNING" >&2
  fail "close Secure RTV before applying this transactional update"
fi

printf '\n==> Validating the current 0.1.19 known-good baseline\n'
[[ -x "$GUI_PY" ]] || fail "GUI interpreter is missing: $GUI_PY"
[[ -x "$BACKEND_PY" ]] || fail "backend interpreter is missing: $BACKEND_PY"
[[ -x "$ROOT/scripts/verify_sandbox.sh" ]] ||
  fail "sandbox verifier is missing"
[[ -x "$ROOT/scripts/self_test.sh" ]] ||
  fail "mock self-test is missing"
[[ -x /usr/bin/ffmpeg && -x /usr/bin/ffprobe ]] ||
  fail "FFmpeg and ffprobe are required"

for target in "${TARGETS[@]}"; do
  [[ -f "$target" && ! -L "$target" ]] ||
    fail "required regular file is missing or is a symlink: $target"
  [[ -r "$target" && -w "$target" ]] ||
    fail "required file is not readable and writable: $target"
done

for relative in "${RELATIVE_FILES[@]}"; do
  source_hash="$(sha256sum "$SOURCE_PACKAGE/$relative" | awk '{print $1}')"
  gui_hash="$(sha256sum "$GUI_PACKAGE/$relative" | awk '{print $1}')"
  backend_hash="$(sha256sum "$BACKEND_PACKAGE/$relative" | awk '{print $1}')"
  [[ "$source_hash" == "$gui_hash" && "$source_hash" == "$backend_hash" ]] ||
    fail "the three $relative copies are not synchronized; no changes were made"
done

[[ "$(sha256sum "$SOURCE_PACKAGE/backend_krea.py" | awk '{print $1}')" == "$EXPECTED_BACKEND_KREA_SHA" ]] ||
  fail "backend_krea.py is not the expected known-good baseline"
[[ "$(sha256sum "$SOURCE_PACKAGE/recorder.py" | awk '{print $1}')" == "$EXPECTED_RECORDER_SHA" ]] ||
  fail "recorder.py is not the expected known-good baseline"

for token in \
  'self.preview_frames: deque[QImage] = deque(maxlen=16)' \
  'self.preview_timer.setTimerType(Qt.TimerType.PreciseTimer)' \
  'def _display_next_frame(self) -> None:' \
  'self.kv_spin.setRange(2, 8)'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/app.py" ||
    fail "the installed GUI is not the successful 0.1.19 preview baseline: $token"
done

for token in \
  'def validate_start(raw: dict[str, Any]) -> dict[str, object]:' \
  'backend.generate_one()' \
  'recorder = FFmpegRecorder(path, active_width, active_height, active_fps)'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/worker.py" ||
    fail "the installed worker baseline does not contain the expected token: $token"
done

"$ROOT/scripts/verify_sandbox.sh"

printf '\n==> Creating a named known-good checkpoint\n'
mkdir -p "$CHECKPOINT"
for index in "${!TARGETS[@]}"; do
  cp --preserve=mode,timestamps \
    "${TARGETS[$index]}" \
    "$CHECKPOINT/${BACKUP_NAMES[$index]}"
done
(
  cd "$CHECKPOINT"
  sha256sum "${BACKUP_NAMES[@]}" > SHA256SUMS
  sha256sum --check SHA256SUMS
)

cat > "$CHECKPOINT/restore-known-good.sh" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

CHECKPOINT="$CHECKPOINT"

declare -a SOURCES=(
$(for name in "${BACKUP_NAMES[@]}"; do printf '  "$CHECKPOINT/%s"\n' "$name"; done)
)

declare -a DESTINATIONS=(
$(for target in "${TARGETS[@]}"; do printf '  "%s"\n' "$target"; done)
)

cd "\$CHECKPOINT"
sha256sum --check SHA256SUMS

for index in "\${!SOURCES[@]}"; do
  /usr/bin/python3 - "\${SOURCES[\$index]}" "\${DESTINATIONS[\$index]}" <<'PY'
from pathlib import Path
import os
import shutil
import stat
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
if not source.is_file() or source.is_symlink():
    raise SystemExit(f"unsafe checkpoint source: {source}")
if not destination.is_file() or destination.is_symlink():
    raise SystemExit(f"unsafe restore destination: {destination}")
mode = stat.S_IMODE(destination.stat().st_mode)
temporary = destination.with_name(f".{destination.name}.restore-{os.getpid()}")
try:
    with source.open("rb") as src, temporary.open("xb") as dst:
        shutil.copyfileobj(src, dst, length=1024 * 1024)
        dst.flush()
        os.fsync(dst.fileno())
    os.chmod(temporary, mode)
    os.replace(temporary, destination)
finally:
    try:
        temporary.unlink()
    except FileNotFoundError:
        pass
PY
  printf 'RESTORE  %s\n' "\${DESTINATIONS[\$index]}"
done

printf '\nKnown-good Secure RTV files restored.\n'
EOF
chmod 700 "$CHECKPOINT/restore-known-good.sh"

printf 'Known-good checkpoint:\n  %s\n' "$CHECKPOINT"
printf 'Manual one-command restoration:\n  %s\n' "$CHECKPOINT/restore-known-good.sh"

printf '\n==> Building the candidate package away from the live installation\n'
mkdir -p "$CANDIDATE_PARENT"
cp -a "$GUI_PACKAGE" "$CANDIDATE_PACKAGE"
find "$CANDIDATE_PACKAGE" -type d -name __pycache__ -prune -exec rm -rf -- {} +
find "$CANDIDATE_PACKAGE" -type f \
  \( -name '*.pyc' -o -name '*.pyo' \) -delete
for relative in "${RELATIVE_FILES[@]}"; do
  cp "$SOURCE_PACKAGE/$relative" "$CANDIDATE_PACKAGE/$relative"
done

printf '\n==> Installing the candidate auto-refresh backend adapter\n'
cat > "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
from __future__ import annotations

import asyncio
import gc
import logging
import os
import random
import sys
from pathlib import Path
from typing import Callable

import numpy as np
from PIL import Image, ImageOps

log = logging.getLogger(__name__)


class KreaBackend:
    '''Adapter around Krea Realtime 14B's in-process GenerationSession.

    Automatic refresh recreates only the autoregressive generation session.
    The already-loaded model objects stay resident on the GPU. The latest
    generated RGB frame becomes the new start-frame anchor, which clears the
    KV, cross-attention, latent, and streaming VAE state without splitting the
    worker-side recording.
    '''

    _TIMELINE_FPS = 24
    _TIMELINE_FRAMES_PER_BLOCK = 12

    def __init__(
        self,
        backend_root: Path,
        model_folder: Path,
        config_path: Path,
        frame_callback: Callable[[np.ndarray], None],
    ) -> None:
        self.backend_root = backend_root
        self.model_folder = model_folder
        self.config_path = config_path
        self.frame_callback = frame_callback
        self._module = None
        self._models = None
        self._config = None
        self._session = None
        self._finished = True

        self._width = 832
        self._height = 480
        self._current_prompt = ""
        self._seed = 0
        self._steps = 4
        self._kv_frames = 3
        self._total_blocks = 0
        self._blocks_generated = 0
        self._latest_frame: np.ndarray | None = None
        self._auto_refresh_enabled = False
        self._auto_refresh_target_frames = 0
        self._frames_since_refresh = 0
        self._refresh_count = 0

    def load(self) -> None:
        os.environ["MODEL_FOLDER"] = str(self.model_folder)
        os.environ.setdefault("DO_COMPILE", "false")
        os.environ.setdefault("HF_HUB_OFFLINE", "1")
        os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
        os.chdir(self.backend_root)
        sys.path.insert(0, str(self.backend_root))

        import release_server as upstream  # type: ignore[import-not-found]

        self._module = upstream
        self._config = upstream.load_merge_config(str(self.config_path))
        self._models = upstream.load_all(self._config)

    def _new_session(self, start_frame: Image.Image | None) -> None:
        if self._module is None or self._models is None or self._config is None:
            raise RuntimeError("backend has not been loaded")

        remaining_blocks = max(1, self._total_blocks - self._blocks_generated)
        params = self._module.GenerateParams(
            prompt=self._current_prompt,
            width=self._width,
            height=self._height,
            seed=self._seed,
            strength=1.0,
            kv_cache_num_frames=self._kv_frames,
            num_blocks=max(8, remaining_blocks),
            num_denoising_steps=self._steps,
            timestep_shift=5.0,
            block_on_frame=False,
            input_video=None,
            start_frame=start_frame,
        )

        def on_frames(tensor, frame_ids, event) -> None:  # noqa: ANN001
            del frame_ids
            event.synchronize()
            cpu = tensor.detach().float().cpu()
            cpu = cpu.add(1.0).mul(0.5).clamp(0.0, 1.0)
            frames = (
                cpu[0]
                .permute(0, 2, 3, 1)
                .mul(255.0)
                .round()
                .to(dtype=self._module.torch.uint8)
                .numpy()
            )
            for frame in frames:
                contiguous = np.ascontiguousarray(frame)
                self._latest_frame = contiguous.copy()
                self._frames_since_refresh += 1
                self.frame_callback(contiguous)

        self._session = self._module.GenerationSession(
            params=params,
            config=self._config,
            frame_callback=on_frames,
            models=self._models,
        )
        self._frames_since_refresh = 0

    def start(self, options: dict[str, object], input_root: Path) -> None:
        if self._module is None or self._models is None or self._config is None:
            raise RuntimeError("backend has not been loaded")

        self.stop()

        width = int(options.get("width", 832))
        height = int(options.get("height", 480))
        if (width, height) != (832, 480):
            raise ValueError("the first release supports only 832x480")

        prompt = str(options.get("prompt", "")).strip()
        mode = str(options.get("mode", "text"))
        if mode == "image" and not prompt:
            prompt = "natural coherent motion, preserve the subject, appearance, and composition"

        duration_seconds = int(options.get("duration_seconds", 300))
        fps = int(options.get("fps", self._TIMELINE_FPS))
        total_blocks = max(
            8,
            (
                duration_seconds * fps
                + self._TIMELINE_FRAMES_PER_BLOCK
                - 1
            )
            // self._TIMELINE_FRAMES_PER_BLOCK,
        )

        self._width = width
        self._height = height
        self._current_prompt = prompt
        self._seed = int(
            options.get(
                "seed",
                random.SystemRandom().randrange(0, 2**24),
            )
        )
        self._steps = int(options.get("steps", 4))
        self._kv_frames = int(options.get("kv_cache_frames", 3))
        self._total_blocks = total_blocks
        self._blocks_generated = 0
        self._latest_frame = None
        self._refresh_count = 0
        self._auto_refresh_enabled = bool(
            options.get("auto_refresh_enabled", True)
        )
        refresh_seconds = int(
            options.get("auto_refresh_video_seconds", 5)
        )
        self._auto_refresh_target_frames = (
            refresh_seconds * self._TIMELINE_FPS
        )
        self._frames_since_refresh = 0

        initial_image: Image.Image | None = None
        if mode == "image":
            image_name = options.get("image_name")
            if not isinstance(image_name, str) or Path(image_name).name != image_name:
                raise ValueError("image mode requires a confined image file")
            image_path = (input_root / image_name).resolve(strict=True)
            image_path.relative_to(input_root.resolve(strict=True))
            Image.MAX_IMAGE_PIXELS = 50_000_000
            with Image.open(image_path) as source_image:
                initial_image = ImageOps.fit(
                    source_image.convert("RGB"),
                    (width, height),
                    method=Image.Resampling.LANCZOS,
                )

        self._new_session(initial_image)
        self._finished = False

    def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:
        self._current_prompt = prompt
        if self._session is None or self._models is None:
            return
        self._session.params.prompt = prompt
        if self._session.current_prompt_embeds is None:
            return
        self._session.interpolate_prompt_embeds(
            self._models,
            prompt,
            max(2, interpolation_blocks),
        )

    def _refresh_due(self) -> bool:
        if (
            not self._auto_refresh_enabled
            or self._session is None
            or self._latest_frame is None
            or self._frames_since_refresh < self._auto_refresh_target_frames
        ):
            return False
        # Do not cut across an active live-prompt blend. Refresh at the first
        # block boundary after the interpolated embeddings have been consumed.
        return not bool(
            getattr(self._session, "interpolated_prompt_embeds", [])
        )

    def _refresh_from_latest_frame(self) -> bool:
        if not self._refresh_due() or self._latest_frame is None:
            return False

        anchor = Image.fromarray(self._latest_frame.copy(), mode="RGB")
        old_session = self._session
        if old_session is not None:
            old_session.dispose()
        self._session = None
        del old_session
        gc.collect()

        self._refresh_count += 1
        self._new_session(anchor)
        log.info(
            "Automatically refreshed streaming state from the latest frame "
            "(refresh %d)",
            self._refresh_count,
        )
        return True

    def stop(self) -> None:
        if self._session is not None:
            self._session.dispose()
        self._session = None
        self._finished = True

    @property
    def finished(self) -> bool:
        return self._finished or self._blocks_generated >= self._total_blocks

    def generate_one(self) -> int | None:
        if self._session is None or self._models is None:
            raise RuntimeError("no active generation session")
        try:
            self._session.generate_block(self._models)
        except asyncio.CancelledError:
            self._finished = True
            return None

        self._blocks_generated += 1
        if self._blocks_generated >= self._total_blocks:
            self._finished = True
            return None

        if self._refresh_from_latest_frame():
            return self._refresh_count
        return None
PY

printf '\n==> Installing the candidate metadata-aware FFmpeg recorder\n'
cat > "$CANDIDATE_PACKAGE/recorder.py" <<'PY'
from __future__ import annotations

import json
import os
import stat
import subprocess
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any, Mapping


class RecorderError(RuntimeError):
    '''Raised when the bounded FFmpeg recording subprocess fails.'''


class FFmpegRecorder:
    '''Raw-RGB MP4 recorder with final reproducibility metadata remuxing.'''

    _ENCODERS = ("libx264", "mpeg4")
    _MAX_METADATA_JSON_BYTES = 48 * 1024

    def __init__(
        self,
        path: Path,
        width: int,
        height: int,
        fps: int,
        metadata: Mapping[str, Any] | None = None,
    ) -> None:
        self.path = Path(path)
        self.width = width
        self.height = height
        self.fps = fps
        self.frames_written = 0
        self.metadata_warning: str | None = None
        self._metadata: dict[str, Any] = {}
        self.update_metadata(metadata or {})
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

    def update_metadata(self, metadata: Mapping[str, Any]) -> None:
        if not isinstance(metadata, Mapping):
            raise RecorderError("recording metadata must be a mapping")
        merged = dict(self._metadata)
        merged.update(dict(metadata))
        try:
            encoded = json.dumps(
                merged,
                ensure_ascii=False,
                sort_keys=True,
                separators=(",", ":"),
            ).encode("utf-8")
        except (TypeError, ValueError) as exc:
            raise RecorderError(
                f"recording metadata is not JSON serializable: {exc}"
            ) from exc
        if len(encoded) > self._MAX_METADATA_JSON_BYTES:
            raise RecorderError(
                "recording metadata exceeds the 48 KiB safety limit"
            )
        self._metadata = json.loads(encoded.decode("utf-8"))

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
        error = completed.stderr.decode(
            "utf-8", errors="replace"
        ).strip()
        return completed.returncode == 0, error[-8000:]

    def _select_encoder(self) -> str:
        failures: list[str] = []
        for encoder in self._ENCODERS:
            passed, detail = self._probe_encoder(encoder)
            if passed:
                return encoder
            failures.append(
                f"{encoder}: {detail or 'probe exited unsuccessfully'}"
            )
        raise RecorderError(
            "no usable FFmpeg video encoder inside sandbox; "
            + " | ".join(failures)
        )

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
        if (
            self.path.exists()
            or self.path.parent.resolve(strict=True) != self.path.parent
        ):
            raise RecorderError(
                "recording destination is invalid or already exists"
            )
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
            raise RecorderError(
                f"FFmpeg could not start: {exc}"
            ) from exc
        self._stderr_thread = threading.Thread(
            target=self._drain_stderr,
            name="ffmpeg-stderr",
            daemon=True,
        )
        self._stderr_thread.start()
        time.sleep(0.05)
        if self._process.poll() is not None:
            raise RecorderError(
                self._failure_message("FFmpeg exited immediately")
            )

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
            raise RecorderError(
                self._failure_message(
                    "FFmpeg exited during recording"
                )
            )
        try:
            data = memoryview(frame).cast("B")
        except (TypeError, ValueError) as exc:
            raise RecorderError(
                "recording frame is not a contiguous byte buffer"
            ) from exc
        expected = self.width * self.height * 3
        if len(data) != expected:
            raise RecorderError(
                f"recording frame has {len(data)} bytes; "
                f"expected {expected}"
            )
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
            raise RecorderError(
                self._failure_message(
                    f"FFmpeg input failed: {exc}"
                )
            ) from exc
        self.frames_written += 1

    def _finish_stderr_capture(self) -> None:
        if self._stderr_thread is not None:
            self._stderr_thread.join(timeout=2)

    def _failure_message(self, prefix: str) -> str:
        tail = b"".join(self._stderr_tail).decode(
            "utf-8", errors="replace"
        ).strip()
        if len(tail) > 8000:
            tail = tail[-8000:]
        encoder = (
            f" [encoder={self._encoder}]"
            if self._encoder
            else ""
        )
        return (
            f"{prefix}{encoder}: {tail}"
            if tail
            else f"{prefix}{encoder}"
        )

    @staticmethod
    def _tag_value(value: Any) -> str:
        if isinstance(value, bool):
            return "true" if value else "false"
        if isinstance(value, (int, float, str)):
            return str(value)
        return json.dumps(
            value,
            ensure_ascii=False,
            sort_keys=True,
            separators=(",", ":"),
        )

    def _metadata_args(self) -> list[str]:
        metadata_json = json.dumps(
            self._metadata,
            ensure_ascii=False,
            sort_keys=True,
            separators=(",", ":"),
        )
        tags: dict[str, str] = {
            "title": "Secure RTV generation",
            "comment": metadata_json,
            "secure_rtv_parameters_json": metadata_json,
        }
        field_tags = {
            "prompt": "secure_rtv_prompt",
            "seed": "secure_rtv_seed",
            "denoising_steps": "secure_rtv_denoising_steps",
            "context_frames": "secure_rtv_context_frames",
            "prompt_blend_blocks": "secure_rtv_prompt_blend_blocks",
            "maximum_duration_seconds":
                "secure_rtv_maximum_duration_seconds",
            "auto_refresh_enabled":
                "secure_rtv_auto_refresh_enabled",
            "auto_refresh_video_seconds":
                "secure_rtv_auto_refresh_video_seconds",
            "prompt_history": "secure_rtv_prompt_history_json",
        }
        for field, tag in field_tags.items():
            if field in self._metadata:
                tags[tag] = self._tag_value(
                    self._metadata[field]
                )

        arguments: list[str] = []
        for key, value in tags.items():
            if "\x00" in key or "\x00" in value:
                raise RecorderError(
                    "recording metadata may not contain NUL characters"
                )
            arguments.extend(["-metadata", f"{key}={value}"])
        return arguments

    def _apply_metadata(self) -> None:
        temporary = self.path.with_name(
            f".{self.path.stem}.metadata-{os.getpid()}.mp4"
        )
        try:
            temporary.unlink(missing_ok=True)
            command = [
                "/usr/bin/ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                "-nostdin",
                "-n",
                "-i",
                str(self.path),
                "-map",
                "0:v:0",
                "-c",
                "copy",
                "-map_metadata",
                "0",
                *self._metadata_args(),
                "-movflags",
                "+faststart+use_metadata_tags",
                "-f",
                "mp4",
                str(temporary),
            ]
            completed = subprocess.run(
                command,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                timeout=120,
                check=False,
                close_fds=True,
                env=self._environment(),
            )
            if completed.returncode != 0:
                detail = completed.stderr.decode(
                    "utf-8", errors="replace"
                ).strip()
                raise RecorderError(
                    "metadata remux failed: "
                    + (detail[-4000:] or "unknown FFmpeg error")
                )
            info = temporary.lstat()
            if (
                stat.S_ISLNK(info.st_mode)
                or not stat.S_ISREG(info.st_mode)
                or info.st_size <= 0
            ):
                raise RecorderError(
                    "metadata remux produced an invalid MP4"
                )
            os.replace(temporary, self.path)
        except (OSError, subprocess.TimeoutExpired, RecorderError) as exc:
            self.metadata_warning = str(exc)
            try:
                temporary.unlink(missing_ok=True)
            except OSError:
                pass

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
            raise RecorderError(
                "FFmpeg did not finish the recording within 30 seconds"
            )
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
            raise RecorderError(
                self._failure_message(
                    f"FFmpeg exited with code {return_code}"
                )
            )
        try:
            info = self.path.lstat()
        except OSError as exc:
            raise RecorderError(
                f"FFmpeg did not create the recording: {exc}"
            ) from exc
        if (
            stat.S_ISLNK(info.st_mode)
            or not stat.S_ISREG(info.st_mode)
            or info.st_size <= 0
        ):
            raise RecorderError(
                "FFmpeg produced an invalid recording file"
            )
        self._apply_metadata()
        return self.path
PY

printf '\n==> Patching the candidate worker for refresh controls and final MP4 metadata\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/worker.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

# Extend validated start options.
old = '''    result: dict[str, object] = {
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
'''
new = '''    auto_refresh_enabled = raw.get("auto_refresh_enabled", True)
    if not isinstance(auto_refresh_enabled, bool):
        raise ValidationError("auto_refresh_enabled must be true or false")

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
            raw.get("kv_cache_frames", 3), "kv_cache_frames", 2, 8
        ),
        "prompt_blend_blocks": bounded_int(
            raw.get("prompt_blend_blocks", 4),
            "prompt_blend_blocks",
            2,
            12,
        ),
        "auto_refresh_enabled": auto_refresh_enabled,
        "auto_refresh_video_seconds": bounded_int(
            raw.get("auto_refresh_video_seconds", 5),
            "auto_refresh_video_seconds",
            2,
            60,
        ),
    }
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker start-validation anchor mismatch; no candidate changes made"
    )
text = text.replace(old, new, 1)

old = '''    total_frame_count = 0
    interval_frame_count = 0
    metric_start = time.monotonic()

    def stop_recording() -> None:
'''
new = '''    total_frame_count = 0
    interval_frame_count = 0
    metric_start = time.monotonic()
    generation_started = time.monotonic()
    active_options: dict[str, object] = {}
    current_prompt = ""
    prompt_history: list[dict[str, object]] = []
    refresh_history: list[dict[str, object]] = []
    recording_start_frame = 0
    prompt_history_truncated = False
    refresh_history_truncated = False

    def recording_metadata() -> dict[str, object]:
        return {
            "software": "Secure RTV",
            "secure_rtv_version": __version__,
            "model": "Krea Realtime Video 14B",
            "mode": active_options.get("mode", "text"),
            "width": active_width,
            "height": active_height,
            "recording_fps": active_fps,
            "denoising_steps": active_options.get("steps"),
            "context_frames": active_options.get("kv_cache_frames"),
            "prompt_blend_blocks": active_options.get(
                "prompt_blend_blocks"
            ),
            "maximum_duration_seconds": active_options.get(
                "duration_seconds"
            ),
            "seed": active_options.get("seed"),
            "prompt": current_prompt,
            "initial_prompt": (
                prompt_history[0]["prompt"]
                if prompt_history
                else current_prompt
            ),
            "prompt_history": list(prompt_history),
            "prompt_history_truncated": prompt_history_truncated,
            "auto_refresh_enabled": active_options.get(
                "auto_refresh_enabled", True
            ),
            "auto_refresh_video_seconds": active_options.get(
                "auto_refresh_video_seconds", 5
            ),
            "auto_refresh_events": list(refresh_history),
            "auto_refresh_history_truncated":
                refresh_history_truncated,
            "recording_start_frame": recording_start_frame,
            "generated_frames_at_metadata_write":
                total_frame_count,
        }

    def refresh_recorder_metadata() -> None:
        if recorder is not None:
            try:
                recorder.update_metadata(
                    recording_metadata()
                )
            except RecorderError as exc:
                recorder.metadata_warning = (
                    "metadata update was skipped: "
                    + str(exc)
                )
                writer.send(
                    {
                        "type": "error",
                        "message": (
                            "recording continues, but its "
                            "reproducibility metadata is "
                            "currently incomplete: "
                            + str(exc)
                        ),
                    }
                )

    def stop_recording() -> None:
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker state anchor mismatch; no candidate changes made"
    )
text = text.replace(old, new, 1)

old = '''        current = recorder
        try:
            path = current.stop()
            writer.send(
'''
new = '''        current = recorder
        try:
            try:
                current.update_metadata(
                    recording_metadata()
                )
            except RecorderError as exc:
                current.metadata_warning = (
                    "final metadata update was skipped: "
                    + str(exc)
                )
            path = current.stop()
            if current.metadata_warning:
                writer.send(
                    {
                        "type": "error",
                        "message": (
                            "recording was saved, but reproducibility "
                            "metadata could not be embedded: "
                            + current.metadata_warning
                        ),
                    }
                )
            writer.send(
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker stop-recording anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''    def start_recording(raw_name: object) -> None:
        nonlocal recorder
        if recorder is not None:
            return
'''
new = '''    def start_recording(raw_name: object) -> None:
        nonlocal recorder, recording_start_frame
        if recorder is not None:
            return
        recording_start_frame = total_frame_count
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker start-recording declaration anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''        recorder = FFmpegRecorder(path, active_width, active_height, active_fps)
        recorder.start()
'''
new = '''        recorder = FFmpegRecorder(
            path,
            active_width,
            active_height,
            active_fps,
            metadata=recording_metadata(),
        )
        recorder.start()
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker recorder-construction anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''                    if kind == "prompt":
                        prompt = prompt_text(message.header.get("prompt", ""))
                        interpolation = bounded_int(
                            message.header.get("interpolation_blocks", 3),
                            "interpolation_blocks",
                            2,
                            12,
                        )
                        backend.update_prompt(prompt, interpolation)
                        writer.send({"type": "prompt_applied", "prompt": prompt})
'''
new = '''                    if kind == "prompt":
                        prompt = prompt_text(
                            message.header.get("prompt", "")
                        )
                        interpolation = bounded_int(
                            message.header.get(
                                "interpolation_blocks", 3
                            ),
                            "interpolation_blocks",
                            2,
                            12,
                        )
                        current_prompt = prompt
                        active_options[
                            "prompt_blend_blocks"
                        ] = interpolation
                        event = {
                            "frame": total_frame_count,
                            "video_seconds": (
                                total_frame_count / active_fps
                            ),
                            "wall_seconds": (
                                time.monotonic()
                                - generation_started
                            ),
                            "blend_blocks": interpolation,
                            "prompt": prompt,
                        }
                        if len(prompt_history) < 8:
                            prompt_history.append(event)
                        else:
                            prompt_history_truncated = True
                            prompt_history[-1] = event
                        backend.update_prompt(
                            prompt,
                            interpolation,
                        )
                        refresh_recorder_metadata()
                        writer.send(
                            {
                                "type": "prompt_applied",
                                "prompt": prompt,
                            }
                        )
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker prompt-command anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''                if active:
                    backend.generate_one()
                    if backend.finished:
'''
new = '''                if active:
                    refresh_number = backend.generate_one()
                    if refresh_number is not None:
                        refresh_event = {
                            "refresh": int(refresh_number),
                            "frame": total_frame_count,
                            "video_seconds": (
                                total_frame_count / active_fps
                            ),
                            "wall_seconds": (
                                time.monotonic()
                                - generation_started
                            ),
                        }
                        if len(refresh_history) < 128:
                            refresh_history.append(
                                refresh_event
                            )
                        else:
                            refresh_history_truncated = True
                            refresh_history[-1] = (
                                refresh_event
                            )
                        refresh_recorder_metadata()
                        writer.send(
                            {
                                "type": "status",
                                "state": "generating",
                                "message": (
                                    "Temporal state refreshed "
                                    f"automatically ({refresh_number})"
                                ),
                            }
                        )
                    if backend.finished:
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker generate-one anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''            if kind == "start":
                options = validate_start(message.header)
                active_width = int(options["width"])
                active_height = int(options["height"])
                active_fps = int(options["fps"])
                backend.start(options, input_root)
                active = True
                total_frame_count = 0
                interval_frame_count = 0
                metric_start = time.monotonic()
'''
new = '''            if kind == "start":
                options = validate_start(message.header)
                active_width = int(options["width"])
                active_height = int(options["height"])
                active_fps = int(options["fps"])
                active_options = dict(options)
                current_prompt = str(options["prompt"])
                prompt_history = [
                    {
                        "frame": 0,
                        "video_seconds": 0.0,
                        "wall_seconds": 0.0,
                        "blend_blocks": int(
                            options["prompt_blend_blocks"]
                        ),
                        "prompt": current_prompt,
                    }
                ]
                refresh_history = []
                prompt_history_truncated = False
                refresh_history_truncated = False
                recording_start_frame = 0
                generation_started = time.monotonic()
                backend.start(options, input_root)
                active = True
                total_frame_count = 0
                interval_frame_count = 0
                metric_start = time.monotonic()
'''
if text.count(old) != 1:
    raise SystemExit(
        "worker generation-start anchor mismatch"
    )
text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
PY

printf '\n==> Patching the candidate GUI with automatic-refresh controls\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/app.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

old = '''        self.duration_spin.setSuffix(" s")
        settings_form.addRow("Maximum duration", self.duration_spin)

        seed_row = QWidget()
'''
new = '''        self.duration_spin.setSuffix(" s")
        settings_form.addRow("Maximum duration", self.duration_spin)

        self.auto_refresh = QCheckBox(
            "Reset accumulated streaming state automatically"
        )
        self.auto_refresh.setChecked(True)
        self.auto_refresh.setToolTip(
            "Re-anchors from the latest frame and clears temporal/VAE "
            "state without stopping the recording."
        )
        settings_form.addRow("Drift prevention", self.auto_refresh)

        self.refresh_interval_spin = QSpinBox()
        self.refresh_interval_spin.setRange(2, 60)
        self.refresh_interval_spin.setValue(5)
        self.refresh_interval_spin.setSuffix(" video s")
        self.refresh_interval_spin.setToolTip(
            "Interval on the 24 fps generated-video timeline, not "
            "wall-clock time."
        )
        settings_form.addRow(
            "Refresh interval",
            self.refresh_interval_spin,
        )

        seed_row = QWidget()
'''
if text.count(old) != 1:
    raise SystemExit(
        "GUI generation-controls anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''            "duration_seconds": self.duration_spin.value(),
            "kv_cache_frames": self.kv_spin.value(),
            "record": self.auto_record.isChecked(),
'''
new = '''            "duration_seconds": self.duration_spin.value(),
            "kv_cache_frames": self.kv_spin.value(),
            "prompt_blend_blocks":
                self.interpolation_spin.value(),
            "auto_refresh_enabled":
                self.auto_refresh.isChecked(),
            "auto_refresh_video_seconds":
                self.refresh_interval_spin.value(),
            "record": self.auto_record.isChecked(),
'''
if text.count(old) != 1:
    raise SystemExit(
        "GUI start-message anchor mismatch"
    )
text = text.replace(old, new, 1)

old = '''            self.seed_button,
            self.auto_record,
        ):
'''
new = '''            self.seed_button,
            self.auto_refresh,
            self.refresh_interval_spin,
            self.auto_record,
        ):
'''
if text.count(old) != 1:
    raise SystemExit(
        "GUI control-state anchor mismatch"
    )
text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
PY

printf '\n==> Running static checks against all candidate modules\n'
/usr/bin/python3 - \
  "$CANDIDATE_PACKAGE/app.py" \
  "$CANDIDATE_PACKAGE/worker.py" \
  "$CANDIDATE_PACKAGE/backend_krea.py" \
  "$CANDIDATE_PACKAGE/recorder.py" <<'PY'
import ast
from pathlib import Path
import sys

for raw in sys.argv[1:]:
    path = Path(raw)
    ast.parse(
        path.read_text(encoding="utf-8"),
        filename=str(path),
    )
    print("PASS syntax:", path)
PY

printf '\n==> Testing validation and auto-refresh scheduling in the real backend environment\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
"$BACKEND_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from __future__ import annotations

from pathlib import Path
from types import SimpleNamespace
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

import numpy as np

from secure_rtv.backend_krea import KreaBackend
from secure_rtv.worker import validate_start

validated = validate_start(
    {
        "type": "start",
        "mode": "text",
        "prompt": "metadata and refresh test",
        "width": 832,
        "height": 480,
        "fps": 24,
        "steps": 3,
        "seed": 12345,
        "duration_seconds": 300,
        "kv_cache_frames": 3,
        "prompt_blend_blocks": 5,
        "auto_refresh_enabled": True,
        "auto_refresh_video_seconds": 4,
    }
)
assert validated["prompt_blend_blocks"] == 5
assert validated["auto_refresh_enabled"] is True
assert validated["auto_refresh_video_seconds"] == 4

backend = KreaBackend.__new__(KreaBackend)
backend._auto_refresh_enabled = True
backend._auto_refresh_target_frames = 96
backend._frames_since_refresh = 95
backend._latest_frame = np.zeros((480, 832, 3), dtype=np.uint8)
backend._session = SimpleNamespace(interpolated_prompt_embeds=[])
assert backend._refresh_due() is False
backend._frames_since_refresh = 96
assert backend._refresh_due() is True
backend._session.interpolated_prompt_embeds = [object()]
assert backend._refresh_due() is False

print("PASS new start-option validation")
print("PASS generated-video refresh scheduling")
print("PASS active prompt blends postpone refresh")
PY

printf '\n==> Testing MP4 reproducibility metadata with real FFmpeg/ffprobe\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$GUI_PY" -B -I - "$CANDIDATE_PARENT" "$WORK" <<'PY'
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys

candidate_parent = Path(sys.argv[1])
work = Path(sys.argv[2])
sys.path.insert(0, str(candidate_parent))

import numpy as np

from secure_rtv.recorder import FFmpegRecorder

output = work / "metadata-test.mp4"
recorder = FFmpegRecorder(
    output,
    16,
    16,
    24,
    metadata={
        "prompt": "A precise café portrait",
        "seed": 424242,
        "denoising_steps": 4,
        "context_frames": 3,
        "prompt_blend_blocks": 4,
        "maximum_duration_seconds": 300,
        "auto_refresh_enabled": True,
        "auto_refresh_video_seconds": 5,
        "prompt_history": [
            {
                "frame": 0,
                "prompt": "A precise café portrait",
            }
        ],
    },
)
recorder.start()
for index in range(8):
    frame = np.full(
        (16, 16, 3),
        index * 20,
        dtype=np.uint8,
    )
    recorder.write(frame)
recorder.update_metadata(
    {
        "prompt": "A precise café portrait, smiling",
        "prompt_history": [
            {
                "frame": 0,
                "prompt": "A precise café portrait",
            },
            {
                "frame": 5,
                "prompt":
                    "A precise café portrait, smiling",
            },
        ],
        "generated_frames_at_metadata_write": 8,
    }
)
path = recorder.stop()
if recorder.metadata_warning:
    raise SystemExit(recorder.metadata_warning)

completed = subprocess.run(
    [
        "/usr/bin/ffprobe",
        "-v",
        "error",
        "-show_entries",
        "format_tags",
        "-of",
        "json",
        str(path),
    ],
    check=True,
    capture_output=True,
    text=True,
)
tags = json.loads(completed.stdout)["format"]["tags"]
assert tags["secure_rtv_seed"] == "424242"
assert tags["secure_rtv_denoising_steps"] == "4"
assert tags["secure_rtv_context_frames"] == "3"
assert tags["secure_rtv_prompt_blend_blocks"] == "4"
assert (
    tags["secure_rtv_maximum_duration_seconds"]
    == "300"
)
assert tags["secure_rtv_prompt"] == (
    "A precise café portrait, smiling"
)
history = json.loads(
    tags["secure_rtv_prompt_history_json"]
)
assert len(history) == 2
parameters = json.loads(
    tags["secure_rtv_parameters_json"]
)
assert parameters["auto_refresh_video_seconds"] == 5
assert parameters[
    "generated_frames_at_metadata_write"
] == 8

print("PASS MP4 custom metadata tags")
print("PASS final prompt and prompt history metadata")
print("PASS complete reproducibility JSON metadata")
PY

printf '\n==> Confirming live files remained unchanged during candidate tests\n'
for relative in "${RELATIVE_FILES[@]}"; do
  source_hash="$(sha256sum "$SOURCE_PACKAGE/$relative" | awk '{print $1}')"
  gui_hash="$(sha256sum "$GUI_PACKAGE/$relative" | awk '{print $1}')"
  backend_hash="$(sha256sum "$BACKEND_PACKAGE/$relative" | awk '{print $1}')"
  [[ "$source_hash" == "$gui_hash" && "$source_hash" == "$backend_hash" ]] ||
    fail "live $relative copies changed during candidate testing"
done
[[ "$(sha256sum "$SOURCE_PACKAGE/backend_krea.py" | awk '{print $1}')" == "$EXPECTED_BACKEND_KREA_SHA" ]] ||
  fail "live backend_krea.py changed during candidate testing"
[[ "$(sha256sum "$SOURCE_PACKAGE/recorder.py" | awk '{print $1}')" == "$EXPECTED_RECORDER_SHA" ]] ||
  fail "live recorder.py changed during candidate testing"

printf '\n==> Atomically installing the already-tested candidate files\n'
ROLLBACK_ARMED=1
for package in "${PACKAGES[@]}"; do
  for relative in "${RELATIVE_FILES[@]}"; do
    atomic_copy \
      "$CANDIDATE_PACKAGE/$relative" \
      "$package/$relative"
    printf 'INSTALL  %s\n' "$package/$relative"
  done
done

printf '\n==> Running post-install synchronization and smoke tests\n'
for relative in "${RELATIVE_FILES[@]}"; do
  source_hash="$(sha256sum "$SOURCE_PACKAGE/$relative" | awk '{print $1}')"
  gui_hash="$(sha256sum "$GUI_PACKAGE/$relative" | awk '{print $1}')"
  backend_hash="$(sha256sum "$BACKEND_PACKAGE/$relative" | awk '{print $1}')"
  [[ "$source_hash" == "$gui_hash" && "$source_hash" == "$backend_hash" ]] ||
    fail "installed $relative copies are not synchronized"
done

"$ROOT/scripts/verify_sandbox.sh"
"$ROOT/scripts/self_test.sh"

printf '\n==> Verifying installed metadata support in the real backend environment\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
"$BACKEND_PY" -B -I - <<'PY'
from secure_rtv.backend_krea import KreaBackend
from secure_rtv.recorder import FFmpegRecorder
from secure_rtv.worker import validate_start

assert hasattr(KreaBackend, "_refresh_from_latest_frame")
assert hasattr(FFmpegRecorder, "update_metadata")
validated = validate_start(
    {
        "mode": "text",
        "prompt": "installed verification",
        "width": 832,
        "height": 480,
        "fps": 24,
        "steps": 2,
        "seed": 7,
        "duration_seconds": 30,
        "kv_cache_frames": 3,
        "prompt_blend_blocks": 4,
        "auto_refresh_enabled": True,
        "auto_refresh_video_seconds": 5,
    }
)
assert validated["auto_refresh_video_seconds"] == 5
print("PASS installed auto-refresh and metadata APIs")
PY

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF

Secure RTV transactional automatic-refresh and MP4-metadata installation 0.1.21 PASSED.

The previous 0.1.19 working version is preserved at:
  $CHECKPOINT

One-command manual rollback:
  $CHECKPOINT/restore-known-good.sh

New behavior:
  - automatic state refresh is enabled by default;
  - default interval is every 5 seconds of generated-video time;
  - recording continues in one MP4 across refreshes;
  - each final MP4 includes prompt, seed, steps, context frames,
    prompt blend blocks, maximum duration, refresh settings,
    refresh events, and live prompt history.

Launch:
  cd $ROOT
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

Inspect metadata:
  ffprobe -v error -show_entries format_tags -of json your-video.mp4
EOF
