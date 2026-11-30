#!/usr/bin/env python3
from __future__ import annotations

import base64
import csv
import hashlib
import io
import os
import shutil
from pathlib import Path
from zipfile import ZIP_STORED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
VERSION = "0.1.29"
DIST_INFO = f"secure_rtv-{VERSION}.dist-info"
WHEEL_NAME = f"secure_rtv-{VERSION}-py3-none-any.whl"
FIXED_TIME = (1980, 1, 1, 0, 0, 0)


def digest(data: bytes) -> str:
    value = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
    return "sha256=" + value.decode("ascii")


def zip_info(name: str, *, executable: bool = False) -> ZipInfo:
    info = ZipInfo(name, FIXED_TIME)
    info.compress_type = ZIP_STORED
    info.create_system = 3
    info.external_attr = ((0o100755 if executable else 0o100644) << 16)
    return info


def main() -> int:
    package = ROOT / "secure_rtv"
    sources = sorted(
        path for path in package.glob("*.py") if path.is_file() and not path.is_symlink()
    )
    if not sources:
        raise SystemExit("secure_rtv package sources are missing")
    files: dict[str, bytes] = {}
    for path in sources:
        files[f"secure_rtv/{path.name}"] = path.read_bytes()
    metadata = f"""Metadata-Version: 2.3
Name: secure-rtv
Version: {VERSION}
Summary: Native, offline-sandboxed real-time text and image to video controller
License: LicenseRef-MIT-Commons-Clause
Requires-Python: >=3.11
Requires-Dist: numpy==2.3.5
Requires-Dist: PySide6-Essentials==6.11.1; sys_platform == \"linux\"

Secure RTV provides a native Qt GUI and a mandatory Bubblewrap-isolated worker.
Original Secure RTV code is licensed under the MIT License with Commons Clause v1.0.
""".encode("utf-8")
    wheel = b"""Wheel-Version: 1.0
Generator: secure-rtv-local-builder-1
Root-Is-Purelib: true
Tag: py3-none-any
"""
    entry_points = b"""[gui_scripts]
secure-rtv = secure_rtv.app:main
"""
    files[f"{DIST_INFO}/METADATA"] = metadata
    files[f"{DIST_INFO}/WHEEL"] = wheel
    files[f"{DIST_INFO}/entry_points.txt"] = entry_points

    rows: list[list[str]] = []
    for name in sorted(files):
        data = files[name]
        rows.append([name, digest(data), str(len(data))])
    record_name = f"{DIST_INFO}/RECORD"
    rows.append([record_name, "", ""])
    output = io.StringIO(newline="")
    writer = csv.writer(output, lineterminator="\n")
    writer.writerows(rows)
    files[record_name] = output.getvalue().encode("utf-8")

    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    temporary = dist / (WHEEL_NAME + ".tmp")
    destination = dist / WHEEL_NAME
    for old in dist.glob("secure_rtv-*-py3-none-any.whl"):
        old.unlink()
    with ZipFile(temporary, "w", compression=ZIP_STORED, strict_timestamps=True) as archive:
        for name in sorted(files):
            archive.writestr(zip_info(name), files[name])
    os.replace(temporary, destination)
    print(destination.relative_to(ROOT))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
