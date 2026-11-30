#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
KREA="$ROOT/vendor/krea-realtime-video"
BACKEND_PY="$KREA/.venv/bin/python"
COMMIT="d1a57a546c3d395b1ffcbeecc66d81db76f3b4b5"
REPO="https://github.com/thu-ml/SageAttention.git"
CUDA_HOME="${CUDA_HOME:-/usr/local/cuda-12.8}"
BUILD_JOBS="${SRTV_SAGE_BUILD_JOBS:-4}"
WORK="$ROOT/.build-cache/sageattention-${COMMIT:0:12}"
SRC="$WORK/source"
WHEEL_DIR="$WORK/wheel"
TEST_SITE="$WORK/test-site"
VERIFIED="$ROOT/.sageattention-verified"

fail() { printf 'SageAttention build failed: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

[[ -x "$BACKEND_PY" ]] || fail "backend Python is missing; run the base installer first"
command -v git >/dev/null 2>&1 || fail "git is required"
[[ -x "$CUDA_HOME/bin/nvcc" ]] || {
  warn "CUDA Toolkit 12.8 compiler not found at $CUDA_HOME/bin/nvcc"
  warn "Secure RTV will remain usable with PyTorch SDPA attention."
  rm -f "$VERIFIED"
  exit 0
}

mapfile -t INFO < <("$BACKEND_PY" -B -I - <<'PY'
import torch
if not torch.cuda.is_available():
    raise SystemExit("NO_CUDA")
device = int(__import__("os").environ.get("SRTV_CUDA_DEVICE", "0"))
name = torch.cuda.get_device_name(device)
major, minor = torch.cuda.get_device_capability(device)
mem = torch.cuda.get_device_properties(device).total_memory / 1024**3
print(name)
print(f"{major}.{minor}")
print(f"{mem:.1f}")
print(torch.__version__)
print(torch.version.cuda)
PY
) || fail "could not query the selected CUDA GPU"

GPU_NAME="${INFO[0]}"
ARCH="${INFO[1]}"
VRAM="${INFO[2]}"
TORCH_VERSION="${INFO[3]}"
TORCH_CUDA="${INFO[4]}"
printf 'GPU: %s\nCompute capability: %s\nVRAM: %s GiB\nPyTorch: %s (CUDA %s)\n' \
  "$GPU_NAME" "$ARCH" "$VRAM" "$TORCH_VERSION" "$TORCH_CUDA"

case "$ARCH" in
  8.0|8.6|8.9|9.0|10.0|12.0|12.1) ;;
  *)
    warn "SageAttention 2.2.x does not build this GPU architecture ($ARCH)."
    warn "Secure RTV will use PyTorch SDPA instead."
    rm -f "$VERIFIED"
    exit 0
    ;;
esac

if [[ "$ARCH" == 12.* ]]; then
  "$CUDA_HOME/bin/nvcc" --version | grep -q 'release 12\.8' || \
    fail "Blackwell requires CUDA Toolkit 12.8 for this pinned SageAttention build"
fi

rm -rf "$WORK"
mkdir -p "$SRC" "$WHEEL_DIR" "$TEST_SITE"
printf '\n==> Fetching pinned SageAttention source\n'
git -C "$SRC" init -q
git -C "$SRC" remote add origin "$REPO"
git -C "$SRC" fetch --depth=1 origin "$COMMIT"
git -C "$SRC" checkout --detach -q FETCH_HEAD
[[ "$(git -C "$SRC" rev-parse HEAD)" == "$COMMIT" ]] || fail "SageAttention commit mismatch"

printf '\n==> Ensuring local wheel-build dependencies\n'
"$BACKEND_PY" -m pip install --disable-pip-version-check -U \
  'setuptools==80.9.0' wheel packaging ninja

printf '\n==> Building SageAttention locally for compute capability %s\n' "$ARCH"
(
  cd "$SRC"
  CUDA_HOME="$CUDA_HOME" \
  PATH="$CUDA_HOME/bin:/usr/bin:/bin:$PATH" \
  TORCH_CUDA_ARCH_LIST="$ARCH" \
  MAX_JOBS="$BUILD_JOBS" \
  EXT_PARALLEL="${SRTV_SAGE_EXT_PARALLEL:-2}" \
  NVCC_APPEND_FLAGS="--threads ${SRTV_SAGE_NVCC_THREADS:-4}" \
  "$BACKEND_PY" -m pip wheel . --no-build-isolation --no-deps --wheel-dir "$WHEEL_DIR"
)

mapfile -t wheels < <(find "$WHEEL_DIR" -maxdepth 1 -type f -name 'sageattention-*.whl' -print)
(( ${#wheels[@]} == 1 )) || fail "expected exactly one built SageAttention wheel"
WHEEL="${wheels[0]}"
WHEEL_SHA="$(sha256sum "$WHEEL" | awk '{print $1}')"

printf '\n==> Testing the locally built wheel before installation\n'
PIP_NO_INDEX=1 "$BACKEND_PY" -m pip install --no-deps --target "$TEST_SITE" "$WHEEL"
PYTHONPATH="$TEST_SITE" "$BACKEND_PY" -B - <<'PY'
import torch
import torch.nn.functional as F
from sageattention import sageattn

device = int(__import__("os").environ.get("SRTV_CUDA_DEVICE", "0"))
torch.cuda.set_device(device)
torch.manual_seed(29129)
q = torch.randn((1, 8, 256, 128), device="cuda", dtype=torch.bfloat16)
k = torch.randn_like(q)
v = torch.randn_like(q)
with torch.inference_mode():
    got = sageattn(q, k, v, tensor_layout="HND", is_causal=False)
    ref = F.scaled_dot_product_attention(q, k, v, is_causal=False)
torch.cuda.synchronize()
if got.shape != ref.shape or not torch.isfinite(got).all():
    raise SystemExit("SageAttention returned invalid output")
cos = F.cosine_similarity(got.float().flatten(), ref.float().flatten(), dim=0).item()
rel = ((got.float()-ref.float()).norm()/ref.float().norm().clamp_min(1e-12)).item()
print(f"Sage/SDPA test: cosine={cos:.6f}, relative_l2={rel:.6f}")
if cos < 0.97 or rel > 0.25:
    raise SystemExit("SageAttention numerical comparison failed")
PY

printf '\n==> Installing verified SageAttention wheel\n'
PIP_NO_INDEX=1 "$BACKEND_PY" -m pip install --no-deps --force-reinstall "$WHEEL"

cat > "$VERIFIED" <<META
repository=$REPO
commit=$COMMIT
compute_capability=$ARCH
gpu=$GPU_NAME
wheel=$(basename "$WHEEL")
wheel_sha256=$WHEEL_SHA
torch=$TORCH_VERSION
torch_cuda=$TORCH_CUDA
cuda_toolkit=$CUDA_HOME
META
chmod 600 "$VERIFIED"
printf '\nSageAttention build and GPU validation PASSED.\n'
printf 'Wheel: %s\nSHA-256: %s\n' "$WHEEL" "$WHEEL_SHA"
