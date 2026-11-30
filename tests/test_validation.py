from __future__ import annotations

import unittest

from secure_rtv.validation import ValidationError, bounded_int, prompt_text, safe_basename
from secure_rtv.worker import validate_start


class ValidationTests(unittest.TestCase):
    def test_bounded_integer(self) -> None:
        self.assertEqual(bounded_int(4, "steps", 1, 8), 4)
        for bad in (True, 1.5, "4", 0, 9):
            with self.subTest(bad=bad), self.assertRaises(ValidationError):
                bounded_int(bad, "steps", 1, 8)

    def test_prompt(self) -> None:
        self.assertEqual(prompt_text("  hello  "), "hello")
        with self.assertRaises(ValidationError):
            prompt_text("x\x00y")
        with self.assertRaises(ValidationError):
            prompt_text("x" * 4001)

    def test_safe_basename(self) -> None:
        self.assertEqual(safe_basename("video-1.mp4"), "video-1.mp4")
        for bad in ("../video.mp4", "/tmp/x", ".hidden", "a/b", "x y"):
            with self.subTest(bad=bad), self.assertRaises(ValidationError):
                safe_basename(bad)

    def test_safe_basename_fallback(self) -> None:
        self.assertEqual(safe_basename("../bad", "safe.mp4"), "safe.mp4")

    def test_validate_text_start(self) -> None:
        options = validate_start(
            {
                "mode": "text",
                "prompt": "scene",
                "width": 832,
                "height": 480,
                "fps": 24,
                "steps": 4,
                "seed": 1,
                "duration_seconds": 5,
                "kv_cache_frames": 3,
            }
        )
        self.assertEqual(options["mode"], "text")

    def test_validate_image_requires_confined_name(self) -> None:
        with self.assertRaises(ValidationError):
            validate_start({"mode": "image", "image_name": "../x.png"})
        result = validate_start({"mode": "image", "image_name": "input-a.png"})
        self.assertEqual(result["image_name"], "input-a.png")

    def test_validate_fixed_frame_contract(self) -> None:
        with self.assertRaises(ValidationError):
            validate_start({"width": 640, "height": 480})
        with self.assertRaises(ValidationError):
            validate_start({"fps": 30})


if __name__ == "__main__":
    unittest.main()
