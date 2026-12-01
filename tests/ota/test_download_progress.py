#!/usr/bin/env python3
"""Contract tests for live MyUpdate firmware download progress."""
import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from validate_minisign_archive import validate_archive


ROOT = Path(__file__).resolve().parents[2]
VIEW = ROOT / "luci-app-myupdate/htdocs/luci-static/resources/view/myupdate/index.js"
RPC = ROOT / "luci-app-myupdate/root/usr/share/rpcd/ucode/myupdate.uc"
TASK = ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/task.sh"
API = ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/github-api.sh"
DOWNLOADER = ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/github-download-asset.sh"


class DownloadProgressContractTests(unittest.TestCase):
    def test_download_task_passes_manifest_size_to_asset_downloader(self):
        source = TASK.read_text(encoding="utf-8")
        self.assertIn('"$R/firmware.bin" "$SIZE"', source)
        self.assertIn("write_status verifying", source)

    def test_rpc_stale_lock_cleanup_preserves_last_status_instead_of_returning_idle(self):
        rpc = RPC.read_text(encoding="utf-8")
        stale = rpc.split("if ((owner != '' && !owner_alive && !task_alive)", 1)[1].split("\n\t\t}", 1)[0]
        self.assertIn("stale_status_result(status)", stale)
        self.assertNotIn("fs.unlink(STATUS)", stale)
        self.assertIn("最后阶段：", rpc.split("function stale_status_result(status)", 1)[1])
        self.assertNotIn("return idle_status(", stale)

    def test_download_uses_aria2_with_eight_parallel_connections(self):
        source = DOWNLOADER.read_text(encoding="utf-8")
        self.assertIn("aria2c", source)
        self.assertIn("--split=8", source)
        self.assertIn("--max-connection-per-server=8", source)
        self.assertIn("--min-split-size=1M", source)
        self.assertIn("--max-tries=5 --retry-wait=2", source)
        self.assertIn("--check-certificate=true", source)
        self.assertIn("ACTUAL_SIZE", source)
        self.assertIn('[ -e "$R/cancel" ]', source)
        self.assertNotIn("curl --fail -sS --location", source)
        # printf must emit a real newline, not the two literal characters \\ and n.
        self.assertIn('"task_id":"%s"', source)
        self.assertIn('"estimated":true', source)
        self.assertIn('"estimated":false', source)
        self.assertIn('aria2-console.log', source)
        self.assertIn("grep -Eo '[0-9]{1,3}%'", source)
        transfer_loop = source.split('while kill -0 "$PIDS" 2>/dev/null; do', 1)[1].split('\n\tdone', 1)[0]
        self.assertNotIn('wc -c < "$T/file"', transfer_loop)

    def test_package_declares_aria2_runtime_dependency(self):
        makefile = (ROOT / "luci-app-myupdate/Makefile").read_text(encoding="utf-8")
        self.assertIn("+curl", makefile)
        self.assertIn("+aria2", makefile)
        build = (ROOT / "scripts/build-myupdate-package.sh").read_text(encoding="utf-8")
        self.assertIn("'aria2_*.ipk'", build)
        self.assertIn("'aria2-openssl_*.ipk'", build)

    def test_status_poll_does_not_overwrite_last_good_state_with_empty_rpc_result(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("typeof st.state != 'string' || !st.state", source)
        self.assertIn("return status;", source)
        self.assertIn("Keep displaying the last known backend state", source)

    def test_manual_upload_handoff_timeout_counts_missing_task_identity(self):
        view = VIEW.read_text(encoding="utf-8")
        poll = view.split("poll.add(function() {", 1)[1].split("}, 3);", 1)[0]
        self.assertIn("manualUploadPending && !manualUploadTaskObserved && !st.busy", poll)
        self.assertIn("(!expectedTaskId || st.task_id != expectedTaskId)", poll)
        self.assertIn("manualUploadWaitPolls >= 5", poll)
        self.assertNotIn("st.action != 'upload' && st.state != 'cancelled'", poll)

    def test_rpc_ignores_progress_without_an_exact_current_task_id(self):
        rpc = RPC.read_text(encoding="utf-8")
        guard = "if (progress.task_id != null && status.task_id != null && progress.task_id == status.task_id)"
        self.assertIn(guard, rpc)
        self.assertNotIn("progress.task_id == null || status.task_id == null", rpc)

    def test_rpc_exposes_progress_and_luci_renders_it(self):
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("status.download_percent = progress.percent", rpc)
        self.assertIn("progress.task_id == status.task_id", rpc)
        self.assertIn("progressFill.style.width = percent + '%'", view)
        self.assertIn("formatBytes(s.downloaded_bytes)", view)
        self.assertIn("myupdate-status-panel", view)
        self.assertIn("myupdate-status-message", view)
        self.assertIn("myupdate-status-overview", view)
        self.assertIn("myupdate-settings-heading", view)
        self.assertIn("myupdate-actions-final", view)
        self.assertIn("state-error", view)
        self.assertIn("识别并转换", view)


    def test_metadata_stages_are_sequential_and_fail_fast(self):
        source = TASK.read_text(encoding="utf-8")
        self.assertIn("Release 已获取，正在下载 Manifest", source)
        self.assertIn("Manifest 已下载，正在下载签名", source)
        self.assertIn('run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$MANIFEST_ID"', source)
        self.assertIn('run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$SIGNATURE_ID"', source)
        self.assertNotIn("MANIFEST_PID", source)
        self.assertNotIn("SIGNATURE_PID", source)
        self.assertIn("verify-manifest.sh", source)
        self.assertIn("CHILD_PIDS", source)

    def test_metadata_timeouts_are_bounded_without_shortening_firmware_download(self):
        api = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/github-api.sh").read_text(encoding="utf-8")
        downloader = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/github-download-asset.sh").read_text(encoding="utf-8")
        self.assertIn("--connect-timeout 10 --max-time 120", api)
        self.assertIn("--retry 2 --retry-delay 2 --retry-max-time 300", api)
        self.assertIn("--retry 3 --retry-delay 2 --retry-max-time 600", downloader)
        self.assertIn("--connect-timeout 10 --max-time 300", downloader)
        self.assertIn("--max-tries=5 --retry-wait=2 --connect-timeout=10 --timeout=30", downloader)
        self.assertIn("--split=8 --max-connection-per-server=8", downloader)


    def test_manual_actions_cannot_replace_active_or_queued_tasks(self):
        rpc = RPC.read_text(encoding="utf-8")
        task = TASK.read_text(encoding="utf-8")
        self.assertIn("let active = fs.access(LOCK) === true", rpc)
        self.assertIn("已有任务正在执行", rpc)
        self.assertIn("已有任务（' + queued_action + '）正在排队", rpc)
        self.assertNotIn("cancel_active", rpc)
        self.assertNotIn("replace\\n", rpc)
        self.assertIn("status.action == 'upgrade'", rpc)
        self.assertIn("cancel_if_requested()", task)
        self.assertIn('"action":"%s"', task)
        self.assertIn('write_status cancelled', task)

    def test_manual_upload_is_verified_against_the_signed_release_manifest(self):
        task = TASK.read_text(encoding="utf-8")
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        acl = (ROOT / "luci-app-myupdate/root/usr/share/rpcd/acl.d/luci-app-myupdate.json").read_text(encoding="utf-8")
        self.assertIn("check|download|upload|upgrade", task)
        self.assertIn('LOCAL_IMAGE="$LOCAL_UPLOAD_IMAGE"', task)
        self.assertIn('verify-image.sh "$LOCAL_IMAGE" "$HASH" "$SIZE"', task)
        self.assertIn('mv "$LOCAL_IMAGE" "$R/firmware.bin"', task)
        self.assertIn("start_upload: { args: { upload_id: 'String' }", rpc)
        self.assertIn("discard_upload: { args: { upload_id: 'String' }", rpc)
        self.assertIn("REQUEST_UPLOAD_ID", (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8"))
        self.assertIn("callUpload", view)
        self.assertIn("ui.uploadFile('/tmp/myupdate/manual-upload-' + manualUploadId + '.bin'", view)
        self.assertIn("callUpload(manualUploadId)", view)
        self.assertIn("callDiscardUpload(manualUploadId)", view)
        self.assertIn("var uploadProgressText = document.createTextNode('')", view)
        self.assertIn("myupdate-upload-progress", view)
        self.assertIn("manualUploadPending && expectedTaskId", view)
        self.assertIn("st.task_id == expectedTaskId && !st.busy", view)
        self.assertIn("manualUploadWaitPolls >= 5", view)
        self.assertIn("printf '%s\\n' \"$ASSET\" > \"$R/image-name\"", task)
        self.assertLess(view.index("myupdate-manual-upload-button"), view.index("myupdate-upgrade-button"))
        acl_data = json.loads(acl)
        self.assertEqual(acl_data["luci-app-myupdate"]["write"]["cgi-io"], ["upload"])
        self.assertEqual(acl_data["luci-app-myupdate"]["write"]["file"]["/tmp/myupdate/manual-upload-*.bin"], ["write"])

    def test_service_stop_cancels_download_and_scheduler_recovers_orphaned_locks(self):
        init = (ROOT / "luci-app-myupdate/root/etc/init.d/myupdate").read_text(encoding="utf-8")
        scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
        task = TASK.read_text(encoding="utf-8")
        rpc = RPC.read_text(encoding="utf-8")
        self.assertIn("stop_service()", init)
        self.assertIn('touch "$R/cancel"', init)
        self.assertIn('if [ "$STATE" = upgrading ]; then', init)
        self.assertIn('*sysupgrade*', init)
        self.assertIn('while kill -0 "$PID" 2>/dev/null; do sleep 2; done', init)
        self.assertIn('TASK_CMD="$(tr', init)
        self.assertNotIn('kill -TERM "$PID"', init)
        self.assertIn('if [ "$STATE" = upgrading ]; then', init)
        self.assertNotIn('[ "$ACTION" != upgrade ]', init)
        self.assertIn('recover_stale_task()', scheduler)
        self.assertIn('kill -0 "$OWNER"', scheduler)
        self.assertIn('rm -rf "$R/task.lock" "$R/dispatch"', scheduler)
        self.assertIn('task.pid', task)
        self.assertIn("trap 'exit 143' HUP INT TERM", task)
        self.assertIn("function clear_stale_runtime()", rpc)
        self.assertIn("任务进程已结束，但未收到完成状态", rpc)
        self.assertIn("status.state = 'error'", rpc)
        self.assertNotIn("return idle_status('后台任务已停止，状态已重置", rpc)

    def test_scheduler_claims_requests_atomically_before_dispatch(self):
        scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
        self.assertIn('CLAIM_DIR="$R/dispatch"', scheduler)
        self.assertIn('mv "$REQUEST_DIR" "$CLAIM_DIR"', scheduler)
        self.assertIn('rm -rf "$CLAIM_DIR"', scheduler)
        self.assertLess(scheduler.index('mkdir "$R/task.lock"'), scheduler.index('mv "$REQUEST_DIR" "$CLAIM_DIR"'))
        self.assertIn('MYUPDATE_LOCK_HELD=1 "$TASK_SCRIPT"', scheduler)
        self.assertIn('LOCK_HELD="${MYUPDATE_LOCK_HELD:-0}"', (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/task.sh").read_text(encoding="utf-8"))

    def test_rpc_reports_requests_during_scheduler_handoff_as_queued(self):
        rpc = RPC.read_text(encoding="utf-8")
        self.assertIn("let pending_action = trim(fs.readfile(REQUEST + '/action')", rpc)
        self.assertIn("fs.readfile(RUNTIME + '/dispatch/action')", rpc)
        self.assertIn("status.state = 'queued'", rpc)
        self.assertIn("status.action = pending_action", rpc)
        self.assertIn("pending_action == '' && (status.busy === true", rpc)
        self.assertIn("let queued_action = trim(fs.readfile(REQUEST + '/action')", rpc)
        self.assertIn("queued_action != ''", rpc)

    def test_download_progress_reports_transfer_without_range_probe_stage(self):
        downloader = DOWNLOADER.read_text(encoding="utf-8")
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn('DOWNLOAD_PHASE=downloading', downloader)
        self.assertIn('"phase":"%s"', downloader)
        self.assertIn('status.download_phase = progress.phase', rpc)
        self.assertNotIn('DOWNLOAD_PHASE=probing', downloader)
        self.assertNotIn("正在探测下载服务器能力", view)

    def test_luci_uses_embedded_auto_dismissing_notices(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("myupdate-inline-notice", source)
        self.assertIn("}, 3000);", source)
        self.assertIn("submitTask(callCheck, _('检查任务启动失败'), 'check')", source)
        self.assertIn("submitTask(callDownload, _('下载并验证任务启动失败'), 'download')", source)
        self.assertIn("submitTask(callUpgrade, _('升级任务启动失败，请先下载并验证固件'), 'upgrade')", source)
        self.assertNotIn("ui.addNotification", source)

    def test_filesystem_browser_is_server_side_and_filters_symlinks_and_virtual_paths(self):
        rpc = RPC.read_text(encoding="utf-8")
        self.assertIn("list_keep_paths: { args: { path: 'String' }", rpc)
        self.assertIn("fs.lsdir(path)", rpc)
        self.assertIn("fs.lstat(child)", rpc)
        self.assertIn("fs.realpath(child) == child", rpc)
        self.assertIn("blocked_keep_path(child)", rpc)
        self.assertIn("info.type != 'directory' && info.type != 'file'", rpc)

    def test_keep_paths_must_exist_and_must_not_resolve_through_symlinks(self):
        rpc = RPC.read_text(encoding="utf-8")
        backup = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/prepare-sysupgrade-backup.sh").read_text(encoding="utf-8")
        self.assertIn("info.type != 'file' && info.type != 'directory'", rpc)
        self.assertIn("resolved != path", rpc)
        self.assertIn('[ -L "$path" ]', backup)
        self.assertIn('readlink -f "$path"', backup)
        self.assertIn('Refusing special custom sysupgrade path', backup)

    def test_downgrade_is_staged_as_a_standard_form_flag(self):
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("allow_downgrade: 1", rpc)
        self.assertIn("args.allow_downgrade != '0' && args.allow_downgrade != '1'", rpc)
        self.assertIn("s.option(form.Flag, 'allow_downgrade'", view)
        self.assertIn("点击“保存并应用”后生效", view)
        self.assertNotIn("set_allow_downgrade", view)

    def test_keep_path_input_is_two_rows_and_uses_filesystem_browser(self):
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("'rows': '2'", view)
        self.assertIn("loadDirectory('/')", view)
        self.assertIn("myupdate-browser-entry", view)
        self.assertIn("myupdate-browser-add", view)
        self.assertNotIn("从常用固件目录中选择", view)
        self.assertNotIn("/.uuplugin_uuid", view)


    def test_downgrade_has_no_immediate_commit_rpc_and_uses_unified_save(self):
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        acl = (ROOT / "luci-app-myupdate/root/usr/share/rpcd/acl.d/luci-app-myupdate.json").read_text(encoding="utf-8")
        self.assertIn("out.allow_downgrade = c.get(CONFIG, 'main', 'allow_downgrade') ?? '0';", rpc)
        self.assertIn("allow_downgrade: 1", rpc)
        self.assertNotIn("function set_allow_downgrade(args)", rpc)
        self.assertNotIn("set_allow_downgrade", view)
        self.assertNotIn('"set_allow_downgrade"', acl)
        self.assertIn("s.option(form.Flag, 'allow_downgrade'", view)
        self.assertNotIn("downgradeLabel", view)

    def test_luci_compacts_key_and_keep_path_controls_without_inserting_newlines(self):
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("replace(/\\r?\\n$/, '')", view)
        self.assertIn("keyInput.addEventListener('blur'", view)
        self.assertIn("max-width:560px", view)
        self.assertIn("overflow-wrap:anywhere", view)
        self.assertIn("max-width:680px", view)
        self.assertIn("function onOutsideBrowserClick(ev)", view)
        self.assertIn("document.addEventListener('click', onOutsideBrowserClick)", view)
        self.assertIn("document.removeEventListener('click', onOutsideBrowserClick)", view)

    def test_upgrade_action_follows_download_and_verify_in_same_primary_row(self):
        view = VIEW.read_text(encoding="utf-8")
        row = view.split("myupdate-actions-primary", 1)[1].split("myupdate-downgrade-row", 1)[0]
        self.assertLess(row.index("下载并验证"), row.index("执行升级"))


    def test_myupdate_hero_does_not_stick_over_scrolled_page_content(self):
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("E('div', { 'class': 'myupdate-hero' }", view)
        self.assertIn(".myupdate-hero{position:static!important", view)
        self.assertNotIn("#header,#mainmenu,.navbar,.mainmenu{position:relative;z-index:10000}", view)
        self.assertNotIn(".dropdown-menu{z-index:10001}", view)


    def test_allow_downgrade_defaults_to_disabled_in_shipped_uci_and_rpc(self):
        config = (ROOT / "luci-app-myupdate/root/etc/config/myupdate").read_text(encoding="utf-8")
        rpc = RPC.read_text(encoding="utf-8")
        self.assertIn("option allow_downgrade '0'", config)
        self.assertIn("out.allow_downgrade = c.get(CONFIG, 'main', 'allow_downgrade') ?? '0';", rpc)

    def test_download_checks_tmp_space_and_upgrade_checks_partition_layout(self):
        task = TASK.read_text(encoding="utf-8")
        verifier = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/verify-manifest.sh").read_text(encoding="utf-8")
        checker = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/check-partition-layout.sh").read_text(encoding="utf-8")
        self.assertIn("KERNEL_PARTSIZE=\"$(sed -n '6p' \"$R/verified-manifest.txt\")\"", task)
        self.assertEqual(task.count('check-partition-layout.sh "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE"'), 1)
        download_branch = task.split("write_status downloading", 1)[1].split('if [ "$ACTION" = download ]; then', 1)[0]
        self.assertIn('df -Pk /tmp', download_branch)
        self.assertIn('NEED_KB=$(( (SIZE + 1023) / 1024 + 32768 ))', download_branch)
        self.assertNotIn('check-partition-layout.sh', download_branch)
        self.assertLess(task.index('sysupgrade -T "$R/firmware.bin"'), task.index('check-partition-layout.sh "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE"'))
        self.assertIn("get '@.partition_layout.kernel_partsize_mib'", verifier)
        self.assertIn("get '@.partition_layout.rootfs_partsize_mib'", verifier)
        self.assertIn("get '@.partition_layout.uses_boot_part'", verifier)
        self.assertIn('[ "$KERNEL_SECTORS" -ge "$KERNEL_REQUIRED_SECTORS" ]', checker)
        self.assertIn('[ "$ROOTFS_SECTORS" -ge "$ROOTFS_REQUIRED_SECTORS" ]', checker)
        self.assertIn('awk \'$2 == "/rom"', checker)
        self.assertNotIn("\\\\${", checker)

    def test_build_records_upstream_defaults_and_effective_partition_sizes_with_source_commits(self):
        workflow = (ROOT / ".github/workflows/build.yml").read_text(encoding="utf-8")
        validator = (ROOT / "tests/ota/validate_release.py").read_text(encoding="utf-8")
        self.assertIn("上游源码默认为 64 MiB", workflow)
        self.assertIn("上游源码默认为 448 MiB", workflow)
        self.assertIn("id: partition_defaults", workflow)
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
        self.assertEqual(state["kernel_partsize_mib"], 256)
        self.assertEqual(state["rootfs_partsize_mib"], 4096)
        self.assertIn("steps.last_partition_defaults.outputs.kernel_partsize", workflow)
        self.assertIn("needs.source_check.outputs.last_kernel_partsize", workflow)
        self.assertIn("needs.source_check.outputs.last_rootfs_partsize", workflow)
        self.assertIn("scripts/update-build-partition-defaults.py", workflow)
        self.assertIn('git push origin "HEAD:${GITHUB_REF}"', workflow)
        self.assertIn("contents: write", workflow)
        self.assertIn("上游源码默认为 64 MiB", workflow)
        self.assertIn("上游源码默认为 448 MiB", workflow)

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

    def test_repository_and_credentials_do_not_block_save_but_are_checked_before_update(self):
        view = VIEW.read_text(encoding="utf-8")
        rpc = RPC.read_text(encoding="utf-8")
        task = TASK.read_text(encoding="utf-8")

        self.assertIn("repo.optional = true;", view)
        self.assertIn("repo.rmempty = true;", view)
        self.assertNotIn("repo.validate =", view)
        self.assertNotIn("token.validate =", view)
        self.assertIn("token.optional = true;", view)
        self.assertNotIn("pubkey.validate =", view)
        self.assertIn("pubkey.optional = true;", view)
        self.assertIn("pubkey.rmempty = true;", view)

        self.assertIn("c.delete(CONFIG, 'main', key);", rpc)
        self.assertNotIn("Token 格式无效", rpc)
        self.assertIn("未配置有效的 GitHub 仓库地址", task)
        self.assertIn("GitHub Token 格式无效", task)
        self.assertIn("GitHub Token 含有无效字符", task)
        self.assertIn("尚未配置 Minisign 公钥", task)
        self.assertIn("Minisign 公钥格式无效", task)
        self.assertLess(task.index("未配置有效的 GitHub 仓库地址"), task.index("正在查询 GitHub Release"))
        self.assertLess(task.index("Minisign 公钥格式无效"), task.index("正在查询 GitHub Release"))


    def test_repository_api_errors_are_reported_in_update_status(self):
        api = API.read_text(encoding="utf-8")
        task = TASK.read_text(encoding="utf-8")
        self.assertIn('API_ERROR="$R/api-error"', api)
        self.assertIn("401) fail 'GitHub Token 无效或已过期", api)
        self.assertIn("403) fail 'GitHub API 拒绝访问：Token 权限不足", api)
        self.assertIn("404) fail 'GitHub 仓库不存在", api)
        self.assertIn('API_ERROR="$(cat "$R/api-error" 2>/dev/null || true)"', task)
        self.assertIn('${API_ERROR:-查询 GitHub Release 失败}', task)


class TestSchedulerRecoveryContract(unittest.TestCase):
	def test_stale_scheduler_recovery_reads_identity_from_unconsumed_dispatch(self):
		scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
		recovery = scheduler.split("recover_stale_task()", 1)[1].split("process_manual_request()", 1)[0]
		self.assertIn('cat "$R/dispatch/action"', recovery)
		self.assertIn('cat "$R/dispatch/id"', recovery)
		self.assertIn('cat "$R/dispatch/upload-id"', recovery)
		self.assertIn('if [ ! -d "$R/task.lock" ]; then', recovery)
		self.assertIn('finish_task_if_incomplete "$DISPATCH_ACTION" "$DISPATCH_ID"', recovery)
		self.assertIn('rm -f "$R/manual-upload-$STALE_UPLOAD_ID.bin"', recovery)
		self.assertIn('&& task_is_sysupgrade "$PID"', recovery)
		self.assertIn('[ "$ACTION" = upgrade ] && [ "$STATE" = upgrading ] && task_is_task_shell "$PID"', recovery)

	def test_stale_lock_recovery_preserves_last_task_status(self):
		scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
		rpc = RPC.read_text(encoding="utf-8")
		recovery = scheduler.split("recover_stale_task()", 1)[1].split("process_manual_request()", 1)[0]
		self.assertIn("STALE_ID=", recovery)
		stale_cleanup = recovery.split("STALE_ID=", 1)[1]
		self.assertLess(stale_cleanup.index("finish_task_if_incomplete"), stale_cleanup.index('rm -f "$R/task.pid"'))
		self.assertIn("finish_task_if_incomplete", recovery)
		self.assertNotIn('rm -f "$R/status.json"', recovery)
		self.assertIn("任务进程已结束，但未收到完成状态", rpc)
		self.assertIn("status.state = 'error'", rpc)


class TestActionButtonStyleContract(unittest.TestCase):
    def test_five_primary_actions_share_geometry_and_have_distinct_colors(self):
        view = VIEW.read_text(encoding="utf-8")
        for action in ("check", "download", "upload", "upgrade", "stop"):
            self.assertIn("myupdate-action-" + action, view)
        self.assertIn(".myupdate-actions-primary>.myupdate-action-button{", view)
        for color_rule in (
            ".myupdate-actions-primary>.myupdate-action-check{",
            ".myupdate-actions-primary>.myupdate-action-download{",
            ".myupdate-actions-primary>.myupdate-action-upload{",
            ".myupdate-actions-primary>.myupdate-action-upgrade{",
            ".myupdate-actions-primary>.myupdate-action-stop{",
        ):
            self.assertIn(color_rule, view)
        self.assertIn("min-height:38px;height:38px", view)
        self.assertIn("border-radius:7px", view)
        self.assertIn("font-weight:700", view)


class TestStopTaskContract(unittest.TestCase):
    def test_stop_task_refuses_upgrade_and_sets_cooperative_cancel(self):
        rpc = RPC.read_text(encoding="utf-8")
        self.assertIn("function stop_task()", rpc)
        stop = rpc[rpc.index("function stop_task()"):rpc.index("function start_task(action, upload_id)")]
        self.assertIn("status.state == 'upgrading' || active_action == 'upgrade' && process_is_sysupgrade(active_pid)", stop)
        self.assertIn("fs.mkdir(upgrade_gate, 0o700)", stop)
        self.assertIn("process_alive(gate_pid)", stop)
        self.assertIn("fs.writefile(RUNTIME + '/cancel'", stop)
        self.assertIn("RUNTIME + '/cancel'", rpc)
        self.assertIn("stop_task: { call: function() { return stop_task(); } }", rpc)

    def test_scheduler_does_not_erase_stop_request_after_lock_acquisition(self):
        scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
        self.assertLess(scheduler.index('rm -f "$R/cancel"'), scheduler.index('mkdir "$R/task.lock"'))
        self.assertNotIn('chmod 600 "$R/task-action"\n\trm -f "$R/cancel"', scheduler)

    def test_status_reader_preserves_terminal_result_during_task_exit_trap(self):
        rpc = RPC.read_text(encoding="utf-8")
        # task.sh removes both PID files before removing task.lock. A status
        # poll in that interval must not unlink the successful terminal status.
        self.assertIn("process_is_sysupgrade(pid)", rpc)
        self.assertNotIn("(owner == '' && pid == '' && status.busy !== true && status.state != 'upgrading')", rpc)
        stale_recovery = rpc.split("if ((owner != '' && !owner_alive && !task_alive)", 1)[1].split("\n\t\t}", 1)[0]
        self.assertIn("stale_status_result(status)", stale_recovery)
        self.assertNotIn("fs.unlink(STATUS);", stale_recovery)

    def test_stop_button_follows_upgrade_button_and_has_distinct_style(self):
        view = VIEW.read_text(encoding="utf-8")
        upgrade_button = view.index("myupdate-action-upgrade', click:")
        stop_button = view.index("myupdate-action-stop', click:")
        self.assertLess(upgrade_button, stop_button)
        self.assertIn("method: 'stop_task'", view)
        self.assertIn(".myupdate-stop-button{background:", view)

if __name__ == "__main__":
    unittest.main()
