#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE="$ROOT/secure_rtv/backend_krea.py"
GUI_COPY="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_COPY="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv/backend_krea.py"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
STAMP="$(date +%Y%m%d-%H%M%S)"
CHECKPOINT="$ROOT/.build-cache/known-good-before-refresh-anchor-fix-$STAMP"
WORK="$ROOT/.build-cache/refresh-anchor-candidate-$STAMP"
CANDIDATE_PARENT="$WORK/package"
CANDIDATE_PACKAGE="$CANDIDATE_PARENT/secure_rtv"
ROLLBACK_ARMED=0
INSTALL_COMMITTED=0

fail() {
  printf 'Secure RTV transactional refresh-anchor fix failed: %s\n' "$*" >&2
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
  printf '\n==> Restoring the pre-fix Secure RTV backend adapter\n' >&2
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
      printf '\nThe refresh-anchor update failed, so the prior adapter was restored automatically.\n' >&2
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
  fail "close Secure RTV before applying the refresh-anchor fix"
fi

printf '\n==> Validating the current automatic-refresh installation\n'
[[ -x "$BACKEND_PY" ]] || fail "backend interpreter is missing: $BACKEND_PY"
[[ -x "$ROOT/scripts/verify_sandbox.sh" ]] ||
  fail "sandbox verifier is missing"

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
  'start_frame=start_frame,' \
  'anchor = Image.fromarray(self._latest_frame.copy(), mode="RGB")' \
  'self._new_session(anchor)'
do
  grep -Fq "$token" "$SOURCE" ||
    fail "current automatic-refresh adapter is missing the expected token: $token"
done

if grep -Fq 'params.start_frame = start_frame.copy()' "$SOURCE"; then
  fail "the refresh-anchor fix is already installed; no changes were made"
fi

"$ROOT/scripts/verify_sandbox.sh"

printf '\n==> Creating a named pre-fix checkpoint\n'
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

cat > "$CHECKPOINT/restore-pre-fix-adapter.sh" <<EOF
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

printf '\nPre-fix Secure RTV backend adapter restored.\n'
EOF
chmod 700 "$CHECKPOINT/restore-pre-fix-adapter.sh"

printf 'Checkpoint:\n  %s\n' "$CHECKPOINT"
printf 'Manual rollback:\n  %s\n' "$CHECKPOINT/restore-pre-fix-adapter.sh"

printf '\n==> Building the corrected adapter away from the live installation\n'
mkdir -p "$CANDIDATE_PACKAGE"
cp "$SOURCE" "$CANDIDATE_PACKAGE/backend_krea.py"
touch "$CANDIDATE_PACKAGE/__init__.py"

/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

old = '''        params = self._module.GenerateParams(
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
'''

new = '''        # Krea validates GenerateParams.start_frame as bytes or a path string,
        # then its server adapter replaces the validated value with a PIL image
        # before GenerationSession is constructed. Secure RTV uses the same
        # two-stage pattern for both image-to-video starts and automatic refresh.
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
            start_frame=None,
        )
        if start_frame is not None:
            if not isinstance(start_frame, Image.Image):
                raise TypeError("start frame must be a PIL image")
            if start_frame.mode != "RGB" or start_frame.size != (
                self._width,
                self._height,
            ):
                start_frame = ImageOps.fit(
                    start_frame.convert("RGB"),
                    (self._width, self._height),
                    method=Image.Resampling.LANCZOS,
                )
            params.start_frame = start_frame.copy()

        def on_frames(tensor, frame_ids, event) -> None:  # noqa: ANN001
'''

count = text.count(old)
if count != 1:
    raise SystemExit(
        "candidate patch anchor mismatch: expected exactly one session block, "
        f"found {count}"
    )

text = text.replace(old, new, 1)
path.write_text(text, encoding="utf-8")
PY

printf '\n==> Running static and behavioral tests against the candidate\n'
/usr/bin/python3 - "$CANDIDATE_PACKAGE/backend_krea.py" <<'PY'
import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
ast.parse(text, filename=str(path))
for token in (
    "start_frame=None,",
    "params.start_frame = start_frame.copy()",
    'raise TypeError("start frame must be a PIL image")',
    "ImageOps.fit(",
):
    if token not in text:
        raise SystemExit(f"candidate adapter is missing: {token}")
print("PASS candidate syntax and patch markers")
PY

"$BACKEND_PY" -B -I - "$CANDIDATE_PARENT" <<'PY'
from __future__ import annotations

from pathlib import Path
from types import SimpleNamespace
import sys

candidate_parent = Path(sys.argv[1])
sys.path.insert(0, str(candidate_parent))

from PIL import Image
from pydantic import BaseModel

from secure_rtv.backend_krea import KreaBackend


class FakeGenerateParams(BaseModel):
    prompt: str
    width: int
    height: int
    seed: int
    strength: float
    kv_cache_num_frames: int
    num_blocks: int
    num_denoising_steps: int
    timestep_shift: float
    block_on_frame: bool
    input_video: str | None
    start_frame: bytes | str | None


class FakeGenerationSession:
    def __init__(self, *, params, config, frame_callback, models):
        self.params = params
        self.config = config
        self.frame_callback = frame_callback
        self.models = models


backend = KreaBackend(
    Path("/nonexistent/backend"),
    Path("/nonexistent/models"),
    Path("/nonexistent/config"),
    lambda frame: None,
)
backend._module = SimpleNamespace(
    GenerateParams=FakeGenerateParams,
    GenerationSession=FakeGenerationSession,
)
backend._models = object()
backend._config = object()
backend._current_prompt = "refresh anchor test"
backend._seed = 12345
backend._steps = 4
backend._kv_frames = 2
backend._total_blocks = 30
backend._blocks_generated = 10
backend._width = 832
backend._height = 480

anchor = Image.new("RGB", (832, 480), (12, 34, 56))
backend._new_session(anchor)
stored = backend._session.params.start_frame
assert isinstance(stored, Image.Image)
assert stored is not anchor
assert stored.mode == "RGB"
assert stored.size == (832, 480)
assert stored.getpixel((0, 0)) == (12, 34, 56)

backend._new_session(None)
assert backend._session.params.start_frame is None

wrong_size = Image.new("L", (416, 240), 127)
backend._new_session(wrong_size)
stored = backend._session.params.start_frame
assert isinstance(stored, Image.Image)
assert stored.mode == "RGB"
assert stored.size == (832, 480)

print("PASS Pydantic validation occurs before PIL assignment")
print("PASS RGB anchor is copied into the session")
print("PASS non-RGB and wrong-sized anchors are normalized")
print("PASS text-to-video start without an anchor remains valid")
PY

printf '\n==> Confirming live files remained unchanged during candidate testing\n'
[[ "$(sha256sum "$SOURCE" | awk '{print $1}')" == "$SOURCE_SHA" ]] ||
  fail "live source adapter changed during candidate testing"
[[ "$(sha256sum "$GUI_COPY" | awk '{print $1}')" == "$GUI_SHA" ]] ||
  fail "live GUI adapter changed during candidate testing"
[[ "$(sha256sum "$BACKEND_COPY" | awk '{print $1}')" == "$BACKEND_SHA" ]] ||
  fail "live backend adapter changed during candidate testing"

printf '\n==> Atomically installing the tested adapter\n'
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
from pydantic import BaseModel

from secure_rtv.backend_krea import KreaBackend


class FakeGenerateParams(BaseModel):
    prompt: str
    width: int
    height: int
    seed: int
    strength: float
    kv_cache_num_frames: int
    num_blocks: int
    num_denoising_steps: int
    timestep_shift: float
    block_on_frame: bool
    input_video: str | None
    start_frame: bytes | str | None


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
)
backend._models = object()
backend._config = object()
backend._current_prompt = "post-install refresh test"
backend._seed = 7
backend._steps = 4
backend._kv_frames = 2
backend._total_blocks = 20
backend._blocks_generated = 5

anchor = Image.new("RGB", (832, 480), (90, 80, 70))
backend._new_session(anchor)
assert isinstance(backend._session.params.start_frame, Image.Image)
assert backend._session.params.start_frame.getpixel((0, 0)) == (90, 80, 70)
print("PASS installed refresh-anchor adapter")
PY

"$ROOT/scripts/verify_sandbox.sh"

INSTALL_COMMITTED=1
trap - EXIT INT TERM

cat <<EOF

Secure RTV transactional refresh-anchor fix 0.1.22 PASSED.

The pre-fix adapter is preserved at:
  $CHECKPOINT

One-command manual rollback:
  $CHECKPOINT/restore-pre-fix-adapter.sh

The GUI, preview pacing, recorder, metadata implementation, Krea model loader,
SageAttention build, model files, and sandbox policy were not modified.

Recommended first test:
  cd $ROOT
  SRTV_ATTENTION_BACKEND=sage SRTV_COMPILE=false ./scripts/run.sh

Use:
  Denoising steps: 4
  Context frames: 2
  Automatic refresh: enabled
  Refresh interval: 4 video seconds

The four-second interval is recommended because the uploaded five-second test
showed visible degradation shortly before its scheduled five-second refresh.
EOF
