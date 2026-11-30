from __future__ import annotations

import io
import struct
import unittest

from secure_rtv.protocol import (
    MAX_HEADER_BYTES,
    MAX_PAYLOAD_BYTES,
    ProtocolError,
    encode_message,
    read_message,
)


class ProtocolTests(unittest.TestCase):
    def test_round_trip_without_payload(self) -> None:
        message = read_message(io.BytesIO(encode_message({"type": "stop"})))
        self.assertEqual(message.header["type"], "stop")
        self.assertEqual(message.header["payload_length"], 0)
        self.assertEqual(message.payload, b"")

    def test_round_trip_with_payload(self) -> None:
        message = read_message(io.BytesIO(encode_message({"type": "frame"}, b"abc")))
        self.assertEqual(message.payload, b"abc")
        self.assertEqual(message.header["payload_length"], 3)

    def test_rejects_payload_mismatch(self) -> None:
        with self.assertRaises(ProtocolError):
            encode_message({"payload_length": 2}, b"abc")

    def test_rejects_oversized_payload(self) -> None:
        with self.assertRaises(ProtocolError):
            encode_message({}, b"x" * (MAX_PAYLOAD_BYTES + 1))

    def test_rejects_oversized_header_prefix(self) -> None:
        stream = io.BytesIO(struct.pack(">I", MAX_HEADER_BYTES + 1))
        with self.assertRaises(ProtocolError):
            read_message(stream)

    def test_rejects_boolean_payload_length(self) -> None:
        raw = b'{"payload_length":true}'
        stream = io.BytesIO(struct.pack(">I", len(raw)) + raw)
        with self.assertRaises(ProtocolError):
            read_message(stream)

    def test_truncated_message_is_eof(self) -> None:
        with self.assertRaises(EOFError):
            read_message(io.BytesIO(b"\x00\x00\x00\x08{}"))


if __name__ == "__main__":
    unittest.main()
