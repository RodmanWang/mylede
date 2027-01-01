from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
PLUGIN = ROOT / "luci-app-myupdate"
RPC = (PLUGIN / "root/usr/share/rpcd/ucode/myupdate.uc").read_text()
TASK = (PLUGIN / "root/usr/libexec/myupdate/task.sh").read_text()
SCHEDULER = (PLUGIN / "root/usr/libexec/myupdate/scheduler.sh").read_text()
VIEW = (PLUGIN / "htdocs/luci-static/resources/view/myupdate/index.js").read_text()


class TaskSubmissionContractTests(unittest.TestCase):
    def test_luci_actions_use_native_rpcd_ucode_methods(self):
        for method in ("start_check", "start_download", "start_upload",
                       "start_upgrade", "start_reset", "stop_task"):
            self.assertIn("method: '%s'" % method, VIEW)
            self.assertIn("%s: {" % method, RPC)

    def test_task_submission_uses_documented_unique_temp_directory(self):
        self.assertIn("fs.mkdtemp(RUNTIME + '/request.XXXXXX')", RPC)
        self.assertIn("fs.chmod(RUNTIME, 0o700)", RPC)
        self.assertIn("fs.chmod(temp_dir, 0o700)", RPC)
        self.assertIn("fs.chmod(action_file, 0o600)", RPC)
        self.assertIn("fs.rename(temp_dir, REQUEST)", RPC)
        self.assertNotIn("fs.mkdir(candidate", RPC)
        self.assertIn("request", SCHEDULER)
        self.assertIn("mv", SCHEDULER)

    def test_ucode_status_reader_uses_core_array_index_function(self):
        self.assertIn("index([ 'running', 'downloading', 'verifying', 'upgrading' ], status.state)", RPC)
        self.assertNotIn(".indexOf(", RPC)

    def test_task_submission_reports_the_failing_stage(self):
        self.assertIn("let stage = '检查运行目录'", RPC)
        self.assertIn("stage = '创建唯一任务请求目录'", RPC)
        self.assertIn("stage = '原子发布任务请求'", RPC)
        self.assertIn("Ucode 异常（阶段：' + stage + '）", RPC)

    def test_scheduler_serializes_tasks_with_a_lock(self):
        self.assertIn('mkdir "$R/task.lock"', SCHEDULER)
        self.assertIn("recover_stale_task()", SCHEDULER)
        self.assertIn("task.pid", SCHEDULER)
        self.assertIn('SERVICE_DIR="${MYUPDATE_SERVICE_DIR:-/var/run/myupdate}"', SCHEDULER)
        self.assertIn("ensure_runtime()", SCHEDULER)
        self.assertIn("$SERVICE_DIR/scheduler.pid", SCHEDULER)
        self.assertIn("const SERVICE_RUNTIME = '/var/run/myupdate';", RPC)
        self.assertNotIn("后台服务未运行，请先执行", RPC)

    def test_stop_is_cooperative_until_sysupgrade_commit(self):
        stop = RPC[RPC.index("function stop_task()"):RPC.index("function start_task(")]
        self.assertIn("status.state == 'upgrading'", stop)
        self.assertNotIn("active_action == 'upgrade' ||", stop)
        self.assertIn("RUNTIME + '/cancel'", stop)
        self.assertIn("upgrade-commit.lock", stop)
        self.assertIn("cancel_if_requested()", TASK)
        self.assertIn("upgrade-commit.lock", TASK)

    def test_upgrade_preflight_rechecks_cancellation_before_commit(self):
        self.assertIn("cancel_if_requested", TASK)
        self.assertIn("sysupgrade -T", TASK)
        self.assertIn("check-partition-layout.sh", TASK)
        self.assertLess(TASK.rindex("cancel_if_requested"),
                        TASK.rindex("write_status upgrading"))

    def test_auto_upgrade_is_a_single_cancellable_transaction(self):
        self.assertIn("auto-upgrade.lock", SCHEDULER)
        self.assertIn("auto_upgrade_checkpoint()", SCHEDULER)
        self.assertIn('MYUPDATE_AUTO_TRANSACTION=1 "$TASK_SCRIPT" check', SCHEDULER)
        self.assertIn('MYUPDATE_AUTO_TRANSACTION=1 "$TASK_SCRIPT" download ""', SCHEDULER)
        self.assertIn('MYUPDATE_AUTO_TRANSACTION=1 "$TASK_SCRIPT" upgrade', SCHEDULER)
        self.assertIn("MYUPDATE_AUTO_TRANSACTION", TASK)
        self.assertIn("检测到手动任务排队，自动升级已让出执行权", TASK)
        self.assertIn('if [ "${MYUPDATE_AUTO_TRANSACTION:-0}" != 1 ]; then', TASK)

    def test_manual_requests_preempt_auto_transaction_but_not_committed_flash(self):
        stop = RPC[RPC.index("function stop_task()"):RPC.index("function start_task(")]
        self.assertIn("SERVICE_RUNTIME + '/auto-upgrade.lock'", stop)
        self.assertLess(stop.index("auto-upgrade.lock"), stop.index("remove_queued_request()"))
        start = RPC[RPC.index("function start_task("):]
        self.assertIn("let auto_transaction = fs.access(SERVICE_RUNTIME + '/auto-upgrade.lock') === true", start)
        self.assertIn("if (!auto_transaction)", start)
        self.assertIn("RUNTIME + '/upgrade-commit.lock'", start)
        self.assertIn("已排队的手动任务会继续执行", stop)

    def test_public_repository_is_default_and_token_is_private_only(self):
        self.assertIn("visibility.default = 'public'", VIEW)
        self.assertIn("token.depends('repo_visibility', 'private')", VIEW)
        self.assertIn("s.option(form.Value, 'github_token', _('GitHub Token'))", VIEW)
        self.assertIn("'github_token'", RPC)
        self.assertNotIn("stage_token", RPC)
        self.assertNotIn("apply_pending_token", RPC)
        self.assertNotIn("callStageToken", VIEW)
        self.assertNotIn("callApplyToken", VIEW)
        self.assertIn("repo_visibility", RPC)
        self.assertIn('VIS="$(CFG repo_visibility public)"', TASK)
        self.assertIn('uci -q get myupdate.main.github_token', TASK)
        self.assertNotIn('ETC_DIR/token', TASK)

    def test_public_api_requests_do_not_attach_a_token(self):
        api = (PLUGIN / "root/usr/libexec/myupdate/github-api.sh").read_text()
        self.assertIn('if [ "$VISIBILITY" = private ]; then', api)
        self.assertIn('Authorization: Bearer', api)

    def test_cancelled_status_uses_real_newlines(self):
        self.assertIn("任务已停止；可以重新发起操作", RPC)
        self.assertNotIn("busy\\\\n", RPC)
        self.assertNotIn("user requested stop\\\\n", RPC)

    def test_orphaned_upgrade_process_blocks_new_tasks_and_preserves_upgrade_status(self):
        self.assertIn("function process_is_upgrade_process(pid)", RPC)
        self.assertIn("fs.readfile('/proc/' + pid + '/comm')", RPC)
        self.assertIn("process_is_upgrade_process(pid)", RPC)
        self.assertIn("match(cmdline, /sysupgrade/)", RPC)
        self.assertIn("process_is_upgrade_process(current_pid)", RPC)
        self.assertIn("升级任务仍在执行 sysupgrade", RPC)

    def test_signal_after_stop_request_writes_cancelled_terminal_status(self):
        self.assertIn("handle_signal()", TASK)
        self.assertIn("trap 'handle_signal' HUP INT TERM", TASK)
        self.assertIn("cancel_if_requested", TASK)
        self.assertIn("write_status cancelled '任务已停止'", TASK)

    def test_automatic_download_never_inherits_a_manual_release_tag(self):
        self.assertNotIn('cat "$R/selected-tag"', TASK)
        self.assertIn('SELECTED_TAG="${2:-}"', TASK)
        self.assertIn('REQUEST_TAG="$(cat "$CLAIM_DIR/tag")"', SCHEDULER)
        self.assertIn('"$TASK_SCRIPT" download ""', SCHEDULER)
        self.assertIn('rm -f "$R/selected-tag"', SCHEDULER)

    def test_factory_reset_and_stop_share_the_irreversible_commit_gate(self):
        stop = RPC[RPC.index("function stop_task()"):RPC.index("function start_task(")]
        reset = TASK[TASK.index('if [ "$ACTION" = reset ]'):TASK.index("PROXY_ENABLED=")]
        self.assertIn('mkdir "$R/upgrade-commit.lock"', reset)
        self.assertIn('write_status resetting', reset)
        self.assertIn("status.state == 'resetting'", stop)
        self.assertIn("upgrade-commit.lock", stop)

    def test_check_wait_has_no_fixed_ninety_second_cutoff(self):
        self.assertNotIn("attempt < 90", VIEW)
        self.assertIn("if (status.busy === true)", VIEW)

    def test_repository_manifest_uses_signed_target_and_not_x86_filename_allowlist(self):
        verifier = (PLUGIN / "root/usr/libexec/myupdate/verify-manifest.sh").read_text()
        self.assertIn('"$TARGET" = "$LOCAL_TARGET"', verifier)
        self.assertIn('"$SUBTARGET" = "$LOCAL_SUBTARGET"', verifier)
        self.assertIn('"$ARCH" = "$DISTRIB_ARCH"', verifier)
        self.assertNotIn("openwrt-x86-64-generic-squashfs-combined-efi.img.gz", verifier)
        self.assertIn('USES_BOOT_PART', verifier)
        self.assertIn('printf \'%s\\n%s\\n%s\\n%s\\n%s\\n%s\\n%s\\n%s\\n\'', verifier)
        self.assertIn(r'/\.(bin|img(\.gz)?|itb|trx|chk|ubi|sysupgrade)$/', RPC)

    def test_manual_flash_confirmation_exposes_both_preservation_choices(self):
        self.assertIn("保持设置并保留当前配置", VIEW)
        self.assertIn("保持本插件保留项目", VIEW)
        self.assertIn("callUpgrade(keepConfig.checked, keepPlugin.checked)", VIEW)
        self.assertIn("params: [ 'keep_config', 'keep_plugin' ]", VIEW)

    def test_upgrade_preservation_options_are_persisted_and_forwarded(self):
        self.assertIn("request.args.keep_config, request.args.keep_plugin", RPC)
        self.assertIn("temp_dir + '/keep_config'", RPC)
        self.assertIn("temp_dir + '/keep_plugin'", RPC)
        self.assertIn('REQUEST_KEEP_CONFIG="$(cat "$CLAIM_DIR/keep_config")"', SCHEDULER)
        self.assertIn('REQUEST_KEEP_PLUGIN="$(cat "$CLAIM_DIR/keep_plugin")"', SCHEDULER)
        self.assertIn('"$REQUEST_KEEP_CONFIG" "$REQUEST_KEEP_PLUGIN"', SCHEDULER)

    def test_sysupgrade_modes_match_the_two_independent_checkboxes(self):
        self.assertIn("UPGRADE_ARGS='-n'", TASK)
        self.assertIn('if [ "$KEEP_CONFIG" = 1 ]; then UPGRADE_ARGS=\'-c\'; fi', TASK)
        self.assertIn('UPGRADE_ARGS="-f $R/plugin-keep.tar.gz"', TASK)
        helper = (PLUGIN / "root/usr/libexec/myupdate/prepare-sysupgrade-backup.sh").read_text()
        selective = (PLUGIN / "root/usr/libexec/myupdate/create-plugin-backup.sh").read_text()
        self.assertIn('KEEP_CONFIG="${1:-1}"', helper)
        self.assertIn('KEEP_PLUGIN="${2:-1}"', helper)
        self.assertIn('/etc/config/myupdate', helper)
        self.assertIn('if [ "$KEEP_PLUGIN" = 1 ]; then', helper)
        self.assertIn('tar -czf "$ARCHIVE" -C / -T "$LIST"', selective)
        self.assertIn('/etc/config/myupdate', selective)
        self.assertNotIn('/etc/myupdate/token', selective)
        self.assertIn('/etc/myupdate/token', (PLUGIN / "Makefile").read_text())
        self.assertIn('uci -q get myupdate.main.github_token', (PLUGIN / "root/usr/libexec/myupdate/github-api.sh").read_text())
        self.assertNotIn('/etc/config/network', selective)

    def test_shell_backend_does_not_reference_removed_json_prefix(self):
        self.assertFalse((PLUGIN / "root/usr/libexec/myupdate/control.sh").exists())
        self.assertNotIn("JSON_PREFIX", RPC + TASK)

    def test_original_luci_layout_remains_in_place(self):
        for marker in ("myupdate-hero", "myupdate-status-panel",
                       "myupdate-actions-primary", "myupdate-settings-heading"):
            self.assertIn(marker, VIEW)


if __name__ == "__main__":
    unittest.main()
