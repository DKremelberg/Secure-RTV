#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
VENDOR="$ROOT/vendor/krea-realtime-video"
SERVER="$VENDOR/release_server.py"
WRAPPER="$VENDOR/utils/wan_wrapper.py"
INSTALL_JSON="$ROOT/install.json"
BACKUP_DIR="$ROOT/.build-cache/krea-meta-freqs-repair-$(date +%Y%m%d-%H%M%S)"
PINNED_COMMIT="acf4b7b4e1a3049a0e04782e751d12203334038d"
EXPECTED_CURRENT_SERVER="d9522568fe48ae9ab426ab06a38a65dcd26c0ca41fd19d93cd8055d71dc89d63"
EXPECTED_CURRENT_WRAPPER="f9d7d9ce0b97b596bf23b87ade13ef83d2d3628c148f6ea56930e27b596e5c36"

fail() {
  printf 'Secure RTV Krea meta-frequencies repair failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -d "$VENDOR/.git" ]] || fail "pinned Krea checkout is missing: $VENDOR"
[[ -f "$SERVER" ]] || fail "release_server.py is missing: $SERVER"
[[ -f "$WRAPPER" ]] || fail "wan_wrapper.py is missing: $WRAPPER"
[[ -f "$INSTALL_JSON" ]] || fail "installation manifest is missing: $INSTALL_JSON"
mkdir -p "$BACKUP_DIR"

printf '\n==> Verifying the exact currently approved backend patch\n'
/usr/bin/python3 - \
  "$VENDOR" "$INSTALL_JSON" "$PINNED_COMMIT" \
  "$EXPECTED_CURRENT_SERVER" "$EXPECTED_CURRENT_WRAPPER" <<'PY'
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import subprocess
import sys

vendor = Path(sys.argv[1])
manifest_path = Path(sys.argv[2])
pinned = sys.argv[3]
expected = {
    "release_server.py": sys.argv[4],
    "utils/wan_wrapper.py": sys.argv[5],
}

head = subprocess.check_output(
    ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor), "rev-parse", "HEAD"],
    text=True,
).strip()
if head != pinned:
    raise SystemExit(f"backend commit mismatch: expected {pinned}, found {head}")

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

manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
if manifest.get("approved_backend_patches") != expected:
    raise SystemExit(
        "install.json does not contain the exact currently approved backend hashes"
    )

for relative, wanted in expected.items():
    path = vendor / relative
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != wanted:
        raise SystemExit(
            f"approved backend hash mismatch for {relative}: "
            f"expected {wanted}, found {actual}"
        )

print("current approved backend patch is exact")
PY

cp --preserve=mode,timestamps "$SERVER" "$BACKUP_DIR/release_server.py.before"
cp --preserve=mode,timestamps "$INSTALL_JSON" "$BACKUP_DIR/install.json.before"

printf '\n==> Materializing Krea rotary frequencies after meta-state assignment\n'
/usr/bin/python3 - "$SERVER" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

marker = "Secure RTV: materialize unregistered tensors created under meta initialization"
if marker in text:
    print("release_server.py is already patched")
    raise SystemExit(0)

needle = "    transformer.load_state_dict(state_dict, assign=True)\n"
if text.count(needle) != 1:
    raise SystemExit(
        "expected one exact assign=True load_state_dict line; "
        f"found {text.count(needle)}"
    )

insertion = '''    transformer.load_state_dict(state_dict, assign=True)

    # Secure RTV: materialize unregistered tensors created under meta initialization.
    #
    # CausalWanModel intentionally stores rotary frequencies as a plain attribute
    # rather than a registered buffer.  They therefore are absent from state_dict,
    # and assign=True cannot replace the meta tensor created by meta initialization.
    causal_model = transformer.model
    freqs = getattr(causal_model, "freqs", None)
    if isinstance(freqs, torch.Tensor) and freqs.is_meta:
        from wan.modules.model import rope_params

        dim = int(causal_model.dim)
        num_heads = int(causal_model.num_heads)
        if num_heads <= 0 or dim % num_heads:
            raise RuntimeError(
                f"invalid Wan rotary dimensions: dim={dim}, num_heads={num_heads}"
            )
        head_dim = dim // num_heads
        if head_dim % 2:
            raise RuntimeError(f"Wan attention head dimension must be even: {head_dim}")
        causal_model.freqs = torch.cat(
            [
                rope_params(1024, head_dim - 4 * (head_dim // 6)),
                rope_params(1024, 2 * (head_dim // 6)),
                rope_params(1024, 2 * (head_dim // 6)),
            ],
            dim=1,
        )
        if causal_model.freqs.is_meta:
            raise RuntimeError("failed to materialize Wan rotary frequencies")

    # Refuse to start if any registered state or direct tensor attribute remains
    # on the meta device.  This converts a late, ambiguous inference crash into
    # a precise model-loading failure.
    unresolved_meta = set()
    for name, parameter in transformer.named_parameters():
        if parameter.is_meta:
            unresolved_meta.add(f"parameter:{name}")
    for name, buffer in transformer.named_buffers():
        if buffer.is_meta:
            unresolved_meta.add(f"buffer:{name}")
    for module_name, module in transformer.named_modules():
        prefix = f"{module_name}." if module_name else ""
        for attribute_name, value in vars(module).items():
            if isinstance(value, torch.Tensor) and value.is_meta:
                unresolved_meta.add(f"attribute:{prefix}{attribute_name}")
    if unresolved_meta:
        preview = ", ".join(sorted(unresolved_meta)[:20])
        raise RuntimeError(
            "transformer still contains meta tensors after checkpoint assignment: "
            + preview
        )
'''

text = text.replace(needle, insertion, 1)
path.write_text(text, encoding="utf-8")
print("release_server.py patched")
PY

printf '\n==> Updating the exact approved backend hash manifest\n'
/usr/bin/python3 - "$VENDOR" "$INSTALL_JSON" "$EXPECTED_CURRENT_WRAPPER" <<'PY'
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

vendor = Path(sys.argv[1])
manifest_path = Path(sys.argv[2])
expected_wrapper = sys.argv[3]

changed_raw = subprocess.check_output(
    ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor),
     "diff", "--name-only", "-z", "HEAD", "--"]
)
changed = {
    item.decode("utf-8", errors="surrogateescape")
    for item in changed_raw.split(b"\0") if item
}
approved_names = {"release_server.py", "utils/wan_wrapper.py"}
if changed != approved_names:
    raise SystemExit(
        "backend changes are not exactly the two approved files after patching: "
        f"{sorted(changed)}"
    )

server = vendor / "release_server.py"
wrapper = vendor / "utils/wan_wrapper.py"
server_digest = hashlib.sha256(server.read_bytes()).hexdigest()
wrapper_digest = hashlib.sha256(wrapper.read_bytes()).hexdigest()
if wrapper_digest != expected_wrapper:
    raise SystemExit(
        f"wan_wrapper.py changed unexpectedly: {wrapper_digest}"
    )

manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
manifest["approved_backend_patches"] = {
    "release_server.py": server_digest,
    "utils/wan_wrapper.py": wrapper_digest,
}
tmp = manifest_path.with_name(f".{manifest_path.name}.tmp-{os.getpid()}")
tmp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.chmod(tmp, 0o600)
os.replace(tmp, manifest_path)

print("approved exact backend hashes:")
print(f"  release_server.py: {server_digest}")
print(f"  utils/wan_wrapper.py: {wrapper_digest}")
PY

printf '\n==> Removing only generated backend Python bytecode\n'
while IFS= read -r -d '' directory; do
  printf 'REMOVE  %s\n' "$directory"
  rm -rf -- "$directory"
done < <(
  find "$VENDOR" \
    -path "$VENDOR/.git" -prune -o \
    -path "$VENDOR/.venv" -prune -o \
    -type d -name __pycache__ -print0
)

printf '\n==> Verifying syntax without writing bytecode into the backend checkout\n'
PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 - "$SERVER" <<'PY'
import ast
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
ast.parse(text, filename=str(path))
required = (
    "Secure RTV: materialize unregistered tensors created under meta initialization",
    "rope_params(1024, head_dim - 4 * (head_dim // 6))",
    "transformer still contains meta tensors after checkpoint assignment",
)
for token in required:
    if token not in text:
        raise SystemExit(f"release_server verification failed: {token}")
print("meta-frequency materialization patch is present and syntactically valid")
PY

printf '\n==> Testing the rotary-frequency formula in the backend environment\n'
(
  cd "$VENDOR"
  PYTHONDONTWRITEBYTECODE=1 "$VENDOR/.venv/bin/python" -I - <<'PY'
import torch
from wan.modules.model import rope_params

dim = 5120
num_heads = 40
head_dim = dim // num_heads
freqs = torch.cat(
    [
        rope_params(1024, head_dim - 4 * (head_dim // 6)),
        rope_params(1024, 2 * (head_dim // 6)),
        rope_params(1024, 2 * (head_dim // 6)),
    ],
    dim=1,
)
assert not freqs.is_meta
assert freqs.shape == (1024, head_dim // 2), freqs.shape
print(
    "rotary-frequency tensor materializes correctly:",
    tuple(freqs.shape),
    freqs.dtype,
    freqs.device,
)
PY
)

printf '\n==> Confirming the strict approved-backend integrity check\n'
SRTV_INSTALL_JSON="$INSTALL_JSON" \
QT_QPA_PLATFORM=offscreen \
PYTHONDONTWRITEBYTECODE=1 \
  "$ROOT/.venv-gui/bin/python" -I - <<'PY'
from types import SimpleNamespace
from secure_rtv.app import MainWindow
from secure_rtv.paths import InstallLayout

probe = SimpleNamespace(layout=InstallLayout.load(), mock=False)
MainWindow._verify_backend_checkout(probe)
print("strict approved-backend integrity check PASSED")
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF

Secure RTV Krea meta-frequencies repair PASSED.
Backups: $BACKUP_DIR

The transformer checkpoint was not changed.  This repair reconstructs only
Krea's unregistered rotary-frequency tensor outside the meta-device context
and refuses startup if any meta tensor remains.

Next command:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh
EOF
