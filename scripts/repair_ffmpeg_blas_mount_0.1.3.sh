#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
SOURCE_DIR="$ROOT/secure_rtv"
BUILD_CACHE="$ROOT/.build-cache"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BUILD_CACHE/blas-mount-repair-$STAMP"

fail() {
  printf 'Secure RTV BLAS mount repair failed: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -ne 0 ]] || fail "do not run this script as root"
[[ -d "$ROOT" && ! -L "$ROOT" ]] || fail "invalid project root: $ROOT"
[[ -x "$GUI_PY" ]] || fail "GUI Python is missing: $GUI_PY"
[[ -x "$BACKEND_PY" ]] || fail "backend Python is missing: $BACKEND_PY"
[[ -d "$SOURCE_DIR" && ! -L "$SOURCE_DIR" ]] || fail "source package is missing: $SOURCE_DIR"
[[ -f "$ROOT/install.json" && ! -L "$ROOT/install.json" ]] || fail "installation manifest is missing or unsafe"
[[ -x /usr/bin/ffmpeg ]] || fail "FFmpeg is missing at /usr/bin/ffmpeg"
[[ -d /etc/alternatives && ! -L /etc/alternatives ]] || fail "/etc/alternatives is missing or is a symbolic link"
[[ $(stat -c '%u' /etc/alternatives) -eq 0 ]] || fail "/etc/alternatives is not root-owned"
if find /etc/alternatives -maxdepth 0 -perm /022 -print -quit | grep -q .; then
  fail "/etc/alternatives is group- or world-writable"
fi

mkdir -p "$BUILD_CACHE" "$BACKUP_DIR"
chmod 700 "$BUILD_CACHE" "$BACKUP_DIR" 2>/dev/null || true

GUI_PACKAGE="$($GUI_PY -I - <<'PY'
from pathlib import Path
import secure_rtv
print(Path(secure_rtv.__file__).resolve().parent)
PY
)"
BACKEND_PACKAGE="$($BACKEND_PY -I - <<'PY'
from pathlib import Path
import secure_rtv
print(Path(secure_rtv.__file__).resolve().parent)
PY
)"

DESTINATIONS=(
  "$SOURCE_DIR/sandbox.py"
  "$GUI_PACKAGE/sandbox.py"
  "$BACKEND_PACKAGE/sandbox.py"
)

printf '\n==> Confirming the host FFmpeg dependency chain\n'
if /usr/bin/ldd /usr/bin/ffmpeg | grep -F 'not found'; then
  fail "host FFmpeg itself has unresolved libraries"
fi
for soname in libblas.so.3 liblapack.so.3; do
  path="$(/usr/bin/ldd /usr/bin/ffmpeg | awk -v name="$soname" '$1 == name {found=$3} END {print found}')"
  if [[ -n "$path" ]]; then
    resolved="$(readlink -f "$path")"
    printf '%s -> %s\n' "$soname" "$resolved"
    [[ -f "$resolved" ]] || fail "$soname does not resolve to a regular file"
  fi
done

printf '\n==> Patching the runtime sandbox with a read-only alternatives mount\n'
for destination in "${DESTINATIONS[@]}"; do
  [[ -f "$destination" && ! -L "$destination" ]] || fail "unsafe or missing sandbox module: $destination"
  backup="$BACKUP_DIR/$(printf '%s' "$destination" | sed 's#/#_#g').bak"
  cp -a "$destination" "$backup"
  TARGET="$destination" /usr/bin/python3.11 - <<'PY'
from pathlib import Path
import os

target = Path(os.environ["TARGET"])
text = target.read_text(encoding="utf-8")
needle = '        "/etc/alternatives",\n'
if needle not in text:
    anchor = (
        '        "/etc/ld.so.conf.d",\n'
        '        "/etc/localtime",\n'
    )
    replacement = (
        '        "/etc/ld.so.conf.d",\n'
        '        # Debian routes BLAS/LAPACK sonames through this read-only\n'
        '        # symlink directory. It contains no credentials or user data.\n'
        '        "/etc/alternatives",\n'
        '        "/etc/localtime",\n'
    )
    if anchor not in text:
        raise SystemExit(f"expected sandbox mount anchor was not found in {target}")
    text = text.replace(anchor, replacement, 1)
    target.write_text(text, encoding="utf-8")
PY
  chmod 600 "$destination"
  /usr/bin/python3.11 -m py_compile "$destination"
done

printf '\n==> Verifying the generated Bubblewrap plan\n'
SRTV_INSTALL_JSON="$ROOT/install.json" "$GUI_PY" -I - <<'PY'
from secure_rtv.paths import InstallLayout, SessionLayout
from secure_rtv.sandbox import build_probe_plan

layout = InstallLayout.load()
session = SessionLayout.create()
try:
    args = build_probe_plan(layout, session).arguments
    matches = [i for i, value in enumerate(args) if value == "/etc/alternatives"]
    if len(matches) != 2:
        raise SystemExit(f"expected source and destination alternatives paths; found {len(matches)}")
    source_index, destination_index = matches
    if source_index < 1 or args[source_index - 1] != "--ro-bind":
        raise SystemExit("/etc/alternatives is not mounted read-only")
    if destination_index != source_index + 1:
        raise SystemExit("unexpected alternatives mount construction")
    print("PASS  alternatives_read_only")
finally:
    session.cleanup()
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.verify

printf '\n==> Retesting authenticated IPC, live prompting, and FFmpeg recording\n'
set +e
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.self_test
status=$?
set -e
if [[ $status -ne 0 ]]; then
  printf '\nThe BLAS mount repair did not complete the recording self-test.\n' >&2
  printf 'Backups are preserved in: %s\n' "$BACKUP_DIR" >&2
  exit "$status"
fi

printf '\nSecure RTV BLAS/FFmpeg sandbox repair PASSED.\n'
printf 'Backups: %s\n' "$BACKUP_DIR"
printf 'Next command: %q\n' "$ROOT/scripts/run_mock.sh"
