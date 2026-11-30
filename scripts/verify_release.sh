#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT"

for command in sha256sum unzip; do
  command -v "$command" >/dev/null || { echo "Missing verification command: $command" >&2; exit 1; }
done
if [[ -n "${SRTV_VERIFY_PYTHON:-}" ]]; then
  VERIFY_PYTHON="$SRTV_VERIFY_PYTHON"
elif [[ -x /usr/bin/python3 ]]; then
  VERIFY_PYTHON=/usr/bin/python3
else
  VERIFY_PYTHON="$(command -v python3 || true)"
fi
[[ -n "$VERIFY_PYTHON" && -x "$VERIFY_PYTHON" ]] || {
  echo "Python 3 is required for offline release verification." >&2
  exit 1
}
printf '==> Verification Python: %s\n' "$VERIFY_PYTHON"

if [[ ! -f requirements/release-files.sha256 ]]; then
  echo "Release manifest is missing: requirements/release-files.sha256" >&2
  echo "This copy is incomplete; use the complete Secure RTV release archive." >&2
  exit 1
fi

printf '==> Verifying the complete release file set\n'
sha256sum --check --strict requirements/release-files.sha256

printf '==> Checking shell syntax\n'
for script in scripts/*.sh; do
  bash -n "$script"
done

printf '==> Checking exact requirement manifests\n'
"$VERIFY_PYTHON" - <<'PY'
from pathlib import Path
for name in ("gui-linux-x86_64.txt", "tools-linux-x86_64.txt"):
    path = Path("requirements") / name
    text = path.read_text(encoding="utf-8")
    entries = [line for line in text.splitlines() if line and not line.lstrip().startswith("#")]
    if not entries or "--hash=sha256:" not in text:
        raise SystemExit(f"{path} is not hash-locked")
    if ">=" in text or "~=" in text or "http://" in text or "https://" in text:
        raise SystemExit(f"{path} contains an unpinned or URL requirement")
model_hashes = [
    line for line in Path("requirements/model-files.sha256").read_text().splitlines()
    if line and not line.lstrip().startswith("#")
]
if len(model_hashes) != 4 or any(len(line.split()[0]) != 64 for line in model_hashes):
    raise SystemExit("model-files.sha256 does not contain the four expected SHA-256 entries")
print("requirement manifests are structurally valid")
PY

printf '==> Rebuilding the local application wheel deterministically\n'
"$VERIFY_PYTHON" tools/build_local_wheel.py
sha256sum --check --strict requirements/secure-rtv-wheel.sha256
# The wheel is part of the full release manifest. A second check proves that
# rebuilding it produced byte-for-byte identical output.
sha256sum --check --strict requirements/release-files.sha256 >/dev/null

printf '==> Inspecting wheel paths and contents\n'
"$VERIFY_PYTHON" - <<'PY'
from pathlib import PurePosixPath
from zipfile import ZipFile
wheel = next(__import__('pathlib').Path('dist').glob('secure_rtv-0.1.29-py3-none-any.whl'))
with ZipFile(wheel) as zf:
    names = zf.namelist()
    for raw in names:
        path = PurePosixPath(raw)
        if path.is_absolute() or '..' in path.parts or '\\' in raw:
            raise SystemExit(f"unsafe wheel path: {raw}")
    required = {
        'secure_rtv/app.py',
        'secure_rtv/worker.py',
        'secure_rtv/sandbox.py',
        'secure_rtv-0.1.29.dist-info/RECORD',
    }
    missing = required.difference(names)
    if missing:
        raise SystemExit(f"wheel is missing: {sorted(missing)}")
print(f"wheel contains {len(names)} confined files")
PY

printf '==> Compiling and running unit tests\n'
PYCACHE="$(mktemp -d)"
trap 'rm -rf "$PYCACHE"' EXIT
PYTHONPYCACHEPREFIX="$PYCACHE" "$VERIFY_PYTHON" -m compileall -q -f secure_rtv tests tools
PYTHONPYCACHEPREFIX="$PYCACHE" "$VERIFY_PYTHON" -m unittest discover -s tests -v

printf '\nSecure RTV release verification PASSED.\n'
