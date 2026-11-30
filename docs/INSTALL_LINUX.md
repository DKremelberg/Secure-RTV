# Linux Installation

## Target

The tested baseline is Debian 12 x86_64 with an NVIDIA CUDA-capable GPU. Krea recommends 40 GB+ VRAM for the 14B realtime model.

## Install

```bash
git clone https://github.com/DKremelberg/Secure-RTV.git
cd Secure-RTV
./scripts/install.sh
```

The installer may ask for your sudo password to install Debian packages and the CUDA Toolkit compiler. Do not run the installer itself with `sudo`.

## What gets built locally

SageAttention is not distributed as the author's workstation wheel. The installer detects the selected NVIDIA GPU, checks the compute capability, clones the pinned SageAttention revision, builds a wheel using CUDA Toolkit 12.8, runs a CUDA numerical comparison against PyTorch SDPA, and enables Sage only if the test passes.

If SageAttention cannot be built or validated, Secure RTV falls back to PyTorch SDPA.

## Launch

```bash
./scripts/run.sh
```

## Known-good settings

- 832 x 480
- 3 context frames
- 3 or 4 denoising steps
- automatic temporal refresh off
- soft identity lock on

## Troubleshooting

Run:

```bash
./scripts/verify_sandbox.sh
./scripts/self_test.sh
./scripts/check_gpu.sh
```

The complete installer log is under `.build-cache/`.
