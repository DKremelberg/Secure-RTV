from __future__ import annotations

import json
import struct
from dataclasses import dataclass
from typing import Any, BinaryIO

MAX_HEADER_BYTES = 1 * 1024 * 1024
MAX_PAYLOAD_BYTES = 32 * 1024 * 1024
_PREFIX = struct.Struct(">I")


class ProtocolError(RuntimeError):
    """Raised for malformed or oversized IPC data."""


@dataclass(frozen=True)
class DecodedMessage:
    header: dict[str, Any]
    payload: bytes


def encode_message(header: dict[str, Any], payload: bytes = b"") -> bytes:
    if not isinstance(header, dict):
        raise ProtocolError("message header must be an object")
    if not isinstance(payload, (bytes, bytearray, memoryview)):
        raise ProtocolError("message payload must be bytes")
    payload_bytes = bytes(payload)
    if len(payload_bytes) > MAX_PAYLOAD_BYTES:
        raise ProtocolError("message payload exceeds the protocol limit")
    encoded_header = dict(header)
    existing = encoded_header.get("payload_length")
    if existing is not None and existing != len(payload_bytes):
        raise ProtocolError("payload_length does not match the payload")
    encoded_header["payload_length"] = len(payload_bytes)
    try:
        header_bytes = json.dumps(
            encoded_header,
            ensure_ascii=False,
            allow_nan=False,
            separators=(",", ":"),
            sort_keys=True,
        ).encode("utf-8")
    except (TypeError, ValueError) as exc:
        raise ProtocolError(f"header is not valid JSON: {exc}") from exc
    if not header_bytes or len(header_bytes) > MAX_HEADER_BYTES:
        raise ProtocolError("message header exceeds the protocol limit")
    return _PREFIX.pack(len(header_bytes)) + header_bytes + payload_bytes


def read_message(stream: BinaryIO) -> DecodedMessage:
    prefix = _read_exact(stream, _PREFIX.size)
    (header_length,) = _PREFIX.unpack(prefix)
    if header_length < 2 or header_length > MAX_HEADER_BYTES:
        raise ProtocolError("invalid message header length")
    raw_header = _read_exact(stream, header_length)
    try:
        decoded = json.loads(raw_header.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ProtocolError("invalid JSON message header") from exc
    if not isinstance(decoded, dict):
        raise ProtocolError("message header must decode to an object")
    payload_length = decoded.get("payload_length", 0)
    if isinstance(payload_length, bool) or not isinstance(payload_length, int):
        raise ProtocolError("payload_length must be an integer")
    if payload_length < 0 or payload_length > MAX_PAYLOAD_BYTES:
        raise ProtocolError("invalid message payload length")
    payload = _read_exact(stream, payload_length) if payload_length else b""
    return DecodedMessage(decoded, payload)


def _read_exact(stream: BinaryIO, length: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < length:
        data = stream.read(length - len(chunks))
        if not data:
            if not chunks:
                raise EOFError("IPC stream closed")
            raise EOFError("IPC stream closed during a message")
        chunks.extend(data)
    return bytes(chunks)
