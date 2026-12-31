#!/usr/bin/env python3
"""Tests for robust parsing of indented LEDE Kconfig definitions."""
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / ".github" / "ci"))
from verify_x86_partition_defaults import find_x86_default


class X86PartitionDefaultValidationTests(unittest.TestCase):
    def test_accepts_indented_config_headers_and_x86_default(self):
        source = """
    config TARGET_KERNEL_PARTSIZE
        int "Kernel partition"
        default 64 if TARGET_x86
        default 128 if TARGET_arm

    config NEXT_OPTION
        bool
"""
        self.assertEqual(find_x86_default(source, "TARGET_KERNEL_PARTSIZE"), 64)

    def test_does_not_confuse_x86_64_with_x86(self):
        source = """
    config TARGET_KERNEL_PARTSIZE
        int "Kernel partition"
        default 128 if TARGET_x86_64
        default 64
"""
        self.assertEqual(find_x86_default(source, "TARGET_KERNEL_PARTSIZE"), 64)

    def test_rejects_ambiguous_x86_defaults(self):
        source = """
    config TARGET_KERNEL_PARTSIZE
        default 64 if TARGET_x86
        default 128 if TARGET_x86
"""
        with self.assertRaisesRegex(ValueError, "multiple TARGET_x86 defaults"):
            find_x86_default(source, "TARGET_KERNEL_PARTSIZE")


if __name__ == "__main__":
    unittest.main()
