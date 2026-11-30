#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
VENDOR="$ROOT/vendor/krea-realtime-video"
INSTALL_JSON="$ROOT/install.json"
SOURCE_APP="$ROOT/secure_rtv/app.py"
GUI_APP="$ROOT/.venv-gui/lib/python3.11/site-packages/secure_rtv/app.py"
BACKEND_APP="$VENDOR/.venv/lib/python3.11/site-packages/secure_rtv/app.py"
BACKUP_DIR="$ROOT/.build-cache/approved-backend-patch-$(date +%Y%m%d-%H%M%S)"
PINNED_COMMIT="acf4b7b4e1a3049a0e04782e751d12203334038d"

fail() {
  printf 'Secure RTV approved-backend-patch repair failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -d "$VENDOR/.git" ]] || fail "pinned Krea checkout is missing: $VENDOR"
[[ -f "$INSTALL_JSON" ]] || fail "installation manifest is missing: $INSTALL_JSON"
[[ -f "$SOURCE_APP" ]] || fail "canonical app.py is missing: $SOURCE_APP"
[[ -f "$GUI_APP" ]] || fail "installed GUI app.py is missing: $GUI_APP"
mkdir -p "$BACKUP_DIR"

printf '\n==> Verifying the pinned backend and exact sanctioned patch\n'
/usr/bin/python3 - "$VENDOR" "$INSTALL_JSON" "$PINNED_COMMIT" <<'PY'
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

vendor = Path(sys.argv[1])
manifest_path = Path(sys.argv[2])
pinned = sys.argv[3]


def git(*args: str, text: bool = True):
    return subprocess.check_output(
        ["/usr/bin/git", "-c", "safe.directory=*", "-C", str(vendor), *args],
        text=text,
    )

head = git("rev-parse", "HEAD").strip()
if head != pinned:
    raise SystemExit(f"backend commit mismatch: expected {pinned}, found {head}")

changed_raw = git("diff", "--name-only", "-z", "HEAD", "--", text=False)
changed = {
    item.decode("utf-8", errors="surrogateescape")
    for item in changed_raw.split(b"\0")
    if item
}
allowed = {"release_server.py", "utils/wan_wrapper.py"}
if changed != allowed:
    raise SystemExit(
        "backend changes are not exactly the two sanctioned files; "
        f"found {sorted(changed)}"
    )


def patch_wrapper(text: str) -> str:
    lines = text.splitlines(keepends=True)
    class_index = next(
        (i for i, line in enumerate(lines) if line.startswith("class WanDiffusionWrapper")),
        None,
    )
    if class_index is None:
        raise SystemExit("WanDiffusionWrapper class was not found in pinned source")
    start = next(
        (
            i
            for i in range(class_index, min(len(lines), class_index + 100))
            if lines[i].strip() == "if is_causal:"
        ),
        None,
    )
    if start is None:
        raise SystemExit("causal constructor branch was not found in pinned source")
    indent = lines[start][: len(lines[start]) - len(lines[start].lstrip())]
    else_index = next(
        (
            i
            for i in range(start + 1, min(len(lines), start + 20))
            if lines[i].startswith(indent) and lines[i].strip() == "else:"
        ),
        None,
    )
    if else_index is None:
        raise SystemExit("causal constructor else branch was not found in pinned source")
    end = next(
        (
            i
            for i in range(else_index + 1, min(len(lines), else_index + 10))
            if "WanModel.from_pretrained(model_path)" in lines[i]
        ),
        None,
    )
    if end is None:
        raise SystemExit("non-causal WanModel constructor was not found in pinned source")
    child = indent + "    "
    cont = child + "    "
    replacement = [
        f"{indent}if is_causal:\n",
        f"{child}# The released Krea checkpoint is loaded immediately by\n",
        f"{child}# release_server.py.  Construct the architecture from the\n",
        f"{child}# local config only; do not load redundant Wan base weights.\n",
        f"{child}model_config = CausalWanModel.load_config(model_path)\n",
        f"{child}self.model = CausalWanModel.from_config(\n",
        f"{cont}model_config,\n",
        f"{cont}local_attn_size=local_attn_size,\n",
        f"{cont}sink_size=sink_size,\n",
        f"{child})\n",
        f"{indent}else:\n",
        f"{child}self.model = WanModel.from_pretrained(model_path)\n",
    ]
    lines[start : end + 1] = replacement
    return "".join(lines)


def patch_server(text: str) -> str:
    lines = text.splitlines(keepends=True)
    function_index = next(
        (i for i, line in enumerate(lines) if line.startswith("def load_transformer(")),
        None,
    )
    if function_index is None:
        raise SystemExit("load_transformer() was not found in pinned source")
    constructor_index = next(
        (
            i
            for i in range(function_index, min(len(lines), function_index + 80))
            if "transformer = WanDiffusionWrapper(" in lines[i]
        ),
        None,
    )
    if constructor_index is None:
        raise SystemExit("WanDiffusionWrapper construction was not found in pinned source")
    constructor = lines[constructor_index]
    if "meta_init=True" not in constructor:
        close = constructor.rfind(")")
        if close < 0:
            raise SystemExit("could not patch pinned WanDiffusionWrapper constructor")
        lines[constructor_index] = constructor[:close] + ", meta_init=True" + constructor[close:]
    load_index = next(
        (
            i
            for i in range(constructor_index, min(len(lines), constructor_index + 30))
            if "transformer.load_state_dict(state_dict" in lines[i]
        ),
        None,
    )
    if load_index is None:
        raise SystemExit("transformer.load_state_dict() was not found in pinned source")
    load_line = lines[load_index]
    if "assign=True" not in load_line:
        old = "transformer.load_state_dict(state_dict)"
        if old not in load_line:
            raise SystemExit("unexpected pinned load_state_dict syntax")
        lines[load_index] = load_line.replace(
            old, "transformer.load_state_dict(state_dict, assign=True)", 1
        )
    return "".join(lines)

expected = {
    "utils/wan_wrapper.py": patch_wrapper(git("show", "HEAD:utils/wan_wrapper.py")),
    "release_server.py": patch_server(git("show", "HEAD:release_server.py")),
}

hashes: dict[str, str] = {}
for relative, expected_text in expected.items():
    path = vendor / relative
    current = path.read_text(encoding="utf-8")
    if current != expected_text:
        raise SystemExit(
            f"{relative} does not exactly match the sanctioned deterministic patch"
        )
    hashes[relative] = hashlib.sha256(path.read_bytes()).hexdigest()

try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
    raise SystemExit(f"could not read install.json: {exc}")
if not isinstance(manifest, dict):
    raise SystemExit("install.json is not a JSON object")
manifest["approved_backend_patches"] = hashes

tmp = manifest_path.with_name(f".{manifest_path.name}.tmp-{os.getpid()}")
tmp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.chmod(tmp, 0o600)
os.replace(tmp, manifest_path)
print("approved exact backend hashes:")
for relative in sorted(hashes):
    print(f"  {relative}: {hashes[relative]}")
PY

printf '\n==> Patching the trusted GUI integrity check to require exact approved hashes\n'
for target in "$SOURCE_APP" "$GUI_APP" "$BACKEND_APP"; do
  [[ -f "$target" ]] || continue
  cp --preserve=mode,timestamps "$target" "$BACKUP_DIR/$(echo "$target" | sed 's#/#_#g').before"
  /usr/bin/python3 - "$target" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

if "approved_backend_patches" in text and "backend patch hash mismatch" in text:
    print(f"already patched: {path}")
    raise SystemExit(0)

if "import hashlib\n" not in text:
    text = text.replace("import argparse\n", "import argparse\nimport hashlib\n", 1)
if "import json\n" not in text:
    text = text.replace("import hashlib\n", "import hashlib\nimport json\n", 1)

old = '''        changed = subprocess.run(
            [*command_base, "status", "--porcelain", "--untracked-files=no"],
            check=True,
            capture_output=True,
            text=True,
            timeout=15,
        ).stdout.strip()
        if changed:
            raise RuntimeError("tracked files in the pinned backend checkout have been modified")
'''

new = '''        manifest_path = self.layout.app_root / "install.json"
        try:
            manifest_data = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise RuntimeError(f"could not read approved backend patch manifest: {exc}") from exc
        approved_raw = manifest_data.get("approved_backend_patches", {})
        if not isinstance(approved_raw, dict):
            raise RuntimeError("approved_backend_patches must be a JSON object")
        approved: dict[str, str] = {}
        for relative, digest in approved_raw.items():
            if (
                not isinstance(relative, str)
                or not relative
                or Path(relative).is_absolute()
                or ".." in Path(relative).parts
                or not isinstance(digest, str)
                or len(digest) != 64
                or any(character not in "0123456789abcdef" for character in digest)
            ):
                raise RuntimeError("approved backend patch manifest contains an invalid entry")
            approved[relative] = digest

        changed_raw = subprocess.run(
            [*command_base, "diff", "--name-only", "-z", "HEAD", "--"],
            check=True,
            capture_output=True,
            timeout=15,
        ).stdout
        changed_paths = {
            entry.decode("utf-8", errors="surrogateescape")
            for entry in changed_raw.split(b"\\0")
            if entry
        }
        if changed_paths != set(approved):
            raise RuntimeError(
                "backend modifications do not match the approved patch set: "
                f"changed={sorted(changed_paths)}, approved={sorted(approved)}"
            )
        for relative, expected_digest in approved.items():
            candidate = self.layout.backend_root / relative
            try:
                info = candidate.lstat()
            except OSError as exc:
                raise RuntimeError(f"approved backend patch is missing: {relative}") from exc
            if candidate.is_symlink() or not candidate.is_file():
                raise RuntimeError(f"approved backend patch is not a regular file: {relative}")
            digest = hashlib.sha256()
            with candidate.open("rb") as handle:
                for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                    digest.update(chunk)
            actual_digest = digest.hexdigest()
            if actual_digest != expected_digest:
                raise RuntimeError(
                    f"backend patch hash mismatch for {relative}: "
                    f"expected {expected_digest}, found {actual_digest}"
                )
'''

if old not in text:
    raise SystemExit(f"expected strict-clean-check block was not found in {path}")
text = text.replace(old, new, 1)
path.write_text(text, encoding="utf-8")
print(f"patched: {path}")
PY
done

printf '\n==> Compiling and exercising the stricter integrity check\n'
/usr/bin/python3 -m py_compile "$SOURCE_APP"
"$ROOT/.venv-gui/bin/python" -m py_compile "$GUI_APP"
if [[ -f "$BACKEND_APP" ]]; then
  "$VENDOR/.venv/bin/python" -m py_compile "$BACKEND_APP"
fi

SRTV_INSTALL_JSON="$INSTALL_JSON" QT_QPA_PLATFORM=offscreen \
  "$ROOT/.venv-gui/bin/python" -I - <<'PY'
from secure_rtv.app import MainWindow
from secure_rtv.paths import InstallLayout

window = object.__new__(MainWindow)
window.layout = InstallLayout.load()
window.mock = False
window._verify_backend_checkout()
print("strict approved-backend integrity check PASSED")
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF2

Secure RTV approved-backend-patch repair PASSED.
Backups: $BACKUP_DIR

The GUI will now accept only the two deterministic Krea source modifications
whose SHA-256 hashes are recorded in install.json. Any additional edit still
causes startup to fail.

Next command:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh
EOF2
