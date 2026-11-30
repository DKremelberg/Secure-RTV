#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
GUI_PY="$ROOT/.venv-gui/bin/python"
BACKEND_PY="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
SOURCE_DIR="$ROOT/secure_rtv"
BUILD_CACHE="$ROOT/.build-cache"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BUILD_CACHE/protocol-decoder-repair-$STAMP"

fail() {
  printf 'Secure RTV protocol decoder repair failed: %s\n' "$*" >&2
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

grep -q '^def encode_message' "$SOURCE_PROTOCOL" || fail "source protocol.py lacks encode_message"
grep -q '^class DecodedMessage' "$SOURCE_PROTOCOL" || fail "source protocol.py lacks DecodedMessage"
grep -q 'IncrementalDecoder' "$SOURCE_WORKER" || fail "source worker.py is not the shutdown-patched version"
grep -q 'daemon=False' "$SOURCE_WORKER" || fail "source worker.py still uses a daemon command reader"

mkdir -p "$BUILD_CACHE" "$BACKUP_DIR"
chmod 700 "$BUILD_CACHE" "$BACKUP_DIR" 2>/dev/null || true
cp -a "$SOURCE_PROTOCOL" "$BACKUP_DIR/source-protocol.py.bak"
cp -a "$SOURCE_WORKER" "$BACKUP_DIR/source-worker.py.bak"

printf '\n==> Installing the bounded incremental IPC decoder in canonical source\n'
TARGET="$SOURCE_PROTOCOL" /usr/bin/python3.11 - <<'PY'
from pathlib import Path
import os

path = Path(os.environ["TARGET"])
text = path.read_text(encoding="utf-8")

if "class IncrementalDecoder:" in text:
    required = (
        "def feed(self, data: bytes) -> list[DecodedMessage]:",
        "IPC receive buffer exceeds the protocol maximum",
        "invalid IPC header length",
        "invalid IPC payload length",
    )
    missing = [item for item in required if item not in text]
    if missing:
        raise SystemExit(f"existing IncrementalDecoder is incomplete: {missing}")
    print(f"already present and complete: {path}")
    raise SystemExit(0)

block = r'''

class IncrementalDecoder:
    """Bounded incremental decoder for asynchronous, unbuffered IPC pipes."""

    def __init__(self) -> None:
        self._buffer = bytearray()

    def feed(self, data: bytes) -> list[DecodedMessage]:
        if not isinstance(data, (bytes, bytearray, memoryview)):
            raise ProtocolError("decoder input must be bytes")
        self._buffer.extend(data)

        maximum_buffer = _PREFIX.size + MAX_HEADER_BYTES + MAX_PAYLOAD_BYTES
        if len(self._buffer) > maximum_buffer:
            raise ProtocolError("IPC receive buffer exceeds the protocol maximum")

        messages: list[DecodedMessage] = []
        while True:
            if len(self._buffer) < _PREFIX.size:
                break

            (header_length,) = _PREFIX.unpack(self._buffer[: _PREFIX.size])
            if not 1 <= header_length <= MAX_HEADER_BYTES:
                raise ProtocolError("invalid IPC header length")

            header_end = _PREFIX.size + header_length
            if len(self._buffer) < header_end:
                break

            raw_header = bytes(self._buffer[_PREFIX.size:header_end])
            try:
                header = json.loads(raw_header.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                raise ProtocolError("invalid UTF-8 JSON message header") from exc
            if not isinstance(header, dict):
                raise ProtocolError("message header must decode to an object")

            payload_length = header.get("payload_length", 0)
            if isinstance(payload_length, bool) or not isinstance(payload_length, int):
                raise ProtocolError("payload_length must be an integer")
            if not 0 <= payload_length <= MAX_PAYLOAD_BYTES:
                raise ProtocolError("invalid IPC payload length")

            message_end = header_end + payload_length
            if len(self._buffer) < message_end:
                break

            payload = bytes(self._buffer[header_end:message_end])
            del self._buffer[:message_end]
            messages.append(DecodedMessage(header=header, payload=payload))

        return messages
'''

path.write_text(text.rstrip() + block + "\n", encoding="utf-8")
print(f"patched: {path}")
PY

/usr/bin/python3.11 -m py_compile "$SOURCE_PROTOCOL" "$SOURCE_WORKER"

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

printf '\n==> Unit-testing incremental framing and deterministic reader shutdown\n'
for python_bin in "$GUI_PY" "$BACKEND_PY"; do
  "$python_bin" -I - <<'PY'
import os
import queue

from secure_rtv.protocol import IncrementalDecoder, ProtocolError, encode_message
from secure_rtv.worker import CommandReader

packet = encode_message({"type": "prompt", "prompt": "decoder test"}, b"abc")
decoder = IncrementalDecoder()
parts = [packet[:2], packet[2:9], packet[9:-1], packet[-1:]]
messages = []
for part in parts:
    messages.extend(decoder.feed(part))
assert len(messages) == 1
assert messages[0].header["type"] == "prompt"
assert messages[0].payload == b"abc"

try:
    IncrementalDecoder().feed(b"\x00\x00\x00\x00")
except ProtocolError:
    pass
else:
    raise AssertionError("invalid zero-length header was accepted")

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

read_fd, write_fd = os.pipe()
commands = queue.Queue(maxsize=4)
reader = CommandReader(read_fd, commands)
reader.start()
os.close(write_fd)
message = commands.get(timeout=2.0)
assert message.header["type"] == "shutdown"
reader.join(timeout=2.0)
assert not reader.is_alive(), "reader did not terminate after EOF"
print("PASS  protocol_decoder_and_reader_shutdown")
PY
done

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.verify

printf '\n==> Retesting authenticated IPC, live prompting, recording, export, and clean exit\n'
set +e
SRTV_INSTALL_JSON="$ROOT/install.json" \
  "$GUI_PY" -I -m secure_rtv.self_test
status=$?
set -e
if [[ $status -ne 0 ]]; then
  printf '\nThe protocol decoder repair did not complete the end-to-end self-test.\n' >&2
  printf 'Backups are preserved in: %s\n' "$BACKUP_DIR" >&2
  exit "$status"
fi

printf '\nSecure RTV protocol decoder repair PASSED.\n'
printf 'Backups: %s\n' "$BACKUP_DIR"
printf 'Next command: %s/scripts/run_mock.sh\n' "$ROOT"
