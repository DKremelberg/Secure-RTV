#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SOURCE="$ROOT/secure_rtv/sandbox.py"
GUI_COPY="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/sandbox.py"
BACKEND_COPY="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv/sandbox.py"
BACKUP_DIR="$ROOT/.build-cache/blackwell-attention-repair-$(date +%Y%m%d-%H%M%S)"

fail() {
  printf 'Secure RTV Blackwell attention repair failed: %s\n' "$*" >&2
  exit 1
}

for path in "$SOURCE" "$GUI_COPY" "$BACKEND_COPY"; do
  [[ -f "$path" ]] || fail "required sandbox module is missing: $path"
done
mkdir -p "$BACKUP_DIR"

printf '\n==> Backing up the synchronized sandbox modules\n'
for path in "$SOURCE" "$GUI_COPY" "$BACKEND_COPY"; do
  name="$(printf '%s' "$path" | sed 's#/#_#g; s#^_##')"
  cp --preserve=mode,timestamps "$path" "$BACKUP_DIR/$name.before"
done

printf '\n==> Adding a selectable SageAttention/SDPA policy\n'
/usr/bin/python3 - "$SOURCE" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

helper_marker = "def _disable_sageattention() -> str:"
setenv_marker = '"DISABLE_SAGEATTENTION"'

if helper_marker not in text:
    anchor = '''def _cuda_device() -> str:
    raw = os.environ.get("SRTV_CUDA_DEVICE", "0").strip()
    if re.fullmatch(r"[0-9]+", raw) is None:
        raise SandboxError("SRTV_CUDA_DEVICE must be a single non-negative GPU index")
    return raw


'''
    if text.count(anchor) != 1:
        raise SystemExit(
            "could not find the exact CUDA-device helper anchor; no changes made"
        )
    helper = '''def _disable_sageattention() -> str:
    """Return the Krea SageAttention disable flag for the selected backend.

    PyTorch SDPA is the portable default. SageAttention remains opt-in for a
    future wheel that is verified to contain kernels for the installed GPU.
    """

    raw = os.environ.get("SRTV_ATTENTION_BACKEND", "sdpa").strip().lower()
    if raw in {"sdpa", "pytorch"}:
        return "1"
    if raw in {"sage", "sageattention"}:
        return "0"
    raise SandboxError(
        "SRTV_ATTENTION_BACKEND must be 'sdpa' or 'sage'"
    )


'''
    text = text.replace(anchor, anchor + helper, 1)

if setenv_marker not in text:
    anchor = '''            "--setenv",
            "DO_COMPILE",
            _compile_setting(),
'''
    if text.count(anchor) != 1:
        raise SystemExit(
            "could not find the exact DO_COMPILE environment anchor; no changes made"
        )
    replacement = '''            "--setenv",
            "DO_COMPILE",
            _compile_setting(),
            "--setenv",
            "DISABLE_SAGEATTENTION",
            _disable_sageattention(),
'''
    text = text.replace(anchor, replacement, 1)

path.write_text(text, encoding="utf-8")
print(f"patched: {path}")
PY

printf '\n==> Synchronizing installed copies\n'
for target in "$GUI_COPY" "$BACKEND_COPY"; do
  install -m 644 "$SOURCE" "$target"
  printf 'SYNC  %s\n' "$target"
done

printf '\n==> Verifying syntax without generating bytecode\n'
/usr/bin/python3 - "$SOURCE" <<'PY'
import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
ast.parse(text, filename=str(path))
for token in (
    "def _disable_sageattention() -> str:",
    'os.environ.get("SRTV_ATTENTION_BACKEND", "sdpa")',
    '"DISABLE_SAGEATTENTION"',
    "_disable_sageattention(),",
):
    if token not in text:
        raise SystemExit(f"missing expected repair token: {token}")
print("attention policy patch is present and syntactically valid")
PY

printf '\n==> Exercising default, Sage opt-in, and invalid settings\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
QT_QPA_PLATFORM=offscreen \
"$ROOT/.venv-gui/bin/python" -B -I - <<'PY'
from __future__ import annotations

import os

from secure_rtv.paths import InstallLayout, SessionLayout
from secure_rtv.sandbox import SandboxError, build_worker_plan


def env_value(command: list[str], name: str) -> str:
    matches = []
    for index in range(len(command) - 2):
        if command[index:index + 2] == ["--setenv", name]:
            matches.append(command[index + 2])
    if len(matches) != 1:
        raise RuntimeError(f"expected exactly one {name} setting, found {matches}")
    return matches[0]


layout = InstallLayout.load()
session = SessionLayout.create()
try:
    os.environ.pop("SRTV_ATTENTION_BACKEND", None)
    default_plan = build_worker_plan(
        layout,
        session,
        mock=False,
        handshake_token="a" * 64,
    )
    assert env_value(default_plan.command, "DISABLE_SAGEATTENTION") == "1"
    print("PASS  default attention backend: PyTorch SDPA")

    os.environ["SRTV_ATTENTION_BACKEND"] = "sage"
    sage_plan = build_worker_plan(
        layout,
        session,
        mock=False,
        handshake_token="b" * 64,
    )
    assert env_value(sage_plan.command, "DISABLE_SAGEATTENTION") == "0"
    print("PASS  optional attention backend: SageAttention")

    os.environ["SRTV_ATTENTION_BACKEND"] = "invalid"
    try:
        build_worker_plan(
            layout,
            session,
            mock=False,
            handshake_token="c" * 64,
        )
    except SandboxError:
        print("PASS  invalid attention backend rejected")
    else:
        raise RuntimeError("invalid attention backend was not rejected")
finally:
    session.cleanup()
    os.environ.pop("SRTV_ATTENTION_BACKEND", None)
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF

Secure RTV Blackwell attention fallback repair PASSED.
Backups: $BACKUP_DIR

Secure RTV now defaults to PyTorch scaled-dot-product attention, which avoids
the incompatible SageAttention SM89 kernel in the currently installed wheel.

Launch the real backend with:
  cd $ROOT
  SRTV_ATTENTION_BACKEND=sdpa SRTV_COMPILE=false ./scripts/run.sh

Do not select SRTV_ATTENTION_BACKEND=sage until a Blackwell-compatible
SageAttention build has been installed and verified.
EOF
