#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
CUDA_VERSION="12.8"
CUDA_PACKAGE="cuda-toolkit-12-8"

fail() { printf 'CUDA toolkit setup failed: %s\n' "$*" >&2; exit 1; }

NVCC="$(command -v nvcc 2>/dev/null || true)"
if [[ -z "$NVCC" && -x /usr/local/cuda-12.8/bin/nvcc ]]; then
  NVCC=/usr/local/cuda-12.8/bin/nvcc
fi
if [[ -n "$NVCC" ]] && "$NVCC" --version | grep -q 'release 12\.8'; then
  printf 'CUDA Toolkit 12.8 already available: %s\n' "$NVCC"
  exit 0
fi

[[ $EUID -ne 0 ]] || fail "run this script as your normal user; it invokes sudo only when needed"
if ! command -v curl >/dev/null 2>&1; then
  sudo apt-get update
  sudo apt-get install -y curl
fi
command -v dpkg >/dev/null 2>&1 || fail "dpkg is required"

. /etc/os-release
repo=""
if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
  case "${ID:-}:${VERSION_ID:-}" in
    ubuntu:*) repo="wsl-ubuntu" ;;
    # For Debian WSL, use NVIDIA's Debian 12 repository and install only the
    # toolkit-only meta package below; never install cuda-drivers in WSL.
    debian:12*) repo="debian12" ;;
    *) fail "automatic CUDA Toolkit installation under WSL supports Ubuntu and Debian 12" ;;
  esac
else
  case "${ID:-}:${VERSION_ID:-}" in
    debian:12*) repo="debian12" ;;
    ubuntu:22.04*) repo="ubuntu2204" ;;
    ubuntu:24.04*) repo="ubuntu2404" ;;
    *) fail "automatic CUDA Toolkit installation supports Debian 12, Ubuntu 22.04/24.04, and Ubuntu on WSL2" ;;
  esac
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
url="https://developer.download.nvidia.com/compute/cuda/repos/${repo}/x86_64/cuda-keyring_1.1-1_all.deb"
printf '\n==> Installing NVIDIA CUDA Toolkit %s from the official NVIDIA repository\n' "$CUDA_VERSION"
curl -fL --retry 3 --proto '=https' --tlsv1.2 "$url" -o "$tmp/cuda-keyring.deb"
sudo dpkg -i "$tmp/cuda-keyring.deb"
sudo apt-get update
# Do not install cuda-drivers, especially under WSL2. The Windows host driver
# supplies CUDA to WSL. This package is toolkit/compiler only.
sudo apt-get install -y "$CUDA_PACKAGE"

if [[ -x /usr/local/cuda-12.8/bin/nvcc ]]; then
  printf 'CUDA Toolkit 12.8 installed at /usr/local/cuda-12.8\n'
else
  fail "installation completed but /usr/local/cuda-12.8/bin/nvcc was not found"
fi
