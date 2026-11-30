#!/usr/bin/env python3
from __future__ import annotations

import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "requirements" / "release-files.sha256"
TOP_LEVEL = (
    ".gitignore",
    "CHANGELOG.md",
    "CITATION.cff",
    "CONTRIBUTING.md",
    "LICENSE",
    "README.md",
    "RELEASE_NOTES_v0.1.29.md",
    "SECURITY.md",
    "THIRD_PARTY_NOTICES.md",
)
DIRECTORIES = (
    "config",
    "docs",
    "requirements",
    "scripts",
    "secure_rtv",
    "tests",
    "tools",
    "dist",
    "windows",
    ".github",
)
EXCLUDED = {
    OUTPUT.relative_to(ROOT).as_posix(),
    "dist/.gitkeep",
}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> int:
    paths: set[Path] = set()
    for name in TOP_LEVEL:
        paths.add(ROOT / name)
    for directory_name in DIRECTORIES:
        directory = ROOT / directory_name
        for path in directory.rglob("*"):
            relative = path.relative_to(ROOT).as_posix()
            if (
                not path.is_file()
                or path.is_symlink()
                or relative in EXCLUDED
                or "__pycache__" in path.parts
                or path.suffix == ".pyc"
            ):
                continue
            paths.add(path)
    missing = [path for path in paths if not path.is_file()]
    if missing:
        raise SystemExit(f"release inputs are missing: {missing}")
    lines = [
        f"{sha256(path)}  {path.relative_to(ROOT).as_posix()}"
        for path in sorted(paths, key=lambda item: item.relative_to(ROOT).as_posix())
    ]
    OUTPUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(OUTPUT.relative_to(ROOT))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
