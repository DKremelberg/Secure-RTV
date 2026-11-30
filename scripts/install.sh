#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
LOG_DIR="$ROOT/.build-cache"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$LOG_DIR/install-0.1.29-$STAMP.log"
mkdir -p "$LOG_DIR"

exec > >(tee -a "$LOG") 2>&1

fail() { printf '\nSecure RTV 0.1.29 installation FAILED: %s\nLog: %s\n' "$*" "$LOG" >&2; exit 1; }

[[ $EUID -ne 0 ]] || fail "run as your normal user, not root"
[[ "$(uname -m)" == "x86_64" ]] || fail "this release currently supports x86_64 Linux/WSL2"

cat <<'BANNER'
Secure RTV 0.1.29 installer
============================
This installer downloads about 46 GB of model/support data, creates isolated
Python environments, patches the pinned Krea backend to the tested Secure RTV
state, builds SageAttention locally for the selected NVIDIA GPU when supported,
and runs sandbox/mock/GPU verification.
BANNER

printf '\n==> Phase 1/6: base application, pinned Krea checkout, and models\n'
"$ROOT/scripts/install_debian.sh"

printf '\n==> Phase 2/6: applying the frozen compatibility/security repair chain\n'
PATCHES=(
  repair_secure_rtv_backend_0.1.1.sh
  repair_ffmpeg_recording_0.1.2.sh
  repair_ffmpeg_blas_mount_0.1.3.sh
  repair_worker_shutdown_0.1.4.sh
  repair_protocol_sync_0.1.5.sh
  repair_protocol_decoder_0.1.6.sh
  repair_krea_14b_config_0.1.7.sh
  repair_krea_meta_init_0.1.8.sh
  repair_approved_backend_patch_0.1.9.sh
  repair_integrity_check_test_0.1.10.sh
  repair_backend_pycache_0.1.11.sh
  convert_t5_pth_to_safetensors_0.1.12.sh
  repair_krea_meta_freqs_0.1.13.sh
  repair_blackwell_attention_fallback_0.1.14.sh
)
for patch in "${PATCHES[@]}"; do
  printf '\n---- %s ----\n' "$patch"
  "$ROOT/scripts/$patch"
done

printf '\n==> Phase 3/6: preparing CUDA compiler for locally built SageAttention\n'
if ! "$ROOT/scripts/ensure_cuda_toolkit.sh"; then
  printf '\nWARNING: CUDA Toolkit setup did not complete. Continuing with PyTorch SDPA.\n'
fi

printf '\n==> Phase 4/6: building SageAttention for this machine\n'
if ! "$ROOT/scripts/build_install_sageattention.sh"; then
  printf '\nWARNING: SageAttention build/validation failed. Secure RTV will use PyTorch SDPA.\n'
  rm -f "$ROOT/.sageattention-verified"
fi

printf '\n==> Phase 5/6: applying the tested UI/streaming/metadata 0.1.29 chain\n'
PATCHES=(
  repair_live_preview_pacing_0.1.17.sh
  install_transactional_live_preview_0.1.19.sh
  install_transactional_auto_refresh_metadata_0.1.21.sh
  install_transactional_refresh_anchor_fix_0.1.22.sh
  install_transactional_locked_identity_anchor_0.1.23.sh
  install_transactional_prompt_refresh_guard_0.1.24.sh
  install_transactional_continuous_live_prompt_0.1.26.sh
  install_transactional_switch_scene_0.1.28.sh
  install_transactional_soft_identity_lock_0.1.29.sh
)
for patch in "${PATCHES[@]}"; do
  printf '\n---- %s ----\n' "$patch"
  "$ROOT/scripts/$patch"
done

printf '\n==> Phase 6/6: final verification\n'
"$ROOT/scripts/verify_sandbox.sh"
"$ROOT/scripts/self_test.sh"
"$ROOT/scripts/check_gpu.sh"

ATTENTION="sdpa"
[[ -f "$ROOT/.sageattention-verified" ]] && ATTENTION="sage"
cat <<EOF2

Secure RTV 0.1.29 installation PASSED.

Selected attention backend for normal launch: $ATTENTION
Installation log:
  $LOG

Launch:
  cd "$ROOT"
  ./scripts/run.sh

Known-good settings:
  Resolution: 832x480
  Context frames: 3
  Denoising steps: 3 or 4
  Automatic temporal refresh: Off
  Soft identity lock: On
EOF2
