#!/usr/bin/env python3
"""Tests for firmware kernel version resolution precedence."""
import json, subprocess, sys, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/resolve-kernel-version.py"

class ResolveKernelVersionTests(unittest.TestCase):
    def run_resolver(self, requested="", history="7.3", upstream="6.18", configs=("7.3", "6.18")):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            x86 = root / "x86"
            x86.mkdir()
            (x86 / "Makefile").write_text(f"KERNEL_PATCHVER:={upstream}\n", encoding="utf-8")
            for version in configs:
                (x86 / f"config-{version}").write_text("# fixture\n", encoding="utf-8")
            state = root / "state.json"
            state.write_text(json.dumps({"kernel_version": history}) if history else "{}", encoding="utf-8")
            return subprocess.run([sys.executable, str(SCRIPT), str(state), str(x86), requested], capture_output=True, text=True)

    def test_manual_input_has_highest_priority(self):
        result = self.run_resolver(requested="6.18")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("kernel_version=6.18", result.stdout)
        self.assertIn("kernel_version_source=manual input", result.stdout)

    def test_blank_input_uses_last_successful_manifest(self):
        result = self.run_resolver()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("kernel_version=7.3", result.stdout)
        self.assertIn("kernel_version_source=last successful Manifest", result.stdout)

    def test_latest_manifest_overrides_stale_state_when_input_blank(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            x86 = root / "x86"
            x86.mkdir()
            (x86 / "Makefile").write_text("KERNEL_PATCHVER:=6.18\\n", encoding="utf-8")
            (x86 / "config-7.3").write_text("# fixture\\n", encoding="utf-8")
            (x86 / "config-6.18").write_text("# fixture\\n", encoding="utf-8")
            state = root / "state.json"
            state.write_text(json.dumps({"kernel_version": "6.18"}), encoding="utf-8")
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({"kernel_version": "7.3"}), encoding="utf-8")
            result = subprocess.run([sys.executable, str(SCRIPT), str(state), str(x86), "", str(manifest)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("kernel_version=7.3", result.stdout)

    def test_no_history_uses_lede_kernel_patchver(self):
        result = self.run_resolver(history="")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("kernel_version=6.18", result.stdout)
        self.assertIn("kernel_version_source=LEDE KERNEL_PATCHVER", result.stdout)

    def test_unsupported_history_fails_instead_of_scanning(self):
        result = self.run_resolver(history="7.2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing config-7.2", result.stderr)

if __name__ == "__main__":
    unittest.main()
