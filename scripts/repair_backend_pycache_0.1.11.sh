#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
VENDOR="$ROOT/vendor/krea-realtime-video"
INSTALL_JSON="$ROOT/install.json"
GUI_PY="$ROOT/.venv-gui/bin/python"
SOURCE_APP="$ROOT/secure_rtv/app.py"
GUI_APP="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/app.py"
BACKEND_APP="$VENDOR/.venv/lib/python3.11/site-packages/secure_rtv/app.py"
REPAIR_019="$ROOT/scripts/repair_approved_backend_patch_0.1.9.sh"
REPAIR_0110="$ROOT/scripts/repair_integrity_check_test_0.1.10.sh"
EXPECTED_RELEASE="d9522568fe48ae9ab426ab06a38a65dcd26c0ca41fd19d93cd8055d71dc89d63"
EXPECTED_WRAPPER="f9d7d9ce0b97b596bf23b87ade13ef83d2d3628c148f6ea56930e27b596e5c36"

fail() {
  printf 'Secure RTV backend-pycache repair failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -d "$VENDOR/.git" ]] || fail "pinned backend checkout is missing: $VENDOR"
[[ -f "$INSTALL_JSON" ]] || fail "installation manifest is missing: $INSTALL_JSON"
[[ -x "$GUI_PY" ]] || fail "GUI Python is missing: $GUI_PY"

printf '\n==> Verifying the approved backend patch before cleanup\n'
/usr/bin/python3 - "$VENDOR" "$INSTALL_JSON" "$EXPECTED_RELEASE" "$EXPECTED_WRAPPER" <<'PY'
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

vendor = Path(sys.argv[1])
manifest_path = Path(sys.argv[2])
expected = {
    "release_server.py": sys.argv[3],
    "utils/wan_wrapper.py": sys.argv[4],
}

manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
if manifest.get("approved_backend_patches") != expected:
    raise SystemExit("approved backend manifest is not the expected exact patch set")

head = subprocess.check_output(
    ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor), "rev-parse", "HEAD"],
    text=True,
).strip()
if head != "acf4b7b4e1a3049a0e04782e751d12203334038d":
    raise SystemExit(f"backend commit mismatch: {head}")

changed_raw = subprocess.check_output(
    ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor),
     "diff", "--name-only", "-z", "HEAD", "--"]
)
changed = {
    item.decode("utf-8", errors="surrogateescape")
    for item in changed_raw.split(b"\0") if item
}
if changed != set(expected):
    raise SystemExit(
        "tracked backend changes are not exactly the approved patch set: "
        f"{sorted(changed)}"
    )

for relative, wanted in expected.items():
    path = vendor / relative
    if path.is_symlink() or not path.is_file():
        raise SystemExit(f"approved backend file is not a regular file: {relative}")
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != wanted:
        raise SystemExit(
            f"approved backend hash mismatch for {relative}: expected {wanted}, found {actual}"
        )

tracked_raw = subprocess.check_output(
    ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor), "ls-files", "-z"]
)
tracked = {
    item.decode("utf-8", errors="surrogateescape")
    for item in tracked_raw.split(b"\0") if item
}
unexpected: list[str] = []
for current, directories, files in os.walk(vendor, followlinks=False):
    current_path = Path(current)
    relative_dir = current_path.relative_to(vendor)
    if relative_dir == Path("."):
        directories[:] = [name for name in directories if name not in {".git", ".venv"}]
    for directory in list(directories):
        candidate = current_path / directory
        if candidate.is_symlink():
            relative = candidate.relative_to(vendor).as_posix()
            if relative not in tracked:
                unexpected.append(relative)
            directories.remove(directory)
    for filename in files:
        relative = (current_path / filename).relative_to(vendor).as_posix()
        if relative not in tracked:
            unexpected.append(relative)

bad = []
for relative in unexpected:
    parts = Path(relative).parts
    if "__pycache__" not in parts or Path(relative).suffix not in {".pyc", ".pyo"}:
        bad.append(relative)
if bad:
    raise SystemExit(
        "refusing cleanup because non-cache untracked backend files are present: "
        + ", ".join(sorted(bad)[:20])
    )
print("approved source hashes remain exact")
print("cache artifacts eligible for removal:")
for relative in sorted(unexpected):
    print(f"  {relative}")
PY

printf '\n==> Removing only generated Python bytecode from the backend source tree\n'
while IFS= read -r -d '' directory; do
  printf 'REMOVE  %s\n' "$directory"
  rm -rf -- "$directory"
done < <(
  find "$VENDOR" \
    -path "$VENDOR/.git" -prune -o \
    -path "$VENDOR/.venv" -prune -o \
    -type d -name __pycache__ -print0
)

printf '\n==> Hardening historical repair tests against recreating backend bytecode\n'
/usr/bin/python3 - "$REPAIR_019" "$REPAIR_0110" <<'PY'
from pathlib import Path
import sys

for raw in sys.argv[1:]:
    path = Path(raw)
    if not path.exists():
        print(f"NOTICE  historical repair absent: {path}")
        continue
    text = path.read_text(encoding="utf-8")
    original = text
    replacements = {
        '"$VENDOR/.venv/bin/python" -m py_compile "$BACKEND_APP"':
            'PYTHONPYCACHEPREFIX="$ROOT/.build-cache/test-pycache" "$VENDOR/.venv/bin/python" -m py_compile "$BACKEND_APP"',
        '"$ROOT/vendor/krea-realtime-video/.venv/bin/python" -m py_compile "$BACKEND_APP"':
            'PYTHONPYCACHEPREFIX="$ROOT/.build-cache/test-pycache" "$ROOT/vendor/krea-realtime-video/.venv/bin/python" -m py_compile "$BACKEND_APP"',
    }
    for old, new in replacements.items():
        text = text.replace(old, new)
    if text != original:
        path.write_text(text, encoding="utf-8")
        print(f"PATCH  {path}")
    else:
        print(f"OK     {path}")
PY

printf '\n==> Exercising the strict integrity check without writing bytecode\n'
SRTV_INSTALL_JSON="$INSTALL_JSON" \
QT_QPA_PLATFORM=offscreen \
PYTHONDONTWRITEBYTECODE=1 \
  "$GUI_PY" -I - <<'PY'
from types import SimpleNamespace
from secure_rtv.app import MainWindow
from secure_rtv.paths import InstallLayout

probe = SimpleNamespace(layout=InstallLayout.load(), mock=False)
MainWindow._verify_backend_checkout(probe)
print("strict approved-backend integrity check PASSED")
PY

printf '\n==> Confirming the backend source tree remains free of untracked files\n'
/usr/bin/python3 - "$VENDOR" <<'PY'
from pathlib import Path
import os
import subprocess
import sys

vendor = Path(sys.argv[1])
tracked_raw = subprocess.check_output(
    ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor), "ls-files", "-z"]
)
tracked = {
    item.decode("utf-8", errors="surrogateescape")
    for item in tracked_raw.split(b"\0") if item
}
unexpected: list[str] = []
for current, directories, files in os.walk(vendor, followlinks=False):
    current_path = Path(current)
    relative_dir = current_path.relative_to(vendor)
    if relative_dir == Path("."):
        directories[:] = [name for name in directories if name not in {".git", ".venv"}]
    for directory in list(directories):
        candidate = current_path / directory
        if candidate.is_symlink():
            relative = candidate.relative_to(vendor).as_posix()
            if relative not in tracked:
                unexpected.append(relative)
            directories.remove(directory)
    for filename in files:
        relative = (current_path / filename).relative_to(vendor).as_posix()
        if relative not in tracked:
            unexpected.append(relative)
if unexpected:
    raise SystemExit("unexpected backend files remain: " + ", ".join(sorted(unexpected)[:20]))
print("backend source tree contains no untracked executable artifacts")
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF2

Secure RTV backend-pycache repair PASSED.

The strict untracked-file check remains enabled. Only Python bytecode generated
by the earlier repair test was removed, and future reruns of those tests are
prevented from writing bytecode into the pinned backend checkout.

Next command:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh
EOF2
