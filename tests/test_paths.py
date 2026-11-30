from __future__ import annotations

import json
import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from secure_rtv.paths import (
    MAX_RECORDING_BYTES,
    ConfigurationError,
    InstallLayout,
    _safe_rmtree,
    export_recording,
    stage_input_file,
)


class PathTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.inputs = self.root / "inputs"
        self.outputs = self.root / "outputs"
        self.export = self.root / "export"
        for path in (self.inputs, self.outputs, self.export):
            path.mkdir(mode=0o700)

    def tearDown(self) -> None:
        self.temp.cleanup()


    def _make_install_manifest(self) -> Path:
        app_root = self.root / "app"
        backend_root = app_root / "vendor" / "krea-realtime-video"
        models = app_root / "models"
        export = self.root / "recordings"
        config = app_root / "config" / "krea_secure.yaml"
        for path in (models, export, config.parent):
            path.mkdir(parents=True, exist_ok=True)
        config.write_text("checkpoint_path: test\n", encoding="utf-8")
        for venv in (app_root / ".venv-gui", backend_root / ".venv"):
            (venv / "bin").mkdir(parents=True, exist_ok=True)
            (venv / "pyvenv.cfg").write_text(
                "home = /usr/bin\ninclude-system-site-packages = false\n",
                encoding="utf-8",
            )
            interpreter = venv / "bin" / "python-real"
            shutil.copy2("/bin/true", interpreter)
            interpreter.chmod(0o755)
            (venv / "bin" / "python").symlink_to("python-real")
        manifest = app_root / "install.json"
        manifest.write_text(
            json.dumps(
                {
                    "app_root": str(app_root),
                    "gui_python": str(app_root / ".venv-gui" / "bin" / "python"),
                    "backend_root": str(backend_root),
                    "backend_python": str(backend_root / ".venv" / "bin" / "python"),
                    "models_dir": str(models),
                    "default_export_dir": str(export),
                    "config_file": str(config),
                    "krea_commit": "a" * 40,
                }
            ),
            encoding="utf-8",
        )
        return manifest

    def test_install_layout_accepts_confined_venv_launcher_symlinks(self) -> None:
        manifest = self._make_install_manifest()
        layout = InstallLayout.load(manifest)
        self.assertTrue(layout.gui_python.is_symlink())
        self.assertTrue(layout.backend_python.is_symlink())

    def test_install_layout_rejects_unexpected_interpreter_path(self) -> None:
        manifest = self._make_install_manifest()
        data = json.loads(manifest.read_text(encoding="utf-8"))
        data["gui_python"] = "/bin/true"
        manifest.write_text(json.dumps(data), encoding="utf-8")
        with self.assertRaises(ConfigurationError):
            InstallLayout.load(manifest)

    def test_stage_input_copies_regular_file(self) -> None:
        source = self.root / "picture.png"
        source.write_bytes(b"PNG-test")
        staged = stage_input_file(source, self.inputs, allowed_suffixes={".png"})
        self.assertEqual(staged.read_bytes(), b"PNG-test")
        self.assertEqual(staged.parent, self.inputs)
        self.assertNotEqual(staged.name, source.name)

    def test_stage_input_rejects_suffix(self) -> None:
        source = self.root / "picture.txt"
        source.write_bytes(b"x")
        with self.assertRaises(ValueError):
            stage_input_file(source, self.inputs, allowed_suffixes={".png"})

    def test_stage_input_rejects_symlink(self) -> None:
        source = self.root / "real.png"
        source.write_bytes(b"x")
        link = self.root / "link.png"
        link.symlink_to(source)
        with self.assertRaises(OSError):
            stage_input_file(link, self.inputs, allowed_suffixes={".png"})

    def test_stage_input_rejects_size(self) -> None:
        source = self.root / "large.png"
        source.write_bytes(b"xx")
        with self.assertRaises(ValueError):
            stage_input_file(source, self.inputs, allowed_suffixes={".png"}, max_bytes=1)

    def test_export_recording(self) -> None:
        source = self.outputs / "clip.mp4"
        source.write_bytes(b"valid recording bytes")
        exported = export_recording(self.outputs, source.name, self.export)
        self.assertEqual(exported.read_bytes(), source.read_bytes())
        self.assertTrue(source.exists())

    def test_export_never_overwrites(self) -> None:
        (self.outputs / "clip.mp4").write_bytes(b"new")
        (self.export / "clip.mp4").write_bytes(b"old")
        with self.assertRaises(FileExistsError):
            export_recording(self.outputs, "clip.mp4", self.export)
        self.assertEqual((self.export / "clip.mp4").read_bytes(), b"old")

    def test_export_rejects_source_symlink(self) -> None:
        real = self.outputs / "real.mp4"
        real.write_bytes(b"x")
        (self.outputs / "clip.mp4").symlink_to(real)
        with self.assertRaises(OSError):
            export_recording(self.outputs, "clip.mp4", self.export)

    def test_export_rejects_path_traversal(self) -> None:
        with self.assertRaises(ValueError):
            export_recording(self.outputs, "../clip.mp4", self.export)


    def test_safe_rmtree_does_not_follow_substituted_symlink(self) -> None:
        runtime = self.root / "runtime"
        runtime.mkdir()
        target = self.root / "valuable"
        target.mkdir()
        marker = target / "keep.txt"
        marker.write_text("keep", encoding="utf-8")
        link = runtime / "session-link"
        link.symlink_to(target, target_is_directory=True)
        _safe_rmtree(link, runtime)
        self.assertTrue(marker.exists())
        self.assertTrue(link.is_symlink())

    def test_safe_rmtree_removes_real_direct_child(self) -> None:
        runtime = self.root / "runtime"
        runtime.mkdir()
        session = runtime / "session-real"
        session.mkdir()
        (session / "temporary").write_text("x", encoding="utf-8")
        _safe_rmtree(session, runtime)
        self.assertFalse(session.exists())

    def test_export_checks_available_space(self) -> None:
        (self.outputs / "clip.mp4").write_bytes(b"123456")
        with mock.patch("secure_rtv.paths.shutil.disk_usage") as usage:
            usage.return_value = os.statvfs_result((0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            # statvfs_result does not expose the named free field portably; use
            # a tiny object with the required attribute instead.
            usage.return_value = type("Disk", (), {"free": 0})()
            with self.assertRaises(RuntimeError):
                export_recording(self.outputs, "clip.mp4", self.export)


if __name__ == "__main__":
    unittest.main()
