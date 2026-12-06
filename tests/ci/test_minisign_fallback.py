#!/usr/bin/env python3
"""Tests for advancing the standalone Minisign fallback after successful release."""
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
UPDATER = ROOT / "scripts/update-minisign-fallback.py"
INITIAL_HASH = "1" * 64
NEW_HASH = "2" * 64


class MinisignFallbackTests(unittest.TestCase):
    def run_update(self, current_version, current_hash, new_version, new_hash):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        makefile = root / "Makefile"
        manifest = root / "manifest.json"
        versions = root / "versions.mk"
        versions.write_text(
            "PKG_VERSION:=" + current_version + "\n"
            "PKG_HASH:=" + current_hash + "\n",
            encoding="utf-8",
        )
        makefile.write_text(
            "PKG_VERSION:=" + current_version + "\n"
            "PKG_RELEASE:=1\n"
            "PKG_HASH:=" + current_hash + "\n"
            "PKG_SOURCE:=minisign-$(PKG_VERSION).tar.gz\n"
            "MINISIGN_LOCK_VERSION := $(shell awk ... )\n"
            "MINISIGN_LOCK_HASH := $(shell awk ... )\n"
            "PKG_VERSION:=$(MINISIGN_LOCK_VERSION)\n"
            "PKG_HASH:=$(MINISIGN_LOCK_HASH)\n",
            encoding="utf-8",
        )
        manifest.write_text(json.dumps({
            "minisign_release": {
                "url": "https://github.com/jedisct1/minisign.git",
                "version": new_version,
                "sha256": new_hash,
            }
        }), encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(UPDATER), str(manifest), str(makefile), str(versions)],
            capture_output=True, text=True,
        )
        return result, makefile.read_text(encoding="utf-8"), versions.read_text(encoding="utf-8")

    def test_newer_successful_release_updates_version_and_hash(self):
        result, content, versions = self.run_update("0.11", INITIAL_HASH, "0.12", NEW_HASH)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PKG_VERSION:=0.12", content)
        self.assertIn("PKG_HASH:=" + NEW_HASH, content)
        self.assertIn("PKG_VERSION:=0.12", versions)
        self.assertIn("PKG_HASH:=" + NEW_HASH, versions)

    def test_makefile_lock_overrides_do_not_confuse_fallback_detection(self):
        result, content, versions = self.run_update("0.11", INITIAL_HASH, "0.12", NEW_HASH)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PKG_VERSION:=0.12", content)
        self.assertIn("PKG_HASH:=" + NEW_HASH, content)
        self.assertIn("PKG_VERSION:=$(MINISIGN_LOCK_VERSION)", content)
        self.assertIn("PKG_HASH:=$(MINISIGN_LOCK_HASH)", content)
        self.assertIn("PKG_VERSION:=0.12", versions)
        self.assertIn("PKG_HASH:=" + NEW_HASH, versions)

    def test_same_release_is_idempotent(self):
        result, content, versions = self.run_update("0.12", NEW_HASH, "0.12", NEW_HASH)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PKG_VERSION:=0.12", content)
        self.assertIn("PKG_HASH:=" + NEW_HASH, content)
        self.assertIn("PKG_VERSION:=0.12", versions)
        self.assertIn("PKG_HASH:=" + NEW_HASH, versions)

    def test_older_release_never_downgrades_fallback(self):
        result, content, versions = self.run_update("0.13", NEW_HASH, "0.12", INITIAL_HASH)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PKG_VERSION:=0.13", content)
        self.assertIn("PKG_HASH:=" + NEW_HASH, content)
        self.assertIn("PKG_VERSION:=0.13", versions)
        self.assertIn("PKG_HASH:=" + NEW_HASH, versions)

    def test_non_upstream_manifest_cannot_update_fallback_hash(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            makefile = root / "Makefile"
            versions_file = root / "versions.mk"
            manifest = root / "manifest.json"
            makefile.write_text("PKG_VERSION:=0.11\nPKG_HASH:=" + INITIAL_HASH + "\n", encoding="utf-8")
            versions_file.write_text("PKG_VERSION:=0.11\nPKG_HASH:=" + INITIAL_HASH + "\n", encoding="utf-8")
            manifest.write_text(json.dumps({"minisign_release": {"url": "https://example.com/minisign", "version": "0.12", "sha256": NEW_HASH}}), encoding="utf-8")
            result = subprocess.run([sys.executable, str(UPDATER), str(manifest), str(makefile), str(versions_file)], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("must come from the upstream repository", result.stderr)
            self.assertIn(INITIAL_HASH, makefile.read_text(encoding="utf-8"))
            self.assertIn(INITIAL_HASH, versions_file.read_text(encoding="utf-8"))

    def test_same_version_with_different_hash_updates_both_fallback_files(self):
        result, content, versions = self.run_update("0.12", INITIAL_HASH, "0.12", NEW_HASH)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PKG_VERSION:=0.12", content)
        self.assertIn("PKG_HASH:=" + NEW_HASH, content)
        self.assertIn("PKG_VERSION:=0.12", versions)
        self.assertIn("PKG_HASH:=" + NEW_HASH, versions)

    def test_versions_mk_mismatch_is_repaired_even_when_makefile_is_current(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            makefile = root / "Makefile"
            versions_file = root / "versions.mk"
            manifest = root / "manifest.json"
            makefile.write_text("PKG_VERSION:=0.12\nPKG_HASH:=" + NEW_HASH + "\n", encoding="utf-8")
            versions_file.write_text("PKG_VERSION:=0.12\nPKG_HASH:=" + INITIAL_HASH + "\n", encoding="utf-8")
            manifest.write_text(json.dumps({"minisign_release": {"url": "https://github.com/jedisct1/minisign.git", "version": "0.12", "sha256": NEW_HASH}}), encoding="utf-8")
            result = subprocess.run([sys.executable, str(UPDATER), str(manifest), str(makefile), str(versions_file)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("PKG_HASH:=" + NEW_HASH, makefile.read_text(encoding="utf-8"))
            self.assertIn("PKG_HASH:=" + NEW_HASH, versions_file.read_text(encoding="utf-8"))

    def test_workflow_updates_fallback_only_after_release_creation(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        release = workflow.index("gh release create")
        update = workflow.index("scripts/update-minisign-fallback.py")
        commit = workflow.index('git commit -m "ci(build): remember last successful firmware partition layout"')
        self.assertLess(release, update)
        self.assertLess(update, commit)
        self.assertIn("release-input/manifest.json minisign/Makefile minisign/versions.mk", workflow)
        self.assertIn("git add build-config/last-successful-partition-layout.json .github/workflows/build.yml minisign/Makefile minisign/versions.mk", workflow)

    def test_publish_job_downloads_and_revalidates_locked_minisign_archive(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        publish_job = workflow.split("  publish:", 1)[1]
        self.assertIn(
            "name: 下载预检阶段锁定的 Minisign 源码归档",
            publish_job,
        )
        self.assertIn("name: 源码版本锁定清单", publish_job)
        self.assertIn("path: ${{ runner.temp }}/minisign-source-lock", publish_job)
        self.assertIn(
            'SOURCE_ARCHIVE="$RUNNER_TEMP/minisign-source-lock/minisign-${MINISIGN_VERSION}.tar.gz"',
            publish_job,
        )
        self.assertIn(
            'printf \'%s  %s\\n\' "$MINISIGN_SHA256" "$ARCHIVE" | sha256sum --check -',
            publish_job,
        )
        self.assertNotIn(
            'SOURCE_ARCHIVE="/home/ubuntu/dl/minisign-',
            publish_job,
        )

    def test_release_notes_hide_internal_manifest_and_minisign_metadata(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        release_step = workflow.split("      - name: 发布固件版本", 1)[1].split(
            "      - name: 保存成功构建元数据并更新 Minisign 托底版本", 1
        )[0]
        self.assertNotIn("- 发布清单：manifest.json", release_step)
        self.assertNotIn("- 清单签名：manifest.minisig", release_step)
        self.assertNotIn("- Minisign：", release_step)
        self.assertIn("release-input/manifest.json", release_step)
        self.assertIn("release-input/manifest.minisig", release_step)

    def test_download_cache_filename_is_project_prefixed(self):
        makefile = (ROOT / "minisign" / "Makefile").read_text()
        self.assertIn("PKG_SOURCE:=minisign-$(PKG_VERSION).tar.gz", makefile)
        self.assertIn(
            "PKG_SOURCE_URL:=https://github.com/jedisct1/minisign/archive/refs/tags",
            makefile,
        )
        self.assertIn("PKG_SOURCE_URL_FILE:=$(PKG_VERSION).tar.gz", makefile)

    def test_updater_preserves_project_prefixed_source_filename(self):
        result, content, versions = self.run_update("0.11", INITIAL_HASH, "0.12", NEW_HASH)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PKG_SOURCE:=minisign-$(PKG_VERSION).tar.gz", content)
        self.assertNotIn("PKG_SOURCE:= $(PKG_VERSION).tar.gz", content)

    def test_makefile_uses_the_upstream_tag_archive_url(self):
        makefile = (ROOT / "minisign/Makefile").read_text(encoding="utf-8")
        versions = (ROOT / "minisign/versions.mk").read_text(encoding="utf-8")
        self.assertIn(
            "PKG_SOURCE_URL:=https://github.com/jedisct1/minisign/archive/refs/tags",
            makefile,
        )
        self.assertIn("PKG_SOURCE_URL_FILE:=$(PKG_VERSION).tar.gz", makefile)
        self.assertIn("PKG_SOURCE:=minisign-$(PKG_VERSION).tar.gz", makefile)
        version_match = re.search(r"(?m)^PKG_VERSION:=([^\\s]+)$", versions)
        hash_match = re.search(r"(?m)^PKG_HASH:=([0-9a-f]{64})$", versions)
        self.assertIsNotNone(version_match, "versions.mk must define one literal PKG_VERSION")
        self.assertIsNotNone(hash_match, "versions.mk must define one SHA-256 PKG_HASH")
        self.assertIn(f"PKG_VERSION:={version_match.group(1)}", makefile)
        self.assertIn(f"PKG_HASH:={hash_match.group(1)}", makefile)

    def test_preflight_hashes_upstream_tag_archive_not_git_archive(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        source_lock = (ROOT / "scripts/resolve-local-source-lock.sh").read_text(encoding="utf-8")
        self.assertIn(
            "https://github.com/jedisct1/minisign/archive/refs/tags/${MINISIGN_VERSION}.tar.gz",
            workflow,
        )
        self.assertNotIn('git -C "$MINISIGN_REPO" archive', workflow)
        self.assertIn('archive_url = f"{archive_base_url}/{minisign_version}.tar.gz"', source_lock)


if __name__ == "__main__":
    unittest.main()
