from __future__ import annotations

import asyncio
import logging
import os
import random
import sys
from pathlib import Path
from typing import Callable

import numpy as np
from PIL import Image, ImageOps

log = logging.getLogger(__name__)


class KreaBackend:
    """Adapter around Krea Realtime 14B's in-process GenerationSession.

    The upstream FastAPI application is imported only as a Python module. No
    ASGI server is started, no socket is opened, and its HTTP routes are never
    reachable. The complete process is additionally placed in an offline
    filesystem namespace by the desktop controller.
    """

    def __init__(
        self,
        backend_root: Path,
        model_folder: Path,
        config_path: Path,
        frame_callback: Callable[[np.ndarray], None],
    ) -> None:
        self.backend_root = backend_root
        self.model_folder = model_folder
        self.config_path = config_path
        self.frame_callback = frame_callback
        self._module = None
        self._models = None
        self._config = None
        self._session = None
        self._finished = True

    def load(self) -> None:
        os.environ["MODEL_FOLDER"] = str(self.model_folder)
        os.environ.setdefault("DO_COMPILE", "false")
        os.environ.setdefault("HF_HUB_OFFLINE", "1")
        os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
        os.chdir(self.backend_root)
        sys.path.insert(0, str(self.backend_root))

        import release_server as upstream  # type: ignore[import-not-found]

        self._module = upstream
        self._config = upstream.load_merge_config(str(self.config_path))
        self._models = upstream.load_all(self._config)

    def start(self, options: dict[str, object], input_root: Path) -> None:
        if self._module is None or self._models is None or self._config is None:
            raise RuntimeError("backend has not been loaded")

        # Dispose a completed or interrupted session before allocating the next
        # autoregressive state. This avoids retaining stale CUDA tensors between
        # consecutive generations in the same desktop process.
        self.stop()
        self._session = None

        width = int(options.get("width", 832))
        height = int(options.get("height", 480))
        if (width, height) != (832, 480):
            raise ValueError("the first release supports only 832x480")
        prompt = str(options.get("prompt", "")).strip()
        mode = str(options.get("mode", "text"))
        if mode == "image" and not prompt:
            prompt = "natural coherent motion, preserve the subject, appearance, and composition"

        duration_seconds = int(options.get("duration_seconds", 300))
        fps = int(options.get("fps", 24))
        frames_per_block = 12
        num_blocks = max(8, (duration_seconds * fps + frames_per_block - 1) // frames_per_block)
        seed = int(options.get("seed", random.SystemRandom().randrange(0, 2**24)))
        steps = int(options.get("steps", 4))
        kv_frames = int(options.get("kv_cache_frames", 3))

        params = self._module.GenerateParams(
            prompt=prompt,
            width=width,
            height=height,
            seed=seed,
            strength=1.0,
            kv_cache_num_frames=kv_frames,
            num_blocks=num_blocks,
            num_denoising_steps=steps,
            timestep_shift=5.0,
            block_on_frame=False,
            input_video=None,
            start_frame=None,
        )
        if mode == "image":
            image_name = options.get("image_name")
            if not isinstance(image_name, str) or Path(image_name).name != image_name:
                raise ValueError("image mode requires a confined image file")
            image_path = (input_root / image_name).resolve(strict=True)
            image_path.relative_to(input_root.resolve(strict=True))
            Image.MAX_IMAGE_PIXELS = 50_000_000
            with Image.open(image_path) as source_image:
                image = ImageOps.fit(
                    source_image.convert("RGB"),
                    (width, height),
                    method=Image.Resampling.LANCZOS,
                )
            # Pydantic validates the wire type, so mutate after construction just
            # as the upstream server does after loading an uploaded file.
            params.start_frame = image

        def on_frames(tensor, frame_ids, event) -> None:  # noqa: ANN001
            del frame_ids
            event.synchronize()
            cpu = tensor.detach().float().cpu()
            cpu = cpu.add(1.0).mul(0.5).clamp(0.0, 1.0)
            frames = (
                cpu[0]
                .permute(0, 2, 3, 1)
                .mul(255.0)
                .round()
                .to(dtype=self._module.torch.uint8)
                .numpy()
            )
            for frame in frames:
                self.frame_callback(np.ascontiguousarray(frame))

        self._session = self._module.GenerationSession(
            params=params,
            config=self._config,
            frame_callback=on_frames,
            models=self._models,
        )
        self._finished = False

    def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:
        if self._session is None or self._models is None:
            return
        self._session.params.prompt = prompt
        if self._session.current_prompt_embeds is None:
            return
        self._session.interpolate_prompt_embeds(
            self._models,
            prompt,
            max(2, interpolation_blocks),
        )

    def stop(self) -> None:
        if self._session is not None:
            self._session.dispose()
        self._finished = True

    @property
    def finished(self) -> bool:
        if self._session is None:
            return True
        return self._finished or self._session.block_idx >= self._session.num_blocks

    def generate_one(self) -> None:
        if self._session is None or self._models is None:
            raise RuntimeError("no active generation session")
        try:
            self._session.generate_block(self._models)
        except asyncio.CancelledError:
            self._finished = True
        if self._session.block_idx >= self._session.num_blocks:
            self._finished = True
