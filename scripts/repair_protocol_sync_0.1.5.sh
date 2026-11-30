#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
SOURCE_DIR="$ROOT/secure_rtv"
BUILD_CACHE="$ROOT/.build-cache"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BUILD_CACHE/protocol-sync-repair-$STAMP"

fail() {
  printf 'Secure RTV protocol synchronization repair failed: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -ne 0 ]] || fail "do not run this script as root"
[[ -d "$ROOT" && ! -L "$ROOT" ]] || fail "invalid project root: $ROOT"
[[ -x "$GUI_PY" ]] || fail "GUI Python is missing: $GUI_PY"
[[ -x "$BACKEND_PY" ]] || fail "backend Python is missing: $BACKEND_PY"
[[ -d "$SOURCE_DIR" && ! -L "$SOURCE_DIR" ]] || fail "source package is missing: $SOURCE_DIR"
[[ -f "$ROOT/install.json" && ! -L "$ROOT/install.json" ]] || fail "installation manifest is missing or unsafe"

SOURCE_PROTOCOL="$SOURCE_DIR/protocol.py"
SOURCE_WORKER="$SOURCE_DIR/worker.py"
[[ -f "$SOURCE_PROTOCOL" && ! -L "$SOURCE_PROTOCOL" ]] || fail "source protocol module is missing or unsafe"
[[ -f "$SOURCE_WORKER" && ! -L "$SOURCE_WORKER" ]] || fail "source worker module is missing or unsafe"

grep -q '^class IncrementalDecoder:' "$SOURCE_PROTOCOL" || \
  fail "source protocol.py does not contain IncrementalDecoder"
grep -q 'from \.protocol import DecodedMessage, IncrementalDecoder, ProtocolError, encode_message' "$SOURCE_WORKER" || \
  fail "source worker.py is not the shutdown-patched version"
grep -q 'class CommandReader(threading.Thread):' "$SOURCE_WORKER" || \
  fail "source worker.py does not contain CommandReader"
grep -q 'daemon=False' "$SOURCE_WORKER" || \
  fail "source worker.py still uses a daemon command reader"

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

for package_dir in "$GUI_PACKAGE" "$BACKEND_PACKAGE"; do
  [[ -d "$package_dir" && ! -L "$package_dir" ]] || fail "unsafe installed package directory: $package_dir"
done

printf '\n==> Synchronizing protocol.py and worker.py in both installed environments\n'
for package_dir in "$GUI_PACKAGE" "$BACKEND_PACKAGE"; do
  for module in protocol.py worker.py; do
    destination="$package_dir/$module"
    [[ -f "$destination" && ! -L "$destination" ]] || fail "unsafe or missing module: $destination"
    backup_name="$(printf '%s' "$destination" | sed 's#/#_#g').bak"
    cp -a "$destination" "$BACKUP_DIR/$backup_name"
    install -m 0644 "$SOURCE_DIR/$module" "$destination"
    printf 'SYNC  %s\n' "$destination"
  done
done

printf '\n==> Compiling synchronized modules\n'
/usr/bin/python3.11 -m py_compile "$SOURCE_PROTOCOL" "$SOURCE_WORKER"
for python_bin in "$GUI_PY" "$BACKEND_PY"; do
  "$python_bin" -I - <<'PY'
from secure_rtv.protocol import IncrementalDecoder, encode_message
from secure_rtv.worker import CommandReader
print("PASS  synchronized imports")
PY
done

printf '\n==> Unit-testing framed commands and clean reader shutdown\n'
for python_bin in "$GUI_PY" "$BACKEND_PY"; do
  "$python_bin" -I - <<'PY'
import os
import queue

from secure_rtv.protocol import encode_message
from secure_rtv.worker import CommandReader

# Decode a complete framed message without touching Python's buffered stdin.
read_fd, write_fd = os.pipe()
commands = queue.Queue(maxsize=4)
reader = CommandReader(read_fd, commands)
reader.start()
os.write(write_fd, encode_message({"type": "prompt", "prompt": "protocol sync test"}))
message = commands.get(timeout=2.0)
assert message.header["type"] == "prompt"
reader.stop()
reader.join(timeout=2.0)
assert not reader.is_alive(), "reader did not honor its stop event"
os.close(write_fd)

# EOF must produce the shutdown sentinel and terminate without a daemon thread.
read_fd, write_fd = os.pipe()
commands = queue.Queue(maxsize=4)
reader = CommandReader(read_fd, commands)
reader.start()
os.close(write_fd)
message = commands.get(timeout=2.0)
assert message.header["type"] == "shutdown"
reader.join(timeout=2.0)
assert not reader.is_alive(), "reader did not terminate after EOF"
print("PASS  command_reader_clean_shutdown")
PY
done

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.verify

printf '\n==> Retesting authenticated IPC, live prompting, FFmpeg recording, export, and clean exit\n'
set +e
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.self_test
status=$?
set -e
if [[ $status -ne 0 ]]; then
  printf '\nThe synchronized worker/protocol repair did not complete the end-to-end self-test.\n' >&2
  printf 'Backups are preserved in: %s\n' "$BACKUP_DIR" >&2
  exit "$status"
fi

printf '\nSecure RTV protocol synchronization repair PASSED.\n'
printf 'Backups: %s\n' "$BACKUP_DIR"
printf 'Next command: %s/scripts/run_mock.sh\n' "$ROOT"
