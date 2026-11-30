#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE_PACKAGE="$ROOT/secure_rtv"
GUI_PACKAGE="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv"
BACKEND_PACKAGE="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-soft-identity-lock-$STAMP"
WORK="$ROOT/.build-cache/soft-identity-lock-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional soft-identity-lock update failed: %s\n' "$*" >&2
  exit 1
}

declare -a TARGETS=(
  "$SOURCE_PACKAGE/backend_krea.py"
  "$GUI_PACKAGE/backend_krea.py"
  "$BACKEND_PACKAGE/backend_krea.py"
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
      printf '\nThe soft-identity-lock update failed, so the prior adapter was restored automatically.\n' >&2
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
  fail "close Secure RTV before applying the soft-identity-lock update"
fi

printf '\n==> Validating the current continuous Switch Scene installation\n'
[[ -x "$BACKEND_PY" ]] || fail "backend interpreter is missing: $BACKEND_PY"
[[ -x "$ROOT/scripts/verify_sandbox.sh" ]] || fail "sandbox verifier is missing"
for target in "${TARGETS[@]}"; do
  [[ -f "$target" && ! -L "$target" ]] ||
    fail "required regular file is missing or is a symlink: $target"
  [[ -r "$target" && -w "$target" ]] ||
    fail "required file is not readable and writable: $target"
done

SOURCE_SHA="$(sha256sum "${TARGETS[0]}" | awk '{print $1}')"
GUI_SHA="$(sha256sum "${TARGETS[1]}" | awk '{print $1}')"
BACKEND_SHA="$(sha256sum "${TARGETS[2]}" | awk '{print $1}')"
[[ "$SOURCE_SHA" == "$GUI_SHA" && "$SOURCE_SHA" == "$BACKEND_SHA" ]] ||
  fail "the three backend_krea.py copies are not synchronized; no changes were made"

for token in \
  'def switch_scene(self, prompt: str) -> None:' \
  'Continuous mode: automatic temporal refresh is disabled' \
  'Queued live prompt transition in continuous mode' \
  'kv_cache_num_frames=self._kv_frames,' \
  'start_frame=None,'
do
  grep -Fq "$token" "${TARGETS[0]}" ||
    fail "current backend adapter is missing the expected token: $token"
done

if grep -Fq 'SRTV_KEEP_FIRST_FRAME' "${TARGETS[0]}"; then
  fail "the soft-identity-lock update appears to be already installed; no changes were made"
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
  "${TARGETS[0]}"
  "${TARGETS[1]}"
  "${TARGETS[2]}"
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

printf '\nKnown-good Secure RTV backend adapter restored.\n'
EOF2
chmod 700 "$CHECKPOINT/restore-known-good.sh"
printf 'Known-good checkpoint:\n  %s\n' "$CHECKPOINT"
printf 'Manual one-command restoration:\n  %s\n' "$CHECKPOINT/restore-known-good.sh"

printf '\n==> Building the complete temporary candidate package\n'
mkdir -p "$CANDIDATE_PACKAGE"
cp -a "$SOURCE_PACKAGE/." "$CANDIDATE_PACKAGE/"
[[ -f "$CANDIDATE_PACKAGE/backend_krea.py" && ! -L "$CANDIDATE_PACKAGE/backend_krea.py" ]] ||
  fail "candidate package copy is missing backend_krea.py"
[[ -f "$CANDIDATE_PACKAGE/__init__.py" && ! -L "$CANDIDATE_PACKAGE/__init__.py" ]] ||
  fail "candidate package copy is missing __init__.py"

printf '\n==> Enabling Krea soft first-frame context retention in the candidate\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
from __future__ import annotations

import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
ast.parse(text, filename=str(path))

old = '''            kv_cache_num_frames=self._kv_frames,
'''
new = '''            # Soft identity lock: retain the first latent frame of the
            # current scene while continuing to use recent motion context.
            # This does not restart or rewind the generation session.
            keep_first_frame=(
                os.environ.get("SRTV_KEEP_FIRST_FRAME", "true")
                .strip()
                .lower()
                not in {"0", "false", "no", "off"}
            ),
            kv_cache_num_frames=self._kv_frames,
'''

count = text.count(old)
if count != 1:
    raise SystemExit(
        "candidate patch anchor mismatch: expected exactly one "
        f"kv_cache_num_frames assignment, found {count}"
    )
if "SRTV_KEEP_FIRST_FRAME" in text:
    raise SystemExit("candidate already contains the soft identity lock")

text = text.replace(old, new, 1)
ast.parse(text, filename=str(path))
path.write_text(text, encoding="utf-8")
PY

printf '\n==> Running static and behavioral tests against the temporary candidate\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
ast.parse(text, filename=str(path))
for token in (
    'keep_first_frame=(',
    'SRTV_KEEP_FIRST_FRAME',
    'This does not restart or rewind the generation session.',
    'def switch_scene(self, prompt: str) -> None:',
    'Continuous mode: automatic temporal refresh is disabled',
):
    if token not in text:
        raise SystemExit(f"candidate backend is missing: {token}")
print("PASS candidate syntax and required markers")
PY

"$BACKEND_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from __future__ import annotations

import os
from pathlib import Path
from types import SimpleNamespace
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

from secure_rtv.backend_krea import KreaBackend


class FakeGenerateParams:
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


class FakeGenerationSession:
    def __init__(self, *, params, config, frame_callback, models):
        self.params = params
        self.config = config
        self.frame_callback = frame_callback
        self.models = models

    def dispose(self):
        return None


backend = KreaBackend(
    Path("/nonexistent/backend"),
    Path("/nonexistent/models"),
    Path("/nonexistent/config"),
    lambda frame: None,
)
backend._module = SimpleNamespace(
    GenerateParams=FakeGenerateParams,
    GenerationSession=FakeGenerationSession,
    torch=SimpleNamespace(uint8=object()),
)
backend._models = object()
backend._config = object()
backend._current_prompt = "soft identity lock test"
backend._width = 832
backend._height = 480
backend._seed = 123
backend._steps = 4
backend._kv_frames = 3
backend._total_blocks = 30
backend._blocks_generated = 5

os.environ.pop("SRTV_KEEP_FIRST_FRAME", None)
backend._new_session(None)
assert backend._session.params.keep_first_frame is True
assert backend._session.params.kv_cache_num_frames == 3
print("PASS soft identity lock defaults to enabled")

os.environ["SRTV_KEEP_FIRST_FRAME"] = "false"
backend._new_session(None)
assert backend._session.params.keep_first_frame is False
print("PASS SRTV_KEEP_FIRST_FRAME=false provides a rollback-free escape hatch")

os.environ["SRTV_KEEP_FIRST_FRAME"] = "true"
backend._session = FakeGenerationSession(
    params=SimpleNamespace(),
    config=object(),
    frame_callback=lambda *args: None,
    models=object(),
)
backend._latest_frame = object()
backend._frames_since_refresh = 12
backend._frames_since_anchor_reset = 7
backend._prompt_transition_blocks_remaining = 0
backend._identity_anchor = None
backend._identity_anchor_source = None
old_blocks = backend._blocks_generated
backend.switch_scene("a new stable scene")
assert backend._blocks_generated == old_blocks
assert backend._session.params.keep_first_frame is True
assert backend._session.params.start_frame is None
print("PASS Switch Scene starts a new soft-locked scene without resetting run duration")
PY

printf '\n==> Confirming live files remained unchanged during candidate testing\n'
[[ "$(sha256sum "${TARGETS[0]}" | awk '{print $1}')" == "$SOURCE_SHA" ]] ||
  fail "live source adapter changed during candidate testing"
[[ "$(sha256sum "${TARGETS[1]}" | awk '{print $1}')" == "$GUI_SHA" ]] ||
  fail "live GUI adapter changed during candidate testing"
[[ "$(sha256sum "${TARGETS[2]}" | awk '{print $1}')" == "$BACKEND_SHA" ]] ||
  fail "live backend adapter changed during candidate testing"

printf '\n==> Atomically installing the tested backend adapter\n'
ROLLBACK_ARMED=1
for target in "${TARGETS[@]}"; do
  atomic_copy "$CANDIDATE_PACKAGE/backend_krea.py" "$target"
done

printf '\n==> Running post-install checks\n'
NEW_SHA="$(sha256sum "${TARGETS[0]}" | awk '{print $1}')"
[[ "$(sha256sum "${TARGETS[1]}" | awk '{print $1}')" == "$NEW_SHA" ]] ||
  fail "installed GUI backend adapter is not synchronized"
[[ "$(sha256sum "${TARGETS[2]}" | awk '{print $1}')" == "$NEW_SHA" ]] ||
  fail "installed worker backend adapter is not synchronized"

grep -Fq 'SRTV_KEEP_FIRST_FRAME' "${TARGETS[0]}" ||
  fail "installed backend is missing the soft identity lock"
grep -Fq 'def switch_scene(self, prompt: str) -> None:' "${TARGETS[0]}" ||
  fail "installed backend lost Switch Scene support"
grep -Fq 'Continuous mode: automatic temporal refresh is disabled' "${TARGETS[0]}" ||
  fail "installed backend lost continuous-mode refresh protection"

"$BACKEND_PY" -B -I - <<'PY'
from __future__ import annotations

import os
from pathlib import Path
from types import SimpleNamespace

from secure_rtv.backend_krea import KreaBackend


class FakeGenerateParams:
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


class FakeGenerationSession:
    def __init__(self, *, params, config, frame_callback, models):
        self.params = params


backend = KreaBackend(
    Path("/nonexistent/backend"),
    Path("/nonexistent/models"),
    Path("/nonexistent/config"),
    lambda frame: None,
)
backend._module = SimpleNamespace(
    GenerateParams=FakeGenerateParams,
    GenerationSession=FakeGenerationSession,
    torch=SimpleNamespace(uint8=object()),
)
backend._models = object()
backend._config = object()
backend._current_prompt = "installed soft lock test"
backend._width = 832
backend._height = 480
backend._seed = 5
backend._steps = 4
backend._kv_frames = 3
backend._total_blocks = 20
backend._blocks_generated = 2
os.environ.pop("SRTV_KEEP_FIRST_FRAME", None)
backend._new_session(None)
assert backend._session.params.keep_first_frame is True
assert backend._session.params.kv_cache_num_frames == 3
print("PASS installed soft-identity-lock backend adapter")
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF2

Secure RTV transactional soft-identity-lock update 0.1.29 PASSED.

Known-good checkpoint:
  $CHECKPOINT

One-command manual restoration:
  $CHECKPOINT/restore-known-good.sh

This update changes only backend_krea.py. It preserves:
  - continuous generation with automatic temporal refresh disabled;
  - Apply Prompt Now;
  - Switch Scene Now;
  - preview pacing;
  - recording and metadata;
  - SageAttention, model files, and sandbox policy.

Behavior change:
  - each scene now asks Krea to retain its first latent frame as a persistent
    reference while also using the newest temporal context;
  - no session is restarted, rewound, or periodically refreshed;
  - Switch Scene Now automatically begins a new first-frame reference for the
    newly created scene.

Recommended launch:
  cd $ROOT
  SRTV_KEEP_FIRST_FRAME=true \\
  SRTV_ATTENTION_BACKEND=sage \\
  SRTV_COMPILE=false \\
  ./scripts/run.sh

Recommended first test:
  - Context frames: 3
  - Denoising steps: 4
  - Automatic refresh: Off
  - Prompt blend blocks: 4

Emergency escape hatch without uninstalling:
  SRTV_KEEP_FIRST_FRAME=false SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh
EOF2
