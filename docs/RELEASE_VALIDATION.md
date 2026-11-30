# Release Validation

Before publishing or tagging a release:

```bash
./scripts/verify_release.sh
```

On a target NVIDIA machine after installation:

```bash
./scripts/verify_sandbox.sh
./scripts/self_test.sh
./scripts/check_gpu.sh
```

Then perform a real-model smoke test at 832 x 480 with:

- context frames 3;
- denoising steps 3, then 4;
- automatic temporal refresh off;
- soft identity lock on;
- a text-to-video run;
- an image-to-video run;
- one gradual Apply Prompt Now change;
- one Switch Scene Now change;
- MP4 recording/export.

A release should not be described as validated on a GPU architecture until this end-to-end test has actually been completed on that architecture.
