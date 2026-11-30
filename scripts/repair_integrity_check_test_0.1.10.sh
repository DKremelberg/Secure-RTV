#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
INSTALL_JSON="$ROOT/install.json"
SOURCE_APP="$ROOT/secure_rtv/app.py"
GUI_APP="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/app.py"
BACKEND_APP="$ROOT/vendor/krea-realtime-video/.venv/lib/python3.11/site-packages/secure_rtv/app.py"
REPAIR_019="$ROOT/scripts/repair_approved_backend_patch_0.1.9.sh"
EXPECTED_RELEASE="d9522568fe48ae9ab426ab06a38a65dcd26c0ca41fd19d93cd8055d71dc89d63"
EXPECTED_WRAPPER="f9d7d9ce0b97b596bf23b87ade13ef83d2d3628c148f6ea56930e27b596e5c36"

fail() {
  printf 'Secure RTV integrity-check test repair failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -f "$INSTALL_JSON" ]] || fail "installation manifest is missing: $INSTALL_JSON"
[[ -f "$SOURCE_APP" ]] || fail "canonical app.py is missing: $SOURCE_APP"
[[ -x "$ROOT/.venv-gui/bin/python" ]] || fail "GUI Python is missing"

printf '\n==> Confirming the approved backend patch manifest\n'
/usr/bin/python3 - "$INSTALL_JSON" "$EXPECTED_RELEASE" "$EXPECTED_WRAPPER" <<'PY'
from __future__ import annotations

import json
from pathlib import Path
import sys

manifest_path = Path(sys.argv[1])
expected = {
    "release_server.py": sys.argv[2],
    "utils/wan_wrapper.py": sys.argv[3],
}
try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
    raise SystemExit(f"could not read install.json: {exc}")
actual = manifest.get("approved_backend_patches")
if actual != expected:
    raise SystemExit(
        "approved_backend_patches does not match the exact sanctioned patch: "
        f"expected={expected!r}, found={actual!r}"
    )
print("approved backend manifest is exact")
PY

printf '\n==> Confirming the stricter GUI integrity code is synchronized\n'
for target in "$SOURCE_APP" "$GUI_APP" "$BACKEND_APP"; do
  [[ -f "$target" ]] || continue
  grep -q 'approved_backend_patches' "$target" || fail "approved patch logic missing from $target"
  grep -q 'backend patch hash mismatch' "$target" || fail "hash enforcement missing from $target"
  printf 'PASS  %s\n' "$target"
done

printf '\n==> Correcting the 0.1.9 repair self-test for future reruns\n'
if [[ -f "$REPAIR_019" ]]; then
  /usr/bin/python3 - "$REPAIR_019" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
old = '''from secure_rtv.app import MainWindow
from secure_rtv.paths import InstallLayout

window = object.__new__(MainWindow)
window.layout = InstallLayout.load()
window.mock = False
window._verify_backend_checkout()
print("strict approved-backend integrity check PASSED")
'''
new = '''from types import SimpleNamespace
from secure_rtv.app import MainWindow
from secure_rtv.paths import InstallLayout

probe = SimpleNamespace(layout=InstallLayout.load(), mock=False)
MainWindow._verify_backend_checkout(probe)
print("strict approved-backend integrity check PASSED")
'''
if old in text:
    path.write_text(text.replace(old, new, 1), encoding="utf-8")
    print(f"patched future self-test: {path}")
elif "SimpleNamespace(layout=InstallLayout.load(), mock=False)" in text:
    print(f"future self-test already corrected: {path}")
else:
    print(f"NOTICE: self-test block in {path} was not recognized; runtime code is unaffected")
PY
else
  printf 'NOTICE: %s is absent; no historical repair script needed patching\n' "$REPAIR_019"
fi

printf '\n==> Compiling all synchronized application copies\n'
/usr/bin/python3 -m py_compile "$SOURCE_APP"
"$ROOT/.venv-gui/bin/python" -m py_compile "$GUI_APP"
if [[ -f "$BACKEND_APP" ]]; then
  "$ROOT/vendor/krea-realtime-video/.venv/bin/python" -m py_compile "$BACKEND_APP"
fi

printf '\n==> Exercising the strict approved-backend integrity check safely\n'
SRTV_INSTALL_JSON="$INSTALL_JSON" QT_QPA_PLATFORM=offscreen \
  "$ROOT/.venv-gui/bin/python" -I - <<'PY'
from types import SimpleNamespace
from secure_rtv.app import MainWindow
from secure_rtv.paths import InstallLayout

# Do not instantiate the Qt MainWindow merely to test a method that only needs
# layout and mock.  QObject subclasses must be created through their own
# allocator; a lightweight proxy is both sufficient and deterministic here.
probe = SimpleNamespace(layout=InstallLayout.load(), mock=False)
MainWindow._verify_backend_checkout(probe)
print("strict approved-backend integrity check PASSED")
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF2

Secure RTV integrity-check test repair PASSED.

The 0.1.9 runtime patch was already installed correctly. Its failure was only
in the test harness, which attempted to allocate a PySide MainWindow with
object.__new__(). The strict backend hash check now passes without weakening
or bypassing it.

Next command:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh
EOF2
