# Contributing

Contributions are welcome subject to the project license and all third-party license terms.

Before opening a pull request:

1. Do not add model checkpoints, local wheels, virtual environments, or build caches.
2. Preserve the mandatory sandbox boundary; do not add an unsandboxed runtime fallback.
3. Keep network access disabled in the inference worker.
4. Run `bash -n scripts/*.sh`, `python -m compileall secure_rtv tests tools`, and `python -m unittest discover -s tests -v`.
5. For GPU-affecting changes, include GPU model, compute capability, PyTorch/CUDA versions, and an end-to-end generation result.
6. For changes to Krea or SageAttention integration, retain pinned revisions and document any new third-party licensing implications.

The known-good 0.1.29 behavior should remain recoverable before experimental performance or stability work is merged.
