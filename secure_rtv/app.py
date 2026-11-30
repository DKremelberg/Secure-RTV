from __future__ import annotations

import argparse
import os
import subprocess
import secrets
import sys
from datetime import datetime
from pathlib import Path
from typing import Any

from PySide6.QtCore import QSettings, QSize, Qt, QTimer, QUrl
from PySide6.QtGui import QCloseEvent, QDesktopServices, QImage, QPixmap
from PySide6.QtWidgets import (
    QApplication,
    QCheckBox,
    QComboBox,
    QFileDialog,
    QFormLayout,
    QFrame,
    QGroupBox,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMainWindow,
    QMessageBox,
    QPlainTextEdit,
    QPushButton,
    QScrollArea,
    QSpinBox,
    QSplitter,
    QStatusBar,
    QTextEdit,
    QVBoxLayout,
    QWidget,
)

from . import __version__
from .controller import WorkerController
from .paths import (
    MAX_INPUT_BYTES,
    ConfigurationError,
    InstallLayout,
    SessionLayout,
    cleanup_stale_sessions,
    export_recording,
    stage_input_file,
)
from .validation import safe_basename
from .verify import VerificationError, run_probe


_ALLOWED_IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".webp", ".bmp"}


class MainWindow(QMainWindow):
    def __init__(self, layout: InstallLayout, *, mock: bool = False) -> None:
        super().__init__()
        self.layout = layout
        self.mock = mock
        self.session = SessionLayout.create()
        self.controller = WorkerController(self)
        self.settings = QSettings("SecureRTV", "SecureRTV")
        self.selected_image: Path | None = None
        self.last_frame: QImage | None = None
        self.worker_ready = False
        self.generating = False
        self.recording = False
        self.closing = False
        self.preserve_session = False

        stored_export = self.settings.value("export_dir", str(layout.default_export_dir))
        self.export_dir = Path(str(stored_export)).expanduser().resolve(strict=False)
        self.export_dir.mkdir(parents=True, exist_ok=True, mode=0o700)

        self.setWindowTitle(f"Secure RTV {__version__}")
        self.setMinimumSize(1050, 720)
        self.resize(1380, 900)
        self._build_ui()
        self._connect_signals()
        self._update_controls()
        QTimer.singleShot(0, self._launch_worker)

    def _build_ui(self) -> None:
        splitter = QSplitter(Qt.Orientation.Horizontal)
        splitter.setChildrenCollapsible(False)
        self.setCentralWidget(splitter)

        controls_scroll = QScrollArea()
        controls_scroll.setWidgetResizable(True)
        controls_scroll.setMinimumWidth(360)
        controls_scroll.setMaximumWidth(500)
        controls = QWidget()
        controls_layout = QVBoxLayout(controls)
        controls_layout.setContentsMargins(14, 14, 14, 14)
        controls_layout.setSpacing(12)

        title = QLabel("Secure Real-Time Video")
        title.setStyleSheet("font-size: 22px; font-weight: 700;")
        subtitle = QLabel(
            "Native Qt interface · offline isolated worker · no HTTP server · no plugins"
        )
        subtitle.setWordWrap(True)
        subtitle.setStyleSheet("color: palette(mid);")
        controls_layout.addWidget(title)
        controls_layout.addWidget(subtitle)

        self.security_label = QLabel("Starting mandatory Bubblewrap sandbox…")
        self.security_label.setWordWrap(True)
        self.security_label.setFrameShape(QFrame.Shape.StyledPanel)
        self.security_label.setStyleSheet(
            "padding: 9px; border-radius: 5px; font-weight: 600;"
        )
        controls_layout.addWidget(self.security_label)

        source_group = QGroupBox("Source")
        source_form = QFormLayout(source_group)
        self.mode_combo = QComboBox()
        self.mode_combo.addItem("Text to video", "text")
        self.mode_combo.addItem("Image to video", "image")
        source_form.addRow("Mode", self.mode_combo)

        image_row = QWidget()
        image_layout = QHBoxLayout(image_row)
        image_layout.setContentsMargins(0, 0, 0, 0)
        self.image_button = QPushButton("Choose image…")
        self.image_clear_button = QPushButton("Clear")
        image_layout.addWidget(self.image_button, 1)
        image_layout.addWidget(self.image_clear_button)
        source_form.addRow("Start image", image_row)
        self.image_label = QLabel("No image selected")
        self.image_label.setWordWrap(True)
        self.image_label.setStyleSheet("color: palette(mid);")
        source_form.addRow("", self.image_label)
        controls_layout.addWidget(source_group)

        prompt_group = QGroupBox("Live prompt")
        prompt_layout = QVBoxLayout(prompt_group)
        self.prompt_edit = QTextEdit()
        self.prompt_edit.setAcceptRichText(False)
        self.prompt_edit.setPlaceholderText(
            "Describe the scene and motion. Edit this while generation is running."
        )
        self.prompt_edit.setMinimumHeight(130)
        prompt_layout.addWidget(self.prompt_edit)
        prompt_help = QLabel(
            "Changes are applied after a short pause and blended over several generation blocks."
        )
        prompt_help.setWordWrap(True)
        prompt_help.setStyleSheet("color: palette(mid);")
        prompt_layout.addWidget(prompt_help)
        self.apply_prompt_button = QPushButton("Apply prompt now")
        prompt_layout.addWidget(self.apply_prompt_button)
        controls_layout.addWidget(prompt_group)

        settings_group = QGroupBox("Generation")
        settings_form = QFormLayout(settings_group)
        fixed_size = QLabel("832 × 480")
        fixed_size.setToolTip("The pinned Krea backend is optimized for this resolution.")
        settings_form.addRow("Resolution", fixed_size)
        fixed_fps = QLabel("24 fps timeline")
        fixed_fps.setToolTip(
            "Frames are encoded on a 24 fps timeline; wall-clock generation speed depends on the GPU."
        )
        settings_form.addRow("Recording rate", fixed_fps)
        self.steps_spin = QSpinBox()
        self.steps_spin.setRange(1, 8)
        self.steps_spin.setValue(4)
        self.steps_spin.setToolTip("Four steps is the upstream real-time performance setting.")
        settings_form.addRow("Denoising steps", self.steps_spin)
        self.kv_spin = QSpinBox()
        self.kv_spin.setRange(1, 8)
        self.kv_spin.setValue(3)
        settings_form.addRow("Context frames", self.kv_spin)
        self.interpolation_spin = QSpinBox()
        self.interpolation_spin.setRange(2, 12)
        self.interpolation_spin.setValue(4)
        settings_form.addRow("Prompt blend blocks", self.interpolation_spin)
        self.duration_spin = QSpinBox()
        self.duration_spin.setRange(5, 1800)
        self.duration_spin.setValue(300)
        self.duration_spin.setSuffix(" s")
        settings_form.addRow("Maximum duration", self.duration_spin)

        seed_row = QWidget()
        seed_layout = QHBoxLayout(seed_row)
        seed_layout.setContentsMargins(0, 0, 0, 0)
        self.seed_spin = QSpinBox()
        self.seed_spin.setRange(0, 2**31 - 1)
        self.seed_spin.setValue(secrets.randbelow(2**24))
        self.seed_button = QPushButton("Randomize")
        seed_layout.addWidget(self.seed_spin, 1)
        seed_layout.addWidget(self.seed_button)
        settings_form.addRow("Seed", seed_row)
        controls_layout.addWidget(settings_group)

        recording_group = QGroupBox("Recording")
        recording_layout = QVBoxLayout(recording_group)
        self.auto_record = QCheckBox("Record automatically when generation starts")
        self.auto_record.setChecked(True)
        recording_layout.addWidget(self.auto_record)
        export_row = QHBoxLayout()
        self.export_label = QLineEdit(str(self.export_dir))
        self.export_label.setReadOnly(True)
        self.export_button = QPushButton("Change…")
        export_row.addWidget(self.export_label, 1)
        export_row.addWidget(self.export_button)
        recording_layout.addLayout(export_row)
        self.open_export_button = QPushButton("Open recordings folder")
        recording_layout.addWidget(self.open_export_button)
        controls_layout.addWidget(recording_group)

        button_row = QHBoxLayout()
        self.start_button = QPushButton("Start")
        self.start_button.setMinimumHeight(42)
        self.stop_button = QPushButton("Stop")
        self.stop_button.setMinimumHeight(42)
        button_row.addWidget(self.start_button, 2)
        button_row.addWidget(self.stop_button, 1)
        controls_layout.addLayout(button_row)
        self.record_button = QPushButton("Start recording")
        self.record_button.setMinimumHeight(36)
        controls_layout.addWidget(self.record_button)
        controls_layout.addStretch(1)
        controls_scroll.setWidget(controls)
        splitter.addWidget(controls_scroll)

        right = QWidget()
        right_layout = QVBoxLayout(right)
        right_layout.setContentsMargins(12, 12, 12, 12)
        right_layout.setSpacing(10)

        preview_header = QHBoxLayout()
        self.status_label = QLabel("Initializing")
        self.status_label.setStyleSheet("font-size: 16px; font-weight: 600;")
        self.metrics_label = QLabel("0.0 generated fps · 0 frames")
        self.metrics_label.setAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
        preview_header.addWidget(self.status_label, 1)
        preview_header.addWidget(self.metrics_label)
        right_layout.addLayout(preview_header)

        self.preview = QLabel("The first generated frame will appear here")
        self.preview.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.preview.setMinimumSize(QSize(640, 370))
        self.preview.setStyleSheet(
            "background: #111; color: #aaa; border: 1px solid #333; border-radius: 7px;"
        )
        right_layout.addWidget(self.preview, 1)

        log_header = QHBoxLayout()
        log_title = QLabel("Worker log")
        log_title.setStyleSheet("font-weight: 600;")
        self.clear_log_button = QPushButton("Clear")
        log_header.addWidget(log_title)
        log_header.addStretch(1)
        log_header.addWidget(self.clear_log_button)
        right_layout.addLayout(log_header)
        self.log_view = QPlainTextEdit()
        self.log_view.setReadOnly(True)
        # Untrusted backend diagnostics are useful, but must not grow the GUI's
        # memory without bound. Older lines are discarded automatically.
        self.log_view.document().setMaximumBlockCount(2_000)
        self.log_view.setMaximumHeight(220)
        right_layout.addWidget(self.log_view)
        splitter.addWidget(right)
        splitter.setStretchFactor(0, 0)
        splitter.setStretchFactor(1, 1)
        splitter.setSizes([410, 970])

        status_bar = QStatusBar()
        backend_name = "Mock test backend" if self.mock else "Krea Realtime 14B"
        status_bar.showMessage(
            f"Backend: {backend_name} · pinned commit {self.layout.krea_commit[:12]}"
        )
        self.setStatusBar(status_bar)

        self.prompt_timer = QTimer(self)
        self.prompt_timer.setSingleShot(True)
        self.prompt_timer.setInterval(650)

    def _connect_signals(self) -> None:
        self.controller.message_received.connect(self._on_worker_message)
        self.controller.log_received.connect(self._append_log)
        self.controller.process_started.connect(
            lambda: self._append_log("Worker process started; waiting for sandbox handshake")
        )
        self.controller.process_stopped.connect(self._on_worker_stopped)
        self.controller.fatal_error.connect(self._fatal)

        self.mode_combo.currentIndexChanged.connect(self._mode_changed)
        self.image_button.clicked.connect(self._choose_image)
        self.image_clear_button.clicked.connect(self._clear_image)
        self.prompt_edit.textChanged.connect(lambda: self.prompt_timer.start())
        self.prompt_timer.timeout.connect(self._apply_prompt)
        self.apply_prompt_button.clicked.connect(self._apply_prompt)
        self.seed_button.clicked.connect(
            lambda: self.seed_spin.setValue(secrets.randbelow(2**24))
        )
        self.export_button.clicked.connect(self._choose_export_dir)
        self.open_export_button.clicked.connect(
            lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(self.export_dir)))
        )
        self.start_button.clicked.connect(self._start_generation)
        self.stop_button.clicked.connect(self._stop_generation)
        self.record_button.clicked.connect(self._toggle_recording)
        self.clear_log_button.clicked.connect(self.log_view.clear)

    def _launch_worker(self) -> None:
        self.status_label.setText("Verifying sandbox boundary…")
        try:
            self._verify_backend_checkout()
            passed, checks = run_probe(self.layout, self.session)
        except (OSError, subprocess.SubprocessError, VerificationError, RuntimeError) as exc:
            self.security_label.setText("Sandbox verification failed; the model was not started.")
            self._fatal(f"Mandatory sandbox verification failed: {exc}")
            return
        if not passed:
            failed = ", ".join(sorted(key for key, value in checks.items() if value is not True))
            self.security_label.setText("Sandbox verification failed; the model was not started.")
            self._fatal(f"Mandatory sandbox checks failed: {failed or 'unknown check'}")
            return
        self.security_label.setText(
            "Sandbox boundary verified: no network or host home; backend, models, config and inputs are read-only."
        )
        self.security_label.setStyleSheet(
            "padding: 9px; border-radius: 5px; font-weight: 600; "
            "background: #173b2a; color: #bdf4d2;"
        )
        self.status_label.setText("Loading model…")
        self.controller.launch(self.layout, self.session, mock=self.mock)

    def _verify_backend_checkout(self) -> None:
        if self.mock:
            return
        command_base = [
            "/usr/bin/git",
            "-c",
            "safe.directory=*",
            "-C",
            str(self.layout.backend_root),
        ]
        head = subprocess.run(
            [*command_base, "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
            timeout=10,
        ).stdout.strip()
        if head != self.layout.krea_commit:
            raise RuntimeError(
                f"pinned backend commit mismatch: expected {self.layout.krea_commit}, found {head}"
            )
        changed = subprocess.run(
            [*command_base, "status", "--porcelain", "--untracked-files=no"],
            check=True,
            capture_output=True,
            text=True,
            timeout=15,
        ).stdout.strip()
        if changed:
            raise RuntimeError("tracked files in the pinned backend checkout have been modified")

        tracked_raw = subprocess.run(
            [*command_base, "ls-files", "-z"],
            check=True,
            capture_output=True,
            timeout=15,
        ).stdout
        tracked = {
            entry.decode("utf-8", errors="surrogateescape")
            for entry in tracked_raw.split(b"\0")
            if entry
        }
        unexpected: list[str] = []
        backend = self.layout.backend_root
        for current, directories, files in os.walk(backend, followlinks=False):
            current_path = Path(current)
            relative_dir = current_path.relative_to(backend)
            if relative_dir == Path("."):
                directories[:] = [name for name in directories if name not in {".git", ".venv"}]
            for directory in list(directories):
                candidate = current_path / directory
                if candidate.is_symlink():
                    relative = candidate.relative_to(backend).as_posix()
                    if relative not in tracked:
                        unexpected.append(relative)
                    directories.remove(directory)
            for filename in files:
                relative = (current_path / filename).relative_to(backend).as_posix()
                if relative not in tracked:
                    unexpected.append(relative)
                    if len(unexpected) >= 20:
                        break
            if len(unexpected) >= 20:
                break
        if unexpected:
            detail = ", ".join(sorted(unexpected))
            raise RuntimeError(
                "untracked files are present in the executable backend source tree: " + detail
            )

    def _mode_changed(self) -> None:
        image_mode = self.mode_combo.currentData() == "image"
        self.image_button.setEnabled(image_mode and not self.generating)
        self.image_clear_button.setEnabled(image_mode and not self.generating)
        if image_mode and self.selected_image is None:
            self.image_label.setText("Choose an image before starting image-to-video.")
        elif not image_mode:
            self.image_label.setText("Image input is disabled in text-to-video mode.")
        elif self.selected_image is not None:
            self.image_label.setText(self.selected_image.name)
        self._update_controls()

    def _choose_image(self) -> None:
        filename, _ = QFileDialog.getOpenFileName(
            self,
            "Choose a start image",
            str(Path.home()),
            "Images (*.png *.jpg *.jpeg *.webp *.bmp)",
        )
        if not filename:
            return
        source = Path(filename).expanduser()
        try:
            destination = stage_input_file(
                source,
                self.session.inputs,
                allowed_suffixes=_ALLOWED_IMAGE_SUFFIXES,
                max_bytes=MAX_INPUT_BYTES,
            )
        except (OSError, ValueError) as exc:
            QMessageBox.critical(self, "Image could not be staged", str(exc))
            return
        old = self.selected_image
        self.selected_image = destination
        if old is not None:
            try:
                old.unlink(missing_ok=True)
            except OSError:
                pass
        self.image_label.setText(source.name)
        self.mode_combo.setCurrentIndex(self.mode_combo.findData("image"))
        self._update_controls()

    def _clear_image(self) -> None:
        if self.selected_image is not None:
            try:
                self.selected_image.unlink(missing_ok=True)
            except OSError:
                pass
        self.selected_image = None
        self.image_label.setText("No image selected")
        self._update_controls()

    def _choose_export_dir(self) -> None:
        selected = QFileDialog.getExistingDirectory(
            self,
            "Choose recordings folder",
            str(self.export_dir),
        )
        if not selected:
            return
        directory = Path(selected).expanduser().resolve(strict=True)
        if not directory.is_dir() or not os.access(directory, os.W_OK | os.X_OK):
            QMessageBox.critical(self, "Invalid folder", "That folder is not writable.")
            return
        self.export_dir = directory
        self.export_label.setText(str(directory))
        self.settings.setValue("export_dir", str(directory))

    def _new_recording_name(self) -> str:
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        return safe_basename(f"secure_rtv_{stamp}_{secrets.token_hex(3)}.mp4")

    def _start_generation(self) -> None:
        if not self.worker_ready or self.generating:
            return
        mode = str(self.mode_combo.currentData())
        if mode == "image" and self.selected_image is None:
            QMessageBox.warning(self, "Image required", "Choose a start image first.")
            return
        prompt = self.prompt_edit.toPlainText().replace("\x00", "").strip()
        if len(prompt) > 4000:
            QMessageBox.warning(self, "Prompt too long", "Prompts are limited to 4,000 characters.")
            return
        message: dict[str, Any] = {
            "type": "start",
            "mode": mode,
            "prompt": prompt,
            "width": 832,
            "height": 480,
            "fps": 24,
            "steps": self.steps_spin.value(),
            "seed": self.seed_spin.value(),
            "duration_seconds": self.duration_spin.value(),
            "kv_cache_frames": self.kv_spin.value(),
            "record": self.auto_record.isChecked(),
            "record_filename": self._new_recording_name(),
        }
        if mode == "image" and self.selected_image is not None:
            message["image_name"] = self.selected_image.name
        try:
            self.controller.send(message)
        except RuntimeError as exc:
            self._fatal(str(exc))
            return
        self.status_label.setText("Starting generation…")
        self.start_button.setEnabled(False)

    def _stop_generation(self) -> None:
        try:
            self.controller.request_stop()
        except RuntimeError as exc:
            self._append_log(str(exc))

    def _apply_prompt(self) -> None:
        if not self.generating:
            return
        prompt = self.prompt_edit.toPlainText().replace("\x00", "").strip()
        if len(prompt) > 4000:
            self.status_label.setText("Prompt not applied: over 4,000 characters")
            return
        try:
            self.controller.send(
                {
                    "type": "prompt",
                    "prompt": prompt,
                    "interpolation_blocks": self.interpolation_spin.value(),
                }
            )
        except RuntimeError as exc:
            self._append_log(str(exc))

    def _toggle_recording(self) -> None:
        if not self.generating:
            return
        try:
            if self.recording:
                self.controller.send({"type": "record_stop"})
            else:
                self.controller.send(
                    {
                        "type": "record_start",
                        "filename": self._new_recording_name(),
                        "width": 832,
                        "height": 480,
                        "fps": 24,
                    }
                )
        except RuntimeError as exc:
            self._fatal(str(exc))

    def _on_worker_message(self, header: dict[str, Any], payload: bytes) -> None:
        kind = header.get("type")
        if kind == "hello":
            if not header.get("sandboxed"):
                self._fatal("The inference worker did not enter the required sandbox.")
                return
            self.security_label.setText(
                "Sandbox verified and worker handshake accepted: no network or host home; only disposable session folders are writable."
            )
            self.security_label.setStyleSheet(
                "padding: 9px; border-radius: 5px; font-weight: 600; "
                "background: #173b2a; color: #bdf4d2;"
            )
            self._append_log(
                f"Protocol {header.get('protocol')} handshake accepted; worker version {header.get('version')}"
            )
        elif kind == "status":
            state = str(header.get("state", ""))
            message = str(header.get("message", state))
            self.status_label.setText(message)
            if state == "ready":
                self.worker_ready = True
                self.generating = False
            elif state == "generating":
                self.worker_ready = True
                self.generating = True
            elif state == "loading":
                self.worker_ready = False
                self.generating = False
            self._update_controls()
        elif kind == "frame":
            width = header.get("width")
            height = header.get("height")
            stride = header.get("stride")
            expected_width, expected_height = 832, 480
            expected_stride = expected_width * 3
            expected_bytes = expected_stride * expected_height
            if (
                header.get("format") != "rgb24"
                or isinstance(width, bool)
                or isinstance(height, bool)
                or isinstance(stride, bool)
                or width != expected_width
                or height != expected_height
                or stride != expected_stride
                or len(payload) != expected_bytes
            ):
                self.controller.abort(
                    "Worker violated the fixed RGB24 preview-frame contract"
                )
                return
            image = QImage(
                payload,
                expected_width,
                expected_height,
                expected_stride,
                QImage.Format.Format_RGB888,
            )
            if image.isNull():
                self.controller.abort("Worker supplied an unusable raw preview frame")
                return
            # Detach immediately from the temporary IPC byte buffer.
            self.last_frame = image.copy()
            self._refresh_preview()
        elif kind == "metrics":
            fps = float(header.get("generated_fps", 0.0))
            frames = int(header.get("frames", 0))
            self.metrics_label.setText(f"{fps:.2f} generated fps · {frames:,} frames")
        elif kind == "prompt_applied":
            self.status_label.setText("Prompt transition queued")
        elif kind == "recording_started":
            self.recording = True
            self.record_button.setText("Stop recording")
            self._append_log(f"Recording staged as {header.get('path')}")
            self._update_controls()
        elif kind == "recording_stopped":
            self.recording = False
            self.record_button.setText("Start recording")
            name = header.get("path")
            if isinstance(name, str):
                try:
                    exported = export_recording(self.session.outputs, name, self.export_dir)
                    try:
                        (self.session.outputs / name).unlink(missing_ok=True)
                    except OSError:
                        pass
                    self._append_log(f"Recording securely exported to {exported}")
                    self.statusBar().showMessage(f"Saved {exported}", 12_000)
                except (OSError, RuntimeError) as exc:
                    self.preserve_session = True
                    recovery = self.session.outputs / name
                    self._fatal(
                        "Recording finished but could not be exported: "
                        f"{exc}\n\nThe staged recording was preserved at:\n{recovery}"
                    )
            self._update_controls()
        elif kind == "error":
            self._append_log(str(header.get("message", "Worker error")))
        elif kind == "fatal":
            trace = str(header.get("traceback", ""))
            if trace:
                self._append_log(trace)
            self._fatal(str(header.get("message", "Inference worker failed")))

    def _refresh_preview(self) -> None:
        if self.last_frame is None:
            return
        pixmap = QPixmap.fromImage(self.last_frame)
        size = self.preview.size()
        if size.width() > 10 and size.height() > 10:
            pixmap = pixmap.scaled(
                size,
                Qt.AspectRatioMode.KeepAspectRatio,
                Qt.TransformationMode.SmoothTransformation,
            )
        self.preview.setPixmap(pixmap)

    def resizeEvent(self, event) -> None:  # noqa: ANN001, N802
        super().resizeEvent(event)
        self._refresh_preview()

    def _append_log(self, line: str) -> None:
        if line:
            text = line.rstrip()
            if len(text) > 16_000:
                text = text[:16_000] + " …[truncated]"
            self.log_view.appendPlainText(text)

    def _on_worker_stopped(self, exit_code: int, status: str) -> None:
        self.worker_ready = False
        self.generating = False
        self.recording = False
        self._update_controls()
        self._append_log(f"Worker exited with code {exit_code} ({status})")
        if not self.closing and exit_code != 0:
            self.security_label.setText("Worker stopped; no inference process is running.")
            self.status_label.setText("Worker stopped")

    def _fatal(self, message: str) -> None:
        self._append_log(f"FATAL: {message}")
        self.status_label.setText("Error")
        if not self.closing:
            display = message if len(message) <= 8_000 else message[:8_000] + " …[truncated]"
            QMessageBox.critical(self, "Secure RTV", display)

    def _update_controls(self) -> None:
        image_mode = self.mode_combo.currentData() == "image"
        can_start = self.worker_ready and not self.generating
        if image_mode and self.selected_image is None:
            can_start = False
        self.start_button.setEnabled(can_start)
        self.stop_button.setEnabled(self.generating)
        self.record_button.setEnabled(self.generating)
        self.record_button.setText("Stop recording" if self.recording else "Start recording")
        self.mode_combo.setEnabled(not self.generating)
        self.image_button.setEnabled(image_mode and not self.generating)
        self.image_clear_button.setEnabled(
            image_mode and not self.generating and self.selected_image is not None
        )
        for widget in (
            self.steps_spin,
            self.kv_spin,
            self.duration_spin,
            self.seed_spin,
            self.seed_button,
            self.auto_record,
        ):
            widget.setEnabled(not self.generating)
        self.apply_prompt_button.setEnabled(self.generating)

    def closeEvent(self, event: QCloseEvent) -> None:  # noqa: N802
        self.closing = True
        self.status_label.setText("Stopping isolated worker…")
        self.controller.shutdown_blocking()
        if not self.preserve_session:
            self.session.cleanup()
        else:
            self._append_log(f"Preserved recovery session: {self.session.root}")
        event.accept()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Secure RTV native desktop application")
    parser.add_argument(
        "--mock",
        action="store_true",
        help="use the synthetic backend to test UI, IPC, sandboxing and recording",
    )
    args = parser.parse_args(argv)

    cleanup_stale_sessions()
    application = QApplication(sys.argv[:1])
    application.setApplicationName("Secure RTV")
    application.setOrganizationName("SecureRTV")
    application.setStyle("Fusion")
    try:
        layout = InstallLayout.load()
    except ConfigurationError as exc:
        QMessageBox.critical(None, "Secure RTV is not installed", str(exc))
        return 2
    window = MainWindow(layout, mock=args.mock)
    window.show()
    return application.exec()


if __name__ == "__main__":
    raise SystemExit(main())
