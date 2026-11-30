from __future__ import annotations

import argparse
import json
import subprocess
from typing import Any

from .paths import InstallLayout, SessionLayout
from .sandbox import SandboxError, build_probe_plan

_REQUIRED_CHECKS = {
    "sandbox_marker",
    "host_home_hidden",
    "windows_mount_hidden",
    "home_private",
    "network_blocked",
    "app_read_only",
    "backend_read_only",
    "models_read_only",
    "inputs_read_only",
    "staging_writable",
}


class VerificationError(RuntimeError):
    """Raised when the mandatory runtime sandbox cannot be proven."""


def run_probe(
    layout: InstallLayout,
    session: SessionLayout,
    *,
    timeout: float = 20.0,
) -> tuple[bool, dict[str, Any]]:
    try:
        plan = build_probe_plan(layout, session)
    except (OSError, SandboxError) as exc:
        raise VerificationError(str(exc)) from exc
    try:
        result = subprocess.run(
            plan.command,
            check=False,
            capture_output=True,
            text=True,
            timeout=timeout,
            env={"PATH": "/usr/bin:/bin"},
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise VerificationError(f"sandbox probe could not run: {exc}") from exc
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise VerificationError(
            f"sandbox probe exited with code {result.returncode}: {detail[:4000]}"
        )
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if len(lines) != 1:
        raise VerificationError("sandbox probe returned an unexpected response")
    try:
        checks = json.loads(lines[0])
    except json.JSONDecodeError as exc:
        raise VerificationError("sandbox probe returned invalid JSON") from exc
    if not isinstance(checks, dict):
        raise VerificationError("sandbox probe response is not an object")
    missing = _REQUIRED_CHECKS.difference(checks)
    unexpected = set(checks).difference(_REQUIRED_CHECKS)
    if missing or unexpected:
        raise VerificationError(
            f"sandbox probe check set mismatch; missing={sorted(missing)}, unexpected={sorted(unexpected)}"
        )
    passed = all(checks.get(name) is True for name in _REQUIRED_CHECKS)
    return passed, checks


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify the Secure RTV runtime sandbox")
    parser.add_argument("--json", action="store_true", help="print machine-readable output")
    args = parser.parse_args(argv)
    layout = InstallLayout.load()
    session = SessionLayout.create()
    try:
        passed, checks = run_probe(layout, session)
    finally:
        session.cleanup()
    if args.json:
        print(json.dumps({"passed": passed, "checks": checks}, sort_keys=True))
    else:
        for name in sorted(checks):
            print(f"{'PASS' if checks[name] is True else 'FAIL'}  {name}")
        print("Sandbox verification PASSED" if passed else "Sandbox verification FAILED")
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
