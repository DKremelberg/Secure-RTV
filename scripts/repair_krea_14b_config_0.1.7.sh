#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
VENDOR="$ROOT/vendor/krea-realtime-video"
WRAPPER="$VENDOR/utils/wan_wrapper.py"
MODEL_DIR="$ROOT/models/wan_models/Wan2.1-T2V-14B"
CONFIG="$MODEL_DIR/config.json"
BACKUP_DIR="$ROOT/.build-cache/krea-14b-config-repair-$(date +%Y%m%d-%H%M%S)"

fail() {
  printf 'Secure RTV Krea 14B repair failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -f "$WRAPPER" ]] || fail "pinned Krea wrapper is missing: $WRAPPER"
[[ -f "$ROOT/models/checkpoints/krea-realtime-video-14b.safetensors" ]] || \
  fail "Krea 14B checkpoint is missing"
[[ -d "$ROOT/models/wan_models/Wan2.1-T2V-1.3B" ]] || \
  fail "Wan 1.3B support-file directory is missing"

mkdir -p "$BACKUP_DIR" "$MODEL_DIR"
cp --preserve=mode,timestamps "$WRAPPER" "$BACKUP_DIR/wan_wrapper.py.before"
[[ ! -e "$CONFIG" ]] || cp --preserve=mode,timestamps "$CONFIG" "$BACKUP_DIR/config.json.before"

printf '\n==> Installing the official Wan 2.1 14B architecture configuration\n'
TMP_CONFIG="$MODEL_DIR/.config.json.tmp.$$"
cat > "$TMP_CONFIG" <<'JSON'
{
  "_class_name": "WanModel",
  "_diffusers_version": "0.30.0",
  "dim": 5120,
  "eps": 1e-06,
  "ffn_dim": 13824,
  "freq_dim": 256,
  "in_dim": 16,
  "model_type": "t2v",
  "num_heads": 40,
  "num_layers": 40,
  "out_dim": 16,
  "text_len": 512
}
JSON
chmod 600 "$TMP_CONFIG"
mv -f "$TMP_CONFIG" "$CONFIG"

printf '\n==> Patching Krea to construct the 14B architecture from config only\n'
/usr/bin/python3 - "$WRAPPER" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
old = '''        if is_causal:
            self.model = CausalWanModel.from_pretrained(
                model_path, local_attn_size=local_attn_size, sink_size=sink_size)
        else:
            self.model = WanModel.from_pretrained(model_path)
'''
new = '''        if is_causal:
            # Krea's released checkpoint already contains the complete 14B
            # transformer weights.  Load only the local architecture config;
            # do not require or transiently load the 69 GB Wan base weights.
            model_config = CausalWanModel.load_config(model_path)
            model_config["local_attn_size"] = local_attn_size
            model_config["sink_size"] = sink_size
            self.model = CausalWanModel.from_config(model_config)
        else:
            self.model = WanModel.from_pretrained(model_path)
'''
if new in text:
    print("Krea wrapper is already patched")
elif old in text:
    path.write_text(text.replace(old, new, 1), encoding="utf-8")
    print("Krea wrapper patched")
else:
    raise SystemExit(
        "expected pinned WanDiffusionWrapper block was not found; no source changes made"
    )
PY

printf '\n==> Verifying configuration and patch\n'
/usr/bin/python3 - "$CONFIG" "$WRAPPER" <<'PY'
import json
from pathlib import Path
import sys

config_path = Path(sys.argv[1])
wrapper_path = Path(sys.argv[2])
config = json.loads(config_path.read_text(encoding="utf-8"))
expected = {
    "dim": 5120,
    "ffn_dim": 13824,
    "num_heads": 40,
    "num_layers": 40,
    "in_dim": 16,
    "out_dim": 16,
    "text_len": 512,
    "model_type": "t2v",
}
for key, value in expected.items():
    if config.get(key) != value:
        raise SystemExit(f"unexpected 14B config value: {key}={config.get(key)!r}")
source = wrapper_path.read_text(encoding="utf-8")
required = (
    "CausalWanModel.load_config(model_path)",
    "CausalWanModel.from_config(model_config)",
)
for token in required:
    if token not in source:
        raise SystemExit(f"wrapper patch verification failed: {token}")
print("14B architecture configuration and config-only loader verified")
PY

printf '\n==> Re-verifying the mandatory runtime sandbox\n'
"$ROOT/scripts/verify_sandbox.sh"

cat <<EOF2

Secure RTV Krea 14B configuration repair PASSED.
Backups: $BACKUP_DIR

Start the first real-model test without compilation:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh

The first load can take several minutes and may look quiet while the 14B model is allocated.
EOF2
