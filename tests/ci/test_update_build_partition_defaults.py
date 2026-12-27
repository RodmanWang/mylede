#!/usr/bin/env python3
"""Regression tests for persisted GitHub Actions dispatch defaults."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "update-build-partition-defaults.py"


class UpdateBuildPartitionDefaultsTests(unittest.TestCase):
    def test_updates_dispatch_defaults_from_successful_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / "manifest.json"
            state = root / "last-successful-partition-layout.json"
            workflow = root / "build.yml"
            manifest.write_text(json.dumps({
                "schema_version": 2,
                "tag": "mylede-v-test",
                "version": "test",
                "kernel_version": "6.12",
                "partition_layout": {
                    "kernel_partsize_mib": 256,
                    "rootfs_partsize_mib": 4096,
                    "upstream_defaults_mib": {
                        "kernel_partsize": 64,
                        "rootfs_partsize": 448,
                    },
                    "uses_boot_part": True,
                },
                "lan_address": {
                    "address": "192.168.23.1",
                    "upstream_default": "192.168.1.1",
                },
            }), encoding="utf-8")
            workflow.write_text(
                "on:\n"
                "  workflow_dispatch:\n"
                "    inputs:\n"
                "      kernel_version:\n"
                "        description: initial kernel description\n"
                "        type: string\n"
                "        default: ''\n"
                "      kernel_partsize:\n"
                "        description: old kernel hint\n"
                "        type: string\n"
                "        default: ''\n"
                "      rootfs_partsize:\n"
                "        description: old rootfs hint\n"
                "        type: string\n"
                "        default: ''\n"
                "      lan_ip:\n"
                "        description: old LAN hint\n"
                "        type: string\n"
                "        default: ''\n"
                "      force_private_rebuild:\n"
                "        type: boolean\n"
                "        default: false\n",
                encoding="utf-8",
            )

            subprocess.run(
                [sys.executable, str(SCRIPT), str(manifest), str(state), str(workflow)],
                check=True,
                capture_output=True,
                text=True,
            )

            result = workflow.read_text(encoding="utf-8")
            self.assertIn("      kernel_version:\n        description: 固件 Linux 内核版本；当前上次成功构建值：6.12；留空时自动选择本次 LEDE x86 目录中最高可用版本；也可手动指定其他可用版本\n        type: string\n        default: '6.12'", result)
            self.assertIn("        default: '256'", result)
            self.assertIn("        default: '4096'", result)
            self.assertIn("        default: '192.168.23.1'", result)
            self.assertIn("        default: false", result)
            self.assertIn("当前上次成功构建值：256 MiB", result)
            self.assertIn("当前 x86 默认值：64 MiB", result)
            self.assertIn("当前上次成功构建值：4096 MiB", result)
            self.assertIn("当前 x86 默认值：448 MiB", result)
            self.assertIn("当前上次成功构建值：192.168.23.1", result)
            self.assertIn("当前默认值：192.168.1.1", result)

            self.assertEqual(
                json.loads(state.read_text(encoding="utf-8"))["kernel_partsize_mib"],
                256,
            )
            self.assertEqual(json.loads(state.read_text(encoding="utf-8"))["kernel_version"], "6.12")
            self.assertEqual(
                json.loads(state.with_name("last-successful-lan-address.json").read_text(
                    encoding="utf-8"
                ))["lan_ip"],
                "192.168.23.1",
            )


if __name__ == "__main__":
    unittest.main()
