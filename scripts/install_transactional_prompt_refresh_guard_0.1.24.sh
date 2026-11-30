#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE="$ROOT/secure_rtv/backend_krea.py"
GUI_COPY="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_COPY="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-prompt-refresh-guard-$STAMP"
WORK="$ROOT/.build-cache/prompt-refresh-guard-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional prompt-refresh-guard update failed: %s\n' "$*" >&2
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
      printf '\nThe prompt-refresh-guard update failed, so the prior adapter was restored automatically.\n' >&2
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
  fail "close Secure RTV before applying the prompt-refresh-guard update"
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
  'self._identity_anchor = None' \
  'self._identity_anchor_source = None' \
  'self._display_frames_generated += 1' \
  'def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:' \
  'def _refresh_due(self) -> bool:' \
  'Automatically refreshed streaming state from %s (refresh %d)'
do
  grep -Fq "$token" "$SOURCE" ||
    fail "current backend adapter is missing the expected token: $token"
done

if grep -Fq 'self._prompt_transition_blocks_remaining = 0' "$SOURCE"; then
  fail "the prompt-refresh-guard update is already installed; no changes were made"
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

old_state = '''        self._display_frames_generated = 0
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
new_state = '''        self._display_frames_generated = 0
        self._frames_since_anchor_reset = 0
        self._prompt_transition_blocks_remaining = 0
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

old_on_frames = '''            for frame in frames:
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
new_on_frames = '''            for frame in frames:
                contiguous = np.ascontiguousarray(frame)
                self._latest_frame = contiguous.copy()
                self._frames_since_refresh += 1
                self._display_frames_generated += 1
                self._frames_since_anchor_reset += 1
                if (
                    self._identity_anchor_enabled
                    and self._identity_anchor is None
                    and self._frames_since_anchor_reset
                    >= self._identity_anchor_capture_frame
                ):
                    self._identity_anchor = Image.fromarray(
                        contiguous.copy(), mode="RGB"
                    )
                    self._identity_anchor_source = (
                        f"generated_frame_after_reset_{self._frames_since_anchor_reset}"
                    )
                    log.info(
                        "Locked identity anchor from generated frame %d after reset",
                        self._frames_since_anchor_reset,
                    )
                self.frame_callback(contiguous)
'''

old_update = '''    def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:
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
'''
new_update = '''    def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:
        self._current_prompt = prompt
        if self._session is None or self._models is None:
            return
        self._session.params.prompt = prompt
        blend_blocks = max(2, interpolation_blocks)
        self._prompt_transition_blocks_remaining = max(
            self._prompt_transition_blocks_remaining,
            blend_blocks + 1,
        )
        self._frames_since_refresh = 0
        self._frames_since_anchor_reset = 0
        if self._identity_anchor_enabled:
            self._identity_anchor = None
            self._identity_anchor_source = None
        log.info(
            "Queued live prompt transition; suspended auto refresh for %d blocks",
            self._prompt_transition_blocks_remaining,
        )
        if self._session.current_prompt_embeds is None:
            return
        self._session.interpolate_prompt_embeds(
            self._models,
            prompt,
            blend_blocks,
        )
'''

old_refresh_due = '''    def _refresh_due(self) -> bool:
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
'''
new_refresh_due = '''    def _refresh_due(self) -> bool:
        if (
            not self._auto_refresh_enabled
            or self._session is None
            or self._latest_frame is None
            or self._frames_since_refresh < self._auto_refresh_target_frames
            or self._prompt_transition_blocks_remaining > 0
        ):
            return False
        # Do not cut across an active live-prompt blend. Refresh at the first
        # block boundary after the interpolated embeddings have been consumed.
        return not bool(
            getattr(self._session, "interpolated_prompt_embeds", [])
        )
'''

old_generate = '''    def generate_one(self) -> int | None:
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
'''
new_generate = '''    def generate_one(self) -> int | None:
        if self._session is None or self._models is None:
            raise RuntimeError("no active generation session")
        try:
            self._session.generate_block(self._models)
        except asyncio.CancelledError:
            self._finished = True
            return None

        self._blocks_generated += 1
        if self._prompt_transition_blocks_remaining > 0:
            self._prompt_transition_blocks_remaining -= 1
        if self._blocks_generated >= self._total_blocks:
            self._finished = True
            return None

        if self._refresh_from_latest_frame():
            return self._refresh_count
        return None
'''

replacements = [
    (old_state, new_state, 'state reset block'),
    (old_on_frames, new_on_frames, 'frame callback block'),
    (old_update, new_update, 'update_prompt block'),
    (old_refresh_due, new_refresh_due, 'refresh_due block'),
    (old_generate, new_generate, 'generate_one block'),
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
    'self._frames_since_anchor_reset = 0',
    'self._prompt_transition_blocks_remaining = 0',
    'suspended auto refresh for %d blocks',
    'generated_frame_after_reset_',
    'or self._prompt_transition_blocks_remaining > 0',
):
    if token not in text:
        raise SystemExit(f'missing candidate token: {token}')
print('PASS candidate syntax and patch markers')
PY

"$BACKEND_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from pathlib import Path
from types import SimpleNamespace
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
backend._models = object()
interp_calls = {}
backend._session = SimpleNamespace(
    params=SimpleNamespace(prompt='old'),
    current_prompt_embeds=object(),
    interpolate_prompt_embeds=lambda models, prompt, blocks: interp_calls.update(
        {'models': models, 'prompt': prompt, 'blocks': blocks}
    ),
)
backend._current_prompt = 'old'
backend._identity_anchor_enabled = True
backend._identity_anchor = Image.new('RGB', (832, 480), (1, 2, 3))
backend._identity_anchor_source = 'input_image'
backend._frames_since_refresh = 99
backend._frames_since_anchor_reset = 7
backend._prompt_transition_blocks_remaining = 0
backend.update_prompt('new prompt', 4)
assert backend._current_prompt == 'new prompt'
assert backend._session.params.prompt == 'new prompt'
assert interp_calls['prompt'] == 'new prompt'
assert interp_calls['blocks'] == 4
assert backend._prompt_transition_blocks_remaining == 5
assert backend._frames_since_refresh == 0
assert backend._frames_since_anchor_reset == 0
assert backend._identity_anchor is None
assert backend._identity_anchor_source is None
print('PASS update_prompt resets refresh timing and clears the stale anchor')

backend._auto_refresh_enabled = True
backend._latest_frame = np.zeros((2, 2, 3), dtype=np.uint8)
backend._auto_refresh_target_frames = 1
backend._frames_since_refresh = 1
backend._session = SimpleNamespace(interpolated_prompt_embeds=[])
backend._prompt_transition_blocks_remaining = 3
assert backend._refresh_due() is False
backend._prompt_transition_blocks_remaining = 0
assert backend._refresh_due() is True
print('PASS refresh is deferred while a prompt transition cooldown is active')

backend._session = SimpleNamespace(generate_block=lambda models: None)
backend._models = object()
backend._finished = False
backend._blocks_generated = 0
backend._total_blocks = 20
backend._prompt_transition_blocks_remaining = 3
backend._refresh_from_latest_frame = lambda: False
result = backend.generate_one()
assert result is None
assert backend._blocks_generated == 1
assert backend._prompt_transition_blocks_remaining == 2
print('PASS generation decrements the prompt-transition refresh cooldown')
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

from PIL import Image

from secure_rtv.backend_krea import KreaBackend

backend = KreaBackend(
    Path('/nonexistent/backend'),
    Path('/nonexistent/models'),
    Path('/nonexistent/config'),
    lambda frame: None,
)
backend._models = object()
call = {}
backend._session = SimpleNamespace(
    params=SimpleNamespace(prompt='before'),
    current_prompt_embeds=object(),
    interpolate_prompt_embeds=lambda models, prompt, blocks: call.update(
        {'prompt': prompt, 'blocks': blocks}
    ),
)
backend._identity_anchor_enabled = True
backend._identity_anchor = Image.new('RGB', (832, 480), (8, 8, 8))
backend._identity_anchor_source = 'generated_frame_after_reset_4'
backend._frames_since_refresh = 42
backend._frames_since_anchor_reset = 9
backend._prompt_transition_blocks_remaining = 0
backend.update_prompt('after', 3)
assert call == {'prompt': 'after', 'blocks': 3}
assert backend._prompt_transition_blocks_remaining == 4
assert backend._frames_since_refresh == 0
assert backend._frames_since_anchor_reset == 0
assert backend._identity_anchor is None
print('PASS installed prompt-refresh-guard adapter')
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF2

Secure RTV transactional prompt-refresh-guard update 0.1.24 PASSED.

Known-good checkpoint:
  $CHECKPOINT

One-command manual restoration:
  $CHECKPOINT/restore-known-good.sh

This update changes only backend_krea.py. It preserves the current working
preview-pacing, locked-identity-anchor, recorder/metadata, Krea loader,
SageAttention, model files, and sandbox policy.

Behavior change:
  - when you click Apply Prompt Now, Secure RTV resets the refresh timer,
    clears the stale locked anchor, and suspends automatic refresh for the
    prompt-blend period plus one extra block;
  - while the new prompt is taking effect, automatic refresh cannot immediately
    pull the stream back toward the old scene;
  - after a few new frames, Secure RTV captures a fresh locked identity anchor
    from the post-change stream.

Recommended first test:
  cd $ROOT
  export SRTV_IDENTITY_ANCHOR_CAPTURE_FRAME=4
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

Prompt-change test suggestion:
  - Automatic refresh: enabled
  - Refresh interval: 2 video seconds
  - Denoising steps: 4
  - Context frames: 2
  - Prompt blend blocks: 4
  - Start a run, wait until it stabilizes, then change the prompt once.

Expected improvement:
  the live prompt change should become visible again without needing to stop
  and restart the whole run.
EOF2
