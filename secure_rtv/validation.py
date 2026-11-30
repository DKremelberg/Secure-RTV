from __future__ import annotations

import re
from pathlib import Path
from typing import Any

MAX_PROMPT_CHARS = 4_000
_BASENAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


class ValidationError(ValueError):
    """Raised when data crossing the trusted-worker boundary is invalid."""


def bounded_int(value: Any, name: str, minimum: int, maximum: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValidationError(f"{name} must be an integer")
    if value < minimum or value > maximum:
        raise ValidationError(f"{name} must be between {minimum} and {maximum}")
    return value


def prompt_text(value: Any) -> str:
    if not isinstance(value, str):
        raise ValidationError("prompt must be text")
    if "\x00" in value:
        raise ValidationError("prompt may not contain NUL characters")
    value = value.strip()
    if len(value) > MAX_PROMPT_CHARS:
        raise ValidationError(f"prompt is limited to {MAX_PROMPT_CHARS:,} characters")
    return value


def safe_basename(value: Any, default: str | None = None) -> str:
    """Return a strictly confined ASCII filename.

    A supplied default is used only when *value* is absent or malformed. Both
    the selected value and the default must still satisfy the same rules.
    """

    candidate = value if isinstance(value, str) else None
    if candidate is None or not _is_safe_basename(candidate):
        candidate = default
    if candidate is None or not _is_safe_basename(candidate):
        raise ValidationError("filename must be a simple ASCII basename")
    return candidate


def _is_safe_basename(value: str) -> bool:
    if not value or "\x00" in value or len(value.encode("utf-8")) > 128:
        return False
    if Path(value).name != value or value in {".", ".."}:
        return False
    if value.startswith(".") or not _BASENAME_RE.fullmatch(value):
        return False
    return True
