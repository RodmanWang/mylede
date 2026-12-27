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

    def test_private_overlay_is_injected_before_custom_configuration_and_full_build(self):
        script = DIRECT_BUILD.read_text(encoding="utf-8")
        injection = script.index('cp -a "$PRIVATE_FILES/." "$BASE_DIR/files/"')
        first_stage = script.index("for stage in 01-check-env.sh")
        configure = script.index("04-configure.sh")
        prepare = script.index('bash "$BASE_DIR/scripts/07-build.sh" --prepare')
        compile_full = script.index('bash "$GITHUB_WORKSPACE/scripts/08-compile.sh"')
        self.assertLess(injection, first_stage)
        self.assertLess(first_stage, configure)
        self.assertLess(configure, prepare)
        self.assertLess(prepare, compile_full)
        for stage in (
            "01-check-env.sh", "02-update-source.sh", "03-update-feeds.sh",
            "04-configure.sh", "06-clean-build.sh",
        ):
            self.assertIn(stage, script)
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
            script.index("for stage in 01-check-env.sh"),
        )
        publisher = PUBLISH.read_text(encoding="utf-8")
        self.assertIn('etc/myupdate/build-version', publisher)
        self.assertIn('ROOTFS_VERSION" == "$PRIVATE_VERSION"', publisher)

    def test_original_upstream_partition_and_lan_defaults_are_captured_before_customization(self):
        script = DIRECT_BUILD.read_text(encoding="utf-8")
        helper = CAPTURE_DEFAULTS.read_text(encoding="utf-8")
        call = script.index("capture-private-build-defaults.py")
        configure = script.index("for stage in 01-check-env.sh")
        self.assertLess(call, configure)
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
        self.assertIn("https://github.com/RodmanWang/mylede/commit/{meta['mylede_commit']}", publisher)
        self.assertIn("https://github.com/{os.environ['PRIVATE_REPO']}/commit/{meta['private_config_commit']}", publisher)
        self.assertIn("{meta['minisign_release']['url']}/releases/tag/{meta['minisign_release']['version']}", publisher)

    def test_manifest_keeps_partition_lan_source_and_compatibility_metadata(self):
        publisher = PUBLISH.read_text(encoding="utf-8")
        validator = (ROOT / "tests/ota/validate_release.py").read_text(encoding="utf-8")
        self.assertIn('"partition_layout"', publisher)
        self.assertIn('"upstream_defaults_mib"', publisher)
        self.assertIn('"lan_address"', publisher)
        self.assertIn('"kernel_version": kernel_version', publisher)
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

    def test_kernel_version_blank_defaults_to_highest_available_x86_config(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        direct = DIRECT_BUILD.read_text(encoding="utf-8")
        configure = (ROOT / "scripts/04-configure.sh").read_text(encoding="utf-8")
        self.assertRegex(workflow, r"kernel_version:[\s\S]*?default: '(?:|[0-9]+(?:\.[0-9]+)+)'")
        self.assertIn("自动选择本次 LEDE x86 目录中最高可用版本", workflow)
        self.assertIn("也可手动指定其他可用版本", workflow)
        self.assertIn("KERNEL_VERSION: ${{ inputs.kernel_version }}", workflow)
        self.assertIn('export KERNEL_VERSION="${KERNEL_VERSION:-}"', direct)
        self.assertIn('kernel_version = os.environ.get("KERNEL_VERSION", "").strip()', configure)
        self.assertIn('selected = kernel_version or max(versions)[1]', configure)
        self.assertIn('x86_dir / f"config-{selected}"', configure)
        self.assertIn("当前可选：", configure)

    def test_scheduled_and_blank_inputs_reuse_last_successful_private_defaults(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("id: build_params", workflow)
        self.assertIn("REQUESTED_KERNEL_PARTSIZE", workflow)
        self.assertIn("REQUESTED_ROOTFS_PARTSIZE", workflow)
        self.assertIn("REQUESTED_LAN_IP", workflow)
        self.assertIn('build-config/last-successful-partition-layout.json', workflow)
        self.assertIn('build-config/last-successful-lan-address.json', workflow)
        self.assertIn('kernel_saved or kernel_upstream', workflow)
        self.assertIn('rootfs_saved or rootfs_upstream', workflow)
        self.assertIn('lan_saved or str(upstream_address)', workflow)
        self.assertIn('capture-private-build-defaults.py', workflow)
        self.assertIn('REQUESTED_KERNEL_PARTSIZE', workflow)
        self.assertIn('REQUESTED_ROOTFS_PARTSIZE', workflow)
        self.assertIn('REQUESTED_LAN_IP', workflow)
        self.assertIn('RFC1918 私有 IPv4 有效', workflow)
        self.assertIn("无历史记录时采用 LEDE 源码默认值", workflow)
        partition_state = json.loads(
            (ROOT / "build-config/last-successful-partition-layout.json").read_text(encoding="utf-8")
        )
        lan_state = json.loads(
            (ROOT / "build-config/last-successful-lan-address.json").read_text(encoding="utf-8")
        )
        self.assertRegex(
            workflow,
            rf"kernel_partsize:[\s\S]*?default: '{partition_state['kernel_partsize_mib']}'",
        )
        self.assertRegex(
            workflow,
            rf"rootfs_partsize:[\s\S]*?default: '{partition_state['rootfs_partsize_mib']}'",
        )
        self.assertRegex(
            workflow,
            rf"lan_ip:[\s\S]*?default: '{lan_state['lan_ip']}'",
        )
        self.assertNotRegex(workflow, r"kernel_partsize:[\s\S]*?default: ''")
        self.assertNotRegex(workflow, r"rootfs_partsize:[\s\S]*?default: ''")
        self.assertNotRegex(workflow, r"lan_ip:[\s\S]*?default: ''")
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
        updater = (ROOT / "scripts/update-build-partition-defaults.py").read_text(encoding="utf-8")
        self.assertIn('manifest.get("kernel_version")', updater)
        self.assertIn('dispatch_defaults["kernel_version"]', updater)
        self.assertIn("scripts/update-minisign-fallback.py", workflow)
        self.assertIn("build-config/last-successful-partition-layout.json", workflow)
        self.assertIn("minisign/versions.mk", workflow)
        self.assertIn("github.ref == 'refs/heads/main'", workflow)

    def test_build_and_signing_logs_are_not_persisted_or_published(self):
        direct = DIRECT_BUILD.read_text(encoding="utf-8")
        publisher = PUBLISH.read_text(encoding="utf-8")
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn("private-direct-build.log", direct)
        self.assertNotIn("tee -a", direct)
        self.assertNotIn("publish-private-build-diagnostics.sh", direct)
        self.assertNotIn("private-direct-build.log", publisher)
        self.assertNotIn("tee -a", publisher)
        self.assertNotIn("publish-private-build-diagnostics.sh", publisher)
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
