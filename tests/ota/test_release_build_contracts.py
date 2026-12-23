#!/usr/bin/env python3
"""Regression coverage for repository build/release contracts unaffected by MyUpdate rollback."""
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


class ReleaseBuildContractTests(unittest.TestCase):
    def test_build_records_upstream_defaults_and_effective_partition_sizes_with_source_commits(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        validator = (ROOT / "tests/ota/validate_release.py").read_text(encoding="utf-8")

        # The preparation script captures the pristine pinned-upstream Kconfig
        # defaults before applying the Actions overrides, then exposes them to
        # the workflow through the preparation step outputs.
        configure = (ROOT / "scripts/04-configure.sh").read_text(encoding="utf-8")
        self.assertIn('read("config/Config-images.in")', configure)
        self.assertIn('Capture the genuine pinned-upstream defaults BEFORE', configure)
        self.assertIn('b"TARGET_KERNEL_PARTSIZE"', configure)
        self.assertIn('b"TARGET_ROOTFS_PARTSIZE"', configure)
        self.assertIn('b"TARGET_x86" in item[1].split()', configure)
        self.assertIn('upstream_kernel_partsize=', configure)
        self.assertIn('upstream_rootfs_partsize=', configure)
        self.assertIn("id: prepare_scripts", workflow)
        self.assertIn("steps.prepare_scripts.outputs.upstream_kernel_partsize", workflow)
        self.assertIn("steps.prepare_scripts.outputs.upstream_rootfs_partsize", workflow)
        self.assertIn("id: partition_defaults", workflow)
        self.assertNotIn('source = Path("config/Config-images.in")', workflow)
        self.assertIn('"boot-part" in features.group(1).split()', workflow)
        self.assertIn("'partition_layout': {", workflow)
        self.assertIn("'partition_layout': meta['partition_layout']", workflow)
        self.assertIn("'schema_version': 2", workflow)
        self.assertIn('manifest.get("schema_version") != 2', validator)
        self.assertIn('"uses_boot_part") is not True', validator)


    def test_release_notes_display_effective_partition_layout_from_manifest(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn("mapfile -t PARTITION_VALUES", workflow)
        self.assertIn("release-input/manifest.json", workflow)
        self.assertIn('layout.get("kernel_partsize_mib")', workflow)
        self.assertIn('layout.get("rootfs_partsize_mib")', workflow)
        self.assertIn("本次固件内核分区大小：${KERNEL_PARTSIZE} MiB", workflow)
        self.assertIn("本次固件根文件系统分区大小：${ROOTFS_PARTSIZE} MiB", workflow)
        self.assertIn("UPSTREAM_KERNEL_PARTSIZE", workflow)
        self.assertIn("UPSTREAM_ROOTFS_PARTSIZE", workflow)

    def test_build_uses_last_successful_partition_values_for_auto_and_manual_runs(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        state = json.loads((ROOT / "build-config/last-successful-partition-layout.json").read_text(encoding="utf-8"))

        # The persisted values advance after successful releases, so validate
        # their schema and wiring rather than freezing one historical layout.
        for key in ("kernel_partsize_mib", "rootfs_partsize_mib"):
            self.assertIsInstance(state.get(key), int)
            self.assertNotIsInstance(state.get(key), bool)
            self.assertGreater(state[key], 0)
        # Historical input defaults are the last successful effective sizes.
        # Upstream defaults are independent metadata and may be absent until a
        # successful build records values captured from pristine Kconfig.
        upstream = state.get("upstream_defaults_mib")
        if upstream is not None:
            for key in ("kernel_partsize", "rootfs_partsize"):
                self.assertIsInstance(upstream.get(key), int)
                self.assertGreater(upstream[key], 0)

        for input_name, state_key in (
            ("kernel_partsize", "kernel_partsize_mib"),
            ("rootfs_partsize", "rootfs_partsize_mib"),
        ):
            block = re.search(
                rf"(?ms)^      {input_name}:\n(.*?)(?=^      [a-z_]+:|\Z)",
                workflow,
            )
            self.assertIsNotNone(block, f"missing workflow_dispatch input {input_name}")
            self.assertRegex(block.group(1), r"(?m)^        default: ''\s*$")

        self.assertIn("id: last_partition_defaults", workflow)
        self.assertIn("build-config/last-successful-partition-layout.json", workflow)
        self.assertIn('data.get("kernel_partsize_mib")', workflow)
        self.assertIn('data.get("rootfs_partsize_mib")', workflow)
        self.assertNotIn('data.get("upstream_defaults_mib")', workflow)
        self.assertIn('not isinstance(value, int) or isinstance(value, bool) or value <= 0', workflow)
        self.assertIn("steps.last_partition_defaults.outputs.kernel_partsize", workflow)
        self.assertIn("steps.last_partition_defaults.outputs.rootfs_partsize", workflow)
        self.assertIn("REQUESTED_KERNEL_PARTSIZE", workflow)
        self.assertIn("REQUESTED_ROOTFS_PARTSIZE", workflow)
        self.assertIn("LAST_KERNEL_PARTSIZE: ${{ steps.last_partition_defaults.outputs.kernel_partsize }}", workflow)
        self.assertIn("LAST_ROOTFS_PARTSIZE: ${{ steps.last_partition_defaults.outputs.rootfs_partsize }}", workflow)
        self.assertIn('upstream_default("TARGET_KERNEL_PARTSIZE")', workflow)
        self.assertIn('upstream_default("TARGET_ROOTFS_PARTSIZE")', workflow)
        self.assertIn("steps.detect.outputs.kernel_partsize", workflow)
        self.assertIn("steps.detect.outputs.rootfs_partsize", workflow)
        # Values written to GITHUB_OUTPUT are step outputs, not shell variables
        # in the current detect process. The fingerprint therefore needs an
        # explicit read-back before referencing KERNEL_PARTSIZE / ROOTFS_PARTSIZE.
        self.assertIn('KERNEL_PARTSIZE="$(awk -F= \'$1 == "kernel_partsize" { value=$2 } END { print value }\' "$GITHUB_OUTPUT")"', workflow)
        self.assertIn('ROOTFS_PARTSIZE="$(awk -F= \'$1 == "rootfs_partsize" { value=$2 } END { print value }\' "$GITHUB_OUTPUT")"', workflow)
        self.assertIn('[[ "$KERNEL_PARTSIZE" =~ ^[1-9][0-9]*$ ]] ||', workflow)
        self.assertIn('[[ "$ROOTFS_PARTSIZE" =~ ^[1-9][0-9]*$ ]] ||', workflow)
        self.assertLess(workflow.index('KERNEL_PARTSIZE="$(awk -F='),
                        workflow.index('FINGERPRINT="$(sha256sum'))
        self.assertNotIn("|| '256'", workflow)
        self.assertNotIn("|| '4096'", workflow)
        self.assertIn("LAN_IP: ${{ inputs.lan_ip || steps.last_lan_defaults.outputs.lan_ip }}", workflow)
        self.assertIn('requested = sys.argv[2].strip() or upstream', workflow)
        self.assertNotIn("needs.source_check.outputs.", workflow)
        self.assertIn("scripts/update-build-partition-defaults.py", workflow)
        self.assertIn("id: last_lan_defaults", workflow)
        self.assertIn("steps.last_lan_defaults.outputs.lan_ip", workflow)
        self.assertIn("LAN_IP: ${{ inputs.lan_ip || steps.last_lan_defaults.outputs.lan_ip }}", workflow)
        self.assertIn("build-config/last-successful-lan-address.json", workflow)
        self.assertIn('git push origin "HEAD:${GITHUB_REF}"', workflow)
        self.assertIn("contents: write", workflow)

    def test_manual_lan_default_persistence_accepts_empty_and_nonempty_defaults(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn("r\"        default: ')[^']*('\")", workflow)

        pattern = re.compile(
            r"(^      lan_ip:\n"
            r"        description: [^\n]*\n"
            r"        type: string\n"
            r"        required: false\n"
            r"        default: ')[^']*(')",
            re.MULTILINE,
        )
        for previous_default in ("", "192.168.1.1"):
            with self.subTest(previous_default=previous_default):
                source = (
                    "      lan_ip:\n"
                    "        description: LAN address\n"
                    "        type: string\n"
                    "        required: false\n"
                    f"        default: '{previous_default}'"
                )
                updated, count = pattern.subn(
                    lambda match: match.group(1) + "192.168.23.1" + match.group(2),
                    source,
                    count=1,
                )
                self.assertEqual(count, 1)
                self.assertIn("default: '192.168.23.1'", updated)

    def test_generated_partition_state_commit_does_not_invalidate_build_fingerprint(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn("fetch-depth: 0", workflow)
        self.assertIn("ci(build): remember last successful firmware partition layout", workflow)
        self.assertIn("MYLEDE_BUILD_COMMIT", workflow)


    def test_minisign_release_discovery_uses_git_not_github_rest_api(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('git -C "$MINISIGN_REPO" ls-remote --tags --refs origin', workflow)
        self.assertIn('MINISIGN_TAGS="$RUNNER_TEMP/minisign-tags.txt"', workflow)
        self.assertIn('No stable numeric minisign version tags were found via Git.', workflow)
        self.assertNotIn("api.github.com/repos/jedisct1/minisign/releases/latest", workflow)
        self.assertNotIn("MINISIGN_RELEASE_API", workflow)

    def test_minisign_repository_is_initialized_once_for_tag_archive_discovery(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertEqual(workflow.count('git init "$MINISIGN_REPO"'), 1)
        self.assertEqual(workflow.count('git -C "$MINISIGN_REPO" remote add origin "$MINISIGN_REPO_URL"'), 1)
        self.assertIn('MINISIGN_REPO_URL="$(cat "$RUNNER_TEMP/minisign-repository.txt")"', workflow)
        self.assertIn('github_git_url(minisign_source, "minisign")', workflow)
        self.assertNotIn('git -C "$MINISIGN_REPO" fetch --no-tags --depth=1 origin "refs/tags/${MINISIGN_VERSION}"', workflow)
        self.assertIn('MINISIGN_ARCHIVE_URL="https://github.com/jedisct1/minisign/archive/refs/tags/${MINISIGN_VERSION}.tar.gz"', workflow)
        self.assertNotIn('git -C "$MINISIGN_REPO" archive', workflow)

    def test_minisign_archive_validator_accepts_upstream_tag_archive_root_directory_entry(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            archive = Path(temp_dir) / "minisign-0.12.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                root = tarfile.TarInfo("minisign-0.12")
                root.type = tarfile.DIRTYPE
                tar.addfile(root)
                payload = b"fixture\\n"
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
                payload = b"unexpected\\n"
                entry = tarfile.TarInfo("other/README.md")
                entry.size = len(payload)
                tar.addfile(entry, io.BytesIO(payload))
            with self.assertRaises(ValueError):
                validate_archive(str(archive), "0.12")

    def test_minisign_upstream_tag_archive_is_reused_by_firmware_job(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('MINISIGN_ARCHIVE_URL="https://github.com/jedisct1/minisign/archive/refs/tags/${MINISIGN_VERSION}.tar.gz"', workflow)
        self.assertNotIn('git -C "$MINISIGN_REPO" archive --format=tar.gz', workflow)
        self.assertNotIn('git -C "$MINISIGN_GIT" archive --format=tar.gz', workflow)
        self.assertIn('SOURCE_ARCHIVE="$RUNNER_TEMP/minisign-source-lock/minisign-${MINISIGN_VERSION}.tar.gz"', workflow)
        self.assertIn('name: 下载预检阶段锁定的 Minisign 源码归档', workflow)
        self.assertIn('printf \'%s  %s\\n\' "$MINISIGN_SHA256" "$ARCHIVE" | sha256sum --check -', workflow)
        self.assertIn('cp "$SOURCE_ARCHIVE" "$ARCHIVE"', workflow)
        self.assertIn('source-lock-artifact/source-revisions.tsv', workflow)
        self.assertIn('shutil.copyfile(archive, artifact_dir / archive.name)', workflow)
        self.assertIn('hashlib.sha256(archive.read_bytes()).hexdigest()', workflow)
        self.assertIn('target = download_dir / archive.name', workflow)
        self.assertIn('shutil.copyfile(archive, target)', workflow)
        self.assertLess(workflow.index('path: /home/ubuntu/dl'), workflow.index('已安装并校验预检阶段锁定的 minisign 源码归档'))
        validator = (ROOT / "scripts/validate_minisign_archive.py").read_text(encoding="utf-8")
        self.assertIn(
            'python3 scripts/validate_minisign_archive.py "$MINISIGN_ARCHIVE" "$MINISIGN_VERSION"',
            workflow,
        )
        self.assertIn('tarfile.open(archive, "r:gz")', validator)

    def test_source_lock_validates_git_commits_and_minisign_archive_digest_separately(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('expected_length = 64 if name == "MINISIGN_RELEASE" else 40', workflow)
        self.assertIn('rf"[0-9a-f]{{{expected_length}}}"', workflow)
        self.assertIn('kind = "SHA-256 digest" if name == "MINISIGN_RELEASE" else "Git commit SHA"', workflow)

    def test_build_reads_pinned_feeds_config_from_git_not_raw_cdn(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('LEDE_REF="$(git ls-remote --symref "$LEDE_URL" HEAD', workflow)
        self.assertIn('LEDE_BRANCH="${LEDE_REF#refs/heads/}"', workflow)
        self.assertIn('clone --depth=1 --single-branch --branch "$LEDE_BRANCH" "$LEDE_URL"', workflow)
        self.assertIn('FEEDS_FILE="$LEDE_PREFLIGHT_REPO/feeds.conf.default"', workflow)
        self.assertIn('fetch --no-tags --depth=1 origin "$LEDE_COMMIT"', workflow)
        self.assertNotIn('https://raw.githubusercontent.com/coolsnowwolf/lede/', workflow)
        self.assertIn("LEDE_PREFLIGHT_REPO", workflow)
        self.assertLess(workflow.index('clone --depth=1 --single-branch --branch "$LEDE_BRANCH" "$LEDE_URL"'), workflow.index('git ls-remote "$repo_url" "$repo_ref"'))

    def test_upstream_plugin_repositories_are_derived_from_package_recipes(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('make_value("smartdns/Makefile", "PKG_SOURCE_URL")', workflow)
        self.assertIn('make_value("smartdns/Makefile", "SMARTDNS_WEBUI_SOURCE_URL")', workflow)
        self.assertIn('make_value("luci-app-smartdns/Makefile", "PKG_SOURCE_URL")', workflow)
        self.assertIn('scripts/03-update-feeds.sh', workflow)
        self.assertNotIn("add('plugin:smartdns', 'https://github.com/", workflow)


    def test_release_metadata_uses_locked_repository_urls_and_refs(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('outputs[f"{output_name}_url"] = url', workflow)
        self.assertIn('outputs[f"{output_name}_ref"] = ref', workflow)
        self.assertIn('outputs["lede_url"] = locked["LEDE"][0]', workflow)
        self.assertIn("'source_repositories': source_repositories", workflow)
        self.assertIn("meta['source_repositories'].values()", workflow)
        self.assertIn("OPENCLASH_SOURCE_REF", workflow)
        self.assertIn("SMARTDNS_SOURCE_REF", workflow)
        self.assertNotIn("'coolsnowwolf/lede': {", workflow)
        self.assertNotIn("'pymumu/smartdns': {", workflow)
        self.assertNotIn("'dev (preflight-locked)'", workflow)
        self.assertNotIn("https://github.com/vernesong/OpenClash/commit/", workflow)


if __name__ == "__main__":
    unittest.main()
