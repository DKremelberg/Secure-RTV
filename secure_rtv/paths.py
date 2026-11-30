from __future__ import annotations

import json
import os
import secrets
import shutil
import stat
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

MAX_INPUT_BYTES = 50 * 1024 * 1024
MAX_RECORDING_BYTES = 8 * 1024 * 1024 * 1024
_COPY_CHUNK = 1024 * 1024


class ConfigurationError(RuntimeError):
    """Raised when the installed layout is missing or unsafe."""


@dataclass(frozen=True)
class InstallLayout:
    app_root: Path
    gui_python: Path
    backend_root: Path
    backend_python: Path
    models_dir: Path
    default_export_dir: Path
    config_file: Path
    krea_commit: str

    @classmethod
    def load(cls, manifest: Path | None = None) -> "InstallLayout":
        if manifest is None:
            env = os.environ.get("SRTV_INSTALL_JSON")
            candidates: list[Path] = []
            if env:
                candidates.append(Path(env))
            candidates.append(Path.cwd() / "install.json")
            package = Path(__file__).resolve()
            candidates.extend(parent / "install.json" for parent in package.parents[:8])
            manifest = next((item for item in candidates if item.is_file()), None)
        if manifest is None:
            raise ConfigurationError(
                "install.json was not found. Run scripts/install_debian.sh from the release directory."
            )
        manifest = _regular_file(Path(manifest), "installation manifest")
        try:
            data = json.loads(manifest.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ConfigurationError(f"could not read {manifest}: {exc}") from exc
        if not isinstance(data, dict):
            raise ConfigurationError("installation manifest must contain a JSON object")

        def directory(name: str) -> Path:
            value = data.get(name)
            if not isinstance(value, str):
                raise ConfigurationError(f"installation manifest is missing {name}")
            raw = Path(value).expanduser()
            try:
                info = raw.lstat()
            except OSError as exc:
                raise ConfigurationError(f"{name} is missing: {raw}") from exc
            if raw.is_symlink() or not stat.S_ISDIR(info.st_mode):
                raise ConfigurationError(f"{name} is not a real directory: {raw}")
            return raw.resolve(strict=True)

        def file_path(name: str) -> Path:
            value = data.get(name)
            if not isinstance(value, str):
                raise ConfigurationError(f"installation manifest is missing {name}")
            return _regular_file(Path(value).expanduser(), name)

        def venv_python(name: str, venv_root: Path) -> Path:
            value = data.get(name)
            if not isinstance(value, str):
                raise ConfigurationError(f"installation manifest is missing {name}")
            raw = Path(value).expanduser()
            expected = venv_root / "bin" / "python"
            if Path(os.path.abspath(raw)) != expected:
                raise ConfigurationError(f"{name} is not the expected virtual-environment interpreter")
            try:
                venv_info = venv_root.lstat()
                config_info = (venv_root / "pyvenv.cfg").lstat()
                target = raw.resolve(strict=True)
                target_info = target.stat()
            except OSError as exc:
                raise ConfigurationError(f"{name} virtual environment is incomplete") from exc
            if (
                venv_root.is_symlink()
                or not stat.S_ISDIR(venv_info.st_mode)
                or (venv_root / "pyvenv.cfg").is_symlink()
                or not stat.S_ISREG(config_info.st_mode)
                or not stat.S_ISREG(target_info.st_mode)
                or not os.access(target, os.X_OK)
            ):
                raise ConfigurationError(f"{name} virtual environment is unsafe")
            # A copied interpreter confined inside the real venv is safe and
            # useful for tests and relocatable environments. Debian-created
            # venv launchers normally resolve to /usr/bin/python3.11; require
            # that exact interpreter only when the launcher leaves the venv.
            try:
                target.relative_to(venv_root.resolve(strict=True))
                target_is_confined = True
            except ValueError:
                target_is_confined = False
            if not target_is_confined:
                try:
                    system_target = Path("/usr/bin/python3.11").resolve(strict=True)
                except OSError as exc:
                    raise ConfigurationError("Debian Python 3.11 is missing") from exc
                if target != system_target:
                    raise ConfigurationError(f"{name} resolves outside its venv and Debian Python")
            return raw

        commit = data.get("krea_commit")
        if not isinstance(commit, str) or len(commit) != 40 or any(
            character not in "0123456789abcdef" for character in commit
        ):
            raise ConfigurationError("installation manifest contains an invalid backend commit")
        export_raw = Path(str(data.get("default_export_dir", ""))).expanduser()
        export_raw.mkdir(parents=True, exist_ok=True, mode=0o700)
        try:
            export_info = export_raw.lstat()
        except OSError as exc:
            raise ConfigurationError("default_export_dir is missing") from exc
        if export_raw.is_symlink() or not stat.S_ISDIR(export_info.st_mode):
            raise ConfigurationError("default_export_dir is not a real directory")
        export = export_raw.resolve(strict=True)
        app_root = directory("app_root")
        backend_root = directory("backend_root")
        models_dir = directory("models_dir")
        gui_venv = app_root / ".venv-gui"
        backend_venv = backend_root / ".venv"
        return cls(
            app_root=app_root,
            gui_python=venv_python("gui_python", gui_venv),
            backend_root=backend_root,
            backend_python=venv_python("backend_python", backend_venv),
            models_dir=models_dir,
            default_export_dir=export,
            config_file=file_path("config_file"),
            krea_commit=commit,
        )


@dataclass(frozen=True)
class SessionLayout:
    root: Path
    inputs: Path
    outputs: Path
    cache: Path

    @classmethod
    def create(cls) -> "SessionLayout":
        base = _runtime_base()
        root = Path(tempfile.mkdtemp(prefix="session-", dir=base))
        os.chmod(root, 0o700)
        paths = []
        for name in ("inputs", "outputs", "cache"):
            path = root / name
            path.mkdir(mode=0o700)
            paths.append(path)
        return cls(root, *paths)

    def cleanup(self) -> None:
        _safe_rmtree(self.root, _runtime_base())


def cleanup_stale_sessions(*, maximum_age_seconds: int = 24 * 60 * 60) -> None:
    base = _runtime_base()
    now = time.time()
    for candidate in base.glob("session-*"):
        try:
            info = candidate.lstat()
            if stat.S_ISDIR(info.st_mode) and not candidate.is_symlink():
                if now - info.st_mtime > maximum_age_seconds:
                    _safe_rmtree(candidate, base)
        except OSError:
            continue


def stage_input_file(
    source: Path,
    destination_dir: Path,
    *,
    allowed_suffixes: Iterable[str],
    max_bytes: int = MAX_INPUT_BYTES,
) -> Path:
    source = Path(source).expanduser()
    suffixes = {value.lower() for value in allowed_suffixes}
    suffix = source.suffix.lower()
    if suffix not in suffixes:
        raise ValueError(f"unsupported input type: {suffix or '(none)'}")
    destination_dir = _real_directory(destination_dir, "input staging directory")
    source_fd = os.open(
        source,
        os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | getattr(os, "O_NONBLOCK", 0),
    )
    destination_fd = -1
    destination_name = f"input-{secrets.token_hex(16)}{suffix}"
    destination_path = destination_dir / destination_name
    try:
        info = os.fstat(source_fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("selected input must be a regular file")
        if info.st_size <= 0 or info.st_size > max_bytes:
            raise ValueError(f"selected input must be between 1 byte and {max_bytes:,} bytes")
        directory_fd = os.open(destination_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        try:
            destination_fd = os.open(
                destination_name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW,
                0o600,
                dir_fd=directory_fd,
            )
        finally:
            os.close(directory_fd)
        _copy_bounded(source_fd, destination_fd, max_bytes)
        os.fsync(destination_fd)
    except BaseException:
        try:
            destination_path.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    finally:
        os.close(source_fd)
        if destination_fd >= 0:
            os.close(destination_fd)
    return destination_path


def export_recording(source_dir: Path, source_name: str, destination_dir: Path) -> Path:
    from .validation import safe_basename

    name = safe_basename(source_name)
    if not name.lower().endswith(".mp4"):
        raise ValueError("recording must have an .mp4 suffix")
    source_dir = _real_directory(source_dir, "recording staging directory")
    destination_dir = _real_directory(destination_dir, "recording destination")
    source_directory_fd = os.open(source_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    destination_directory_fd = os.open(
        destination_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC
    )
    source_fd = destination_fd = -1
    destination_path = destination_dir / name
    created = False
    try:
        source_fd = os.open(
            name,
            os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | getattr(os, "O_NONBLOCK", 0),
            dir_fd=source_directory_fd,
        )
        info = os.fstat(source_fd)
        if not stat.S_ISREG(info.st_mode):
            raise RuntimeError("staged recording is not a regular file")
        if info.st_size <= 0 or info.st_size > MAX_RECORDING_BYTES:
            raise RuntimeError("staged recording has an invalid size")
        free = shutil.disk_usage(destination_dir).free
        required = info.st_size + max(64 * 1024 * 1024, info.st_size // 20)
        if free < required:
            raise RuntimeError("recording destination does not have enough free space")
        destination_fd = os.open(
            name,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC | os.O_NOFOLLOW,
            0o600,
            dir_fd=destination_directory_fd,
        )
        created = True
        copied = _copy_bounded(source_fd, destination_fd, MAX_RECORDING_BYTES)
        if copied != info.st_size:
            raise RuntimeError("recording changed while it was being exported")
        os.fsync(destination_fd)
        os.fsync(destination_directory_fd)
    except BaseException:
        if created:
            try:
                os.unlink(name, dir_fd=destination_directory_fd)
            except OSError:
                pass
        raise
    finally:
        for descriptor in (source_fd, destination_fd, source_directory_fd, destination_directory_fd):
            if descriptor >= 0:
                os.close(descriptor)
    return destination_path


def _copy_bounded(source_fd: int, destination_fd: int, maximum: int) -> int:
    total = 0
    while True:
        chunk = os.read(source_fd, min(_COPY_CHUNK, maximum - total + 1))
        if not chunk:
            break
        total += len(chunk)
        if total > maximum:
            raise ValueError("file exceeds the configured size limit")
        view = memoryview(chunk)
        while view:
            written = os.write(destination_fd, view)
            if written <= 0:
                raise OSError("short file write")
            view = view[written:]
    return total


def _runtime_base() -> Path:
    configured = os.environ.get("XDG_RUNTIME_DIR")
    if configured:
        parent_raw = Path(configured).expanduser()
        try:
            info = parent_raw.lstat()
            if (
                parent_raw.is_symlink()
                or not stat.S_ISDIR(info.st_mode)
                or info.st_uid != os.getuid()
            ):
                raise OSError
            parent = parent_raw.resolve(strict=True)
            base = parent / "secure-rtv"
        except OSError:
            base = Path.home() / ".cache" / "secure-rtv" / "runtime"
    else:
        base = Path.home() / ".cache" / "secure-rtv" / "runtime"
    base.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        info = base.lstat()
    except OSError as exc:
        raise ConfigurationError(f"runtime directory is unavailable: {base}") from exc
    if base.is_symlink() or not stat.S_ISDIR(info.st_mode):
        raise ConfigurationError(f"runtime directory must be a real directory: {base}")
    os.chmod(base, 0o700)
    return base.resolve(strict=True)


def _real_directory(path: Path, label: str) -> Path:
    path = Path(path).expanduser()
    resolved = path.resolve(strict=True)
    if path.is_symlink() or not resolved.is_dir():
        raise ValueError(f"{label} is not a real directory")
    return resolved


def _regular_file(path: Path, label: str) -> Path:
    path = Path(path).expanduser()
    try:
        info = path.lstat()
    except OSError as exc:
        raise ConfigurationError(f"{label} is missing: {path}") from exc
    if path.is_symlink() or not stat.S_ISREG(info.st_mode):
        raise ConfigurationError(f"{label} is not a regular file: {path}")
    return path.resolve(strict=True)


def _safe_rmtree(path: Path, parent: Path) -> None:
    # Session directories are direct children of a private runtime directory.
    # Check the directory entry before resolution so a substituted symlink can
    # never redirect cleanup into another tree.
    raw = Path(path)
    try:
        parent_resolved = Path(parent).resolve(strict=True)
        info = raw.lstat()
        if raw.is_symlink() or not stat.S_ISDIR(info.st_mode):
            return
        if raw.parent.resolve(strict=True) != parent_resolved:
            return
        if raw.resolve(strict=True) == parent_resolved:
            return
        shutil.rmtree(raw)
    except (OSError, ValueError):
        return
