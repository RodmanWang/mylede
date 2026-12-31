#!/usr/bin/env python3
"""Guard the OpenClash feed installation and Kconfig selection contract."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]


class OpenClashPackageSelectionTests(unittest.TestCase):
    def test_lan_validation_ignores_config_generate_indentation(self):
        script = (ROOT / "scripts/04-configure.sh").read_text(encoding="utf-8")

        self.assertIn("sed -E 's/^[[:space:]]+//'", script)
        self.assertIn("grep -Fx --", script)
        self.assertIn('>/dev/null || {', script)
        self.assertNotIn("grep -Fqx", script)
        self.assertIn('package/base-files/files/bin/config_generate" |', script)

    def test_openclash_is_explicitly_installed_and_selected_before_defconfig(self):
        script = (ROOT / "scripts/04-configure.sh").read_text(encoding="utf-8")
        install = "./scripts/feeds install -p OpenClash luci-app-openclash"
        first_defconfig = 'echo "========== 2. 第一次 make defconfig =========="'

        self.assertIn('OPENCLASH_SOURCE="$TOPDIR/feeds/OpenClash/luci-app-openclash/Makefile"', script)
        self.assertIn(install, script)
        self.assertIn('[[ -f "$OPENCLASH_LINK/Makefile" ]]', script)
        self.assertIn(r"printf '\nCONFIG_PACKAGE_luci-app-openclash=y\n'", script)
        self.assertLess(script.index(install), script.index(first_defconfig))
        self.assertLess(script.index("CONFIG_PACKAGE_luci-app-openclash=y"), script.index(first_defconfig))
        self.assertIn("for package in luci-app-smartdns luci-app-myupdate luci-app-openclash", script)


if __name__ == "__main__":
    unittest.main()
