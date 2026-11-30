#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE_APP="$ROOT/secure_rtv/app.py"
SOURCE_CONTROLLER="$ROOT/secure_rtv/controller.py"
GUI_PACKAGE="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv"
BACKEND_PACKAGE="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv"
BACKUP_DIR="$ROOT/.build-cache/live-preview-pacing-repair-$(date +%Y%m%d-%H%M%S)"

fail() {
  printf 'Secure RTV live-preview repair failed: %s\n' "$*" >&2
  exit 1
}

for path in \
  "$SOURCE_APP" \
  "$SOURCE_CONTROLLER" \
  "$GUI_PACKAGE/app.py" \
  "$GUI_PACKAGE/controller.py" \
  "$BACKEND_PACKAGE/app.py" \
  "$BACKEND_PACKAGE/controller.py"
do
  [[ -f "$path" ]] || fail "required application file is missing: $path"
done

mkdir -p "$BACKUP_DIR"
for path in \
  "$SOURCE_APP" \
  "$SOURCE_CONTROLLER" \
  "$GUI_PACKAGE/app.py" \
  "$GUI_PACKAGE/controller.py" \
  "$BACKEND_PACKAGE/app.py" \
  "$BACKEND_PACKAGE/controller.py"
do
  name="$(printf '%s' "$path" | sed 's#/#_#g; s#^_##')"
  cp --preserve=mode,timestamps "$path" "$BACKUP_DIR/$name.before"
done

printf '\n==> Patching the bounded controller frame queue\n'
/usr/bin/python3 - "$SOURCE_CONTROLLER" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
marker = "_MAX_PENDING_FRAMES = 32"

if marker in text:
    print("controller.py is already patched")
    raise SystemExit(0)

replacements = [
    (
        "_MAX_PENDING_MESSAGES = 64\n_MAX_PENDING_LOGS = 128\n",
        "_MAX_PENDING_MESSAGES = 64\n"
        "_MAX_PENDING_FRAMES = 32\n"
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
        "                # Preserve a bounded sequence of generated frames so block-wise\n"
        "                # inference can be displayed as a paced live stream. If the GUI\n"
        "                # ever falls far behind, discard the oldest preview frame rather\n"
        "                # than increasing latency without bound. Worker-side recording\n"
        "                # remains lossless and is unaffected by preview-frame eviction.\n"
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
            "controller patch anchor was expected exactly once but appeared "
            f"{count} times:\n{old[:180]}"
        )
    text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
print("patched:", path)
PY

printf '\n==> Patching paced live playback in the native GUI\n'
/usr/bin/python3 - "$SOURCE_APP" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
marker = "self.preview_frames: deque[QImage] = deque(maxlen=32)"

if marker in text:
    print("app.py is already patched")
    raise SystemExit(0)

replacements = [
    (
        "import argparse\nimport os\n",
        "import argparse\nfrom collections import deque\nimport os\n",
    ),
    (
        "        self.last_frame: QImage | None = None\n"
        "        self.worker_ready = False\n",
        "        self.last_frame: QImage | None = None\n"
        "        self.preview_frames: deque[QImage] = deque(maxlen=32)\n"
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
        "        # Generated frames arrive in short block-wise bursts. Buffer the\n"
        "        # individual frames and repaint them at the measured generation\n"
        "        # rate instead of immediately replacing the preview several times\n"
        "        # before Qt has an opportunity to draw the intermediate frames.\n"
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
        "            # queue the frame for paced display. The queue is deliberately\n"
        "            # bounded; if rendering falls behind, evict the oldest frame\n"
        "            # to preserve low latency rather than accumulating delay.\n"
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
        '                # Run the display clock five percent faster than the measured\n'
        '                # producer rate. This absorbs normal timing jitter and prevents\n'
        '                # a slowly growing latency buffer while still showing every frame\n'
        '                # during ordinary steady-state generation.\n'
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
]

for old, new in replacements:
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            "GUI patch anchor was expected exactly once but appeared "
            f"{count} times:\n{old[:180]}"
        )
    text = text.replace(old, new, 1)

# Prevent the already identified one-context-frame upstream edge case.
old = "        self.kv_spin.setRange(1, 8)\n"
new = "        self.kv_spin.setRange(2, 8)\n"
if text.count(old) == 1:
    text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
print("patched:", path)
PY

printf '\n==> Synchronizing the trusted GUI and backend package copies\n'
for package in "$GUI_PACKAGE" "$BACKEND_PACKAGE"; do
  install -m 644 "$SOURCE_APP" "$package/app.py"
  install -m 644 "$SOURCE_CONTROLLER" "$package/controller.py"
  printf 'SYNC  %s\n' "$package"
done

printf '\n==> Validating syntax without creating bytecode\n'
/usr/bin/python3 - "$SOURCE_APP" "$SOURCE_CONTROLLER" <<'PY'
import ast
from pathlib import Path
import sys

for raw in sys.argv[1:]:
    path = Path(raw)
    ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    print("PASS ", path)

app_text = Path(sys.argv[1]).read_text(encoding="utf-8")
controller_text = Path(sys.argv[2]).read_text(encoding="utf-8")
for token in (
    "self.preview_frames: deque[QImage] = deque(maxlen=32)",
    "self.preview_timer.setTimerType(Qt.TimerType.PreciseTimer)",
    "def _display_next_frame(self) -> None:",
    "preview fps",
):
    if token not in app_text:
        raise SystemExit(f"missing expected app token: {token}")
for token in (
    "_MAX_PENDING_FRAMES = 32",
    "self._frames: deque[tuple[dict[str, Any], bytes]] = deque()",
    "message_item = self._frames.popleft()",
):
    if token not in controller_text:
        raise SystemExit(f"missing expected controller token: {token}")
PY

printf '\n==> Testing bounded frame retention in the installed GUI environment\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$ROOT/.venv-gui/bin/python" -B -I - <<'PY'
from PySide6.QtCore import QCoreApplication

from secure_rtv.controller import WorkerController, _MAX_PENDING_FRAMES

application = QCoreApplication.instance() or QCoreApplication([])
controller = WorkerController()
payload = bytes(832 * 480 * 3)
for index in range(_MAX_PENDING_FRAMES + 11):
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
assert controller._frames[0][0]["index"] == 11
assert controller._frames[-1][0]["index"] == _MAX_PENDING_FRAMES + 10
print(
    "bounded controller queue retained the newest",
    _MAX_PENDING_FRAMES,
    "frames in order",
)
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<END_MESSAGE

Secure RTV paced live-preview repair PASSED.
Backups: $BACKUP_DIR

The inference model and worker-side recording path were not changed.

Launch the current Blackwell SageAttention configuration with:
  cd $ROOT
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

At approximately 7 generated fps, the preview should now repaint at roughly
7.35 fps with a small rolling buffer instead of showing only the final frame
from each generated block.
END_MESSAGE
