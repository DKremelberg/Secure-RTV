# Third-Party Notices

Secure RTV is original controller/sandbox/desktop-integration code around separately licensed third-party inference software, models, and libraries. This file is informational; the authoritative license files distributed by each upstream project control.

## Krea Realtime 14B inference code

- Repository: https://github.com/krea-ai/realtime-video
- Secure RTV pinned commit: `acf4b7b4e1a3049a0e04782e751d12203334038d`
- Repository license: Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (CC BY-NC-SA 4.0)
- The Secure RTV installer downloads the repository rather than bundling it into this source archive.
- Secure RTV applies a narrowly defined set of compatibility/runtime patches after verifying the pinned checkout.

The Krea repository's license imposes noncommercial and ShareAlike conditions. Review the upstream `LICENSE.md` before redistributing an installed or patched Krea checkout.

## Krea Realtime model checkpoint

- Model: https://huggingface.co/krea/krea-realtime-video
- Secure RTV downloads the pinned Krea realtime 14B checkpoint.
- The Hugging Face model card currently identifies the model license as Apache-2.0.

## Wan 2.1 support files

- Model/support repository: https://huggingface.co/Wan-AI/Wan2.1-T2V-1.3B
- Secure RTV uses the VAE, text encoder/support files, tokenizer/config data, and an architecture configuration required by the Krea 14B inference path.
- The Wan 2.1 model card identifies these model files as Apache-2.0.

Secure RTV converts the verified T5 `.pth` file into Safetensors locally; the original upstream file is retained and remains under its upstream license.

## SageAttention

- Repository: https://github.com/thu-ml/SageAttention
- Pinned source commit used by the local build script: `d1a57a546c3d395b1ffcbeecc66d81db76f3b4b5`
- License: Apache License 2.0
- Secure RTV does not distribute the author's workstation-built wheel. The installer compiles a wheel on the target machine, verifies it numerically against PyTorch SDPA, and enables it only after the test succeeds.

## PyTorch and CUDA ecosystem

Secure RTV installs PyTorch CUDA wheels and uses the NVIDIA CUDA Toolkit on the target machine. PyTorch, CUDA, NVIDIA drivers, FFmpeg, Qt/PySide6, NumPy, Hugging Face libraries, and their transitive dependencies retain their respective upstream licenses and terms.

## Secure RTV's own license

Original Secure RTV code is licensed separately under the MIT License with Commons Clause License Condition v1.0. See `LICENSE`.
