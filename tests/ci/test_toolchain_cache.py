#!/usr/bin/env python3
"""Contract tests for the compatibility-keyed LEDE toolchain cache."""
import importlib.util
from pathlib import Path
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / ".github/ci/lede-toolchain-cache.py"
SPEC = importlib.util.spec_from_file_location("lede_toolchain_cache", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class ToolchainCacheTests(unittest.TestCase):
    def test_cache_tag_is_deterministic_and_separate_from_firmware_releases(self):
        asset = "lede-toolchain-x86-64-" + "a" * 64 + ".tar.zst"
        self.assertEqual(
            MODULE.cache_tag(asset),
            "lede-toolchain-cache-x86-64-" + "a" * 64,
        )

    def test_cache_tag_rejects_unexpected_asset_names(self):
        for asset in (
            "firmware.img.gz",
            "lede-toolchain-x86-64-deadbeef.tar.zst",
            "../lede-toolchain-x86-64-" + "a" * 64 + ".tar.zst",
        ):
            with self.subTest(asset=asset):
                with self.assertRaises(ValueError):
                    MODULE.cache_tag(asset)


if __name__ == "__main__":
    unittest.main()
