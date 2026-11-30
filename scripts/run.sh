#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
[[ -x "$ROOT/.venv-gui/bin/python" && -f "$ROOT/install.json" ]] || {
  echo "Secure RTV is not installed. Run ./scripts/install.sh first." >&2; exit 1;
}
[[ -f "$ROOT/models/secure-rtv-model-manifest.json" ]] || {
  echo "Verified models are missing. Run ./scripts/download_models.sh first." >&2; exit 1;
}
if find "$ROOT/models" -type l -print -quit | grep -q .; then
  echo "Refusing to run because the model tree contains a symbolic link." >&2; exit 1;
fi
export SRTV_INSTALL_JSON="$ROOT/install.json"
export SRTV_KEEP_FIRST_FRAME="${SRTV_KEEP_FIRST_FRAME:-true}"
export SRTV_COMPILE="${SRTV_COMPILE:-false}"
if [[ -z "${SRTV_ATTENTION_BACKEND:-}" ]]; then
  if [[ -f "$ROOT/.sageattention-verified" ]]; then
    export SRTV_ATTENTION_BACKEND=sage
  else
    export SRTV_ATTENTION_BACKEND=sdpa
  fi
fi
exec "$ROOT/.venv-gui/bin/python" -I -m secure_rtv.app "$@"
