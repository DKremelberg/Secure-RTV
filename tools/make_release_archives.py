#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import os
import tarfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION = "0.1.29"
OUT = ROOT / "release-artifacts"
EXCLUDED_TOP = {
    ".git",
    ".venv-gui",
    ".tools",
    ".build-cache",
    "vendor",
    "models",
    "release-artifacts",
}
EXCLUDED_FILES = {"install.json", ".sageattention-verified"}


def include(path: Path) -> bool:
    rel = path.relative_to(ROOT)
    if rel.parts and rel.parts[0] in EXCLUDED_TOP:
        return False
    if rel.name in EXCLUDED_FILES:
        return False
    if "__pycache__" in rel.parts or rel.suffix in {".pyc", ".pyo"}:
        return False
    return True


def files() -> list[Path]:
    return sorted(
        [p for p in ROOT.rglob("*") if p.is_file() and not p.is_symlink() and include(p)],
        key=lambda p: p.relative_to(ROOT).as_posix(),
    )


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def make_tar(paths: list[Path]) -> Path:
    dest = OUT / f"Secure-RTV-{VERSION}-Linux.tar.gz"
    prefix = f"Secure-RTV-{VERSION}"
    with tarfile.open(dest, "w:gz", compresslevel=9) as tf:
        for path in paths:
            tf.add(path, arcname=f"{prefix}/{path.relative_to(ROOT).as_posix()}", recursive=False)
    return dest


def make_zip(paths: list[Path]) -> Path:
    dest = OUT / f"Secure-RTV-{VERSION}-Windows-WSL2.zip"
    prefix = f"Secure-RTV-{VERSION}"
    with zipfile.ZipFile(dest, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for path in paths:
            rel = f"{prefix}/{path.relative_to(ROOT).as_posix()}"
            info = zipfile.ZipInfo.from_file(path, arcname=rel)
            info.compress_type = zipfile.ZIP_DEFLATED
            # Preserve executable bits for Linux shell scripts when extracted by tools that honor them.
            mode = path.stat().st_mode & 0o777
            info.external_attr = (mode & 0xFFFF) << 16
            with path.open("rb") as f:
                zf.writestr(info, f.read())
    return dest


def main() -> int:
    OUT.mkdir(exist_ok=True)
    paths = files()
    tar = make_tar(paths)
    win = make_zip(paths)
    sums = OUT / "SHA256SUMS.txt"
    sums.write_text(
        f"{sha256(tar)}  {tar.name}\n{sha256(win)}  {win.name}\n",
        encoding="utf-8",
    )
    print(tar)
    print(win)
    print(sums)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
