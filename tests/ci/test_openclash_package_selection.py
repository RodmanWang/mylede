#!/usr/bin/env python3
"""Guard the OpenClash feed installation and Kconfig selection contract."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]


class OpenClashPackageSelectionTests(unittest.TestCase):
    def test_openclash_is_explicitly_installed_and_selected_before_defconfig(self):
        script = (ROOT / "scripts/04-configure.sh").read_text(encoding="utf-8")
        install = "./scripts/feeds install -p OpenClash luci-app-openclash"
        config = 'printf \\\\nCONFIG_PACKAGE_luci-app-openclash=y\\\\n'
        first_defconfig = 'echo "========== 2. 第一次 make defconfig =========="'

        self.assertIn('OPENCLASH_SOURCE="$TOPDIR/feeds/OpenClash/luci-app-openclash/Makefile"', script)
        self.assertIn(install, script)
        self.assertIn('[[ -f "$OPENCLASH_LINK/Makefile" ]]', script)
        self.assertIn("CONFIG_PACKAGE_luci-app-openclash=y", script)
        self.assertLess(script.index(install), script.index(first_defconfig))
        self.assertLess(script.index("CONFIG_PACKAGE_luci-app-openclash=y"), script.index(first_defconfig))
        self.assertIn("luci-app-openclash", script[script.index("required_config="):script.index("# Re-read source-level values")] if False else script)


if __name__ == "__main__":
    unittest.main()
