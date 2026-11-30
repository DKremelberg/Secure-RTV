from __future__ import annotations

import hashlib
import time
from pathlib import Path
from typing import Callable

import numpy as np


class MockBackend:
    """Deterministic synthetic stream used to test the complete product shell."""

    def __init__(self, frame_callback: Callable[[np.ndarray], None]) -> None:
        self.frame_callback = frame_callback
        self._active = False
        self._frame = 0
        self._maximum_frames = 0
        self._prompt = ""
        self._seed = 0
        self._mode = "text"
        self._start_time = 0.0

    def load(self) -> None:
        return

    def start(self, options: dict[str, object], input_root: Path) -> None:
        del input_root
        self._prompt = str(options.get("prompt", ""))
        self._seed = int(options.get("seed", 0))
        self._mode = str(options.get("mode", "text"))
        fps = int(options.get("fps", 24))
        duration = int(options.get("duration_seconds", 300))
        self._maximum_frames = max(1, fps * duration)
        self._frame = 0
        self._start_time = time.monotonic()
        self._active = True

    def update_prompt(self, prompt: str, interpolation_blocks: int) -> None:
        del interpolation_blocks
        self._prompt = prompt

    def stop(self) -> None:
        self._active = False

    @property
    def finished(self) -> bool:
        return not self._active or self._frame >= self._maximum_frames

    def generate_one(self) -> None:
        if not self._active:
            raise RuntimeError("no active mock generation session")
        height, width = 480, 832
        y, x = np.indices((height, width), dtype=np.uint16)
        digest = hashlib.blake2s(
            f"{self._prompt}|{self._seed}|{self._mode}".encode("utf-8"),
            digest_size=6,
        ).digest()
        t = self._frame
        wave = ((x + t * 7) ^ (y * 2 + t * 3)) & 0xFF
        frame = np.empty((height, width, 3), dtype=np.uint8)
        frame[..., 0] = (wave + digest[0]) & 0xFF
        frame[..., 1] = ((x // 3 + y // 2 + t * 5 + digest[1]) & 0xFF).astype(np.uint8)
        frame[..., 2] = ((255 - wave + digest[2] + (40 if self._mode == "image" else 0)) & 0xFF).astype(np.uint8)
        # Moving high-contrast marker makes temporal and prompt changes obvious.
        cx = int((t * 13 + digest[3] * 3) % width)
        cy = int((height / 2) + 120 * np.sin((t + digest[4]) / 18.0))
        x0, x1 = max(0, cx - 22), min(width, cx + 22)
        y0, y1 = max(0, cy - 22), min(height, cy + 22)
        frame[y0:y1, x0:x1] = np.array([255, 255, 255], dtype=np.uint8)
        self.frame_callback(frame)
        self._frame += 1
        # A steady 24 fps mock stream keeps UI/recording tests realistic.
        deadline = self._start_time + self._frame / 24.0
        delay = deadline - time.monotonic()
        if delay > 0:
            time.sleep(min(delay, 0.05))
        if self._frame >= self._maximum_frames:
            self._active = False
