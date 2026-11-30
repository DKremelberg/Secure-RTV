from __future__ import annotations

import shutil
import tempfile
import unittest
from pathlib import Path

try:
    import numpy as np
except ModuleNotFoundError:  # Pre-install release verification may use bare Debian Python.
    np = None  # type: ignore[assignment]

if np is not None:
    from secure_rtv.backend_mock import MockBackend
    from secure_rtv.recorder import FFmpegRecorder
else:
    MockBackend = None  # type: ignore[assignment,misc]
    FFmpegRecorder = None  # type: ignore[assignment,misc]


@unittest.skipIf(np is None, "NumPy is installed by Secure RTV during target setup")
class MockBackendTests(unittest.TestCase):
    def test_text_and_live_prompt(self) -> None:
        assert np is not None and MockBackend is not None
        frames: list[np.ndarray] = []
        backend = MockBackend(lambda frame: frames.append(frame.copy()))
        backend.load()
        backend.start(
            {"mode": "text", "prompt": "first", "seed": 1, "fps": 24, "duration_seconds": 5},
            Path("."),
        )
        backend.generate_one()
        first = frames[-1]
        backend.update_prompt("second", 4)
        backend.generate_one()
        second = frames[-1]
        self.assertEqual(first.shape, (480, 832, 3))
        self.assertEqual(first.dtype, np.uint8)
        self.assertFalse(np.array_equal(first, second))
        backend.stop()
        self.assertTrue(backend.finished)

    def test_image_mode_streams(self) -> None:
        assert MockBackend is not None
        frames = []
        backend = MockBackend(frames.append)
        backend.start(
            {"mode": "image", "prompt": "", "seed": 2, "fps": 24, "duration_seconds": 5},
            Path("."),
        )
        backend.generate_one()
        self.assertEqual(len(frames), 1)


@unittest.skipUnless(
    np is not None and shutil.which("ffmpeg"),
    "NumPy and FFmpeg are required for recorder integration tests",
)
class RecorderTests(unittest.TestCase):
    def test_rejects_relative_output_path(self) -> None:
        assert FFmpegRecorder is not None
        recorder = FFmpegRecorder(Path("relative.mp4"), 64, 48, 24)
        with self.assertRaisesRegex(Exception, "absolute"):
            recorder.start()

    def test_records_mp4(self) -> None:
        assert np is not None and FFmpegRecorder is not None
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "clip.mp4"
            recorder = FFmpegRecorder(path, 64, 48, 24)
            recorder.start()
            for value in range(5):
                frame = np.full((48, 64, 3), value * 30, dtype=np.uint8)
                recorder.write(frame)
            result = recorder.stop()
            self.assertEqual(result, path)
            self.assertGreater(path.stat().st_size, 100)
            self.assertEqual(recorder.frames_written, 5)


if __name__ == "__main__":
    unittest.main()
