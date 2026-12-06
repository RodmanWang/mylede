import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD_SCRIPT = ROOT / "scripts/build-myupdate-package.sh"


class MyUpdatePackageExportTests(unittest.TestCase):
    def test_export_searches_feed_and_target_package_directories(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn('"$TOPDIR/bin/packages"', script)
        self.assertIn('"$TOPDIR/bin/targets"', script)
        self.assertIn('for root in "${package_search_roots[@]}"', script)
        self.assertIn('find "$root" -type f -name "$pattern" -print', script)

    def test_export_deduplicates_identical_ipk_filenames(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn("declare -A seen_package_files=()", script)
        self.assertIn('seen_package_files["$package_name"]=1', script)

    def test_required_coreutils_applets_are_selected_and_built(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn("CONFIG_PACKAGE_coreutils-base64", script)
        self.assertIn("CONFIG_PACKAGE_coreutils-sha256sum", script)
        self.assertIn('COREUTILS_PATH="package/feeds/packages/coreutils"', script)
        self.assertIn('make "$COREUTILS_PATH/compile" V=s -j1', script)

    def test_missing_dependency_error_reports_searched_locations(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn('已检查：${package_search_roots[*]}', script)

    def test_builds_standard_local_opkg_index_and_offline_archive(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn('scripts/ipkg-make-index.sh', script)
        self.assertIn('cd "$OUTPUT_DIR"', script)
        self.assertIn('"$INDEX_GENERATOR" . > Packages', script)
        self.assertIn('Packages.gz', script)
        self.assertIn('myupdate-offline.tar.gz', script)
        self.assertIn('sha256sum ./*.ipk Packages Packages.gz install-myupdate.sh', script)

    def test_offline_installer_uses_local_feed_and_installs_only_top_level_packages(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn('src/gz myupdate-offline file://$BUNDLE_DIR', script)
        self.assertIn('opkg -f "$CONFIG_FILE" update', script)
        self.assertIn('opkg -f "$CONFIG_FILE" install luci-app-myupdate luci-i18n-myupdate-zh-cn', script)
        self.assertIn('option check_signature 0', script)
        self.assertIn('trap cleanup EXIT', script)
        self.assertIn("trap 'exit 1' HUP INT TERM", script)

    def test_output_removes_stale_package_indexes_and_archives(self):
        script = BUILD_SCRIPT.read_text()
        self.assertIn("-name '*.ipk'", script)
        self.assertIn("-name 'myupdate-offline.tar.gz'", script)


if __name__ == "__main__":
    unittest.main()
