#!/usr/bin/env python3
"""Regression contracts for MyUpdate task submission and status presentation."""
from pathlib import Path
import json
import unittest

ROOT = Path(__file__).resolve().parents[2]
RPC = ROOT / "luci-app-myupdate/root/usr/share/rpcd/ucode/myupdate.uc"
TASK = ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/task.sh"
SCHEDULER = ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh"
VIEW = ROOT / "luci-app-myupdate/htdocs/luci-static/resources/view/myupdate/index.js"


class TaskSubmissionContractTests(unittest.TestCase):
    def test_rpc_rejects_new_actions_while_a_task_is_active(self):
        source = RPC.read_text(encoding="utf-8")
        start = source.index("function start_task(action, upload_id)")
        end = source.index("\nreturn { myupdate:", start)
        body = source[start:end]
        self.assertIn("if (active)", body)
        self.assertIn("已有任务正在执行", body)
        self.assertNotIn("cancel_active", body)
        self.assertNotIn("replace\\n", body)

    def test_rpc_task_queue_uses_compatible_atomic_mkdir_not_newer_mkdtemp_api(self):
        source = RPC.read_text(encoding="utf-8")
        self.assertIn("function create_task_request_dir()", source)
        self.assertIn("fs.readfile('/proc/sys/kernel/random/uuid')", source)
        self.assertIn("fs.mkdir(request_dir, 0o700) === true", source)
        self.assertNotIn("fs.mkdtemp(", source)
        self.assertIn("提交任务请求时发生 Ucode 异常（' + stage + '）", source)
        self.assertIn("stage = '发布任务请求队列';", source)

    def test_rpc_preserves_an_already_queued_request(self):
        source = RPC.read_text(encoding="utf-8")
        start = source.index("function start_task(action, upload_id)")
        end = source.index("\nreturn { myupdate:", start)
        body = source[start:end]
        self.assertIn("已有任务（' + queued_action + '）正在排队", body)
        self.assertNotIn("remove_queued_request();", body)

    def test_view_disables_mutating_actions_while_busy(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("actionButtons[i].disabled = !!busy", source)
        self.assertIn("var stoppable = (pending && state == 'submitting') || s.busy === true || state == 'queued' ||", source)
        self.assertIn("stopButton.disabled = !stoppable || state == 'upgrading' || state == 'cancelling'", source)
        self.assertIn("function submitTask(request, fallback, action)", source)
        self.assertIn("if (actionPending || uploadInProgress || status.busy === true)", source)

    def test_action_buttons_use_native_rpcd_ucode_methods(self):
        acl = (ROOT / "luci-app-myupdate/root/usr/share/rpcd/acl.d/luci-app-myupdate.json").read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        rpc = RPC.read_text(encoding="utf-8")
        self.assertNotIn("'require fs';", view)
        self.assertNotIn("control.sh", view)
        for method in ("start_check", "start_download", "start_upload", "start_upgrade", "stop_task", "discard_upload", "set_token"):
            self.assertIn("method: '" + method + "'", view)
            self.assertIn(method + ":", rpc)
        acl_data = json.loads(acl)["luci-app-myupdate"]
        allowed = acl_data["write"]["ubus"]["myupdate"]
        for method in ("start_check", "start_download", "start_upload", "start_upgrade", "stop_task", "discard_upload", "set_token"):
            self.assertIn(method, allowed)
        self.assertEqual(acl_data["write"]["file"]["/tmp/myupdate/manual-upload-*.bin"], ["write"])
        self.assertNotIn("exec", acl_data["write"].get("file", {}).get("/tmp/myupdate/manual-upload-*.bin", []))
        self.assertFalse((ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/control.sh").exists())

    def test_public_upstream_ignores_stale_private_visibility_without_a_token(self):
        source = RPC.read_text(encoding="utf-8")
        self.assertIn("https://github.com/RodmanWang/mylede", source)
        self.assertIn("out.repo_visibility = 'public'", source)
        self.assertIn("visibility.cfgvalue = function() { return cfg.repo_visibility || 'public'; };", VIEW.read_text(encoding="utf-8"))

    def test_repository_visibility_is_detected_before_release_api_access(self):
        api = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/github-api.sh").read_text(encoding="utf-8")
        task = TASK.read_text(encoding="utf-8")
        self.assertIn("Probe anonymously first", api)
        self.assertIn('200)', api)
        self.assertIn('404)', api)
        self.assertIn('Authorization: Bearer %s', api)
        self.assertIn('repo-visibility', api)
        self.assertIn('VIS="$(cat "$R/repo-visibility"', task)
        self.assertLess(api.index('request_repo "$BASE_CFG"'), api.index('Authorization: Bearer %s'))

    def test_public_mode_hides_token_and_private_mode_reveals_it(self):
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("var isPrivate = visibilitySelect.value == 'private';", view)
        self.assertIn("tokenRow.classList.toggle('myupdate-token-hidden', !isPrivate);", view)
        self.assertIn("visibilitySelect.addEventListener('change', syncTokenVisibility);", view)

    def test_status_messages_are_separate_blocks(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("E('div', { 'class': 'myupdate-status-note-text' }", source)
        self.assertIn("E('div', { 'class': 'myupdate-upload-progress'", source)
        self.assertNotIn("E('p', { 'class': 'myupdate-status-note' }, [", source)

    def test_rpc_does_not_report_idle_while_locked_task_is_starting(self):
        source = RPC.read_text(encoding="utf-8")
        self.assertIn("fs.readfile(REQUEST + '/action')", source)
        self.assertIn("fs.readfile(REQUEST + '/id')", source)
        self.assertIn("let locked_id = trim(fs.readfile(RUNTIME + '/task-id') ||", source)
        self.assertIn("status.action = locked_action || 'starting'", source)
        self.assertIn("action = locked_action || status.action || ''", source)
        self.assertGreater(source.index("action = locked_action || status.action || ''"), source.index("status.action = locked_action || 'starting'"))
        self.assertIn("status.task_id != locked_id", source)
        self.assertIn("status.busy = true", source)
        self.assertIn("正在下载并验证固件", source)
        self.assertIn("正在验证手动上传的固件", source)

    def test_upload_status_ignores_older_poll_responses(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("var statusRequestSerial = 0", source)
        self.assertIn("var requestId = ++statusRequestSerial", source)
        self.assertIn("if (requestId == statusRequestSerial)", source)

    def test_upload_submission_notice_has_terminal_and_lost_status_cleanup(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("manualUploadTaskObserved", source)
        self.assertIn("manualUploadWaitPolls >= 5", source)
        self.assertIn("手动上传验证任务状态丢失或未启动", source)
        self.assertIn("st.task_id == expectedTaskId", source)
        self.assertIn("manualUploadPending && expectedTaskId", source)


    def test_status_fallback_never_misreports_a_missing_status_as_not_checked(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("var state = s.state || 'unknown';", source)
        self.assertIn("var fallbackMessage = state == 'idle' ? '尚未检查更新' : '状态信息暂不可用", source)
        self.assertNotIn("尚未检测更新", source)

    def test_manual_upload_does_not_leave_a_submission_message_in_the_progress_line(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertNotIn("固件已上传，验证任务正在提交", source)
        self.assertIn("uploadProgressText.data = '';", source)
        self.assertIn("state: 'uploading', action: 'upload', busy: false", source)
        self.assertIn("message: '固件上传完成，正在提交验证请求'", source)
        self.assertIn("state: 'submitting', action: 'upload', busy: false", source)

    def test_each_task_button_submits_its_explicit_action_and_shows_queued_state(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("submitTask(callCheck, _('检查任务启动失败'), 'check')", source)
        self.assertIn("submitTask(callDownload, _('下载并验证任务启动失败'), 'download')", source)
        self.assertIn("submitTask(callUpgrade, _('升级任务启动失败，请先下载并验证固件'), 'upgrade')", source)
        self.assertIn("state: 'submitting', action: action, busy: false", source)
        self.assertIn("state: 'queued', action: action, busy: true", source)
        self.assertIn("result.queued && (!st || st.state == 'idle' || st.state == 'submitting' || st.action != action)", source)

    def test_queued_upgrade_can_be_cancelled_until_sysupgrade_commit_point(self):
        rpc = RPC.read_text(encoding="utf-8")
        task = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/task.sh").read_text(encoding="utf-8")
        self.assertIn("status.state == 'upgrading' || active_action == 'upgrade' && process_is_sysupgrade(active_pid)", rpc)
        stop = rpc[rpc.index("function stop_task()"):rpc.index("function start_task(action, upload_id)")]
        self.assertIn("if (active_action == 'upgrade')", stop)
        self.assertIn("fs.mkdir(upgrade_gate, 0o700)", stop)
        self.assertIn("process_alive(gate_pid)", stop)
        self.assertIn("if [ \"$ACTION\" = upgrade ]; then write_status cancelled '升级任务已取消，尚未开始刷写'", task)
        self.assertIn('ubus call system validate_firmware_image', task)
        self.assertIn('run_child "$SYSUPGRADE_BIN" --test "$SYSUPGRADE_IMAGE"', task)
        self.assertIn('run_child ubus call rpc-sys upgrade_start', task)
        self.assertIn("fi\ncancel_if_requested\n# Partition layout matters", task)
        self.assertIn("cancel_if_requested\nif ! run_child /bin/sh", task)
        self.assertIn("cancel_if_requested\nwrite_status upgrading", task)
        self.assertIn("write_status upgrading", task)
        self.assertIn('while ! mkdir "$R/upgrade-gate"', task)
        gate_wait = task.split('while ! mkdir "$R/upgrade-gate"', 1)[1].split("UPGRADE_GATE_HELD=1", 1)[0]
        self.assertIn('kill -0 "$GATE_PID"', gate_wait)
        self.assertNotIn("GATE_CMD=", gate_wait)
        self.assertIn('run_child ubus call rpc-sys upgrade_start', task)
        self.assertIn('find_sysupgrade_process()', task)
        self.assertIn('upgrade-started', task)

    def test_every_task_is_correlated_by_id_across_rpc_scheduler_and_status(self):
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        task = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/task.sh").read_text(encoding="utf-8")
        scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
        self.assertIn("temp_dir + '/id'", rpc)
        self.assertIn("task_id: request_id", rpc)
        self.assertIn("status.task_id != pending_id", rpc)
        self.assertIn('printf \'%s\\n\' "$REQUEST_ID" > "$R/task-id"', scheduler)
        self.assertIn('MYUPDATE_TASK_ID="$REQUEST_ID"', scheduler)
        self.assertIn('"task_id":"%s"', task)
        self.assertIn("var expectedTaskId = status.task_id || '';", view)
        self.assertIn("st.task_id != expectedTaskId", view)

    def test_upload_mutex_is_acquired_before_the_first_async_status_read(self):
        source = VIEW.read_text(encoding="utf-8")
        start = source.index("myupdate-manual-upload-button")
        end = source.index("myupdate-action-upgrade', click:", start)
        body = source[start:end]
        self.assertLess(body.index("uploadInProgress = true"), body.index("return refreshStatus()"))
        self.assertIn("rapid second click", body)

    def test_cancel_state_is_not_reported_as_completed_until_task_acknowledges(self):
        rpc = RPC.read_text(encoding="utf-8")
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("status.state = 'cancelling'", rpc)
        self.assertIn("任务退出并完成清理后才会显示已停止", rpc)
        self.assertIn("'cancelling'", view)

    def test_task_start_never_erases_a_stop_request_after_lock_publication(self):
        task = TASK.read_text(encoding="utf-8")
        start = task.index("else\n\t# Clear a previous stop")
        lock = task.index('mkdir "$LOCK"', start)
        clear = task.index('rm -f "$R/cancel"', start)
        self.assertLess(clear, lock)
        self.assertNotIn('rm -f "$R/cancel"', task[lock:task.index("fi", lock)])

    def test_rpc_refuses_new_actions_while_sysupgrade_pid_survives_missing_lock(self):
        rpc = RPC.read_text(encoding="utf-8")
        start = rpc.split("function start_task(action, upload_id)", 1)[1].split("\nreturn { myupdate:", 1)[0]
        status = rpc.split("function read_status()", 1)[1].split("\nfunction get_config()", 1)[0]
        self.assertIn("process_is_sysupgrade(current_task_pid)", start)
        self.assertIn("status.state == 'upgrading' &&", status)
        self.assertIn("process_is_task_shell(pid)", status)
        self.assertIn("process_is_sysupgrade(pid)", status)

    def test_stop_waits_until_startup_identity_exists(self):
        rpc = RPC.read_text(encoding="utf-8")
        stop = rpc.split("function stop_task() {", 1)[1].split("function start_task(", 1)[0]
        self.assertIn("active_action == '' && active_id == ''", stop)
        self.assertIn("后台任务正在初始化", stop)

    def test_rpc_stale_recovery_waits_for_orphaned_helper_before_unlocking(self):
        rpc = RPC.read_text(encoding="utf-8")
        clear = rpc.split("function clear_stale_runtime()", 1)[1].split("\n}", 1)[0]
        status = rpc.split("function read_status()", 1)[1].split("\nfunction get_config()", 1)[0]
        self.assertIn("task-child.pid", clear)
        self.assertIn("task-upload-id", clear)
        self.assertIn("dispatch/upload-id", clear)
        self.assertIn("dispatch/upload-id", clear)
        self.assertIn("let child_alive =", status)
        self.assertIn("split(trim(fs.readfile(RUNTIME + '/task-child.pid') || ''), '\\n')[1]", status)
        self.assertIn("index(child_command, child_expected) >= 0", status)
        self.assertIn("if (child_alive)", status)
        self.assertIn("正在清理遗留辅助进程", status)
        self.assertIn("[ 'checked', 'current', 'downloaded', 'error', 'cancelled' ]", status)
        stale_result = rpc.split("function stale_status_result(status)", 1)[1].split("\n}", 1)[0]
        self.assertIn("[ 'checked', 'current', 'downloaded', 'error', 'cancelled' ]", stale_result)
        self.assertIn("status.busy = false", stale_result)

    def test_frontend_releases_task_id_after_matching_terminal_state(self):
        view = VIEW.read_text(encoding="utf-8")
        self.assertIn("var expectedTaskAction = status.action || ''", view)
        self.assertIn("st.action == expectedTaskAction && !st.busy", view)
        self.assertIn("[ 'checked', 'current', 'downloaded', 'error', 'cancelled' ]", view)
        self.assertIn("expectedTaskId = '';\n\t\t\t\t\texpectedTaskAction = '';", view)
        self.assertIn("manualUploadWaitPolls >= 5", view)

    def test_helper_process_identity_is_persisted_and_reaped_after_task_crash(self):
        task = TASK.read_text(encoding="utf-8")
        scheduler = SCHEDULER.read_text(encoding="utf-8")
        run_child = task.split("run_child() {", 1)[1].split("\n}", 1)[0]
        reaper = scheduler.split("stop_orphaned_task_child() {", 1)[1].split("\n}", 1)[0]
        self.assertIn('printf \'%s\\n%s\\n\' "$CHILD_PIDS" "$CHILD_EXPECTED" > "$CHILD_PID_FILE"', run_child)
        self.assertIn('rm -f "$CHILD_PID_FILE"', run_child)
        self.assertIn('CHILD_CMD="$(tr', reaper)
        self.assertIn('case "$CHILD_CMD" in *"$CHILD_EXPECTED"*)', reaper)
        recovery = scheduler.split("recover_stale_task() {", 1)[1].split("\nprocess_manual_request() {", 1)[0]
        self.assertNotIn('kill -TERM "$PID"', recovery)
        self.assertNotIn('kill -TERM "$LEGACY_PID"', recovery)
        self.assertIn('kill -TERM "$CHILD_PID"', reaper)
        self.assertIn('kill -KILL "$CHILD_PID"', reaper)
        self.assertIn("write_task_cancelled()", scheduler)
        self.assertIn('write_task_cancelled "$FINISH_ACTION" "$FINISH_ID"', scheduler)
        self.assertIn('case "$FINISH_STATE" in', scheduler)
        self.assertIn('running|queued|downloading|verifying|cancelling', scheduler)

    def test_upgrade_commit_and_stop_request_share_an_atomic_gate(self):
        rpc = RPC.read_text(encoding="utf-8")
        task = TASK.read_text(encoding="utf-8")
        stop = rpc.split("function stop_task() {", 1)[1].split("function start_task(action, upload_id)", 1)[0]
        gate = task.index('while ! mkdir "$R/upgrade-gate"')
        cancel = task.index("cancel_if_requested", gate)
        commit = task.index("write_status upgrading", cancel)
        release = task.index('rmdir "$R/upgrade-gate"', commit)
        flash = task.index('run_child ubus call rpc-sys upgrade_start', release)
        self.assertIn("fs.mkdir(upgrade_gate, 0o700)", stop)
        self.assertIn("process_alive(gate_pid)", stop)
        self.assertIn("fs.writefile(RUNTIME + '/cancel'", stop)
        self.assertIn("当前任务已经结束，无需停止", stop)
        self.assertIn("queued_upload_id", stop)
        self.assertIn("queued_upload_id + '.bin'", stop)
        self.assertLess(gate, cancel)
        self.assertLess(cancel, commit)
        self.assertLess(commit, release)
        self.assertLess(release, flash)

    def test_signal_cleanup_converts_a_pending_cancel_to_cancelled_terminal_state(self):
        task = TASK.read_text(encoding="utf-8")
        cleanup = task.split("cleanup_task() {", 1)[1].split("\n}", 1)[0]
        self.assertIn('if [ -e "$R/cancel" ]', cleanup)
        self.assertIn("running|queued|downloading|verifying|cancelling)", cleanup)
        self.assertIn("write_status cancelled", cleanup)
        self.assertIn('rm -f "$R/cancel" "$R/progress.json"', cleanup)

    def test_task_publishes_correlated_start_state_before_loading_device_release(self):
        task = TASK.read_text(encoding="utf-8")
        initial = task.index("write_status running '后台任务已启动，正在读取设备信息'")
        release = task.index('if [ ! -r "$OPENWRT_RELEASE_FILE" ]; then')
        self.assertLess(initial, release)
        self.assertIn("write_status error '无法读取系统版本信息文件，任务未能启动'", task)

    def test_runtime_lock_ownership_uses_process_identity_not_pid_existence(self):
        rpc = RPC.read_text(encoding="utf-8")
        self.assertIn("function process_command(pid)", rpc)
        self.assertIn("function process_is_scheduler(pid)", rpc)
        self.assertIn("function process_is_task_process(pid)", rpc)
        self.assertIn("let scheduler_alive = process_is_scheduler(scheduler_pid)", rpc)
        self.assertIn("let owner_alive = process_is_scheduler(owner) || process_is_task_shell(owner)", rpc)
        self.assertIn("let task_alive = process_is_task_process(pid)", rpc)
        self.assertIn("if (!process_is_scheduler(scheduler_pid))", rpc)

    def test_manual_upload_version_metadata_is_readable_by_upgrade_stage(self):
        task = TASK.read_text(encoding="utf-8")
        self.assertIn('printf \'%s\\n\' "$VERSION" > "$R/image-version"', task)
        self.assertIn('[ "$(cat "$R/image-version" 2>/dev/null || true)" = "$VERSION" ]', task)
        self.assertNotIn('printf \'%s\\\\n\' "$VERSION" > "$R/image-version"', task)

    def test_scheduled_task_finalizes_even_after_task_shell_releases_its_lock(self):
        scheduler = SCHEDULER.read_text(encoding="utf-8")
        run_task = scheduler.split("run_task() {", 1)[1].split("\n}", 1)[0]
        self.assertIn('RUN_ID="scheduled-$SCHEDULER_PID-$TASK_SEQUENCE-$(date +%s)"', run_task)
        self.assertIn('MYUPDATE_TASK_ID="$RUN_ID"', run_task)
        self.assertIn('finish_task_if_incomplete "$RUN_ACTION" "$RUN_ID"', run_task)
        self.assertLess(run_task.index("finish_task_if_incomplete"), run_task.index('if [ -d "$R/task.lock" ]'))

    def test_upgrade_uses_native_lede_25_12_rpc_validation_and_start(self):
        acl = json.loads((ROOT / "luci-app-myupdate/root/usr/share/rpcd/acl.d/luci-app-myupdate.json").read_text(encoding="utf-8"))
        task = TASK.read_text(encoding="utf-8")
        rpc_acl = acl["luci-app-myupdate"]
        self.assertIn("upgrade_start", rpc_acl["read"]["ubus"]["rpc-sys"])
        self.assertIn("validate_firmware_image", rpc_acl["write"]["ubus"]["system"])
        self.assertIn('ln "$R/firmware.bin" "$SYSUPGRADE_IMAGE"', task)
        self.assertIn("native_upgrade_alive", RPC.read_text(encoding="utf-8"))

    def test_scheduler_keeps_upgrade_state_only_while_native_sysupgrade_is_alive(self):
        scheduler = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
        finish = scheduler.split("finish_task_if_incomplete() {", 1)[1].split("\n}", 1)[0]
        self.assertIn('cat "$R/sysupgrade.pid"', finish)
        self.assertIn('task_is_sysupgrade "$SYSUPGRADE_PID"', finish)
        self.assertIn('upgrade-started', finish)

    def test_upgrade_action_remains_confirmed_and_backend_revalidates_before_flash(self):
        view = VIEW.read_text(encoding="utf-8")
        task = (ROOT / "luci-app-myupdate/root/usr/libexec/myupdate/task.sh").read_text(encoding="utf-8")
        self.assertIn("if (!confirm(_('确定升级吗？", view)
        self.assertIn("submitTask(callUpgrade", view)
        self.assertIn('verify-image.sh \"$R/firmware.bin\" \"$HASH\" \"$SIZE\"', task)
        self.assertIn('system validate_firmware_image', task)
        self.assertIn('run_child "$SYSUPGRADE_BIN" --test \"$SYSUPGRADE_IMAGE\"', task)
        self.assertIn('rpc-sys upgrade_start', task)
        self.assertIn('"keep":true', task)


if __name__ == "__main__":
    unittest.main()
