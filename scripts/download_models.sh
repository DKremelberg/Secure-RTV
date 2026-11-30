#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOOLS="$ROOT/.tools"
BACKEND="$ROOT/vendor/krea-realtime-video"
MODELS="$ROOT/models"
BUILD_CACHE="$ROOT/.build-cache"
HASH_FILE="$ROOT/requirements/model-files.sha256"
WAN_REVISION="37ec512624d61f7aa208f7ea8140a131f93afc9a"
KREA_REVISION="bcb9b86332c693d76359c6a428f258a794a25417"

for path in "$TOOLS/bin/uv" "$BACKEND/.venv/bin/python" "$HASH_FILE"; do
  [[ -e "$path" ]] || { echo "Missing $path; run scripts/install_debian.sh first." >&2; exit 1; }
done
command -v bwrap >/dev/null || { echo "bubblewrap is not installed" >&2; exit 1; }
command -v sha256sum >/dev/null || { echo "sha256sum is not installed" >&2; exit 1; }
for mutable in "$MODELS" "$BUILD_CACHE"; do
  if [[ -L "$mutable" ]]; then
    echo "Refusing a symlinked mutable download directory: $mutable" >&2
    exit 1
  fi
done
mkdir -p "$MODELS/wan_models" "$MODELS/checkpoints" "$BUILD_CACHE"
if find "$MODELS" -type l -print -quit | grep -q .; then
  echo "Refusing model download because the models tree contains a symbolic link." >&2
  exit 1
fi
chmod 700 "$MODELS" "$BUILD_CACHE" 2>/dev/null || true

# shellcheck source=build_sandbox.sh
source "$ROOT/scripts/build_sandbox.sh"

printf '\n==> Downloading pinned model weights into the dedicated models directory\n'
printf '%s\n' \
  'The two repositories total about 46.2 GB before caches and filesystem overhead.' \
  'The downloader has network access but cannot see your ordinary home directory.'

MODEL_SCRIPT=$(cat <<PY
from pathlib import Path
from huggingface_hub import hf_hub_download, snapshot_download
base = Path("/models")
snapshot_download(
    repo_id="Wan-AI/Wan2.1-T2V-1.3B",
    revision="$WAN_REVISION",
    local_dir=base / "wan_models" / "Wan2.1-T2V-1.3B",
    local_dir_use_symlinks=False,
)
hf_hub_download(
    repo_id="krea/krea-realtime-video",
    revision="$KREA_REVISION",
    filename="krea-realtime-video-14b.safetensors",
    local_dir=base / "checkpoints",
)
print("Pinned model downloads complete")
PY
)

model_download_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$BACKEND" "$MODELS" \
  /src/.venv/bin/python -I -c "$MODEL_SCRIPT"

CHECKPOINT="$MODELS/checkpoints/krea-realtime-video-14b.safetensors"
BASE_DIR="$MODELS/wan_models/Wan2.1-T2V-1.3B"
[[ -s "$CHECKPOINT" ]] || { echo "Missing Krea checkpoint after download." >&2; exit 1; }
[[ -d "$BASE_DIR" ]] || { echo "Missing Wan base model after download." >&2; exit 1; }

printf '\n==> Verifying published SHA-256 digests (this reads about 46 GB once)\n'
(
  cd "$MODELS"
  # Ignore comment/blank lines while retaining sha256sum's strict path checks.
  grep -Ev '^[[:space:]]*(#|$)' "$HASH_FILE" | sha256sum --check --strict -
)

cat > "$MODELS/secure-rtv-model-manifest.json" <<EOF_MANIFEST
{
  "format": 1,
  "wan_repo": "Wan-AI/Wan2.1-T2V-1.3B",
  "wan_revision": "$WAN_REVISION",
  "krea_repo": "krea/krea-realtime-video",
  "krea_revision": "$KREA_REVISION",
  "hash_list": "requirements/model-files.sha256",
  "large_files_verified": true,
  "verification_scope": "four published large-file SHA-256 digests plus pinned repository revisions"
}
EOF_MANIFEST

if find "$MODELS" -type l -print -quit | grep -q .; then
  echo "Model downloader produced an unexpected symbolic link; refusing the result." >&2
  rm -f "$MODELS/secure-rtv-model-manifest.json"
  exit 1
fi
find "$MODELS" -type d -exec chmod 700 {} + 2>/dev/null || true
find "$MODELS" -type f -exec chmod 600 {} + 2>/dev/null || true
printf '\nModels are verified and ready. Start Secure RTV with:\n  %q\n' "$ROOT/scripts/run.sh"
