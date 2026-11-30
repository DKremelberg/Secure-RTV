from __future__ import annotations

import glob
import os
import re
import shutil
from dataclasses import dataclass
from pathlib import Path

from .paths import InstallLayout, SessionLayout


class SandboxError(RuntimeError):
    """Raised when the mandatory worker sandbox cannot be constructed."""


@dataclass(frozen=True, slots=True)
class LaunchPlan:
    program: str
    arguments: list[str]

    @property
    def command(self) -> list[str]:
        return [self.program, *self.arguments]


def _require_directory(path: Path, name: str) -> Path:
    resolved = path.resolve(strict=True)
    if not resolved.is_dir():
        raise SandboxError(f"{name} is not a directory: {resolved}")
    return resolved


def _require_file(path: Path, name: str) -> Path:
    resolved = path.resolve(strict=True)
    if not resolved.is_file():
        raise SandboxError(f"{name} is not a file: {resolved}")
    return resolved


def _gpu_devices() -> list[str]:
    candidates: set[str] = set()
    for pattern in (
        "/dev/nvidia*",
        "/dev/dxg",
    ):
        for path in glob.glob(pattern):
            if os.path.exists(path):
                candidates.add(path)
    return sorted(candidates)


def _compile_setting() -> str:
    raw = os.environ.get("SRTV_COMPILE", "true").strip().lower()
    if raw in {"1", "true", "yes", "on"}:
        return "true"
    if raw in {"0", "false", "no", "off"}:
        return "false"
    raise SandboxError("SRTV_COMPILE must be true or false")


def _cuda_device() -> str:
    raw = os.environ.get("SRTV_CUDA_DEVICE", "0").strip()
    if re.fullmatch(r"[0-9]+", raw) is None:
        raise SandboxError("SRTV_CUDA_DEVICE must be a single non-negative GPU index")
    return raw


def _base_arguments(layout: InstallLayout, session: SessionLayout) -> list[str]:
    bwrap = shutil.which("bwrap")
    if bwrap is None:
        raise SandboxError("Bubblewrap is required; install the Debian package 'bubblewrap'")

    backend_root = _require_directory(layout.backend_root, "backend root")
    models_dir = _require_directory(layout.models_dir, "models directory")
    config_file = _require_file(layout.config_file, "runtime configuration")
    config_dir = _require_directory(config_file.parent, "runtime configuration directory")
    passwd_file = _require_file(config_dir / "sandbox-passwd", "sandbox passwd file")
    group_file = _require_file(config_dir / "sandbox-group", "sandbox group file")
    inputs = _require_directory(session.inputs, "session input directory")
    outputs = _require_directory(session.outputs, "session output directory")
    cache = _require_directory(session.cache, "session cache directory")

    args = [
        "--die-with-parent",
        "--new-session",
        "--unshare-user",
        "--unshare-pid",
        "--unshare-ipc",
        "--unshare-net",
        "--unshare-uts",
        "--unshare-cgroup-try",
        "--disable-userns",
        "--cap-drop",
        "ALL",
        "--clearenv",
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--tmpfs",
        "/dev/shm",
        "--tmpfs",
        "/tmp",
        "--tmpfs",
        "/run",
        "--tmpfs",
        "/home",
        "--dir",
        "/home/secure-rtv",
        "--dir",
        "/etc",
        "--ro-bind",
        "/usr",
        "/usr",
        "--ro-bind-try",
        "/bin",
        "/bin",
        "--ro-bind-try",
        "/sbin",
        "/sbin",
        "--ro-bind-try",
        "/lib",
        "/lib",
        "--ro-bind-try",
        "/lib64",
        "/lib64",
        "--ro-bind",
        "/sys",
        "/sys",
    ]

    # Bind only narrowly selected system configuration. In particular, do not
    # expose the host passwd database, machine-id, resolver configuration, or
    # the user's normal home environment to the inference process.
    for host_file in (
        "/etc/ld.so.cache",
        "/etc/ld.so.conf",
        "/etc/ld.so.conf.d",
        "/etc/localtime",
        "/etc/nsswitch.conf",
    ):
        if os.path.exists(host_file):
            args.extend(["--ro-bind", host_file, host_file])

    args.extend(
        [
            "--ro-bind",
            str(passwd_file),
            "/etc/passwd",
            "--ro-bind",
            str(group_file),
            "/etc/group",
        ]
    )

    for device in _gpu_devices():
        args.extend(["--dev-bind", device, device])

    # Do not mount the project root. It can contain build caches, metadata, or
    # unrelated files. The worker receives only the runtime config directory,
    # pinned backend checkout/environment, model store, and per-session data.
    args.extend(
        [
            "--ro-bind",
            str(config_dir),
            "/opt/secure-rtv",
            "--ro-bind",
            str(backend_root),
            "/opt/krea",
            "--ro-bind",
            str(models_dir),
            "/models",
            "--ro-bind",
            str(inputs),
            "/inputs",
            "--bind",
            str(outputs),
            "/outputs",
            "--bind",
            str(cache),
            "/cache",
            "--setenv",
            "HOME",
            "/home/secure-rtv",
            "--setenv",
            "USER",
            "secure-rtv",
            "--setenv",
            "LOGNAME",
            "secure-rtv",
            "--setenv",
            "LANG",
            "C.UTF-8",
            "--setenv",
            "PATH",
            "/opt/krea/.venv/bin:/usr/local/bin:/usr/bin:/bin",
            "--setenv",
            "PYTHONNOUSERSITE",
            "1",
            "--setenv",
            "PYTHONDONTWRITEBYTECODE",
            "1",
            "--setenv",
            "PYTHONSAFEPATH",
            "1",
            "--setenv",
            "HF_HUB_OFFLINE",
            "1",
            "--setenv",
            "TRANSFORMERS_OFFLINE",
            "1",
            "--setenv",
            "HF_DATASETS_OFFLINE",
            "1",
            "--setenv",
            "HF_HOME",
            "/cache/huggingface",
            "--setenv",
            "XDG_CACHE_HOME",
            "/cache",
            "--setenv",
            "TORCH_HOME",
            "/cache/torch",
            "--setenv",
            "TRITON_CACHE_DIR",
            "/cache/triton",
            "--setenv",
            "TORCHINDUCTOR_CACHE_DIR",
            "/cache/torchinductor",
            "--setenv",
            "TMPDIR",
            "/tmp",
            "--setenv",
            "NO_PROXY",
            "*",
            "--setenv",
            "no_proxy",
            "*",
            "--setenv",
            "DO_NOT_TRACK",
            "1",
            "--setenv",
            "HF_HUB_DISABLE_TELEMETRY",
            "1",
            "--setenv",
            "WANDB_MODE",
            "disabled",
            "--setenv",
            "WANDB_DISABLED",
            "true",
            "--setenv",
            "TOKENIZERS_PARALLELISM",
            "false",
            "--setenv",
            "SENTRY_DSN",
            "",
            "--setenv",
            "DO_COMPILE",
            _compile_setting(),
            "--setenv",
            "SRTV_SANDBOXED",
            "1",
            "--setenv",
            "CUDA_VISIBLE_DEVICES",
            _cuda_device(),
        ]
    )
    return args


def build_worker_plan(
    layout: InstallLayout,
    session: SessionLayout,
    *,
    mock: bool = False,
    handshake_token: str,
) -> LaunchPlan:
    bwrap = shutil.which("bwrap")
    if bwrap is None:
        raise SandboxError("Bubblewrap is not installed")
    if re.fullmatch(r"[0-9a-f]{64}", handshake_token) is None:
        raise SandboxError("worker handshake token must be 32 random bytes in hexadecimal")
    args = _base_arguments(layout, session)
    # The token is scoped to this inherited pipe/process pair. The worker removes
    # it from its environment before importing any third-party backend code.
    args.extend(["--setenv", "SRTV_HANDSHAKE_TOKEN", handshake_token])
    if mock:
        gui_venv = _require_directory(layout.gui_python.parent.parent, "GUI environment")
        args.extend(["--ro-bind", str(gui_venv), "/opt/gui"])
        python_inside = "/opt/gui/bin/python"
        working_dir = "/opt/secure-rtv"
    else:
        python_inside = "/opt/krea/.venv/bin/python"
        working_dir = "/opt/krea"
    args.extend(
        [
            "--chdir",
            working_dir,
            python_inside,
            "-I",
            "-m",
            "secure_rtv.worker",
            "--backend-root",
            "/opt/krea",
            "--model-folder",
            "/models/wan_models",
            "--config",
            "/opt/secure-rtv/krea_secure.yaml",
            "--input-root",
            "/inputs",
            "--output-root",
            "/outputs",
        ]
    )
    if mock:
        args.append("--mock")
    return LaunchPlan(program=bwrap, arguments=args)


def build_probe_plan(layout: InstallLayout, session: SessionLayout) -> LaunchPlan:
    bwrap = shutil.which("bwrap")
    if bwrap is None:
        raise SandboxError("Bubblewrap is not installed")
    args = _base_arguments(layout, session)
    probe = r'''
import json, os, pathlib, socket
result = {}
result["sandbox_marker"] = os.environ.get("SRTV_SANDBOXED") == "1"
result["host_home_hidden"] = not pathlib.Path(os.environ.get("SRTV_HOST_HOME", "/definitely-hidden")).exists()
result["windows_mount_hidden"] = not pathlib.Path("/mnt/c").exists()
result["home_private"] = pathlib.Path.home() == pathlib.Path("/home/secure-rtv") and not any(pathlib.Path("/home/secure-rtv").iterdir())
try:
    socket.create_connection(("1.1.1.1", 53), timeout=0.25)
except OSError:
    result["network_blocked"] = True
else:
    result["network_blocked"] = False
for key, path in {
    "app_read_only": "/opt/secure-rtv/.probe-write",
    "backend_read_only": "/opt/krea/.probe-write",
    "models_read_only": "/models/.probe-write",
    "inputs_read_only": "/inputs/.probe-write",
}.items():
    try:
        pathlib.Path(path).write_text("bad")
    except OSError:
        result[key] = True
    else:
        result[key] = False
p = pathlib.Path("/outputs/probe-ok")
p.write_text("ok")
result["staging_writable"] = p.read_text() == "ok"
p.unlink()
print(json.dumps(result, sort_keys=True))
'''.strip()
    # The host home path is supplied only as a string to prove that its path is
    # absent; no host directory is mounted at that location.
    args.extend(
        [
            "--setenv",
            "SRTV_HOST_HOME",
            str(Path.home()),
            "--chdir",
            "/opt/secure-rtv",
            "/usr/bin/python3",
            "-I",
            "-c",
            probe,
        ]
    )
    return LaunchPlan(program=bwrap, arguments=args)


def build_gpu_probe_plan(layout: InstallLayout, session: SessionLayout) -> LaunchPlan:
    """Run the third-party PyTorch GPU diagnostic inside the runtime sandbox."""

    bwrap = shutil.which("bwrap")
    if bwrap is None:
        raise SandboxError("Bubblewrap is not installed")
    args = _base_arguments(layout, session)
    probe = r'''
import json
import torch
result = {
    "torch_version": torch.__version__,
    "cuda_runtime": torch.version.cuda,
    "cuda_available": bool(torch.cuda.is_available()),
}
if result["cuda_available"]:
    index = torch.cuda.current_device()
    props = torch.cuda.get_device_properties(index)
    value = (torch.ones((64, 64), device="cuda") @ torch.ones((64, 64), device="cuda")).sum()
    torch.cuda.synchronize()
    result.update({
        "device_index": int(index),
        "device_name": torch.cuda.get_device_name(index),
        "compute_capability": f"{props.major}.{props.minor}",
        "vram_gib": round(props.total_memory / 1024**3, 1),
        "tensor_test": float(value.cpu()),
    })
print(json.dumps(result, sort_keys=True))
'''.strip()
    args.extend(
        [
            "--chdir",
            "/opt/krea",
            "/opt/krea/.venv/bin/python",
            "-I",
            "-c",
            probe,
        ]
    )
    return LaunchPlan(program=bwrap, arguments=args)
