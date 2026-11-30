#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
MODELS="$ROOT/models"
[[ -d "$MODELS" ]] || { echo "Model directory is missing." >&2; exit 1; }
if find "$MODELS" -type l -print -quit | grep -q .; then
  echo "Refusing model verification because the tree contains a symbolic link." >&2; exit 1;
fi
(
  cd "$MODELS"
  grep -Ev '^[[:space:]]*(#|$)' "$ROOT/requirements/model-files.sha256" |
    sha256sum --check --strict -
)
