# Testing and validation

## Tests inherited from the 0.1.1 security base and extended through 0.1.29

The release source is compiled and the full 34-test unit suite exercises:

- incremental framed IPC and hard length limits;
- prompt, integer, basename, and fixed-frame validation;
- Bubblewrap command construction and absence of host-home/network mounts;
- regular input staging, size limits, symlink rejection, and FIFO rejection;
- secure recording export, no overwrite, path confinement, free-space checks, 8 GiB limit, symlink rejection, and FIFO rejection;
- synthetic text and image generation with live prompt changes;
- worker frame-contract validation;
- installation-layout validation for normal virtual-environment interpreter symlinks and path substitution;
- cleanup confinement that refuses substituted session symlinks;
- FFmpeg output-path validation and continuous bounded stderr draining.

The full release file set is SHA-256 verified before testing. The verifier prefers `/usr/bin/python3`, so an active Conda environment does not affect it. On a bare pre-install Debian Python, the four NumPy/FFmpeg integration tests are reported as skipped; the installer reruns the process-level mock and recording path after installing the exact GUI environment. The local application wheel is built reproducibly and inspected for path traversal. Shell scripts are syntax-checked.

A direct process-level mock worker/FFmpeg integration test was also run in the build environment. Bubblewrap, PySide6 display execution, CUDA, Krea model loading, and Blackwell performance could not be executed there because that environment has no target GPU, Qt runtime, or Bubblewrap package.

## Target-machine gates

The installer fails unless Bubblewrap can create the required user and network namespaces. It then runs:

```bash
python -I -m secure_rtv.verify
python -I -m secure_rtv.self_test
```

The self-test is a stronger integration gate than the unit suite. It launches the installed mock worker through the real Bubblewrap plan, validates the one-launch token, streams raw frames, changes the prompt, records through the system FFmpeg, exports using the trusted path, and requires a clean shutdown.

Run these manually after installation:

```bash
./scripts/verify_sandbox.sh
./scripts/self_test.sh
./scripts/run_mock.sh
./scripts/check_gpu.sh
```

Only after all four pass should the real model be started.

## First real-model validation

Use compilation disabled:

```bash
SRTV_COMPILE=false ./scripts/run.sh
```

Test in this order:

1. text-to-video for 10–20 seconds without recording;
2. live prompt change;
3. automatic recording and secure export;
4. image-to-video with a non-sensitive test image;
5. stop/restart generation without restarting the application;
6. compile-enabled launch.

Watch the worker log for attention-backend, CUDA architecture, out-of-memory, or compilation errors. A successful mock test proves the product shell and security boundary; it does not prove the pinned Krea backend is compatible with a particular driver/PyTorch/GPU combination.

## Reporting a failure

Include:

- Debian release and whether it is native Debian or WSL;
- NVIDIA driver and `nvidia-smi` output;
- output of `scripts/check_gpu.sh`;
- output of `scripts/verify_sandbox.sh --json`;
- output of `scripts/self_test.sh`;
- relevant bounded worker log lines.

Do not include Hugging Face tokens, sensitive prompts, private images, SSH keys, or unrelated personal paths.


## 0.1.29 release validation additions

The public 0.1.29 release adds deterministic wheel rebuilding, release-manifest verification, shell/Python syntax checks, the full unit-test suite, mandatory sandbox verification after installation, target-GPU detection, and a local SageAttention build that must pass a CUDA numerical comparison against PyTorch SDPA before it is enabled. Hardware-specific performance and real-model generation must still be validated on each target machine.
