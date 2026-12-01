#!/usr/bin/env python3
"""Contract tests for the restored MyUpdate keep-path and settings baseline."""
from pathlib import Path
import json
import unittest

ROOT = Path(__file__).resolve().parents[2]
PLUGIN = ROOT / "luci-app-myupdate"
BACKEND = (PLUGIN / "root/usr/share/rpcd/ucode/myupdate.uc").read_text(encoding="utf-8")
VIEW = (PLUGIN / "htdocs/luci-static/resources/view/myupdate/index.js").read_text(encoding="utf-8")
BACKUP = (PLUGIN / "root/usr/libexec/myupdate/prepare-sysupgrade-backup.sh").read_text(encoding="utf-8")
ACL = json.loads((PLUGIN / "root/usr/share/rpcd/acl.d/luci-app-myupdate.json").read_text(encoding="utf-8"))


class CustomKeepPathsContractTests(unittest.TestCase):
    def test_backend_reads_uci_lists_and_migrates_legacy_multiline_values(self):
        self.assertIn("type(keep_paths) == 'array'", BACKEND)
        self.assertIn("split(keep_paths, '\\n')", BACKEND)
        self.assertIn("c.set(CONFIG, 'main', 'custom_keep_paths', length(paths) ? paths : '')", BACKEND)
        self.assertIn("function safe_missing_keep_path(path)", BACKEND)
        self.assertIn("function current_keep_path_set(c)", BACKEND)

    def test_luci_keeps_dynamic_list_and_filesystem_browser(self):
        self.assertIn("s.option(form.DynamicList, 'custom_keep_paths'", VIEW)
        self.assertIn("function stageKeepPaths(paths, successMessage)", VIEW)
        self.assertIn("callListKeepPaths(parent)", VIEW)
        self.assertIn("loadDirectory('/')", VIEW)
        self.assertIn("chips.addEventListener('click', function(ev)", VIEW)
        self.assertIn("myupdate-path-editor", VIEW)
        self.assertIn("myupdate-path-chips", VIEW)
        self.assertIn("悬停标签查看完整路径", VIEW)

    def test_private_token_field_is_hidden_for_public_repositories(self):
        self.assertIn("visibility.default = 'public'", VIEW)
        self.assertIn("token.depends('repo_visibility', 'private')", VIEW)
        self.assertIn("公开仓库无需 Token", VIEW)
        self.assertIn("私有仓库需填写 Token", VIEW)

    def test_keep_path_rpc_is_read_only_and_acl_is_scoped(self):
        self.assertIn("list_keep_paths: { args: { path: 'String' }", BACKEND)
        self.assertEqual(ACL["luci-app-myupdate"]["read"]["ubus"]["myupdate"],
                         ["get_status", "get_config", "list_keep_paths"])
        self.assertIn("fs.lsdir(path)", BACKEND)
        self.assertIn("fs.lstat(child)", BACKEND)
        self.assertIn("fs.realpath(child) == child", BACKEND)

    def test_backup_rejects_symlinks_and_special_paths(self):
        self.assertIn('if [ -L "$path" ]; then', BACKUP)
        self.assertIn('readlink -f "$path"', BACKUP)
        self.assertIn("Refusing special custom sysupgrade path", BACKUP)

    def test_auto_upgrade_default_remains_0330(self):
        config = (PLUGIN / "root/etc/config/myupdate").read_text(encoding="utf-8")
        scheduler = (PLUGIN / "root/usr/libexec/myupdate/scheduler.sh").read_text(encoding="utf-8")
        self.assertIn("option auto_upgrade_time '03:30'", config)
        self.assertIn("echo 03:30", scheduler)
        self.assertIn("*) AUTO_TIME=03:30 ;;", scheduler)


if __name__ == "__main__":
    unittest.main()
