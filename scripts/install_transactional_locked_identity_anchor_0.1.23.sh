#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE="$ROOT/secure_rtv/backend_krea.py"
GUI_COPY="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_COPY="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-locked-identity-anchor-$STAMP"
WORK="$ROOT/.build-cache/locked-identity-anchor-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional locked-identity-anchor update failed: %s\n' "$*" >&2
  exit 1
}

declare -a TARGETS=(
  "$SOURCE"
  "$GUI_COPY"
  "$BACKEND_COPY"
)

declare -a BACKUP_NAMES=(
  "source-backend_krea.py"
  "gui-backend_krea.py"
  "backend-backend_krea.py"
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
  printf '\n==> Restoring the pre-update Secure RTV backend adapter\n' >&2
  local index
  for index in "${!TARGETS[@]}"; do
    atomic_copy "$CHECKPOINT/${BACKUP_NAMES[$index]}" "${TARGETS[$index]}"
    printf 'RESTORE  %s\n' "${TARGETS[$index]}" >&2
  done
  printf 'Restoration completed from:\n  %s\n' "$CHECKPOINT" >&2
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
      printf 'Preserve this checkpoint and stop making changes:\n  %s\n' "$CHECKPOINT" >&2
    else
      printf '\nThe locked-identity-anchor update failed, so the prior adapter was restored automatically.\n' >&2
    fi
  fi
  exit "$code"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\n==> Confirming Secure RTV is closed\n'
RUNNING="$({ ps -eo pid=,args= | awk -v root="$ROOT" '
  index($0, root) && ($0 ~ /secure_rtv[.]app/ || $0 ~ /secure_rtv[.]worker/) { print }
'; } )"
if [[ -n "$RUNNING" ]]; then
  printf '%s\n' "$RUNNING" >&2
  fail "close Secure RTV before applying the locked-identity-anchor update"
fi

printf '\n==> Validating the current working installation\n'
[[ -x "$BACKEND_PY" ]] || fail "backend interpreter is missing: $BACKEND_PY"
[[ -x "$ROOT/scripts/verify_sandbox.sh" ]] || fail "sandbox verifier is missing"
for target in "${TARGETS[@]}"; do
  [[ -f "$target" && ! -L "$target" ]] ||
    fail "required regular file is missing or is a symlink: $target"
  [[ -r "$target" && -w "$target" ]] ||
    fail "required file is not readable and writable: $target"
done

SOURCE_SHA="$(sha256sum "$SOURCE" | awk '{print $1}')"
GUI_SHA="$(sha256sum "$GUI_COPY" | awk '{print $1}')"
BACKEND_SHA="$(sha256sum "$BACKEND_COPY" | awk '{print $1}')"
[[ "$SOURCE_SHA" == "$GUI_SHA" && "$SOURCE_SHA" == "$BACKEND_SHA" ]] ||
  fail "the three backend_krea.py copies are not synchronized; no changes were made"

for token in \
  'def _new_session(self, start_frame: Image.Image | None) -> None:' \
  'params.start_frame = start_frame.copy()' \
  'def _refresh_from_latest_frame(self) -> bool:' \
  'anchor = Image.fromarray(self._latest_frame.copy(), mode="RGB")' \
  'self._new_session(anchor)'
do
  grep -Fq "$token" "$SOURCE" ||
    fail "current backend adapter is missing the expected token: $token"
done

if grep -Fq 'self._identity_anchor = initial_image.copy()' "$SOURCE"; then
  fail "the locked-identity-anchor update is already installed; no changes were made"
fi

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

cat > "$CHECKPOINT/restore-known-good.sh" <<EOF2
#!/usr/bin/env bash
set -Eeuo pipefail

CHECKPOINT="$CHECKPOINT"

declare -a SOURCES=(
  "\$CHECKPOINT/source-backend_krea.py"
  "\$CHECKPOINT/gui-backend_krea.py"
  "\$CHECKPOINT/backend-backend_krea.py"
)

declare -a DESTINATIONS=(
  "$SOURCE"
  "$GUI_COPY"
  "$BACKEND_COPY"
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

printf '\nKnown-good Secure RTV adapter restored.\n'
EOF2
chmod 700 "$CHECKPOINT/restore-known-good.sh"
printf 'Known-good checkpoint:\n  %s\n' "$CHECKPOINT"
printf 'Manual one-command restoration:\n  %s\n' "$CHECKPOINT/restore-known-good.sh"

printf '\n==> Building the candidate package away from the live installation\n'
mkdir -p "$CANDIDATE_PACKAGE"
cp "$SOURCE" "$CANDIDATE_PACKAGE/backend_krea.py"
touch "$CANDIDATE_PACKAGE/__init__.py"

/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding='utf-8')

old_state = '''        self._latest_frame = None
        self._refresh_count = 0
        self._auto_refresh_enabled = bool(
            options.get("auto_refresh_enabled", True)
        )
'''
new_state = '''        self._latest_frame = None
        self._refresh_count = 0
        self._display_frames_generated = 0
        self._identity_anchor = None
        self._identity_anchor_source = None
        self._identity_anchor_enabled = True
        self._identity_anchor_capture_frame = max(
            1,
            int(os.environ.get("SRTV_IDENTITY_ANCHOR_CAPTURE_FRAME", "4")),
        )
        self._auto_refresh_enabled = bool(
            options.get("auto_refresh_enabled", True)
        )
'''

old_initial = '''                initial_image = ImageOps.fit(
                    source_image.convert("RGB"),
                    (width, height),
                    method=Image.Resampling.LANCZOS,
                )

        self._new_session(initial_image)
'''
new_initial = '''                initial_image = ImageOps.fit(
                    source_image.convert("RGB"),
                    (width, height),
                    method=Image.Resampling.LANCZOS,
                )
        if initial_image is not None and self._identity_anchor_enabled:
            self._identity_anchor = initial_image.copy()
            self._identity_anchor_source = "input_image"
            log.info("Locked identity anchor from the uploaded start image")

        self._new_session(initial_image)
'''

old_on_frames = '''            for frame in frames:
                contiguous = np.ascontiguousarray(frame)
                self._latest_frame = contiguous.copy()
                self._frames_since_refresh += 1
                self.frame_callback(contiguous)
'''
new_on_frames = '''            for frame in frames:
                contiguous = np.ascontiguousarray(frame)
                self._latest_frame = contiguous.copy()
                self._frames_since_refresh += 1
                self._display_frames_generated += 1
                if (
                    self._identity_anchor_enabled
                    and self._identity_anchor is None
                    and self._display_frames_generated
                    >= self._identity_anchor_capture_frame
                ):
                    self._identity_anchor = Image.fromarray(
                        contiguous.copy(), mode="RGB"
                    )
                    self._identity_anchor_source = (
                        f"generated_frame_{self._display_frames_generated}"
                    )
                    log.info(
                        "Locked identity anchor from generated frame %d",
                        self._display_frames_generated,
                    )
                self.frame_callback(contiguous)
'''

old_refresh = '''        anchor = Image.fromarray(self._latest_frame.copy(), mode="RGB")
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
'''
new_refresh = '''        if self._identity_anchor_enabled and self._identity_anchor is not None:
            anchor = self._identity_anchor.copy()
            refresh_source = (
                self._identity_anchor_source or "locked_identity_anchor"
            )
        else:
            anchor = Image.fromarray(self._latest_frame.copy(), mode="RGB")
            refresh_source = "latest_frame"

        old_session = self._session
        if old_session is not None:
            old_session.dispose()
        self._session = None
        del old_session
        gc.collect()

        self._refresh_count += 1
        self._new_session(anchor)
        log.info(
            "Automatically refreshed streaming state from %s (refresh %d)",
            refresh_source,
            self._refresh_count,
        )
        return True
'''

replacements = [
    (old_state, new_state, 'state reset block'),
    (old_initial, new_initial, 'initial image block'),
    (old_on_frames, new_on_frames, 'frame callback block'),
    (old_refresh, new_refresh, 'refresh block'),
]
for old, new, name in replacements:
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            f"candidate patch anchor mismatch for {name}: expected exactly one occurrence, found {count}"
        )
    text = text.replace(old, new, 1)

path.write_text(text, encoding='utf-8')
PY

printf '\n==> Running candidate static and behavior checks\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding='utf-8')
ast.parse(text, filename=str(path))
for token in (
    'self._identity_anchor = None',
    'self._identity_anchor = initial_image.copy()',
    'Locked identity anchor from generated frame %d',
    'refresh_source = (',
    'Automatically refreshed streaming state from %s (refresh %d)',
):
    if token not in text:
        raise SystemExit(f'missing candidate token: {token}')
print('PASS candidate syntax and patch markers')
PY

"$BACKEND_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from pathlib import Path
from types import SimpleNamespace
import os
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

import numpy as np
from PIL import Image

from secure_rtv.backend_krea import KreaBackend

backend = KreaBackend(
    Path('/nonexistent/backend'),
    Path('/nonexistent/models'),
    Path('/nonexistent/config'),
    lambda frame: None,
)
backend._module = SimpleNamespace()
backend._models = object()
backend._config = object()
backend._current_prompt = 'locked anchor test'
backend._seed = 123
backend._steps = 4
backend._kv_frames = 2
backend._total_blocks = 20
backend._blocks_generated = 4
backend._width = 832
backend._height = 480
backend._auto_refresh_enabled = True
backend._auto_refresh_target_frames = 24
backend._frames_since_refresh = 24
backend._display_frames_generated = 8
backend._latest_frame = np.full((480, 832, 3), 17, dtype=np.uint8)
backend._identity_anchor_enabled = True
backend._identity_anchor = Image.new('RGB', (832, 480), (90, 80, 70))
backend._identity_anchor_source = 'generated_frame_4'
backend._session = SimpleNamespace(
    interpolated_prompt_embeds=[],
    dispose=lambda: None,
)

captured = {}
def fake_new_session(anchor):
    captured['anchor'] = anchor
backend._new_session = fake_new_session

refreshed = backend._refresh_from_latest_frame()
assert refreshed is True
assert isinstance(captured['anchor'], Image.Image)
assert captured['anchor'].size == (832, 480)
assert captured['anchor'].getpixel((0, 0)) == (90, 80, 70)
assert np.all(backend._latest_frame == 17)

backend._identity_anchor = None
captured.clear()
backend._session = SimpleNamespace(
    interpolated_prompt_embeds=[],
    dispose=lambda: None,
)
refreshed = backend._refresh_from_latest_frame()
assert refreshed is True
assert isinstance(captured['anchor'], Image.Image)
assert captured['anchor'].size == (832, 480)
assert captured['anchor'].getpixel((0, 0)) == (17, 17, 17)

print('PASS refresh prefers the locked identity anchor when available')
print('PASS refresh falls back to the latest frame when no anchor exists')
PY

printf '\n==> Confirming live files remained unchanged during candidate testing\n'
[[ "$(sha256sum "$SOURCE" | awk '{print $1}')" == "$SOURCE_SHA" ]] ||
  fail "live source adapter changed during candidate testing"
[[ "$(sha256sum "$GUI_COPY" | awk '{print $1}')" == "$GUI_SHA" ]] ||
  fail "live GUI adapter changed during candidate testing"
[[ "$(sha256sum "$BACKEND_COPY" | awk '{print $1}')" == "$BACKEND_SHA" ]] ||
  fail "live backend adapter changed during candidate testing"

printf '\n==> Atomically installing the tested backend adapter\n'
ROLLBACK_ARMED=1
atomic_copy "$CANDIDATE_PACKAGE/backend_krea.py" "$SOURCE"
atomic_copy "$CANDIDATE_PACKAGE/backend_krea.py" "$GUI_COPY"
atomic_copy "$CANDIDATE_PACKAGE/backend_krea.py" "$BACKEND_COPY"

printf '\n==> Running post-install checks\n'
NEW_SHA="$(sha256sum "$SOURCE" | awk '{print $1}')"
[[ "$(sha256sum "$GUI_COPY" | awk '{print $1}')" == "$NEW_SHA" ]] ||
  fail "installed GUI adapter is not synchronized"
[[ "$(sha256sum "$BACKEND_COPY" | awk '{print $1}')" == "$NEW_SHA" ]] ||
  fail "installed backend adapter is not synchronized"

"$BACKEND_PY" -B -I - <<'PY'
from pathlib import Path
from types import SimpleNamespace
import numpy as np
from PIL import Image

from secure_rtv.backend_krea import KreaBackend

backend = KreaBackend(
    Path('/nonexistent/backend'),
    Path('/nonexistent/models'),
    Path('/nonexistent/config'),
    lambda frame: None,
)
backend._module = SimpleNamespace()
backend._models = object()
backend._config = object()
backend._current_prompt = 'post-install locked anchor test'
backend._seed = 1
backend._steps = 4
backend._kv_frames = 2
backend._total_blocks = 20
backend._blocks_generated = 4
backend._width = 832
backend._height = 480
backend._auto_refresh_enabled = True
backend._auto_refresh_target_frames = 24
backend._frames_since_refresh = 24
backend._display_frames_generated = 8
backend._latest_frame = np.full((480, 832, 3), 23, dtype=np.uint8)
backend._identity_anchor_enabled = True
backend._identity_anchor = Image.new('RGB', (832, 480), (4, 5, 6))
backend._identity_anchor_source = 'generated_frame_4'
backend._session = SimpleNamespace(
    interpolated_prompt_embeds=[],
    dispose=lambda: None,
)
seen = {}
backend._new_session = lambda anchor: seen.setdefault('anchor', anchor)
assert backend._refresh_from_latest_frame() is True
assert seen['anchor'].getpixel((0, 0)) == (4, 5, 6)
print('PASS installed locked-identity-anchor adapter')
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF2

Secure RTV transactional locked-identity-anchor update 0.1.23 PASSED.

Known-good checkpoint:
  $CHECKPOINT

One-command manual restoration:
  $CHECKPOINT/restore-known-good.sh

This update changes only backend_krea.py. It does not modify the GUI, the
preview-pacing changes, the recorder/metadata implementation, the Krea model
loader, SageAttention, the downloaded model files, or the sandbox policy.

Behavior change:
  - If generation starts from an uploaded image, that image becomes the locked
    identity anchor immediately.
  - If generation starts from text, Secure RTV captures a locked identity anchor
    from an early clean generated frame.
  - Automatic refreshes now restart from the locked identity anchor when one is
    available, instead of ratcheting drift from the latest frame.

Default capture frame:
  4

Optional tuning before launch:
  export SRTV_IDENTITY_ANCHOR_CAPTURE_FRAME=4

Recommended first test:
  cd $ROOT
  export SRTV_IDENTITY_ANCHOR_CAPTURE_FRAME=4
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

Recommended settings for the first run:
  Denoising steps: 4
  Context frames: 2
  Automatic refresh: enabled
  Refresh interval: 2 video seconds

If this noticeably reduces drift but causes visible motion resets, the next
revision should be a deeper integration that combines a locked first frame with
recent context retention inside the Krea session logic.
EOF2
