# Changelog

## 0.1.29

Known-good baseline promoted after target-machine testing.

- Native secure real-time Krea 14B generation.
- Blackwell-compatible locally built SageAttention with PyTorch SDPA fallback.
- Transactional preview pacing improvements.
- MP4 recording with generation metadata.
- Continuous mode: automatic hard temporal refresh disabled to prevent looping/restarts.
- Live prompt interpolation retained for gradual changes.
- Added **Switch Scene Now** for definite scene changes without stopping the whole application/recording.
- Added Krea `keep_first_frame` soft identity locking to substantially reduce severe long-run facial/subject drift.
- Fixed image-anchor validation, worker shutdown, protocol synchronization/decoding, FFmpeg sandbox dependencies, Krea 14B config/meta initialization, rotary-frequency materialization, and T5 Safetensors conversion.
- Fixed resolution remains 832 x 480; lower-resolution experiments are not part of this baseline.
