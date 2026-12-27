#!/usr/bin/env python3
"""Contract tests for LuCI-native MyUpdate Save / Apply behavior."""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
INDEX = ROOT / "luci-app-myupdate/htdocs/luci-static/resources/view/myupdate/index.js"
BACKEND = ROOT / "luci-app-myupdate/root/usr/share/rpcd/ucode/myupdate.uc"
ACL = ROOT / "luci-app-myupdate/root/usr/share/rpcd/acl.d/luci-app-myupdate.json"


class MyUpdateLucISaveContracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.index = INDEX.read_text(encoding="utf-8")
        cls.backend = BACKEND.read_text(encoding="utf-8")
        cls.acl = ACL.read_text(encoding="utf-8")

    def test_proxy_fields_are_native_staged_uci_options(self):
        self.assertIn("proxyEnabledOption.formvalue", self.index)
        self.assertIn("proxyUrlOption.formvalue", self.index)
        self.assertIn("proxyEnabledStaged ? '1' : '0'", self.index)
        self.assertIn("proxyEnabledStaged ? proxyUrlStaged : ''", self.index)
        self.assertNotIn("callSaveProxy", self.index)
        self.assertNotIn("function save_proxy", self.backend)
        self.assertNotIn('"save_proxy"', self.acl)

    def test_token_is_staged_until_successful_luci_apply(self):
        self.assertIn("callStageToken(value)", self.index)
        self.assertIn("uci.set('myupdate', section_id, '_token_pending', '1')", self.index)
        self.assertIn("document.addEventListener('uci-applied'", self.index)
        self.assertNotIn("originalMapApply", self.index)
        self.assertIn("callApplyToken()", self.index)
        self.assertIn("const TOKEN_PENDING = RUNTIME + '/token.pending';", self.backend)
        self.assertIn("c.get(CONFIG, 'main', '_token_pending') != '1'", self.backend)
        self.assertIn("c.get(CONFIG, 'main', '_token_pending') == '1'", self.backend)
        self.assertIn("function committed_cursor()", self.backend)
        self.assertIn("uci.cursor('/etc/config', delta)", self.backend)
        self.assertIn("let c = committed_cursor(), out = {};", self.backend)
        self.assertIn("fs.chmod(TOKEN, 0o600)", self.backend)
        self.assertIn("c.delete(CONFIG, 'main', '_token_pending')", self.backend)
        self.assertIn("let c = committed_cursor();", self.backend)
        self.assertNotIn("function set_token", self.backend)
        self.assertNotIn('"set_token"', self.acl)

    def test_legacy_direct_commit_rpc_paths_are_removed(self):
        self.assertIn("function save_config", self.backend)
        save_fn = self.backend.split("function save_config(args) {", 1)[1].split("\nfunction stage_token", 1)[0]
        self.assertIn("c.save(CONFIG)", save_fn)
        self.assertNotIn("c.commit(CONFIG)", save_fn)
        self.assertNotIn("function save_proxy", self.backend)
        self.assertNotIn('"save_config"', self.acl)
        self.assertNotIn('"save_proxy"', self.acl)

    def test_firmware_flashing_shows_modal_and_locks_navigation(self):
        self.assertIn("state == 'upgrading'", self.index)
        self.assertIn("id: 'myupdate-flash-overlay'", self.index)
        self.assertIn("'aria-modal': 'true'", self.index)
        self.assertIn("_('正在刷写固件')", self.index)
        self.assertIn("请保持设备供电", self.index)
        self.assertIn("请勿切换菜单", self.index)
        self.assertIn("position:fixed;inset:0;z-index:2147483000", self.index)
        self.assertIn("event.stopImmediatePropagation()", self.index)
        self.assertIn("[ 'Tab', 'Enter', ' ', 'Escape' ]", self.index)

    def test_custom_layout_requeries_rows_after_save(self):
        self.assertIn("Rebuild the custom grid", self.index)
        self.assertIn("var currentRepo = mapNode.querySelector", self.index)
        self.assertIn("var currentVisibility = mapNode.querySelector", self.index)
        self.assertIn("var currentToken = mapNode.querySelector", self.index)
        self.assertIn("while (grid.firstChild) grid.removeChild(grid.firstChild)", self.index)


if __name__ == "__main__":
    unittest.main()
