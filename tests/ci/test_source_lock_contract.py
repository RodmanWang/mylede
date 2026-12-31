#!/usr/bin/env python3
"""Static contracts for local source locking and release provenance."""
from pathlib import Path
import hashlib
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SourceLockContractTests(unittest.TestCase):
    def test_local_feed_flow_generates_lock_when_actions_lock_is_absent(self):
        script = (ROOT / "scripts/03-update-feeds.sh").read_text(encoding="utf-8")
        self.assertIn('bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$MYLEDE_SOURCE_LOCK"', script)
        self.assertIn('done < "$MYLEDE_SOURCE_LOCK"', script)
        self.assertIn('while IFS=$', script)

    def test_local_resolver_uses_package_recipe_urls_and_openclash_ref(self):
        script = (ROOT / "scripts/resolve-local-source-lock.sh").read_text(encoding="utf-8")
        self.assertIn('"PKG_SOURCE_URL"', script)
        self.assertIn('"SMARTDNS_WEBUI_SOURCE_URL"', script)
        self.assertIn('f"refs/heads/{branch}"', script)
        self.assertIn('"MINISIGN_RELEASE"', script)
        self.assertIn('"--tags", "--refs"', script)
        self.assertIn('"sha256sum"', script)
        self.assertIn('archive_url = f"{archive_base_url}/{minisign_version}.tar.gz"', script)
        self.assertIn('git", "ls-remote"', script)

    def test_local_resolver_writes_plugin_feed_and_minisign_locks(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            (root / "scripts").mkdir()
            (root / "smartdns").mkdir()
            (root / "luci-app-smartdns").mkdir()
            (root / "minisign").mkdir()
            lede = root / "lede"
            (lede / ".git").mkdir(parents=True)
            (root / "scripts/resolve-local-source-lock.sh").write_text(
                (ROOT / "scripts/resolve-local-source-lock.sh").read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            (root / "scripts/03-update-feeds.sh").write_text(
                "OPENCLASH_FEED='src-git OpenClash https://github.com/vernesong/OpenClash.git;dev'\n",
                encoding="utf-8",
            )
            (root / "smartdns/Makefile").write_text(
                "PKG_SOURCE_URL:=https://github.com/pymumu/smartdns.git\n"
                "SMARTDNS_WEBUI_SOURCE_URL:=https://github.com/pymumu/smartdns-webui.git\n",
                encoding="utf-8",
            )
            (root / "luci-app-smartdns/Makefile").write_text(
                "PKG_SOURCE_URL:=https://github.com/pymumu/luci-app-smartdns.git\n",
                encoding="utf-8",
            )
            (root / "minisign/Makefile").write_text(
                "PKG_SOURCE_URL:=https://github.com/jedisct1/minisign/archive/refs/tags\n",
                encoding="utf-8",
            )

            fake_bin = root / "bin"
            fake_bin.mkdir()
            git_script = fake_bin / "git"
            git_script.write_text("""#!/usr/bin/env python3
import sys
args = sys.argv[1:]
sha = 'a' * 40
if args[:2] == ['remote', 'get-url']:
    print('https://github.com/coolsnowwolf/lede.git')
elif args[:2] == ['rev-parse', 'HEAD']:
    print(sha)
elif args[:2] == ['branch', '--show-current']:
    print('main')
elif args and args[0] == 'ls-remote':
    if args[1:3] == ['--tags', '--refs']:
        print('b' * 40 + '\trefs/tags/0.11')
        print('c' * 40 + '\trefs/tags/0.12')
    else:
        print(sha + '\\t' + args[2])
else:
    raise SystemExit('unexpected git arguments: ' + repr(args))
""", encoding="utf-8")
            git_script.chmod(0o755)
            curl_script = fake_bin / "curl"
            curl_script.write_text("""#!/usr/bin/env python3
import pathlib, sys
args = sys.argv[1:]
out = pathlib.Path(args[args.index('-o') + 1])
out.write_bytes(b'fixture minisign archive')
""", encoding="utf-8")
            curl_script.chmod(0o755)

            output = root / "source-revisions.tsv"
            env = dict(os.environ)
            env["PATH"] = str(fake_bin) + os.pathsep + env["PATH"]
            result = subprocess.run(
                ["bash", str(root / "scripts/resolve-local-source-lock.sh"), str(lede), str(output)],
                check=False, env=env, capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            rows = [line.split("\t") for line in output.read_text(encoding="utf-8").splitlines()]
            locked = {row[0]: row[1:] for row in rows}
            self.assertEqual(locked["plugin:smartdns"][1], "HEAD")
            self.assertEqual(locked["plugin:smartdns_webui"][1], "HEAD")
            self.assertEqual(locked["plugin:luci_app_smartdns"][1], "HEAD")
            self.assertEqual(locked["feed:OpenClash"][1], "refs/heads/dev")
            self.assertEqual(locked["MINISIGN_RELEASE"][1], "0.12")
            self.assertEqual(locked["MINISIGN_RELEASE"][2], hashlib.sha256(b"fixture minisign archive").hexdigest())

    def test_four_stage_pipeline_and_compile_are_consolidated(self):
        bd = (ROOT / "bd.sh").read_text(encoding="utf-8")
        feeds = (ROOT / "scripts/03-update-feeds.sh").read_text(encoding="utf-8")
        configure = (ROOT / "scripts/04-configure.sh").read_text(encoding="utf-8")

        for stage in ("01-check-env.sh", "02-update-source.sh",
                      "03-update-feeds.sh", "04-configure.sh"):
            self.assertIn(stage, bd)
        self.assertNotIn("06-clean-build.sh", bd)
        self.assertNotIn("07-build.sh", bd)
        self.assertIn("git reset --hard HEAD", feeds)
        self.assertIn("git clean -fdx", feeds)
        self.assertIn("./scripts/feeds update -a", feeds)
        self.assertIn("resolve-local-source-lock.sh", feeds)
        self.assertIn("./scripts/feeds install -a", configure)
        self.assertGreaterEqual(configure.count("make defconfig"), 2)
        self.assertIn('make V=s -j"$JOBS" -l6', configure)
        self.assertIn("make V=s -j1 -l6", configure)

    def test_build_and_publisher_share_the_package_source_lock_path(self):
        build = (ROOT / ".github/ci/build-private-direct-test.sh").read_text(encoding="utf-8")
        publisher = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        self.assertIn('export MYLEDE_SOURCE_LOCK="$BASE_DIR/source-revisions.tsv"', build)
        self.assertIn('LOCK_FILE="/home/ubuntu/source-revisions.tsv"', publisher)

    def test_minisign_fallback_updates_only_after_successful_private_release(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        publisher = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        update = workflow.index("scripts/update-minisign-fallback.py")
        commit = workflow.index('git commit -m "ci(build): remember last successful private firmware layout"')
        self.assertIn("if: success() && (github.ref == 'refs/heads/main' || github.ref == 'refs/heads/test')", workflow)
        self.assertLess(update, commit)
        self.assertIn('"$RUNNER_TEMP/private-release/manifest.json" minisign/Makefile minisign/versions.mk', workflow)
        self.assertIn("git add build-config/last-successful-partition-layout.json .github/workflows/build.yml minisign/Makefile minisign/versions.mk", workflow)
        self.assertIn('PRIVATE_REPO: RodmanWang/mylede-c', workflow)
        self.assertIn("secrets.PERSON_TOKEN", workflow)
        self.assertIn('gh release create "$TAG" "$OUT/$IMAGE_NAME" --repo "$PRIVATE_REPO"', publisher)

    def test_kernel_version_uses_latest_manifest_then_kernel_patchver(self):
        resolver = (ROOT / "scripts/resolve-kernel-version.py").read_text(encoding="utf-8")
        capture = (ROOT / ".github/ci/capture-private-build-defaults.py").read_text(encoding="utf-8")
        publisher = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        updater = (ROOT / "scripts/update-build-partition-defaults.py").read_text(encoding="utf-8")
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        self.assertIn('manifest.get("kernel_version"', resolver)
        self.assertIn("KERNEL_PATCHVER", resolver)
        self.assertIn('"kernel_version": kernel_matches[0]', capture)
        self.assertIn('"kernel_version": kernel_version', publisher)
        self.assertIn('"upstream_kernel_version": upstream_kernel_version', publisher)
        self.assertIn('kernel_version = manifest.get("kernel_version")', updater)
        self.assertIn("steps.kernel_params.outputs.kernel_version", workflow)
        self.assertIn('git push origin "HEAD:$TARGET_BRANCH"', workflow)
        self.assertIn('releases/latest', workflow)
        self.assertNotIn("最高可用版本", workflow)

    def test_lede_sync_fallback_prefers_configured_upstream(self):
        script = (ROOT / "scripts/02-update-source.sh").read_text(encoding="utf-8")
        self.assertIn("'@{upstream}'", script)
        self.assertIn('LEDE_REMOTE="${LEDE_UPSTREAM%%/*}"', script)
        self.assertIn('git fetch "$LEDE_REMOTE"', script)

    def test_minisign_provenance_is_written_to_signed_manifest(self):
        publisher = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        validator = (ROOT / "tests/ota/validate_release.py").read_text(encoding="utf-8")
        self.assertIn('"minisign_release": {"url": minisign["url"]', publisher)
        self.assertIn('"minisign_release": meta["minisign_release"]', publisher)
        self.assertIn('manifest.get("minisign_release")', validator)
        self.assertIn('minisign.get("sha256", "")', validator)

    def test_release_job_builds_minisign_from_locked_upstream_archive(self):
        publisher = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        self.assertIn('MINISIGN_RELEASE', publisher)
        self.assertIn('MINISIGN_VERSION=', publisher)
        self.assertIn('MINISIGN_SHA=', publisher)
        self.assertIn('sha256sum --check -', publisher)
        self.assertIn('cmake --build "$MINISIGN_BUILD"', publisher)
        self.assertIn('cmake --install "$MINISIGN_BUILD"', publisher)
        self.assertIn('"$MINISIGN_BIN" -S -W', publisher)
        self.assertIn('"$MINISIGN_BIN" -V', publisher)
        self.assertIn('MINISIGN_SECRET_KEY', publisher)
        self.assertNotIn('apt-get install -y minisign', publisher)

    def test_private_release_verifies_locked_plugin_archives(self):
        publisher = (ROOT / ".github/ci/publish-private-firmware-direct.sh").read_text(encoding="utf-8")
        self.assertIn("verify-plugin-source-archives.py", publisher)
        self.assertIn('"$LOCK_FILE" /home/ubuntu/dl "$PLUGIN_SOURCE_VERIFICATION"', publisher)
        self.assertIn("Private plugin source archives verified:", publisher)

if __name__ == "__main__":
    unittest.main()
