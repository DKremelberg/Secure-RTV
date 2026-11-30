# Secure RTV 0.1.29

Secure RTV 0.1.29 is the first GitHub-ready research/engineering release of the current known-good baseline for local Krea Realtime 14B generation.

This public research preview packages the tested development baseline. The public Linux and Windows/WSL2 installation paths still need clean-machine, real-model validation. The Windows package targets Debian 12 (Bookworm) x64 under WSL2.

## Highlights

- Native PySide6 controller; no browser server.
- Mandatory offline Bubblewrap inference sandbox.
- Local text-to-video and image-to-video at the tested 832 x 480 resolution.
- Live generated-FPS display and paced preview.
- MP4 recording with generation metadata.
- **Apply Prompt Now** for gradual prompt steering.
- **Switch Scene Now** for definite scene changes without closing the application or recording.
- Continuous generation with automatic hard temporal refresh disabled.
- Krea `keep_first_frame` soft identity locking to substantially reduce severe autoregressive facial/identity drift.
- Automatic target-GPU SageAttention source build and numerical validation, with PyTorch SDPA fallback.
- Windows 11 support through WSL2 + WSLg so the Linux sandbox boundary is retained.

## Tested baseline

The development baseline was validated on an NVIDIA RTX PRO 6000 Blackwell 96 GB at 832 x 480, with three context frames and three or four denoising steps. Hardware beyond that system requires target-machine validation. Krea recommends 40 GB or more VRAM for the 14B model.

## Important limitations

- Fixed 832 x 480 resolution in this release.
- NVIDIA CUDA only.
- Residual autoregressive/geometric drift can still occur.
- Gradual prompt interpolation is not intended to replace an entire established scene; use **Switch Scene Now** for major transitions.
- Windows support is WSL2/WSLg, not a native unsandboxed Windows worker.
- This release does not bundle model weights or a machine-specific SageAttention wheel.

## License

Original Secure RTV code is licensed under the MIT License with Commons Clause License Condition v1.0. Third-party inference code, models, and libraries retain their respective upstream licenses. See `LICENSE` and `THIRD_PARTY_NOTICES.md`.
