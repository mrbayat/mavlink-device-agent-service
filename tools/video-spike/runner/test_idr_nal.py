"""Unit tests for IDR NAL detection helper (no gi required)."""

from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path


def _load_runner():
    path = Path(__file__).with_name("video-pipeline-runner.py")
    spec = importlib.util.spec_from_file_location("video_pipeline_runner", path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class BufferContainsIdrTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = _load_runner()

    def test_idr_nal_type_5(self) -> None:
        # Annex-B: 00 00 01 | nal_type=5
        data = bytes([0, 0, 1, 0x65, 0x88, 0x84])
        self.assertTrue(self.mod.buffer_contains_idr(data))

    def test_non_idr_slice(self) -> None:
        data = bytes([0, 0, 1, 0x41, 0x00])  # type 1
        self.assertFalse(self.mod.buffer_contains_idr(data))

    def test_four_byte_start_code_idr(self) -> None:
        data = bytes([0, 0, 0, 1, 0x65])
        self.assertTrue(self.mod.buffer_contains_idr(data))


class BuildExtraControlsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mod = _load_runner()

    def test_force_key_frame_flag(self) -> None:
        s = self.mod.build_extra_controls(2500000, 600, force_key_frame=True)
        self.assertIn("force_key_frame=1", s)
        self.assertIn("h264_i_frame_period=600", s)
        self.assertIn("video_bitrate_mode=0", s)


if __name__ == "__main__":
    unittest.main()
