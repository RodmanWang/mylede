#!/usr/bin/env python3
"""Contract tests for preserving MyUpdate's administrator UCI configuration."""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
PACKAGE_MAKEFILE = ROOT / "luci-app-myupdate/Makefile"
PACKAGE_CONFIG = ROOT / "luci-app-myupdate/root/etc/config/myupdate"


class PackageConfigPreservationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = PACKAGE_MAKEFILE.read_text(encoding="utf-8")
        cls.postinst = cls.source.split(
            "define Package/luci-app-myupdate/postinst\n", 1
        )[1].split("\nendef", 1)[0]

    def test_main_uci_file_is_not_shipped_or_declared_as_a_conffile(self):
        self.assertFalse(PACKAGE_CONFIG.exists())
        self.assertNotIn("define Package/luci-app-myupdate/conffiles", self.source)

    def test_postinst_creates_config_only_when_it_is_absent(self):
        self.assertIn('if [ ! -e "$$ROOT/etc/config/myupdate" ]; then', self.postinst)
        self.assertIn("config myupdate 'main'", self.postinst)
        for option in ("github_token", "minisign_public_key", "repo_owner", "repo_name"):
            self.assertIn(f"option {option} ''", self.postinst)
        self.assertIn('> "$$ROOT/etc/config/myupdate"', self.postinst)
        self.assertIn('elif [ ! -f "$$ROOT/etc/config/myupdate" ]; then', self.postinst)
        self.assertIn('chmod 0600 "$$ROOT/etc/config/myupdate"', self.postinst)

    def test_postinst_preserves_existing_config_without_import_or_replacement(self):
        self.assertNotIn("cat > /etc/config/myupdate", self.postinst)
        self.assertNotIn("uci import myupdate", self.postinst)
        self.assertNotIn('uci set myupdate.main', self.postinst.split(
            'if [ ! -e "$$ROOT/etc/config/myupdate" ]; then', 1
        )[0])

    def test_postinst_uses_make_escaped_root_variables(self):
        self.assertIn('ROOT="$$\u007bIPKG_INSTROOT\u007d"', self.postinst)
        self.assertNotIn('"$ROOT/etc/', self.postinst)

    def test_postinst_skips_runtime_actions_for_offline_install_root(self):
        self.assertIn('[ -n "$$\u007bIPKG_INSTROOT\u007d" ] && exit 0', self.postinst)


if __name__ == "__main__":
    unittest.main()
