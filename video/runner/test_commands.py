"""Unit tests for runner command parsing (stdlib unittest — no gi required)."""

from __future__ import annotations

import unittest

from commands import CommandError, ForceIdr, SetBitrate, Stop, parse_command


class ParseCommandTests(unittest.TestCase):
    def test_blank_ignored(self) -> None:
        self.assertIsNone(parse_command(""))
        self.assertIsNone(parse_command("   \n"))

    def test_set_bitrate(self) -> None:
        cmd = parse_command('{"cmd":"set_bitrate","bps":2500000}')
        self.assertEqual(cmd, SetBitrate(bps=2500000))

    def test_force_idr(self) -> None:
        self.assertEqual(parse_command('{"cmd":"force_idr"}'), ForceIdr())

    def test_stop(self) -> None:
        self.assertEqual(parse_command('{"cmd":"stop"}'), Stop())

    def test_unknown_cmd(self) -> None:
        with self.assertRaises(CommandError):
            parse_command('{"cmd":"pause"}')

    def test_bad_json(self) -> None:
        with self.assertRaises(CommandError):
            parse_command("{not json")

    def test_set_bitrate_rejects_non_positive(self) -> None:
        with self.assertRaises(CommandError):
            parse_command('{"cmd":"set_bitrate","bps":0}')
        with self.assertRaises(CommandError):
            parse_command('{"cmd":"set_bitrate","bps":-1}')
        with self.assertRaises(CommandError):
            parse_command('{"cmd":"set_bitrate","bps":"fast"}')

    def test_set_bitrate_rejects_bool(self) -> None:
        with self.assertRaises(CommandError):
            parse_command('{"cmd":"set_bitrate","bps":true}')


if __name__ == "__main__":
    unittest.main()
