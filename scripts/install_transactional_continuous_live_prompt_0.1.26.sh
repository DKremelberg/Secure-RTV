#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE="$ROOT/secure_rtv/backend_krea.py"
GUI_COPY="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_COPY="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-continuous-live-prompt-$STAMP"
WORK="$ROOT/.build-cache/continuous-live-prompt-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional continuous-live-prompt update failed: %s\n' "$*" >&2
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
      printf '\nThe continuous-live-prompt update failed, so the prior adapter was restored automatically.\n' >&2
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
  fail "close Secure RTV before applying the continuous-live-prompt update"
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
  'self._prompt_transition_blocks_remaining = 0' \
  'Queued live prompt transition; suspended auto refresh for %d blocks' \
  'def _refresh_due(self) -> bool:' \
  'def _refresh_from_latest_frame(self) -> bool:' \
  'Automatically refreshed streaming state from %s (refresh %d)'
do
  grep -Fq "$token" "$SOURCE" ||
    fail "current backend adapter is missing the expected token: $token"
done

if grep -Fq 'Continuous mode: automatic temporal refresh is disabled' "$SOURCE"; then
  fail "the continuous-live-prompt update is already installed; no changes were made"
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
import re
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding='utf-8')

# Make the live prompt log message accurate for continuous mode.
old_log = '''        log.info(
            "Queued live prompt transition; suspended auto refresh for %d blocks",
            self._prompt_transition_blocks_remaining,
        )
'''
new_log = '''        log.info(
            "Queued live prompt transition in continuous mode for %d blocks",
            self._prompt_transition_blocks_remaining,
        )
'''
if text.count(old_log) != 1:
    raise SystemExit(
        f"candidate patch anchor mismatch for prompt log block: expected exactly one occurrence, found {text.count(old_log)}"
    )
text = text.replace(old_log, new_log, 1)

refresh_due_pattern = re.compile(
    r"(?ms)^    def _refresh_due\(self\) -> bool:\n.*?(?=^    def )"
)
refresh_from_pattern = re.compile(
    r"(?ms)^    def _refresh_from_latest_frame\(self\) -> bool:\n.*?(?=^    def )"
)

refresh_due_matches = refresh_due_pattern.findall(text)
if len(refresh_due_matches) != 1:
    raise SystemExit(
        f"candidate patch anchor mismatch for _refresh_due: expected exactly one occurrence, found {len(refresh_due_matches)}"
    )
refresh_from_matches = refresh_from_pattern.findall(text)
if len(refresh_from_matches) != 1:
    raise SystemExit(
        f"candidate patch anchor mismatch for _refresh_from_latest_frame: expected exactly one occurrence, found {len(refresh_from_matches)}"
    )

refresh_due_replacement = '''    def _refresh_due(self) -> bool:\n        # Continuous mode: do not perform automatic temporal refreshes.\n        return False\n\n'''
refresh_from_replacement = '''    def _refresh_from_latest_frame(self) -> bool:\n        # Continuous mode: automatic temporal refresh is disabled to avoid\n        # visible looping/restarts and to restore reliable live prompt steering.\n        return False\n\n'''

text = refresh_due_pattern.sub(refresh_due_replacement, text, count=1)
text = refresh_from_pattern.sub(refresh_from_replacement, text, count=1)

if 'Continuous mode: automatic temporal refresh is disabled' not in text:
    raise SystemExit('candidate patch failed to inject continuous-mode refresh disablement')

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
    'Continuous mode: do not perform automatic temporal refreshes.',
    'Continuous mode: automatic temporal refresh is disabled to avoid',
    'Queued live prompt transition in continuous mode for %d blocks',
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

from PIL import Image

from secure_rtv.backend_krea import KreaBackend

backend = KreaBackend(
    Path('/nonexistent/backend'),
    Path('/nonexistent/models'),
    Path('/nonexistent/config'),
    lambda frame: None,
)
backend._auto_refresh_enabled = True
backend._latest_frame = object()
backend._session = SimpleNamespace(interpolated_prompt_embeds=[])
backend._frames_since_refresh = 999999
backend._auto_refresh_target_frames = 1
assert backend._refresh_due() is False
assert backend._refresh_from_latest_frame() is False
print('PASS continuous mode disables automatic refresh unconditionally')

interp_calls = {}
backend._models = object()
backend._session = SimpleNamespace(
    params=SimpleNamespace(prompt='before'),
    current_prompt_embeds=object(),
    interpolate_prompt_embeds=lambda models, prompt, blocks: interp_calls.update(
        {'models': models, 'prompt': prompt, 'blocks': blocks}
    ),
)
backend._identity_anchor_enabled = True
backend._identity_anchor = Image.new('RGB', (832, 480), (9, 9, 9))
backend._identity_anchor_source = 'generated_frame_after_reset_4'
backend._frames_since_refresh = 12
backend._frames_since_anchor_reset = 3
backend._prompt_transition_blocks_remaining = 0
backend.update_prompt('after', 4)
assert interp_calls['prompt'] == 'after'
assert interp_calls['blocks'] == 4
assert backend._frames_since_refresh == 0
assert backend._frames_since_anchor_reset == 0
assert backend._identity_anchor is None
assert backend._identity_anchor_source is None
print('PASS live prompt updates still queue and clear the stale anchor state')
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
backend._auto_refresh_enabled = True
backend._latest_frame = object()
backend._session = SimpleNamespace(interpolated_prompt_embeds=[])
backend._frames_since_refresh = 100
backend._auto_refresh_target_frames = 1
assert backend._refresh_due() is False
assert backend._refresh_from_latest_frame() is False

calls = {}
backend._models = object()
backend._session = SimpleNamespace(
    params=SimpleNamespace(prompt='old'),
    current_prompt_embeds=object(),
    interpolate_prompt_embeds=lambda models, prompt, blocks: calls.update(
        {'prompt': prompt, 'blocks': blocks}
    ),
)
backend._identity_anchor_enabled = True
backend._identity_anchor = Image.new('RGB', (832, 480), (1, 1, 1))
backend._identity_anchor_source = 'generated_frame_after_reset_4'
backend._frames_since_refresh = 88
backend._frames_since_anchor_reset = 2
backend._prompt_transition_blocks_remaining = 0
backend.update_prompt('new prompt', 3)
assert calls == {'prompt': 'new prompt', 'blocks': 3}
assert backend._identity_anchor is None
assert backend._frames_since_refresh == 0
print('PASS installed continuous-live-prompt adapter')
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF2

Secure RTV transactional continuous-live-prompt update 0.1.26 PASSED.

Known-good checkpoint:
  $CHECKPOINT

One-command manual restoration:
  $CHECKPOINT/restore-known-good.sh

This update changes only backend_krea.py. It preserves the current working
preview-pacing, recorder/metadata, Krea loader, SageAttention, model files,
and sandbox policy.

Behavior change:
  - automatic temporal refresh is disabled in continuous mode;
  - no more forced midstream restart loop from auto refresh;
  - live prompt changes are no longer followed by an automatic temporal reset;
  - drift stabilization is deferred for a later revision.

Recommended first test:
  cd $ROOT
  export SRTV_IDENTITY_ANCHOR_CAPTURE_FRAME=4
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

Suggested settings:
  - Automatic refresh: leave it off in the UI (the backend now ignores it)
  - Denoising steps: 4
  - Context frames: 2
  - Prompt blend blocks: 4

Expected improvement:
  the stream should continue forward without visibly restarting, and Apply
  Prompt Now should have a much better chance of visibly affecting the stream.
EOF2
