#!/usr/bin/env bash
set -euo pipefail

KREA_COMMIT="acf4b7b4e1a3049a0e04782e751d12203334038d"
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOOLS="$ROOT/.tools"
GUI_VENV="$ROOT/.venv-gui"
BACKEND="$ROOT/vendor/krea-realtime-video"
MODELS="$ROOT/models"
BUILD_CACHE="$ROOT/.build-cache"
EXPORT_DIR="${XDG_VIDEOS_DIR:-$HOME/Videos}/SecureRTV"
LOCAL_WHEEL="$ROOT/dist/secure_rtv-0.1.29-py3-none-any.whl"
GUI_REQUIREMENTS="$ROOT/requirements/gui-linux-x86_64.txt"
TOOLS_REQUIREMENTS="$ROOT/requirements/tools-linux-x86_64.txt"
SKIP_MODELS=0

usage() {
  cat <<USAGE
Usage: $0 [--skip-models]

Secure RTV 0.1.29 base installer (the final installer automatically applies the verified 0.1.29 patch set).

Installs Secure RTV on Debian 12 x86_64. Trusted GUI wheels are exact and
SHA-256 locked. Package and model download code runs with a private HOME and
cannot read your ordinary home directory. Model downloads can be deferred.
USAGE
}

while (($#)); do
  case "$1" in
    --skip-models) SKIP_MODELS=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [[ ! -f /etc/debian_version ]]; then
  echo "This installer currently supports Debian-family systems only." >&2
  exit 1
fi
if [[ $EUID -eq 0 ]]; then
  echo "Do not run this installer as root. It uses sudo only for Debian packages." >&2
  exit 1
fi
if [[ "$(uname -m)" != "x86_64" ]]; then
  echo "Secure RTV 0.1.29 currently supports x86_64 Linux/WSL2 only." >&2
  exit 1
fi
for required in "$LOCAL_WHEEL" "$GUI_REQUIREMENTS" "$TOOLS_REQUIREMENTS" \
  "$ROOT/requirements/release-files.sha256" \
  "$ROOT/requirements/secure-rtv-wheel.sha256" \
  "$ROOT/requirements/model-files.sha256"; do
  [[ -f "$required" ]] || { echo "Release file is missing: $required" >&2; exit 1; }
done

printf '\n==> Verifying the complete release and bundled application wheel\n'
(
  cd "$ROOT"
  sha256sum --check --strict requirements/release-files.sha256
  sha256sum --check --strict requirements/secure-rtv-wheel.sha256
)

printf '\n==> Installing Debian runtime prerequisites\n'
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  bubblewrap ca-certificates ffmpeg git build-essential pkg-config \
  python3.11 python3.11-venv python3-pip \
  libgl1 libegl1 libdbus-1-3 libfontconfig1 libfreetype6 \
  libx11-6 libx11-xcb1 libxext6 libxi6 libxrender1 libxtst6 \
  libxcb1 libxcb-cursor0 libxcb-glx0 libxcb-icccm4 libxcb-image0 \
  libxcb-keysyms1 libxcb-randr0 libxcb-render0 libxcb-render-util0 \
  libxcb-shape0 libxcb-shm0 libxcb-sync1 libxcb-util1 libxcb-xfixes0 \
  libxcb-xinerama0 libxcb-xkb1 libxkbcommon0 libxkbcommon-x11-0 \
  libwayland-client0 libwayland-cursor0 libwayland-egl1

for command in bwrap git ffmpeg python3.11 sha256sum; do
  command -v "$command" >/dev/null || { echo "Missing required command: $command" >&2; exit 1; }
done

# PySide6 Essentials 6.11.1 is pinned to a manylinux_2_34 x86_64 wheel.
GLIBC_VERSION="$(ldd --version | sed -n '1s/.* //p')"
if ! dpkg --compare-versions "$GLIBC_VERSION" ge 2.34; then
  echo "Secure RTV requires glibc 2.34 or newer; found $GLIBC_VERSION." >&2
  exit 1
fi

# Fail before any network package operation if unprivileged user namespaces are
# unavailable. Secure RTV deliberately has no unsandboxed mode.
printf '\n==> Checking mandatory Bubblewrap user-namespace support\n'
if ! bwrap \
  --die-with-parent --unshare-user --unshare-pid --unshare-net \
  --proc /proc --dev /dev --ro-bind /usr /usr \
  --ro-bind-try /lib /lib --ro-bind-try /lib64 /lib64 \
  /usr/bin/true; then
  cat >&2 <<'ERROR'
Bubblewrap could not create the required unprivileged namespaces.
Secure RTV will not install with the sandbox disabled. Check that your Debian
kernel permits unprivileged user namespaces, then rerun the installer.
ERROR
  exit 1
fi

for mutable in "$ROOT/vendor" "$MODELS" "$BUILD_CACHE"; do
  if [[ -L "$mutable" ]]; then
    echo "Refusing a symlinked mutable installation directory: $mutable" >&2
    exit 1
  fi
done
mkdir -p "$ROOT/vendor" "$MODELS/wan_models" "$MODELS/checkpoints" "$BUILD_CACHE" "$EXPORT_DIR"
chmod 700 "$MODELS" "$BUILD_CACHE" "$EXPORT_DIR" 2>/dev/null || true

# shellcheck source=build_sandbox.sh
source "$ROOT/scripts/build_sandbox.sh"

# Recreate the build-only tool environment. Its sole downloaded package is the
# exact Linux x86_64 uv wheel listed with SHA-256 in requirements/.
printf '\n==> Installing the hash-locked build tool in a private-home sandbox\n'
rm -rf "$TOOLS"
python3.11 -m venv "$TOOLS"
tools_bootstrap_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" \
  /tools/bin/python -m pip install \
  --disable-pip-version-check --require-hashes --only-binary=:all: --no-deps \
  -r /app/requirements/tools-linux-x86_64.txt

# The trusted desktop environment never invokes a remote build backend. It
# receives only three exact, hash-locked third-party wheels plus the bundled
# local application wheel.
printf '\n==> Installing the hash-locked native Qt application environment\n'
rm -rf "$GUI_VENV"
python3.11 -m venv "$GUI_VENV"
build_sandbox_base "$ROOT" "$TOOLS" "$BUILD_CACHE" \
  --bind "$GUI_VENV" /gui \
  /gui/bin/python -m pip install \
  --disable-pip-version-check --require-hashes --only-binary=:all: \
  -r /app/requirements/gui-linux-x86_64.txt
build_sandbox_base "$ROOT" "$TOOLS" "$BUILD_CACHE" \
  --bind "$GUI_VENV" /gui \
  /gui/bin/python -m pip install --disable-pip-version-check \
  --no-index --no-deps /app/dist/secure_rtv-0.1.29-py3-none-any.whl

printf '\n==> Fetching pinned Krea inference source\n'
# Always create a fresh checkout. Reusing an old .git directory would also
# reuse local hooks and other repository metadata that are not part of the
# pinned commit.
if [[ -L "$BACKEND" ]]; then
  echo "Refusing a symlinked backend checkout: $BACKEND" >&2
  exit 1
fi
rm -rf -- "$BACKEND"
source_checkout_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$ROOT/vendor" \
  /usr/bin/git clone --filter=blob:none --no-checkout --no-tags \
  https://github.com/krea-ai/realtime-video.git /vendor/krea-realtime-video
source_checkout_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$ROOT/vendor" \
  /usr/bin/git -C /vendor/krea-realtime-video fetch --depth 1 --no-tags \
  https://github.com/krea-ai/realtime-video.git "$KREA_COMMIT"
source_checkout_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$ROOT/vendor" \
  /usr/bin/git -C /vendor/krea-realtime-video checkout --detach "$KREA_COMMIT"
# Remove untracked and ignored leftovers before executing package tooling.
source_checkout_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$ROOT/vendor" \
  /usr/bin/git -C /vendor/krea-realtime-video clean -ffdx
ACTUAL_COMMIT="$(
  source_checkout_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$ROOT/vendor" \
    /usr/bin/git -C /vendor/krea-realtime-video rev-parse HEAD
)"
[[ "$ACTUAL_COMMIT" == "$KREA_COMMIT" ]] || {
  echo "Pinned backend checkout verification failed." >&2
  exit 1
}

printf '\n==> Preparing the isolated OpenAI CLIP build compatibility overlay\n'
# OpenAI CLIP's legacy setup.py imports pkg_resources. Setuptools 81+ removed
# that module, so CLIP must be built with the upstream project's pinned
# setuptools 80.9.0. The overlay is mounted over pyproject.toml only inside the
# package-build sandbox; the pinned Krea checkout remains byte-for-byte clean.
KREA_PYPROJECT_SHA256="14bcb5de63165cf51bffc7408dafb14780f55ed5441877fe8a233e8186dbfec8"
ACTUAL_PYPROJECT_SHA256="$(sha256sum "$BACKEND/pyproject.toml" | awk '{print $1}')"
[[ "$ACTUAL_PYPROJECT_SHA256" == "$KREA_PYPROJECT_SHA256" ]] || {
  echo "Pinned Krea pyproject.toml digest was unexpected." >&2
  exit 1
}
CLIP_BUILD_OVERLAY="$BUILD_CACHE/krea-pyproject-clip-build.toml"
python3.11 - "$BACKEND/pyproject.toml" "$CLIP_BUILD_OVERLAY" <<'PYCLIP'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text(encoding="utf-8")
needle = '[tool.uv.extra-build-dependencies]\nnvidia-pyindex = ["pip"]\n'
replacement = (
    '[tool.uv.extra-build-dependencies]\n'
    'nvidia-pyindex = ["pip"]\n'
    'clip = ["setuptools==80.9.0"]\n'
)
if source.count(needle) != 1:
    raise SystemExit("could not apply the exact CLIP build-dependency overlay")
Path(sys.argv[2]).write_text(source.replace(needle, replacement), encoding="utf-8")
PYCLIP
chmod 600 "$CLIP_BUILD_OVERLAY"

printf '\n==> Installing pinned backend dependencies inside the build sandbox\n'
rm -rf "$BACKEND/.venv"
mkdir -p "$BACKEND/.venv"
backend_build_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$BACKEND" \
  --ro-bind "$CLIP_BUILD_OVERLAY" /src/pyproject.toml \
  /tools/bin/uv sync --frozen --no-dev --python /usr/bin/python3.11

# The backend is deliberately treated as untrusted at runtime. Its package
# downloads can write only its own environment and the disposable build cache.
# Reinstall the upstream-selected CUDA 12.8 wheels for Blackwell support.
backend_build_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$BACKEND" \
  /tools/bin/uv pip install --python /src/.venv/bin/python --reinstall \
  --only-binary :all: \
  torch==2.8.0 torchvision==0.23.0 torchaudio==2.8.0 \
  --index-url https://download.pytorch.org/whl/cu128

# Do not install Krea's bundled SageAttention wheel here. Binary attention
# kernels are architecture-specific. scripts/build_install_sageattention.sh
# later builds and numerically validates a wheel for this machine; until then
# Secure RTV uses PyTorch SDPA.

# Install the audited controller/worker wheel without running a build backend.
backend_build_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$BACKEND" \
  /tools/bin/uv pip install --python /src/.venv/bin/python \
  --no-index --no-deps /app/dist/secure_rtv-0.1.29-py3-none-any.whl

# Package installers never receive write access to the pinned source tree.
(
  cd "$BACKEND"
  test "$(git rev-parse HEAD)" = "$KREA_COMMIT"
  git diff --quiet --exit-code "$KREA_COMMIT" -- .
)

printf '\n==> Writing installation manifest\n'
ROOT="$ROOT" GUI_VENV="$GUI_VENV" BACKEND="$BACKEND" MODELS="$MODELS" \
EXPORT_DIR="$EXPORT_DIR" KREA_COMMIT="$KREA_COMMIT" python3.11 - <<'PY'
import json, os
from pathlib import Path
root = Path(os.environ["ROOT"]).resolve()
data = {
    "app_root": str(root),
    "gui_python": str(Path(os.environ["GUI_VENV"]).resolve() / "bin" / "python"),
    "backend_root": str(Path(os.environ["BACKEND"]).resolve()),
    "backend_python": str(Path(os.environ["BACKEND"]).resolve() / ".venv" / "bin" / "python"),
    "models_dir": str(Path(os.environ["MODELS"]).resolve()),
    "default_export_dir": str(Path(os.environ["EXPORT_DIR"]).resolve()),
    "config_file": str((root / "config" / "krea_secure.yaml").resolve()),
    "krea_commit": os.environ["KREA_COMMIT"],
}
path = root / "install.json"
path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
path.chmod(0o600)
PY
export SRTV_INSTALL_JSON="$ROOT/install.json"

printf '\n==> Checking environments inside private-home sandboxes\n'
build_sandbox_base "$ROOT" "$TOOLS" "$BUILD_CACHE" \
  --bind "$GUI_VENV" /gui \
  /gui/bin/python -m pip check
backend_build_sandbox "$ROOT" "$TOOLS" "$BUILD_CACHE" "$BACKEND" \
  /tools/bin/uv pip check --python /src/.venv/bin/python

printf '\n==> Verifying mandatory runtime sandbox\n'
"$GUI_VENV/bin/python" -I -m secure_rtv.verify

printf '\n==> Exercising authenticated IPC, live prompting and FFmpeg in the sandbox\n'
"$GUI_VENV/bin/python" -I -m secure_rtv.self_test

if [[ $SKIP_MODELS -eq 0 ]]; then
  "$ROOT/scripts/download_models.sh"
else
  printf '\nModel download deferred. Run:\n  %q\n' "$ROOT/scripts/download_models.sh"
fi

printf '\n==> Installation complete\n'
printf 'Test the complete secure UI/IPC/recording path without loading the AI model:\n  %q\n' "$ROOT/scripts/run_mock.sh"
if [[ $SKIP_MODELS -eq 0 ]]; then
  printf 'Start the real model:\n  %q\n' "$ROOT/scripts/run.sh"
fi
