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


if __name__ == "__main__":
    unittest.main()
