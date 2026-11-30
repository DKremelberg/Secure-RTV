#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
[[ -x "$ROOT/.venv-gui/bin/python" && -f "$ROOT/install.json" ]] || {
  echo "Secure RTV is not installed. Run ./scripts/install_debian.sh --skip-models first." >&2; exit 1;
}
export SRTV_INSTALL_JSON="$ROOT/install.json"
exec "$ROOT/.venv-gui/bin/python" -I -m secure_rtv.app --mock "$@"
