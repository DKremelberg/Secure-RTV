#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
SOURCE_DIR="$ROOT/secure_rtv"
BUILD_CACHE="$ROOT/.build-cache"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BUILD_CACHE/worker-shutdown-repair-$STAMP"

fail() {
  printf 'Secure RTV worker shutdown repair failed: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -ne 0 ]] || fail "do not run this script as root"
[[ -d "$ROOT" && ! -L "$ROOT" ]] || fail "invalid project root: $ROOT"
[[ -x "$GUI_PY" ]] || fail "GUI Python is missing: $GUI_PY"
[[ -x "$BACKEND_PY" ]] || fail "backend Python is missing: $BACKEND_PY"
[[ -d "$SOURCE_DIR" && ! -L "$SOURCE_DIR" ]] || fail "source package is missing: $SOURCE_DIR"
[[ -f "$ROOT/install.json" && ! -L "$ROOT/install.json" ]] || fail "installation manifest is missing or unsafe"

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
  "$SOURCE_DIR/worker.py"
  "$GUI_PACKAGE/worker.py"
  "$BACKEND_PACKAGE/worker.py"
)

printf '\n==> Patching the worker command reader for deterministic shutdown\n'
for destination in "${DESTINATIONS[@]}"; do
  [[ -f "$destination" && ! -L "$destination" ]] || fail "unsafe or missing worker module: $destination"
  backup="$BACKUP_DIR/$(printf '%s' "$destination" | sed 's#/#_#g').bak"
  cp -a "$destination" "$backup"
  TARGET="$destination" /usr/bin/python3.11 - <<'PY'
from pathlib import Path
import os

target = Path(os.environ["TARGET"])
text = target.read_text(encoding="utf-8")
marker = '    """Poll an unbuffered duplicate of stdin and stop cleanly with the worker."""\n'
if marker in text:
    print(f"already patched: {target}")
    raise SystemExit(0)

old_imports = "import resource\nimport sys\n"
new_imports = "import resource\nimport select\nimport sys\n"
if old_imports not in text:
    raise SystemExit(f"expected import anchor was not found in {target}")
text = text.replace(old_imports, new_imports, 1)

old_protocol = (
    "from .protocol import DecodedMessage, ProtocolError, encode_message, read_message\n"
)
new_protocol = (
    "from .protocol import DecodedMessage, IncrementalDecoder, ProtocolError, encode_message\n"
)
if old_protocol not in text:
    raise SystemExit(f"expected protocol import was not found in {target}")
text = text.replace(old_protocol, new_protocol, 1)

old_class = '''class CommandReader(threading.Thread):
    def __init__(self, stream: BinaryIO, commands: queue.Queue[DecodedMessage]) -> None:
        super().__init__(name="command-reader", daemon=True)
        self.stream = stream
        self.commands = commands

    def run(self) -> None:
        try:
            while True:
                self.commands.put(read_message(self.stream))
        except EOFError:
            self.commands.put(DecodedMessage({"type": "shutdown", "payload_length": 0}, b""))
        except BaseException as exc:
            self.commands.put(
                DecodedMessage(
                    {"type": "reader_error", "error": repr(exc), "payload_length": 0},
                    b"",
                )
            )
'''
new_class = '''class CommandReader(threading.Thread):
    """Poll an unbuffered duplicate of stdin and stop cleanly with the worker."""

    def __init__(self, fd: int, commands: queue.Queue[DecodedMessage]) -> None:
        super().__init__(name="command-reader", daemon=False)
        self.fd = fd
        self.commands = commands
        self._stop_requested = threading.Event()

    def stop(self) -> None:
        self._stop_requested.set()

    def _enqueue(self, message: DecodedMessage) -> bool:
        while not self._stop_requested.is_set():
            try:
                self.commands.put(message, timeout=0.1)
                return True
            except queue.Full:
                continue
        return False

    def run(self) -> None:
        decoder = IncrementalDecoder()
        try:
            while not self._stop_requested.is_set():
                readable, _, _ = select.select([self.fd], [], [], 0.1)
                if not readable:
                    continue
                chunk = os.read(self.fd, 64 * 1024)
                if not chunk:
                    self._enqueue(
                        DecodedMessage({"type": "shutdown", "payload_length": 0}, b"")
                    )
                    return
                for message in decoder.feed(chunk):
                    if not self._enqueue(message):
                        return
        except BaseException as exc:
            self._enqueue(
                DecodedMessage(
                    {"type": "reader_error", "error": repr(exc), "payload_length": 0},
                    b"",
                )
            )
        finally:
            try:
                os.close(self.fd)
            except OSError:
                pass
'''
if old_class not in text:
    raise SystemExit(f"expected CommandReader implementation was not found in {target}")
text = text.replace(old_class, new_class, 1)

old_start = '''    writer = ProtocolWriter(protocol_stream)
    commands: queue.Queue[DecodedMessage] = queue.Queue(maxsize=256)
    CommandReader(sys.stdin.buffer, commands).start()
'''
new_start = '''    writer = ProtocolWriter(protocol_stream)
    commands: queue.Queue[DecodedMessage] = queue.Queue(maxsize=256)
    command_reader = CommandReader(os.dup(sys.stdin.fileno()), commands)
    command_reader.start()
'''
if old_start not in text:
    raise SystemExit(f"expected command-reader startup was not found in {target}")
text = text.replace(old_start, new_start, 1)

old_finally = '''    finally:
        try:
            if backend is not None:
                backend.stop()
        except BaseException:
            pass
        try:
            stop_recording()
        except BaseException:
            pass
    return 0
'''
new_finally = '''    finally:
        try:
            if backend is not None:
                backend.stop()
        except BaseException:
            pass
        try:
            stop_recording()
        except BaseException:
            pass
        command_reader.stop()
        command_reader.join(timeout=2.0)
        if command_reader.is_alive():
            log.error("command reader did not stop within the shutdown deadline")
        try:
            protocol_stream.close()
        except OSError:
            pass
    return 0
'''
if old_finally not in text:
    raise SystemExit(f"expected worker shutdown block was not found in {target}")
text = text.replace(old_finally, new_finally, 1)

target.write_text(text, encoding="utf-8")
print(f"patched: {target}")
PY
  /usr/bin/python3.11 -m py_compile "$destination"
done

printf '\n==> Unit-testing the pollable reader in both installed environments\n'
for python_bin in "$GUI_PY" "$BACKEND_PY"; do
  "$python_bin" -I - <<'PY'
import os
import queue

from secure_rtv.protocol import encode_message
from secure_rtv.worker import CommandReader

# A framed command must be decoded without using Python's buffered stdin.
read_fd, write_fd = os.pipe()
commands = queue.Queue(maxsize=4)
reader = CommandReader(read_fd, commands)
reader.start()
os.write(write_fd, encode_message({"type": "prompt", "prompt": "shutdown test"}))
message = commands.get(timeout=2.0)
assert message.header["type"] == "prompt"
reader.stop()
reader.join(timeout=2.0)
assert not reader.is_alive(), "reader did not honor its stop event"
os.close(write_fd)

# EOF must still generate the protocol shutdown sentinel and terminate cleanly.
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

printf '\n==> Retesting authenticated IPC, live prompting, FFmpeg recording, and clean exit\n'
set +e
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.self_test
status=$?
set -e
if [[ $status -ne 0 ]]; then
  printf '\nThe worker shutdown repair did not complete the end-to-end self-test.\n' >&2
  printf 'Backups are preserved in: %s\n' "$BACKUP_DIR" >&2
  exit "$status"
fi

printf '\nSecure RTV worker shutdown repair PASSED.\n'
printf 'Backups: %s\n' "$BACKUP_DIR"
printf 'Next command: %q\n' "$ROOT/scripts/run_mock.sh"
