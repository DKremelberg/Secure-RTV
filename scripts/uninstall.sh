#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [[ "${1:-}" != "--yes" ]]; then
  cat <<EOF
This removes Secure RTV environments, downloaded models, build caches, and the
installation manifest under:
  $ROOT
It does not delete recordings. Re-run with --yes to continue.
EOF
  exit 2
fi
for path in .venv-gui .tools .build-cache vendor models install.json; do
  target="$ROOT/$path"
  [[ ! -L "$target" ]] || { echo "Refusing symlinked uninstall target: $target" >&2; exit 1; }
  rm -rf -- "$target"
done
echo "Secure RTV installation data removed; source files and recordings were retained."
