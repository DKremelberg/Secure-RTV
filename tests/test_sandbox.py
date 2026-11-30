from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from secure_rtv.paths import InstallLayout, SessionLayout
from secure_rtv.sandbox import SandboxError, build_probe_plan, build_worker_plan


class SandboxPlanTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        backend = root / "backend"
        gui = root / "gui"
        models = root / "models"
        config = root / "config"
        session_root = root / "session"
        for path in (backend, gui / "bin", models, config, session_root):
            path.mkdir(parents=True, exist_ok=True)
        for name in ("inputs", "outputs", "cache"):
            (session_root / name).mkdir()
        (gui / "bin" / "python").write_text("", encoding="utf-8")
        os.chmod(gui / "bin" / "python", 0o700)
        (backend / "python").write_text("", encoding="utf-8")
        os.chmod(backend / "python", 0o700)
        for name in ("krea_secure.yaml", "sandbox-passwd", "sandbox-group"):
            (config / name).write_text("x\n", encoding="utf-8")
        self.layout = InstallLayout(
            app_root=root,
            gui_python=gui / "bin" / "python",
            backend_root=backend,
            backend_python=backend / "python",
            models_dir=models,
            default_export_dir=root,
            config_file=config / "krea_secure.yaml",
            krea_commit="a" * 40,
        )
        self.session = SessionLayout(
            session_root,
            session_root / "inputs",
            session_root / "outputs",
            session_root / "cache",
        )

    def tearDown(self) -> None:
        self.temp.cleanup()

    @mock.patch("secure_rtv.sandbox.shutil.which", return_value="/usr/bin/bwrap")
    def test_worker_plan_is_offline_and_confined(self, _which: mock.Mock) -> None:
        plan = build_worker_plan(
            self.layout,
            self.session,
            mock=True,
            handshake_token="a" * 64,
        )
        command = plan.command
        self.assertIn("--unshare-net", command)
        self.assertIn("--cap-drop", command)
        self.assertIn("--clearenv", command)
        self.assertNotIn(str(Path.home()), command)
        self.assertNotIn("/mnt/c", command)
        self.assertIn(str(self.session.outputs.resolve()), command)
        output_index = command.index(str(self.session.outputs.resolve()))
        self.assertEqual(command[output_index - 1], "--bind")
        model_index = command.index(str(self.layout.models_dir.resolve()))
        self.assertEqual(command[model_index - 1], "--ro-bind")

    @mock.patch("secure_rtv.sandbox.shutil.which", return_value="/usr/bin/bwrap")
    def test_probe_plan_uses_private_network(self, _which: mock.Mock) -> None:
        command = build_probe_plan(self.layout, self.session).command
        self.assertIn("--unshare-net", command)
        self.assertIn("SRTV_HOST_HOME", command)

    @mock.patch("secure_rtv.sandbox.shutil.which", return_value="/usr/bin/bwrap")
    def test_rejects_bad_handshake_token(self, _which: mock.Mock) -> None:
        with self.assertRaises(SandboxError):
            build_worker_plan(self.layout, self.session, mock=True, handshake_token="short")


if __name__ == "__main__":
    unittest.main()
