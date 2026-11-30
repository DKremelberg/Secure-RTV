#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOOLS="$ROOT/.tools"
GUI_VENV="$ROOT/.venv-gui"
BACKEND="$ROOT/vendor/krea-realtime-video"
BACKEND_ENV="$BACKEND/.venv"
BUILD_CACHE="$ROOT/.build-cache"
CORE_WHEEL="$BUILD_CACHE/secure_rtv_core-0.1.1.post1-py3-none-any.whl"

fail() {
  printf 'Secure RTV repair failed: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -ne 0 ]] || fail "do not run this script as root"
[[ -d "$ROOT" ]] || fail "project root does not exist: $ROOT"
[[ ! -L "$ROOT" ]] || fail "project root must not be a symbolic link"
[[ -x "$TOOLS/bin/uv" ]] || fail "uv environment is missing: $TOOLS/bin/uv"
[[ -x "$GUI_VENV/bin/python" ]] || fail "GUI environment is missing: $GUI_VENV"
[[ -x "$BACKEND_ENV/bin/python" ]] || fail "backend environment is missing: $BACKEND_ENV"
[[ -f "$ROOT/install.json" ]] || fail "installation manifest is missing: $ROOT/install.json"
[[ -f "$ROOT/scripts/verify_release.sh" ]] || fail "release verifier is missing"
command -v bwrap >/dev/null || fail "bubblewrap is not installed"
command -v python3.11 >/dev/null || fail "python3.11 is not installed"

printf '\n==> Re-verifying the supplied Secure RTV source release\n'
(
  cd "$ROOT"
  ./scripts/verify_release.sh
)

mkdir -p "$BUILD_CACHE"
chmod 700 "$BUILD_CACHE" 2>/dev/null || true

printf '\n==> Building a backend-only Secure RTV wheel from verified local source\n'
ROOT="$ROOT" CORE_WHEEL="$CORE_WHEEL" /usr/bin/python3.11 - <<'PY'
from __future__ import annotations

import base64
import csv
import hashlib
import io
import os
import zipfile
from pathlib import Path

root = Path(os.environ["ROOT"]).resolve(strict=True)
wheel = Path(os.environ["CORE_WHEEL"])
wheel.parent.mkdir(parents=True, exist_ok=True)
dist_info = "secure_rtv_core-0.1.1.post1.dist-info"
fixed_time = (1980, 1, 1, 0, 0, 0)


def digest(data: bytes) -> tuple[str, str]:
    encoded = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
    return f"sha256={encoded.decode('ascii')}", str(len(data))


def add(archive: zipfile.ZipFile, name: str, data: bytes) -> None:
    info = zipfile.ZipInfo(name, fixed_time)
    info.create_system = 3
    info.external_attr = 0o100644 << 16
    info.compress_type = zipfile.ZIP_DEFLATED
    archive.writestr(info, data, compresslevel=9)

entries: dict[str, bytes] = {}
for source in sorted((root / "secure_rtv").glob("*.py")):
    if source.is_symlink() or not source.is_file():
        raise SystemExit(f"unsafe source member: {source}")
    entries[f"secure_rtv/{source.name}"] = source.read_bytes()

entries[f"{dist_info}/METADATA"] = (
    "Metadata-Version: 2.3\n"
    "Name: secure-rtv-core\n"
    "Version: 0.1.1.post1\n"
    "Summary: Backend runtime portion of Secure RTV\n"
    "License-Expression: MIT\n"
    "Requires-Python: >=3.11,<3.12\n"
    "\n"
).encode("utf-8")
entries[f"{dist_info}/WHEEL"] = (
    "Wheel-Version: 1.0\n"
    "Generator: Secure RTV local repair builder\n"
    "Root-Is-Purelib: true\n"
    "Tag: py3-none-any\n"
    "\n"
).encode("utf-8")
entries[f"{dist_info}/top_level.txt"] = b"secure_rtv\n"

rows: list[list[str]] = []
for name in sorted(entries):
    checksum, size = digest(entries[name])
    rows.append([name, checksum, size])
record_name = f"{dist_info}/RECORD"
rows.append([record_name, "", ""])
buffer = io.StringIO(newline="")
csv.writer(buffer, lineterminator="\n").writerows(rows)
entries[record_name] = buffer.getvalue().encode("utf-8")

temporary = wheel.with_suffix(".whl.tmp")
with zipfile.ZipFile(temporary, "w") as archive:
    for name in sorted(entries):
        add(archive, name, entries[name])
temporary.replace(wheel)
print(f"built {wheel}")
print(f"sha256:{hashlib.sha256(wheel.read_bytes()).hexdigest()}")
PY
chmod 600 "$CORE_WHEEL"

repair_sandbox() {
  local -a args=(
    --die-with-parent
    --new-session
    --unshare-user
    --unshare-pid
    --unshare-ipc
    --unshare-uts
    --unshare-cgroup-try
    --disable-userns
    --cap-drop ALL
    --clearenv
    --proc /proc
    --dev /dev
    --tmpfs /tmp
    --tmpfs /run
    --tmpfs /home
    --dir /home/build
    --dir /etc
    --ro-bind /usr /usr
    --ro-bind-try /bin /bin
    --ro-bind-try /sbin /sbin
    --ro-bind-try /lib /lib
    --ro-bind-try /lib64 /lib64
    --ro-bind "$TOOLS" /tools
    --ro-bind "$BACKEND" /src
    --bind "$BACKEND_ENV" /env
    --bind "$BUILD_CACHE" /cache
    --setenv HOME /home/build
    --setenv USER build
    --setenv LOGNAME build
    --setenv LANG C.UTF-8
    --setenv PATH /tools/bin:/usr/local/bin:/usr/bin:/bin
    --setenv VIRTUAL_ENV /env
    --setenv UV_PROJECT_ENVIRONMENT /env
    --setenv PYTHONNOUSERSITE 1
    --setenv PYTHONDONTWRITEBYTECODE 1
    --setenv PIP_DISABLE_PIP_VERSION_CHECK 1
    --setenv PIP_CONFIG_FILE /dev/null
    --setenv PIP_CACHE_DIR /cache/pip
    --setenv UV_CACHE_DIR /cache/uv
    --setenv UV_NO_SYSTEM_CONFIG 1
    --setenv UV_PYTHON_DOWNLOADS never
    --setenv UV_LINK_MODE copy
    --setenv XDG_CACHE_HOME /cache
    --setenv HF_HOME /cache/huggingface
    --setenv HF_HUB_DISABLE_TELEMETRY 1
    --setenv DO_NOT_TRACK 1
    --chdir /src
  )
  local item
  for item in \
    /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/localtime \
    /etc/ld.so.cache /etc/ld.so.conf /etc/ld.so.conf.d \
    /etc/ssl /etc/ca-certificates.conf; do
    [[ -e "$item" ]] && args+=(--ro-bind "$item" "$item")
  done
  /usr/bin/bwrap "${args[@]}" "$@"
}

printf '\n==> Restoring Krea\047s frozen dependency versions\n'
repair_sandbox /tools/bin/uv pip install \
  --python /env/bin/python \
  --reinstall --no-deps --only-binary=:all: \
  filelock==3.18.0 \
  fsspec==2025.7.0 \
  markupsafe==3.0.2 \
  networkx==3.4.2 \
  numpy==2.1.2 \
  pillow==10.4.0 \
  setuptools==80.9.0 \
  typing-extensions==4.14.1

printf '\n==> Replacing GUI-oriented backend package metadata\n'
# The old application wheel declared GUI-only dependencies globally. Remove it
# from the inference environment and install the backend-only wheel. The trusted
# GUI environment remains unchanged and retains its hash-locked Qt packages.
repair_sandbox /tools/bin/uv pip uninstall \
  --python /env/bin/python secure-rtv || true
repair_sandbox /tools/bin/uv pip install \
  --python /env/bin/python --no-index --no-deps \
  /cache/secure_rtv_core-0.1.1.post1-py3-none-any.whl

printf '\n==> Checking the repaired backend dependency graph\n'
repair_sandbox /tools/bin/uv pip check --python /env/bin/python

printf '\n==> Checking exact critical runtime versions\n'
repair_sandbox /env/bin/python - <<'PY'
from importlib.metadata import version
import torch
import secure_rtv

expected = {
    "filelock": "3.18.0",
    "fsspec": "2025.7.0",
    "networkx": "3.4.2",
    "numpy": "2.1.2",
    "Pillow": "10.4.0",
    "setuptools": "80.9.0",
    "typing-extensions": "4.14.1",
    "secure-rtv-core": "0.1.1.post1",
}
for package, wanted in expected.items():
    actual = version(package)
    if actual != wanted:
        raise SystemExit(f"{package}: expected {wanted}, found {actual}")
if torch.__version__ != "2.8.0+cu128":
    raise SystemExit(f"torch: expected 2.8.0+cu128, found {torch.__version__}")
if torch.version.cuda != "12.8":
    raise SystemExit(f"PyTorch CUDA runtime: expected 12.8, found {torch.version.cuda}")
print("backend versions are consistent")
print("Secure RTV module version:", secure_rtv.__version__)
print("PyTorch:", torch.__version__)
print("CUDA runtime:", torch.version.cuda)
PY

printf '\n==> Checking the trusted GUI environment\n'
"$GUI_VENV/bin/python" -m pip check
"$GUI_VENV/bin/python" -I - <<'PY'
import numpy
from PySide6 import QtCore
import secure_rtv
print("GUI NumPy:", numpy.__version__)
print("Qt:", QtCore.qVersion())
print("Secure RTV:", secure_rtv.__version__)
PY

printf '\n==> Verifying the mandatory runtime sandbox\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_VENV/bin/python" -I -m secure_rtv.verify

printf '\n==> Exercising authenticated IPC, live prompting and FFmpeg\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_VENV/bin/python" -I -m secure_rtv.self_test

printf '\nSecure RTV backend repair PASSED.\n'
printf 'Next, test the native application with the mock generator:\n  %q\n' \
  "$ROOT/scripts/run_mock.sh"
printf 'Do not rerun the old install_debian_clipfix.sh; it contains the resolver bug repaired here.\n'
