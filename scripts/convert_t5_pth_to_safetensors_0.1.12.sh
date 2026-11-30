#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
MODEL_DIR="$ROOT/models/wan_models/Wan2.1-T2V-1.3B"
SOURCE="$MODEL_DIR/models_t5_umt5-xxl-enc-bf16.pth"
DESTINATION="$MODEL_DIR/models_t5_umt5-xxl-enc-bf16.safetensors"
CHECKSUM_FILE="$DESTINATION.sha256"
BACKEND_PYTHON="$ROOT/vendor/krea-realtime-video/.venv/bin/python"
EXPECTED_SOURCE_SHA256="7cace0da2b446bbbbc57d031ab6cf163a3d59b366da94e5afe36745b746fd81d"
WORK_DIR="$ROOT/.build-cache/t5-safetensors-conversion-$(date +%Y%m%d-%H%M%S)"
PART="$WORK_DIR/models_t5_umt5-xxl-enc-bf16.safetensors.part"
MIN_FREE_BYTES=$((13 * 1024 * 1024 * 1024))

fail() {
  printf 'Secure RTV T5 conversion failed: %s\n' "$*" >&2
  exit 1
}

[[ -d "$ROOT" ]] || fail "project root is missing: $ROOT"
[[ -d "$MODEL_DIR" ]] || fail "Wan model directory is missing: $MODEL_DIR"
[[ -f "$SOURCE" && ! -L "$SOURCE" ]] || fail "verified Wan T5 .pth file is missing or is a symlink: $SOURCE"
[[ -x "$BACKEND_PYTHON" ]] || fail "backend Python is missing: $BACKEND_PYTHON"

printf '\n==> Verifying the official Wan T5 source checkpoint\n'
actual_source_sha256="$(sha256sum "$SOURCE" | awk '{print $1}')"
[[ "$actual_source_sha256" == "$EXPECTED_SOURCE_SHA256" ]] || \
  fail "source hash mismatch: expected $EXPECTED_SOURCE_SHA256, found $actual_source_sha256"
printf 'source checkpoint: OK\n'

if [[ -e "$DESTINATION" || -L "$DESTINATION" ]]; then
  [[ -f "$DESTINATION" && ! -L "$DESTINATION" ]] || \
    fail "existing destination is not a regular file: $DESTINATION"
  printf '\n==> Validating the existing Safetensors conversion\n'
  DESTINATION="$DESTINATION" "$BACKEND_PYTHON" -I - <<'PY'
from __future__ import annotations

import os
from pathlib import Path
from safetensors import safe_open

path = Path(os.environ["DESTINATION"])
with safe_open(path, framework="pt", device="cpu") as handle:
    keys = list(handle.keys())
    if not keys:
        raise SystemExit("existing Safetensors file contains no tensors")
    first = handle.get_tensor(keys[0])
    if first.numel() == 0:
        raise SystemExit("existing Safetensors file has an invalid first tensor")
print(f"existing conversion is readable: {len(keys)} tensors")
PY
  digest="$(sha256sum "$DESTINATION" | awk '{print $1}')"
  printf '%s  %s\n' "$digest" "$(basename "$DESTINATION")" > "$CHECKSUM_FILE"
  chmod 600 "$CHECKSUM_FILE"
  printf 'existing conversion SHA-256: %s\n' "$digest"
  printf '\nSecure RTV T5 Safetensors conversion already exists and is valid.\n'
  exit 0
fi

free_bytes="$(df --output=avail -B1 "$MODEL_DIR" | awk 'NR==2 {print $1}')"
[[ "$free_bytes" =~ ^[0-9]+$ ]] || fail "could not determine free disk space"
if (( free_bytes < MIN_FREE_BYTES )); then
  fail "at least 13 GiB free is required for conversion; available bytes: $free_bytes"
fi

mkdir -p "$WORK_DIR"
chmod 700 "$WORK_DIR"
trap 'status=$?; if (( status != 0 )); then printf "\nConversion workspace preserved for diagnosis: %s\n" "$WORK_DIR" >&2; fi' EXIT

printf '\n==> Converting the verified .pth weights to non-executable Safetensors\n'
printf 'This writes approximately 11.4 GB and may take several minutes.\n'
SOURCE="$SOURCE" PART="$PART" "$BACKEND_PYTHON" -I - <<'PY'
from __future__ import annotations

import os
from pathlib import Path
from collections.abc import Mapping

import torch
from safetensors import safe_open
from safetensors.torch import save_file

source = Path(os.environ["SOURCE"])
destination = Path(os.environ["PART"])

# weights_only=True uses PyTorch's restricted weights unpickler. mmap=True
# avoids eagerly copying the entire 11.4 GB source into anonymous RAM.
state = torch.load(
    source,
    map_location="cpu",
    weights_only=True,
    mmap=True,
)
if not isinstance(state, Mapping) or not state:
    raise SystemExit("the verified .pth file did not contain a non-empty state dictionary")

normalized: dict[str, torch.Tensor] = {}
for key, value in state.items():
    if not isinstance(key, str):
        raise SystemExit("the verified state dictionary contains a non-string key")
    if not isinstance(value, torch.Tensor):
        raise SystemExit(f"the verified state dictionary contains a non-tensor value at {key!r}")
    if value.layout != torch.strided:
        raise SystemExit(f"unsupported tensor layout at {key!r}: {value.layout}")
    normalized[key] = value if value.is_contiguous() else value.contiguous()

save_file(normalized, destination, metadata={"format": "pt"})

with safe_open(destination, framework="pt", device="cpu") as handle:
    converted_keys = list(handle.keys())
    if set(converted_keys) != set(normalized):
        missing = sorted(set(normalized) - set(converted_keys))[:10]
        extra = sorted(set(converted_keys) - set(normalized))[:10]
        raise SystemExit(f"converted key mismatch; missing={missing}, extra={extra}")
    for key in converted_keys:
        converted = handle.get_tensor(key)
        original = normalized[key]
        if converted.shape != original.shape or converted.dtype != original.dtype:
            raise SystemExit(
                f"converted tensor metadata mismatch at {key!r}: "
                f"expected shape={tuple(original.shape)} dtype={original.dtype}, "
                f"found shape={tuple(converted.shape)} dtype={converted.dtype}"
            )

print(f"converted and re-opened {len(normalized)} tensors successfully")
PY

[[ -f "$PART" && ! -L "$PART" ]] || fail "conversion did not produce a regular output file"

printf '\n==> Publishing the converted file atomically\n'
chmod 400 "$PART"
mv -- "$PART" "$DESTINATION"
destination_sha256="$(sha256sum "$DESTINATION" | awk '{print $1}')"
printf '%s  %s\n' "$destination_sha256" "$(basename "$DESTINATION")" > "$CHECKSUM_FILE"
chmod 600 "$CHECKSUM_FILE"

(
  cd "$MODEL_DIR"
  sha256sum --check "$(basename "$CHECKSUM_FILE")"
)

rmdir "$WORK_DIR"
trap - EXIT

cat <<EOF2

Secure RTV T5 Safetensors conversion PASSED.

Source retained:
  $SOURCE

Krea-compatible converted file:
  $DESTINATION

Converted-file SHA-256:
  $destination_sha256

Next command:
  cd $ROOT
  SRTV_COMPILE=false ./scripts/run.sh
EOF2
