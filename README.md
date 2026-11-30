# Secure RTV 0.1.29

Secure RTV is a native desktop controller for **local real-time text-to-video and image-to-video generation** using Krea Realtime 14B. It was built around a mandatory offline Bubblewrap inference sandbox rather than exposing the model through a browser server.

Version **0.1.29** is the current known-good baseline. It adds continuous generation, live prompt steering for modest changes, **Switch Scene Now** for definite scene changes, MP4 recording with metadata, paced preview, and Krea's `keep_first_frame` soft identity lock to reduce long-run drift.

## Highlights

- Native PySide6 desktop interface; no browser UI or HTTP server.
- Text-to-video and start-image-to-video.
- **Apply Prompt Now** for gradual prompt interpolation.
- **Switch Scene Now** for a definite new text-to-video scene while keeping the same preview and recording session.
- Soft identity stabilization via Krea's first-frame context retention.
- Live generated-FPS and frame-count display.
- MP4 recording with generation metadata.
- Mandatory Bubblewrap worker sandbox with the inference worker offline and the host home/Windows mounts hidden.
- Automatic local SageAttention wheel build for supported NVIDIA architectures; verified builds are selected automatically.
- Safe PyTorch SDPA fallback if SageAttention cannot be built or validated.
- Linux installation and a Windows 11 **WSL2 + WSLg** installation path.

## Important hardware reality

The installer is designed to adapt to NVIDIA GPUs rather than requiring the project author’s locally built wheel. However, **the 14B model itself is not practical on every NVIDIA card**. Krea recommends an NVIDIA GPU with **40 GB or more VRAM**. Lower-memory cards may fail to load the model even when CUDA and SageAttention install correctly.

SageAttention 2.2.x can be built by this installer for supported Ampere-and-newer compute capabilities. If the selected GPU is not supported by the pinned SageAttention build, Secure RTV uses PyTorch scaled-dot-product attention instead.

The tested development system used an RTX PRO 6000 Blackwell 96 GB. Other supported NVIDIA hardware should be treated as target-machine validation until tested by users.

## Known-good generation settings

- Resolution: **832 x 480**
- Context frames: **3**
- Denoising steps: **3 or 4**
- Automatic temporal refresh: **Off**
- Soft identity lock (`keep_first_frame`): **On**
- Attention: SageAttention when locally built and verified; otherwise PyTorch SDPA
- Compilation: Off by default for predictable startup; `SRTV_COMPILE=true` is available for performance experiments

Resolution is intentionally fixed at 832 x 480 in 0.1.29. Attempts to change only the outer application dimensions are unsafe because the pinned Krea causal pipeline contains resolution-dependent internal sequence lengths and caches.

## Linux quick install

Supported public install target: Debian 12 x86_64 or a compatible Debian-family environment with a supported NVIDIA driver.

Clone the repository and run:

```bash
git clone https://github.com/DKremelberg/Secure-RTV.git
cd Secure-RTV
./scripts/install.sh
```

The installer will:

1. verify the release files;
2. install Debian prerequisites;
3. create isolated GUI and backend Python environments;
4. clone the exact pinned Krea inference commit;
5. download the pinned model/support files;
6. convert the verified T5 `.pth` weights to Safetensors using PyTorch's restricted `weights_only=True` loader;
7. apply the frozen Secure RTV repair/update chain that reproduces the 0.1.29 tested state;
8. install CUDA Toolkit 12.8 when needed on supported Debian/Ubuntu environments;
9. build SageAttention locally for the selected GPU and compare it numerically with PyTorch SDPA before enabling it;
10. run sandbox, mock-generation, FFmpeg, and GPU checks.

Expect a large download (roughly 46 GB of model/support files) and allow substantially more free space for models, conversion, build caches, and recordings.

### Launch

```bash
cd Secure-RTV
./scripts/run.sh
```

`run.sh` defaults to the known-good settings at the environment level:

- `SRTV_KEEP_FIRST_FRAME=true`
- `SRTV_COMPILE=false`
- SageAttention if a verified local build marker exists, otherwise SDPA

You can override those explicitly, for example:

```bash
SRTV_ATTENTION_BACKEND=sage \
SRTV_KEEP_FIRST_FRAME=true \
SRTV_COMPILE=false \
./scripts/run.sh
```

## Windows 11

Use a Debian 12 (Bookworm) x64 WSL2 distribution named `Debian`. The Windows installer preserves any existing `~/Secure-RTV-0.1.29` directory and stops if it already exists.

Secure RTV's security model depends on Linux namespaces and Bubblewrap. The Windows release therefore uses **WSL2 + WSLg** rather than silently weakening the sandbox in a native Windows port.

After extracting the Windows package, open PowerShell and run:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\windows\Install-SecureRTV-WSL2.ps1
```

The script installs/uses Debian under WSL2, copies the project into the Linux filesystem, and runs the same Linux installer. If Windows requires a restart or asks you to initialize the Debian distro, complete that step and rerun the PowerShell installer.

Launch afterward with:

```powershell
.\windows\Run-SecureRTV-WSL2.ps1
```

See [windows/README_WINDOWS.md](windows/README_WINDOWS.md) for details.

## SageAttention: no prebuilt author-specific wheel

This repository deliberately does **not** ship the wheel built on the project author's workstation. `scripts/build_install_sageattention.sh`:

- detects the selected GPU and compute capability;
- clones the exact pinned SageAttention source revision;
- uses the local CUDA 12.8 toolkit/compiler;
- builds a wheel specifically for that architecture;
- loads the wheel from a temporary location;
- runs a CUDA numerical comparison against PyTorch SDPA;
- installs the wheel only after validation;
- records the wheel hash and build metadata locally.

If this process cannot complete, Secure RTV remains usable with PyTorch SDPA instead of forcing an incompatible binary.

## Security model

```text
Native PySide6 GUI (trusted side)
        |
        | authenticated, length-framed stdin/stdout IPC
        v
Bubblewrap inference worker (untrusted side)
        |- no network namespace access
        |- private home, /tmp, /run and /dev/shm
        |- host home hidden
        |- Windows mounts hidden when present
        |- backend and models read-only
        |- one staged input directory read-only
        |- disposable cache/recording staging writable
        `- selected NVIDIA device nodes only
```

The permanent recording directory is not exposed to the model process. See [SECURITY.md](SECURITY.md) and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

This is a hardened research/engineering prototype, not an independently audited security product.

## Prompt changes

**Apply Prompt Now** blends a new prompt through Krea's existing scene context. It is most useful for moderate changes such as expression, motion, camera behavior, or visual details.

**Switch Scene Now** creates a fresh text-to-video generation session using the current prompt while keeping the Secure RTV application and MP4 recording active. Use it for major transitions such as moving from an indoor scene to swimming outdoors.

## Drift and subject stability

Autoregressive video generation can accumulate visual error because newly generated frames become context for later frames. Secure RTV 0.1.29 uses Krea's `keep_first_frame` mechanism to retain a stable first-frame reference while continuing to use recent motion context. This substantially reduces severe facial/identity drift without periodic session restarts.

It does not guarantee perfect identity preservation or eliminate all geometric/background drift.

## Frozen patch chain

The initial public base package is followed by a visible, versioned patch chain under `scripts/`. `scripts/install.sh` applies only the successful patches that produced the tested 0.1.29 state; failed experimental versions are intentionally excluded. Keeping the patch chain visible makes the exact development path reproducible rather than hiding machine-local changes.

## Diagnostics

```bash
./scripts/verify_sandbox.sh
./scripts/self_test.sh
./scripts/check_gpu.sh
```

A complete installation log is written under `.build-cache/`.

## License

Original Secure RTV code is distributed under the **MIT License with the Commons Clause License Condition v1.0**, matching the author's prior software licensing approach. You may inspect, copy, modify, and redistribute the code subject to the included license, but the Commons Clause removes the right to sell the software or a product/service whose value derives substantially from it.

This combination is **source-available and noncommercial**, not OSI-approved “open source” and not “free software” in the FSF licensing sense because commercial sale is restricted.

Third-party components retain their own licenses. In particular, the pinned Krea inference-code repository is licensed CC BY-NC-SA 4.0, while the Krea checkpoint and Wan model/support repository identify Apache-2.0 licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## No models or locally built GPU wheels in Git

Do not commit downloaded models, virtual environments, local CUDA/Sage wheels, or build caches. `.gitignore` excludes these generated assets. The release source is intended to reproduce them on the target machine.

## Current limitations

- One model/backend: Krea Realtime 14B.
- Fixed 832 x 480 generation.
- NVIDIA CUDA only.
- High VRAM requirement; 40 GB+ recommended by Krea.
- No audio.
- No arbitrary live video-to-video capture input.
- Gradual prompt interpolation cannot reliably replace an entire existing scene; use **Switch Scene Now** for that.
- Some residual autoregressive drift remains possible.
- Windows support is through WSL2/WSLg, not a native unsandboxed Windows worker.
- Hardware beyond the development system requires target-machine validation.

## Attribution

Secure RTV integrates and adapts the public Krea Realtime 14B inference implementation rather than claiming authorship of the underlying generative model. Please retain all third-party notices and comply with their licenses when redistributing this project.
