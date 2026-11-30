from __future__ import annotations

import json
import subprocess

from .paths import InstallLayout, SessionLayout
from .sandbox import build_gpu_probe_plan


def main() -> int:
    layout = InstallLayout.load()
    session = SessionLayout.create()
    try:
        plan = build_gpu_probe_plan(layout, session)
        result = subprocess.run(
            plan.command,
            check=False,
            capture_output=True,
            text=True,
            timeout=120.0,
            env={"PATH": "/usr/bin:/bin"},
        )
    finally:
        session.cleanup()
    if result.returncode != 0:
        print(result.stderr or result.stdout, end="")
        return result.returncode or 1
    data = json.loads(result.stdout)
    print(json.dumps(data, indent=2, sort_keys=True))
    return 0 if data.get("cuda_available") is True else 1


if __name__ == "__main__":
    raise SystemExit(main())
