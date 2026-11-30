#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
VENDOR="$ROOT/vendor/krea-realtime-video"
WRAPPER="$VENDOR/utils/wan_wrapper.py"
SERVER="$VENDOR/release_server.py"
MODEL_DIR="$ROOT/models/wan_models/Wan2.1-T2V-14B"
CONFIG="$MODEL_DIR/config.json"
CHECKPOINT="$ROOT/models/checkpoints/krea-realtime-video-14b.safetensors"
BACKUP_DIR="$ROOT/.build-cache/krea-meta-init-repair-$(date +%Y%m%d-%H%M%S)"

fail() {
  printf 'Secure RTV Krea meta-init repair failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -f "$WRAPPER" ]] || fail "Krea wrapper is missing: $WRAPPER"
[[ -f "$SERVER" ]] || fail "Krea release_server.py is missing: $SERVER"
[[ -f "$CHECKPOINT" ]] || fail "Krea checkpoint is missing: $CHECKPOINT"
mkdir -p "$MODEL_DIR" "$BACKUP_DIR"

cp --preserve=mode,timestamps "$WRAPPER" "$BACKUP_DIR/wan_wrapper.py.before"
cp --preserve=mode,timestamps "$SERVER" "$BACKUP_DIR/release_server.py.before"
[[ ! -e "$CONFIG" ]] || cp --preserve=mode,timestamps "$CONFIG" "$BACKUP_DIR/config.json.before"

printf '\n==> Installing/validating the local Wan 2.1 14B architecture configuration\n'
/usr/bin/python3 - "$CONFIG" <<'PY'
from __future__ import annotations

import json
import os
from pathlib import Path
import sys

path = Path(sys.argv[1])
expected = {
    "_class_name": "WanModel",
    "_diffusers_version": "0.30.0",
    "dim": 5120,
    "eps": 1e-6,
    "ffn_dim": 13824,
    "freq_dim": 256,
    "in_dim": 16,
    "model_type": "t2v",
    "num_heads": 40,
    "num_layers": 40,
    "out_dim": 16,
    "text_len": 512,
}

if path.exists():
    current = json.loads(path.read_text(encoding="utf-8"))
    for key, value in expected.items():
        if current.get(key) != value:
            raise SystemExit(
                f"existing config has unexpected {key}: {current.get(key)!r}; "
                f"expected {value!r}"
            )
    print(f"14B config already valid: {path}")
else:
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    tmp.write_text(json.dumps(expected, indent=2) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    print(f"14B config created: {path}")
PY

printf '\n==> Patching Krea to construct the 14B model on the meta device\n'
/usr/bin/python3 - "$WRAPPER" "$SERVER" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys

wrapper = Path(sys.argv[1])
server = Path(sys.argv[2])


def patch_wrapper(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    if (
        "CausalWanModel.load_config(model_path)" in text
        and "CausalWanModel.from_config(" in text
    ):
        print("wan_wrapper.py already uses config-only construction")
        return

    lines = text.splitlines(keepends=True)
    class_index = next(
        (i for i, line in enumerate(lines) if line.startswith("class WanDiffusionWrapper")),
        None,
    )
    if class_index is None:
        raise SystemExit("WanDiffusionWrapper class was not found")

    start = None
    for i in range(class_index, min(len(lines), class_index + 100)):
        if lines[i].strip() == "if is_causal:":
            start = i
            break
    if start is None:
        raise SystemExit("is_causal constructor branch was not found")

    indent = lines[start][: len(lines[start]) - len(lines[start].lstrip())]
    else_index = None
    for i in range(start + 1, min(len(lines), start + 20)):
        if lines[i].startswith(indent) and lines[i].strip() == "else:":
            else_index = i
            break
    if else_index is None:
        raise SystemExit("matching causal constructor else branch was not found")

    end = None
    for i in range(else_index + 1, min(len(lines), else_index + 10)):
        if "WanModel.from_pretrained(model_path)" in lines[i]:
            end = i
            break
    if end is None:
        raise SystemExit("non-causal WanModel constructor was not found")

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
    path.write_text("".join(lines), encoding="utf-8")
    print("wan_wrapper.py patched")


def patch_server(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines(keepends=True)

    function_index = next(
        (i for i, line in enumerate(lines) if line.startswith("def load_transformer(")),
        None,
    )
    if function_index is None:
        raise SystemExit("load_transformer() was not found")

    constructor_index = next(
        (
            i
            for i in range(function_index, min(len(lines), function_index + 80))
            if "transformer = WanDiffusionWrapper(" in lines[i]
        ),
        None,
    )
    if constructor_index is None:
        raise SystemExit("WanDiffusionWrapper construction was not found")

    constructor = lines[constructor_index]
    if "meta_init=True" not in constructor:
        close = constructor.rfind(")")
        if close < 0:
            raise SystemExit("could not patch WanDiffusionWrapper constructor")
        constructor = constructor[:close] + ", meta_init=True" + constructor[close:]
        lines[constructor_index] = constructor
        print("release_server.py: enabled meta_init")
    else:
        print("release_server.py: meta_init already enabled")

    load_index = next(
        (
            i
            for i in range(constructor_index, min(len(lines), constructor_index + 30))
            if "transformer.load_state_dict(state_dict" in lines[i]
        ),
        None,
    )
    if load_index is None:
        raise SystemExit("transformer.load_state_dict() was not found")

    load_line = lines[load_index]
    if "assign=True" not in load_line:
        old = "transformer.load_state_dict(state_dict)"
        if old not in load_line:
            raise SystemExit("unexpected load_state_dict syntax")
        lines[load_index] = load_line.replace(
            old, "transformer.load_state_dict(state_dict, assign=True)", 1
        )
        print("release_server.py: enabled assign=True")
    else:
        print("release_server.py: assign=True already enabled")

    path.write_text("".join(lines), encoding="utf-8")


patch_wrapper(wrapper)
patch_server(server)
PY

printf '\n==> Verifying the matched source patch\n'
/usr/bin/python3 -m py_compile "$WRAPPER" "$SERVER"
/usr/bin/python3 - "$WRAPPER" "$SERVER" "$CONFIG" <<'PY'
from __future__ import annotations

import ast
import json
from pathlib import Path
import sys

wrapper = Path(sys.argv[1])
server = Path(sys.argv[2])
config = Path(sys.argv[3])

wrapper_text = wrapper.read_text(encoding="utf-8")
server_text = server.read_text(encoding="utf-8")
ast.parse(wrapper_text, filename=str(wrapper))
ast.parse(server_text, filename=str(server))

required_wrapper = (
    "CausalWanModel.load_config(model_path)",
    "CausalWanModel.from_config(",
    "local_attn_size=local_attn_size",
    "sink_size=sink_size",
)
required_server = (
    "meta_init=True",
    "transformer.load_state_dict(state_dict, assign=True)",
)
for token in required_wrapper:
    if token not in wrapper_text:
        raise SystemExit(f"wrapper verification failed: {token}")
for token in required_server:
    if token not in server_text:
        raise SystemExit(f"server verification failed: {token}")

cfg = json.loads(config.read_text(encoding="utf-8"))
for key, value in {
    "dim": 5120,
    "ffn_dim": 13824,
    "num_heads": 40,
    "num_layers": 40,
    "in_dim": 16,
    "out_dim": 16,
}.items():
    if cfg.get(key) != value:
        raise SystemExit(f"14B config verification failed: {key}")

print("config-only meta construction and direct checkpoint assignment verified")
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF2

Secure RTV Krea meta-init repair PASSED.
Backups: $BACKUP_DIR

Start the real backend without compilation:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh

Expected next milestone: the transformer should load from
$CHECKPOINT without asking for a base-model diffusion_pytorch_model file.
EOF2
