#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE_PACKAGE="$ROOT/secure_rtv"
GUI_PACKAGE="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv"
BACKEND_PACKAGE="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv"
GUI_PY="$ROOT/.venv-gui/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-live-preview-$STAMP"
WORK="$ROOT/.build-cache/live-preview-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional live-preview 0.1.19 install failed: %s\n' "$*" >&2
  exit 1
}

declare -a TARGETS=(
  "$SOURCE_PACKAGE/app.py"
  "$SOURCE_PACKAGE/controller.py"
  "$GUI_PACKAGE/app.py"
  "$GUI_PACKAGE/controller.py"
  "$BACKEND_PACKAGE/app.py"
  "$BACKEND_PACKAGE/controller.py"
)

declare -a BACKUP_NAMES=(
  "source-app.py"
  "source-controller.py"
  "gui-app.py"
  "gui-controller.py"
  "backend-app.py"
  "backend-controller.py"
)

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
  printf '\n==> Restoring the known-good Secure RTV files\n' >&2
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
      printf '\nThe preview update failed, so the previous working Secure RTV files were restored automatically.\n' >&2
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
  fail "close Secure RTV before applying the transactional preview update"
fi

printf '\n==> Validating the current working installation\n'
[[ -x "$GUI_PY" ]] || fail "GUI interpreter is missing: $GUI_PY"
[[ -x "$ROOT/scripts/verify_sandbox.sh" ]] ||
  fail "sandbox verifier is missing"

for target in "${TARGETS[@]}"; do
  [[ -f "$target" && ! -L "$target" ]] ||
    fail "required regular file is missing or is a symlink: $target"
  [[ -r "$target" && -w "$target" ]] ||
    fail "required file is not readable and writable: $target"
done

SOURCE_APP_SHA="$(sha256sum "$SOURCE_PACKAGE/app.py" | awk '{print $1}')"
GUI_APP_SHA="$(sha256sum "$GUI_PACKAGE/app.py" | awk '{print $1}')"
BACKEND_APP_SHA="$(sha256sum "$BACKEND_PACKAGE/app.py" | awk '{print $1}')"
SOURCE_CONTROLLER_SHA="$(sha256sum "$SOURCE_PACKAGE/controller.py" | awk '{print $1}')"
GUI_CONTROLLER_SHA="$(sha256sum "$GUI_PACKAGE/controller.py" | awk '{print $1}')"
BACKEND_CONTROLLER_SHA="$(sha256sum "$BACKEND_PACKAGE/controller.py" | awk '{print $1}')"

[[ "$SOURCE_APP_SHA" == "$GUI_APP_SHA" &&
   "$SOURCE_APP_SHA" == "$BACKEND_APP_SHA" ]] ||
  fail "the three app.py copies are not synchronized; no changes were made"

[[ "$SOURCE_CONTROLLER_SHA" == "$GUI_CONTROLLER_SHA" &&
   "$SOURCE_CONTROLLER_SHA" == "$BACKEND_CONTROLLER_SHA" ]] ||
  fail "the three controller.py copies are not synchronized; no changes were made"

if grep -q 'self.preview_frames: deque\[QImage\]' "$SOURCE_PACKAGE/app.py"; then
  fail "a live-preview queue is already installed; no changes were made"
fi
if grep -q '_MAX_PENDING_FRAMES' "$SOURCE_PACKAGE/controller.py"; then
  fail "a controller frame queue is already installed; no changes were made"
fi

for token in \
  'self._pending_frame: tuple[dict[str, Any], bytes] | None = None' \
  'self._pending_frame = (header, payload)' \
  'message_item = self._pending_frame'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/controller.py" ||
    fail "current controller baseline does not contain the expected token: $token"
done

for token in \
  'self.last_frame: QImage | None = None' \
  'self.last_frame = image.copy()' \
  'self.metrics_label.setText(f"{fps:.2f} generated fps · {frames:,} frames")' \
  'self.kv_spin.setRange(1, 8)'
do
  grep -Fq "$token" "$SOURCE_PACKAGE/app.py" ||
    fail "current GUI baseline does not contain the expected token: $token"
done

"$ROOT/scripts/verify_sandbox.sh"

printf '\n==> Creating the named known-good checkpoint\n'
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
  "\$CHECKPOINT/source-app.py"
  "\$CHECKPOINT/source-controller.py"
  "\$CHECKPOINT/gui-app.py"
  "\$CHECKPOINT/gui-controller.py"
  "\$CHECKPOINT/backend-app.py"
  "\$CHECKPOINT/backend-controller.py"
)

declare -a DESTINATIONS=(
  "$SOURCE_PACKAGE/app.py"
  "$SOURCE_PACKAGE/controller.py"
  "$GUI_PACKAGE/app.py"
  "$GUI_PACKAGE/controller.py"
  "$BACKEND_PACKAGE/app.py"
  "$BACKEND_PACKAGE/controller.py"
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

{
  printf 'created=%s\n' "$STAMP"
  printf 'source_app_sha256=%s\n' "$SOURCE_APP_SHA"
  printf 'source_controller_sha256=%s\n' "$SOURCE_CONTROLLER_SHA"
  printf 'restore_command=%s\n' "$CHECKPOINT/restore-known-good.sh"
} > "$CHECKPOINT/checkpoint-metadata.txt"

printf 'Known-good checkpoint:\n  %s\n' "$CHECKPOINT"
printf 'Manual one-command restoration:\n  %s\n' "$CHECKPOINT/restore-known-good.sh"

printf '\n==> Building the candidate package away from the live installation\n'
mkdir -p "$CANDIDATE_PARENT"
cp -a "$GUI_PACKAGE" "$CANDIDATE_PACKAGE"
find "$CANDIDATE_PACKAGE" -type d -name __pycache__ -prune -exec rm -rf -- {} +
find "$CANDIDATE_PACKAGE" -type f \
  \( -name '*.pyc' -o -name '*.pyo' \) -delete
cp "$SOURCE_PACKAGE/app.py" "$CANDIDATE_PACKAGE/app.py"
cp "$SOURCE_PACKAGE/controller.py" "$CANDIDATE_PACKAGE/controller.py"

printf '\n==> Patching the candidate controller only\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/controller.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

replacements = [
    (
        "_MAX_PENDING_MESSAGES = 64\n_MAX_PENDING_LOGS = 128\n",
        "_MAX_PENDING_MESSAGES = 64\n"
        "_MAX_PENDING_FRAMES = 16\n"
        "_MAX_PENDING_LOGS = 128\n",
    ),
    (
        "        self._messages: deque[tuple[dict[str, Any], bytes]] = deque()\n"
        "        self._pending_frame: tuple[dict[str, Any], bytes] | None = None\n"
        "        self._logs: deque[str] = deque()\n",
        "        self._messages: deque[tuple[dict[str, Any], bytes]] = deque()\n"
        "        self._frames: deque[tuple[dict[str, Any], bytes]] = deque()\n"
        "        self._logs: deque[str] = deque()\n",
    ),
    (
        "                self._messages.clear()\n"
        "                self._pending_frame = None\n"
        "                self._logs.clear()\n",
        "                self._messages.clear()\n"
        "                self._frames.clear()\n"
        "                self._logs.clear()\n",
    ),
    (
        '            if header.get("type") == "frame":\n'
        "                # Keep only the newest preview frame. Recording remains inside\n"
        "                # the worker and is therefore not affected by UI frame drops.\n"
        "                self._pending_frame = (header, payload)\n"
        "            else:\n",
        '            if header.get("type") == "frame":\n'
        "                # Preserve individual frames from each generated block for\n"
        "                # paced live display. Keep the queue bounded so a slow GUI\n"
        "                # cannot create unbounded memory use or continuously growing\n"
        "                # latency. Worker-side recording remains lossless.\n"
        "                if len(self._frames) >= _MAX_PENDING_FRAMES:\n"
        "                    self._frames.popleft()\n"
        "                self._frames.append((header, payload))\n"
        "            else:\n",
    ),
    (
        "            elif self._pending_frame is not None:\n"
        "                # Prefer a current frame over diagnostics so log flooding cannot\n"
        "                # indefinitely starve the live preview.\n"
        "                message_item = self._pending_frame\n"
        "                self._pending_frame = None\n",
        "            elif self._frames:\n"
        "                # Prefer generated frames over diagnostics so log flooding cannot\n"
        "                # indefinitely starve the live preview.\n"
        "                message_item = self._frames.popleft()\n",
    ),
    (
        "            if self._messages or self._pending_frame is not None or self._logs:\n",
        "            if self._messages or self._frames or self._logs:\n",
    ),
]

for old, new in replacements:
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            "candidate controller anchor mismatch: expected exactly one occurrence, "
            f"found {count}:\n{old[:180]}"
        )
    text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
PY

printf '\n==> Patching the candidate GUI only\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/app.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

if "from collections import deque\n" not in text:
    import_anchor = "from datetime import datetime\n"
    if text.count(import_anchor) != 1:
        raise SystemExit(
            "candidate GUI import anchor mismatch: expected exactly one "
            f"from-datetime import, found {text.count(import_anchor)}"
        )
    text = text.replace(
        import_anchor,
        "from collections import deque\n" + import_anchor,
        1,
    )

replacements = [
    (
        "        self.last_frame: QImage | None = None\n"
        "        self.worker_ready = False\n",
        "        self.last_frame: QImage | None = None\n"
        "        self.preview_frames: deque[QImage] = deque(maxlen=16)\n"
        "        self.preview_generated_fps = 1.0\n"
        "        self.preview_display_fps = 1.0\n"
        "        self.preview_dropped_frames = 0\n"
        "        self.worker_ready = False\n",
    ),
    (
        "        self.prompt_timer = QTimer(self)\n"
        "        self.prompt_timer.setSingleShot(True)\n"
        "        self.prompt_timer.setInterval(650)\n",
        "        self.prompt_timer = QTimer(self)\n"
        "        self.prompt_timer.setSingleShot(True)\n"
        "        self.prompt_timer.setInterval(650)\n"
        "\n"
        "        # Generated frames arrive in short blocks. Preserve each frame and\n"
        "        # repaint it at approximately the measured producer rate instead of\n"
        "        # replacing several frames before Qt can draw them.\n"
        "        self.preview_timer = QTimer(self)\n"
        "        self.preview_timer.setTimerType(Qt.TimerType.PreciseTimer)\n"
        "        self.preview_timer.setInterval(1000)\n"
        "        self.preview_timer.timeout.connect(self._display_next_frame)\n"
        "        self.preview_timer.start()\n",
    ),
    (
        "        message: dict[str, Any] = {\n",
        "        self.preview_frames.clear()\n"
        "        self.preview_dropped_frames = 0\n"
        "        self.preview_generated_fps = 1.0\n"
        "        self.preview_display_fps = 1.0\n"
        "        self.preview_timer.setInterval(1000)\n"
        "\n"
        "        message: dict[str, Any] = {\n",
    ),
    (
        "            # Detach immediately from the temporary IPC byte buffer.\n"
        "            self.last_frame = image.copy()\n"
        "            self._refresh_preview()\n",
        "            # Detach immediately from the temporary IPC byte buffer and\n"
        "            # queue the frame for paced live display. If the queue is full,\n"
        "            # discard the oldest preview frame to preserve low latency.\n"
        "            frame = image.copy()\n"
        "            if len(self.preview_frames) >= self.preview_frames.maxlen:\n"
        "                self.preview_frames.popleft()\n"
        "                self.preview_dropped_frames += 1\n"
        "            self.preview_frames.append(frame)\n",
    ),
    (
        '        elif kind == "metrics":\n'
        '            fps = float(header.get("generated_fps", 0.0))\n'
        '            frames = int(header.get("frames", 0))\n'
        '            self.metrics_label.setText(f"{fps:.2f} generated fps · {frames:,} frames")\n',
        '        elif kind == "metrics":\n'
        '            fps = float(header.get("generated_fps", 0.0))\n'
        '            frames = int(header.get("frames", 0))\n'
        '            if fps > 0.0:\n'
        '                self.preview_generated_fps = min(30.0, max(1.0, fps))\n'
        '                # Display five percent faster than the measured producer to\n'
        '                # absorb normal jitter without building long-term latency.\n'
        '                self.preview_display_fps = min(\n'
        '                    30.0,\n'
        '                    max(1.0, self.preview_generated_fps * 1.05),\n'
        '                )\n'
        '                interval_ms = max(\n'
        '                    33,\n'
        '                    min(1000, round(1000.0 / self.preview_display_fps)),\n'
        '                )\n'
        '                self.preview_timer.setInterval(interval_ms)\n'
        '            self.metrics_label.setText(\n'
        '                f"{fps:.2f} generated fps · "\n'
        '                f"{self.preview_display_fps:.2f} preview fps · "\n'
        '                f"{len(self.preview_frames)} buffered · "\n'
        '                f"{frames:,} frames"\n'
        '            )\n',
    ),
    (
        "    def _refresh_preview(self) -> None:\n",
        "    def _display_next_frame(self) -> None:\n"
        "        if not self.preview_frames:\n"
        "            return\n"
        "        self.last_frame = self.preview_frames.popleft()\n"
        "        self._refresh_preview()\n"
        "\n"
        "    def _refresh_preview(self) -> None:\n",
    ),
    (
        "    def _on_worker_stopped(self, exit_code: int, status: str) -> None:\n"
        "        self.worker_ready = False\n"
        "        self.generating = False\n"
        "        self.recording = False\n"
        "        self._update_controls()\n",
        "    def _on_worker_stopped(self, exit_code: int, status: str) -> None:\n"
        "        self.worker_ready = False\n"
        "        self.generating = False\n"
        "        self.recording = False\n"
        "        self.preview_frames.clear()\n"
        "        self._update_controls()\n",
    ),
    (
        "        self.kv_spin.setRange(1, 8)\n",
        "        self.kv_spin.setRange(2, 8)\n",
    ),
]

for old, new in replacements:
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            "candidate GUI anchor mismatch: expected exactly one occurrence, "
            f"found {count}:\n{old[:180]}"
        )
    text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
PY

printf '\n==> Running static and behavioral tests against the temporary candidate\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/app.py" "$CANDIDATE_PACKAGE/controller.py" <<'PY'
import ast
from pathlib import Path
import sys

for raw in sys.argv[1:]:
    path = Path(raw)
    ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    print("PASS syntax:", path)

app_text = Path(sys.argv[1]).read_text(encoding="utf-8")
controller_text = Path(sys.argv[2]).read_text(encoding="utf-8")
for token in (
    "self.preview_frames: deque[QImage] = deque(maxlen=16)",
    "self.preview_timer.setTimerType(Qt.TimerType.PreciseTimer)",
    "def _display_next_frame(self) -> None:",
    "self.kv_spin.setRange(2, 8)",
):
    if token not in app_text:
        raise SystemExit(f"candidate app is missing: {token}")
for token in (
    "_MAX_PENDING_FRAMES = 16",
    "self._frames: deque[tuple[dict[str, Any], bytes]] = deque()",
    "message_item = self._frames.popleft()",
):
    if token not in controller_text:
        raise SystemExit(f"candidate controller is missing: {token}")
PY

SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$GUI_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from __future__ import annotations

from collections import deque
from pathlib import Path
from types import SimpleNamespace
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

from PySide6.QtCore import QCoreApplication
from PySide6.QtGui import QImage

from secure_rtv.app import MainWindow
from secure_rtv.controller import WorkerController, _MAX_PENDING_FRAMES

application = QCoreApplication.instance() or QCoreApplication([])
controller = WorkerController()
payload = bytes(832 * 480 * 3)
for index in range(_MAX_PENDING_FRAMES + 7):
    controller._enqueue(
        {
            "type": "frame",
            "format": "rgb24",
            "width": 832,
            "height": 480,
            "stride": 832 * 3,
            "index": index,
        },
        payload,
    )

assert len(controller._frames) == _MAX_PENDING_FRAMES
assert controller._frames[0][0]["index"] == 7
assert controller._frames[-1][0]["index"] == _MAX_PENDING_FRAMES + 6

first = QImage(832, 480, QImage.Format.Format_RGB888)
second = QImage(832, 480, QImage.Format.Format_RGB888)
refreshes = []
proxy = SimpleNamespace(
    preview_frames=deque([first, second], maxlen=16),
    last_frame=None,
    _refresh_preview=lambda: refreshes.append(True),
)
MainWindow._display_next_frame(proxy)
assert proxy.last_frame is first
assert len(proxy.preview_frames) == 1
assert len(refreshes) == 1

print("PASS candidate bounded frame queue")
print("PASS candidate paced display method")
PY

printf '\n==> Running a real mock-worker smoke test through the candidate controller\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$GUI_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

from PySide6.QtCore import QCoreApplication, QTimer

from secure_rtv.controller import WorkerController
from secure_rtv.paths import InstallLayout, SessionLayout

application = QCoreApplication([])
controller = WorkerController()
layout = InstallLayout.load()
session = SessionLayout.create()
frames: list[int] = []
errors: list[str] = []
started = False
shutdown_sent = False
exit_code: int | None = None

def on_message(header, payload):
    global started, shutdown_sent
    kind = header.get("type")
    if kind == "status" and header.get("state") == "ready" and not started:
        started = True
        controller.send(
            {
                "type": "start",
                "mode": "text",
                "prompt": "transactional live preview smoke test",
                "width": 832,
                "height": 480,
                "fps": 24,
                "steps": 1,
                "seed": 20260723,
                "duration_seconds": 5,
                "kv_cache_frames": 3,
                "record": False,
                "record_filename": "transactional-preview-smoke.mp4",
            }
        )
    elif kind == "frame":
        frames.append(int(header["index"]))
        if len(frames) >= 12 and not shutdown_sent:
            shutdown_sent = True
            controller.send({"type": "shutdown"})
    elif kind == "fatal":
        errors.append(str(header.get("message", "worker fatal error")))

def on_fatal(message):
    errors.append(str(message))

def on_stopped(code, status):
    global exit_code
    exit_code = int(code)
    application.quit()

controller.message_received.connect(on_message)
controller.fatal_error.connect(on_fatal)
controller.process_stopped.connect(on_stopped)

def on_timeout():
    errors.append("candidate controller mock-worker smoke test timed out")
    controller.shutdown_blocking()
    application.quit()

timeout = QTimer()
timeout.setSingleShot(True)
timeout.timeout.connect(on_timeout)
timeout.start(20_000)

try:
    controller.launch(layout, session, mock=True)
    application.exec()
finally:
    controller.shutdown_blocking()
    session.cleanup()

if errors:
    raise SystemExit("; ".join(errors))
if exit_code != 0:
    raise SystemExit(f"mock worker exited with code {exit_code}")
if len(frames) < 12:
    raise SystemExit(f"received only {len(frames)} mock frames")
if frames != sorted(frames):
    raise SystemExit(f"mock frames were delivered out of order: {frames}")

print("PASS authenticated sandboxed mock-worker launch")
print("PASS candidate controller delivered", len(frames), "ordered frames")
PY

printf '\n==> Confirming live files did not change during candidate testing\n'
[[ "$(sha256sum "$SOURCE_PACKAGE/app.py" | awk '{print $1}')" == "$SOURCE_APP_SHA" ]] ||
  fail "live source app.py changed during candidate testing"
[[ "$(sha256sum "$GUI_PACKAGE/app.py" | awk '{print $1}')" == "$GUI_APP_SHA" ]] ||
  fail "live GUI app.py changed during candidate testing"
[[ "$(sha256sum "$BACKEND_PACKAGE/app.py" | awk '{print $1}')" == "$BACKEND_APP_SHA" ]] ||
  fail "live backend app.py changed during candidate testing"
[[ "$(sha256sum "$SOURCE_PACKAGE/controller.py" | awk '{print $1}')" == "$SOURCE_CONTROLLER_SHA" ]] ||
  fail "live source controller.py changed during candidate testing"
[[ "$(sha256sum "$GUI_PACKAGE/controller.py" | awk '{print $1}')" == "$GUI_CONTROLLER_SHA" ]] ||
  fail "live GUI controller.py changed during candidate testing"
[[ "$(sha256sum "$BACKEND_PACKAGE/controller.py" | awk '{print $1}')" == "$BACKEND_CONTROLLER_SHA" ]] ||
  fail "live backend controller.py changed during candidate testing"

printf '\n==> Atomically installing the already-tested candidate\n'
ROLLBACK_ARMED=1
atomic_copy "$CANDIDATE_PACKAGE/app.py" "$SOURCE_PACKAGE/app.py"
atomic_copy "$CANDIDATE_PACKAGE/controller.py" "$SOURCE_PACKAGE/controller.py"
atomic_copy "$CANDIDATE_PACKAGE/app.py" "$GUI_PACKAGE/app.py"
atomic_copy "$CANDIDATE_PACKAGE/controller.py" "$GUI_PACKAGE/controller.py"
atomic_copy "$CANDIDATE_PACKAGE/app.py" "$BACKEND_PACKAGE/app.py"
atomic_copy "$CANDIDATE_PACKAGE/controller.py" "$BACKEND_PACKAGE/controller.py"

printf '\n==> Running post-install checks against the live installation\n'
NEW_APP_SHA="$(sha256sum "$SOURCE_PACKAGE/app.py" | awk '{print $1}')"
NEW_CONTROLLER_SHA="$(sha256sum "$SOURCE_PACKAGE/controller.py" | awk '{print $1}')"

for path in "$GUI_PACKAGE/app.py" "$BACKEND_PACKAGE/app.py"; do
  [[ "$(sha256sum "$path" | awk '{print $1}')" == "$NEW_APP_SHA" ]] ||
    fail "installed app.py copies are not synchronized"
done
for path in "$GUI_PACKAGE/controller.py" "$BACKEND_PACKAGE/controller.py"; do
  [[ "$(sha256sum "$path" | awk '{print $1}')" == "$NEW_CONTROLLER_SHA" ]] ||
    fail "installed controller.py copies are not synchronized"
done

SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$GUI_PY" -B -I - <<'PY'
from collections import deque
from types import SimpleNamespace

from PySide6.QtCore import QCoreApplication
from PySide6.QtGui import QImage

from secure_rtv.app import MainWindow
from secure_rtv.controller import WorkerController, _MAX_PENDING_FRAMES

application = QCoreApplication.instance() or QCoreApplication([])
controller = WorkerController()
payload = bytes(832 * 480 * 3)
for index in range(_MAX_PENDING_FRAMES + 5):
    controller._enqueue(
        {
            "type": "frame",
            "format": "rgb24",
            "width": 832,
            "height": 480,
            "stride": 832 * 3,
            "index": index,
        },
        payload,
    )
assert len(controller._frames) == _MAX_PENDING_FRAMES
assert controller._frames[0][0]["index"] == 5

image = QImage(832, 480, QImage.Format.Format_RGB888)
refreshes = []
proxy = SimpleNamespace(
    preview_frames=deque([image], maxlen=16),
    last_frame=None,
    _refresh_preview=lambda: refreshes.append(True),
)
MainWindow._display_next_frame(proxy)
assert proxy.last_frame is image
assert not proxy.preview_frames
assert refreshes == [True]
print("PASS installed bounded frame queue")
print("PASS installed paced display method")
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF

Secure RTV transactional paced live-preview installation 0.1.19 PASSED.

The previous working version is preserved at:
  $CHECKPOINT

One-command manual rollback:
  $CHECKPOINT/restore-known-good.sh

The inference model, Krea loader, SageAttention build, worker-side recorder,
model weights, and sandbox policy were not modified.

Launch:
  cd $ROOT
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

At about 7 generated fps, the preview should now display approximately
7 frames per second with a small rolling buffer rather than one still image
per generated block.
EOF
