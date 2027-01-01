#!/usr/bin/env python3
"""Regression coverage for the private-only official firmware release flow."""
import io
import json
import re
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from validate_minisign_archive import validate_archive

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/build.yml"
DIRECT_BUILD = ROOT / ".github/ci/build-private-direct-test.sh"
PUBLISH = ROOT / ".github/ci/publish-private-firmware-direct.sh"
CAPTURE_DEFAULTS = ROOT / ".github/ci/capture-private-build-defaults.py"


class ReleaseBuildContractTests(unittest.TestCase):
    def test_official_workflow_only_builds_and_publishes_private_firmware(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("workflow_dispatch:", workflow)
        self.assertIn("schedule:", workflow)
        self.assertIn("RodmanWang/mylede-c", workflow)
        self.assertIn("build-private-direct-test.sh", workflow)
        self.assertIn("publish-private-firmware-direct.sh", workflow)
        self.assertIn("secrets.MINISIGN_SECRET_KEY", workflow)
        self.assertIn("secrets.PERSON_TOKEN", workflow)
        self.assertNotIn("upload-artifact", workflow)
        self.assertNotIn("release-input", workflow)
        self.assertNotIn("force_private_rebuild", workflow)
        self.assertNotIn("build-private-firmware.sh", workflow)
        self.assertNotIn("skip_public_publish", workflow)

    def test_private_overlay_is_injected_before_four_stage_build(self):
        script = DIRECT_BUILD.read_text(encoding="utf-8")
        injection = script.index('cp -a "$PRIVATE_FILES/." "$BASE_DIR/files/"')
        build = script.index('bash "$BASE_DIR/bd.sh"')
        self.assertLess(injection, build)
        self.assertIn('04-configure.sh', (ROOT / "bd.sh").read_text(encoding="utf-8"))
        publisher = PUBLISH.read_text(encoding="utf-8")
        self.assertIn("MINISIGN_SECRET_KEY", publisher)
        self.assertIn("gh release create", publisher)

    def test_private_version_marker_is_written_before_rootfs_build(self):
        script = DIRECT_BUILD.read_text(encoding="utf-8")
        self.assertIn('date +%Y%m%d%H%M%S', script)
        self.assertIn('files/etc/myupdate/build-version', script)
        self.assertIn('echo "private_version=$PRIVATE_VERSION" >> "$GITHUB_OUTPUT"', script)
        self.assertLess(
            script.index('files/etc/myupdate/build-version'),
            script.index('bash "$BASE_DIR/bd.sh"'),
        )
        publisher = PUBLISH.read_text(encoding="utf-8")
        self.assertIn('etc/myupdate/build-version', publisher)
        self.assertIn('ROOTFS_VERSION" == "$PRIVATE_VERSION"', publisher)

    def test_original_upstream_partition_and_lan_defaults_are_captured_before_customization(self):
        script = DIRECT_BUILD.read_text(encoding="utf-8")
        helper = CAPTURE_DEFAULTS.read_text(encoding="utf-8")
        call = script.index("capture-private-build-defaults.py")
        build = script.index('bash "$BASE_DIR/bd.sh"')
        self.assertLess(call, build)
        self.assertIn('TARGET_KERNEL_PARTSIZE', helper)
        self.assertIn('TARGET_ROOTFS_PARTSIZE', helper)
        self.assertIn('config_generate', script)
        self.assertIn('"kernel_partsize_mib"', helper)
        self.assertIn('"rootfs_partsize_mib"', helper)
        self.assertIn('"lan_ip"', helper)

    def test_private_publisher_builds_locked_minisign_and_signs_ota_manifest(self):
        publisher = PUBLISH.read_text(encoding="utf-8")
        self.assertIn('MINISIGN_RELEASE', publisher)
        self.assertIn('sha256sum --check', publisher)
        self.assertIn('MINISIGN_SECRET_KEY', publisher)
        self.assertIn('"$MINISIGN_BIN" -S -W', publisher)
        self.assertIn('manifest.minisig', publisher)
        self.assertIn('tests/ota/validate_release.py', publisher)
        self.assertIn('MYLEDE_OTA_METADATA_V1', publisher)
        self.assertIn('gh release create "$TAG" "$OUT/$IMAGE_NAME" --repo "$PRIVATE_REPO"', publisher)
        self.assertIn('Private Release contract verified', publisher)
        self.assertIn('private_config_commit', publisher)

    def test_private_release_notes_link_short_commit_ids_and_minisign_release(self):
        publisher = PUBLISH.read_text(encoding="utf-8")
        self.assertIn('"mylede_repo": os.environ["GITHUB_REPOSITORY"]', publisher)
        self.assertIn('"private_config_repo": os.environ["PRIVATE_REPO"]', publisher)
        self.assertIn("MyLEDE 配置提交：[{meta['mylede_commit'][:7]}]", publisher)
        self.assertIn("私库配置提交：[{meta['private_config_commit'][:7]}]", publisher)
        self.assertIn("https://github.com/{meta['mylede_repo']}/commit/{meta['mylede_commit']}", publisher)
        self.assertIn("https://github.com/{meta['private_config_repo']}/commit/{meta['private_config_commit']}", publisher)
        self.assertIn("https://github.com/jedisct1/minisign/releases/tag/{meta['minisign_release']['version']}", publisher)
        self.assertNotIn("MyLEDE workflow commit", publisher)
        self.assertNotIn("LEDE：[{meta['lede_commit'][:7]}]", publisher)
        self.assertNotIn("SHA-256 {meta['minisign_release']['sha256']}", publisher)
    def test_manifest_keeps_partition_lan_source_and_compatibility_metadata(self):
        publisher = PUBLISH.read_text(encoding="utf-8")
        validator = (ROOT / "tests/ota/validate_release.py").read_text(encoding="utf-8")
        self.assertIn('"partition_layout"', publisher)
        self.assertIn('"upstream_defaults_mib"', publisher)
        self.assertIn('"lan_address"', publisher)
        self.assertIn('"source_repositories"', publisher)
        self.assertIn('"compatibility"', publisher)
        self.assertIn('"schema_version": 2', publisher)
        self.assertIn('manifest.get("schema_version") != 2', validator)
        self.assertIn('"uses_boot_part") is not True', validator)

    def test_source_lock_requires_expected_feeds_plugins_and_minisign_release(self):
        resolver = (ROOT / "scripts/resolve-local-source-lock.sh").read_text(encoding="utf-8")
        publisher = PUBLISH.read_text(encoding="utf-8")
        self.assertIn('("plugin:smartdns"', resolver)
        self.assertIn('("plugin:smartdns_webui"', resolver)
        self.assertIn('("plugin:luci_app_smartdns"', resolver)
        self.assertIn('("MINISIGN_RELEASE"', resolver)
        for required in (
            "LEDE", "feed:packages", "feed:luci", "feed:OpenClash",
            "plugin:smartdns", "plugin:smartdns_webui",
            "plugin:luci_app_smartdns", "MINISIGN_RELEASE",
        ):
            self.assertIn(required, publisher)

    def test_scheduled_and_blank_inputs_reuse_last_successful_private_defaults(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("id: build_params", workflow)
        self.assertIn("REQUESTED_KERNEL_PARTSIZE", workflow)
        self.assertIn("REQUESTED_ROOTFS_PARTSIZE", workflow)
        self.assertIn("REQUESTED_LAN_IP", workflow)
        self.assertIn('build-config/last-successful-partition-layout.json', workflow)
        self.assertIn('build-config/last-successful-lan-address.json', workflow)
        self.assertIn('partition.get("kernel_partsize_mib") or 256', workflow)
        self.assertIn('partition.get("rootfs_partsize_mib") or 4096', workflow)
        self.assertIn('lan_state.get("lan_ip") or "192.168.23.1"', workflow)
        self.assertIn("steps.build_params.outputs.kernel_partsize", workflow)
        self.assertIn("steps.build_params.outputs.rootfs_partsize", workflow)
        self.assertIn("steps.build_params.outputs.lan_ip", workflow)
        self.assertNotIn("inputs.kernel_partsize || '256'", workflow)
        self.assertNotIn("inputs.rootfs_partsize || '4096'", workflow)

    def test_successful_private_release_persists_partition_and_minisign_defaults(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        state = json.loads(
            (ROOT / "build-config/last-successful-partition-layout.json").read_text(encoding="utf-8")
        )
        for key in ("kernel_partsize_mib", "rootfs_partsize_mib"):
            self.assertIsInstance(state.get(key), int)
            self.assertNotIsInstance(state[key], bool)
            self.assertGreater(state[key], 0)
        self.assertIn("scripts/update-build-partition-defaults.py", workflow)
        self.assertIn("scripts/update-minisign-fallback.py", workflow)
        self.assertIn("build-config/last-successful-partition-layout.json", workflow)
        self.assertIn("minisign/versions.mk", workflow)
        self.assertIn("github.ref == 'refs/heads/test'", workflow)

    def test_build_and_signing_logs_are_not_persisted_or_published(self):
        direct = DIRECT_BUILD.read_text(encoding="utf-8")
        publisher = PUBLISH.read_text(encoding="utf-8")
        workflow = WORKFLOW.read_text(encoding="utf-8")
        # Temporary RUNNER_TEMP logs are allowed, but never published as artifacts.
        self.assertIn('PRIVATE_BUILD_LOG="$RUNNER_TEMP/private-direct-build.log"', direct)
        self.assertNotIn("upload-artifact", workflow)
        self.assertNotIn("private-direct-build.log", publisher)
        self.assertNotIn("RUN_ID:", workflow)
        self.assertNotIn("RUN_ATTEMPT:", workflow)

    def test_minisign_archive_validator_accepts_upstream_tag_archive_root_directory_entry(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            archive = Path(temp_dir) / "minisign-0.12.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                root = tarfile.TarInfo("minisign-0.12")
                root.type = tarfile.DIRTYPE
                tar.addfile(root)
                payload = b"fixture\n"
                child = tarfile.TarInfo("minisign-0.12/README.md")
                child.size = len(payload)
                tar.addfile(child, io.BytesIO(payload))
            names = validate_archive(str(archive), "0.12")
            self.assertEqual(names[0], "minisign-0.12")
            self.assertIn("minisign-0.12/README.md", names)

    def test_minisign_archive_validator_rejects_entries_outside_release_root(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            archive = Path(temp_dir) / "invalid.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                payload = b"unexpected\n"
                entry = tarfile.TarInfo("other/README.md")
                entry.size = len(payload)
                tar.addfile(entry, io.BytesIO(payload))
            with self.assertRaises(ValueError):
                validate_archive(str(archive), "0.12")


if __name__ == "__main__":
    unittest.main()
