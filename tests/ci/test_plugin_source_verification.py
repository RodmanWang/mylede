#!/usr/bin/env python3
"""Tests for verification of OpenWrt-cached plugin source archives."""
import importlib.util
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
import io

ROOT = Path(__file__).resolve().parents[2]
MODULE_PATH = ROOT / ".github/ci/verify-plugin-source-archives.py"
SPEC = importlib.util.spec_from_file_location("verify_plugin_source_archives", MODULE_PATH)
verifier = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = verifier
SPEC.loader.exec_module(verifier)


def write_archive(path: Path, root: str, payload: bytes) -> None:
    with tarfile.open(path, "w:gz") as archive:
        info = tarfile.TarInfo(f"{root}/src/example.c")
        info.size = len(payload)
        info.mode = 0o644
        archive.addfile(info, io.BytesIO(payload))


class PluginSourceArchiveTests(unittest.TestCase):
    def test_archive_tree_ignores_generated_top_level_directory(self):
        with tempfile.TemporaryDirectory() as temp:
            first = Path(temp) / "first.tar.gz"
            second = Path(temp) / "second.tar.gz"
            write_archive(first, "openwrt-cache-name", b"locked source")
            write_archive(second, "github-repository-commit", b"locked source")
            self.assertEqual(verifier.archive_tree(first), verifier.archive_tree(second))

    def test_archive_tree_detects_content_mismatch(self):
        with tempfile.TemporaryDirectory() as temp:
            first = Path(temp) / "first.tar.gz"
            second = Path(temp) / "second.tar.gz"
            write_archive(first, "cache", b"source A")
            write_archive(second, "upstream", b"source B")
            self.assertNotEqual(verifier.archive_tree(first), verifier.archive_tree(second))

    def test_cache_lookup_requires_plugin_prefix_and_locked_commit_prefix(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            commit = "a" * 40
            good = root / f"smartdns-26.12.23-{commit[:8]}.tar.gz"
            wrong_repo = root / f"other-26.12.23-{commit[:8]}.tar.gz"
            wrong_commit = root / f"smartdns-26.12.23-{'b' * 8}.tar.gz"
            for path in (good, wrong_repo, wrong_commit):
                path.write_bytes(b"fixture")
            self.assertEqual(
                verifier.find_cached_archive(root, "smartdns-", commit),
                good,
            )

    def test_lock_requires_all_three_plugin_revisions(self):
        with tempfile.TemporaryDirectory() as temp:
            lock = Path(temp) / "source-revisions.tsv"
            rows = [
                f"{name}\thttps://github.com/pymumu/{repo}.git\tHEAD\t{'a' * 40}"
                for name, repo in (
                    ("plugin:smartdns", "smartdns"),
                    ("plugin:smartdns_webui", "smartdns-webui"),
                    ("plugin:luci_app_smartdns", "luci-app-smartdns"),
                )
            ]
            lock.write_text("\n".join(rows) + "\n", encoding="utf-8")
            self.assertEqual(set(verifier.parse_lock(lock)), set(verifier.PLUGIN_SPECS))

    def test_private_publisher_uses_archive_verification_results(self):
        script = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        self.assertIn("verify-plugin-source-archives.py", script)
        self.assertIn("plugin-source-verification.json", script)
        self.assertIn("Private plugin source archives verified:", script)



if __name__ == "__main__":
    unittest.main()
