#!/usr/bin/env python3
"""Regression contracts for MyUpdate task submission and status presentation."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
RPC = ROOT / "luci-app-myupdate/root/usr/share/rpcd/ucode/myupdate.uc"
VIEW = ROOT / "luci-app-myupdate/htdocs/luci-static/resources/view/myupdate/index.js"


class TaskSubmissionContractTests(unittest.TestCase):
    def test_rpc_rejects_new_actions_while_a_task_is_active(self):
        source = RPC.read_text(encoding="utf-8")
        start = source.index("function start_task(action)")
        end = source.index("\nreturn { myupdate:", start)
        body = source[start:end]
        self.assertIn("if (active)", body)
        self.assertIn("已有任务正在执行", body)
        self.assertNotIn("cancel_active", body)
        self.assertNotIn("replace\\n", body)

    def test_rpc_preserves_an_already_queued_request(self):
        source = RPC.read_text(encoding="utf-8")
        start = source.index("function start_task(action)")
        end = source.index("\nreturn { myupdate:", start)
        body = source[start:end]
        self.assertIn("已有任务（' + queued_action + '）正在排队", body)
        self.assertNotIn("remove_queued_request();", body)

    def test_view_disables_mutating_actions_while_busy(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("actionButtons[i].disabled = !!busy", source)
        self.assertIn("stopButton.disabled = !stoppable || state == 'upgrading'", source)
        self.assertIn("function submitTask(request, fallback)", source)
        self.assertIn("if (actionPending || uploadInProgress || status.busy === true)", source)

    def test_status_messages_are_separate_blocks(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertIn("E('div', { 'class': 'myupdate-status-note-text' }", source)
        self.assertIn("E('div', { 'class': 'myupdate-upload-progress'", source)
        self.assertNotIn("E('p', { 'class': 'myupdate-status-note' }, [", source)

    def test_rpc_does_not_report_idle_while_locked_task_is_starting(self):
        source = RPC.read_text(encoding="utf-8")
        self.assertIn("let locked_action = trim(fs.readfile(RUNTIME + '/task-action') || '')", source)
        self.assertIn("if (status.state == 'idle' && locked_action != '')", source)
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
        self.assertIn("st.action == 'upload' || st.state == 'cancelled'", source)


if __name__ == "__main__":
    unittest.main()
