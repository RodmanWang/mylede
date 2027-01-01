from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
PLUGIN = ROOT / "luci-app-myupdate"
TASK = (PLUGIN / "root/usr/libexec/myupdate/task.sh").read_text()
DOWNLOAD = (PLUGIN / "root/usr/libexec/myupdate/github-download-asset.sh").read_text()
RPC = (PLUGIN / "root/usr/share/rpcd/ucode/myupdate.uc").read_text()
VIEW = (PLUGIN / "htdocs/luci-static/resources/view/myupdate/index.js").read_text()


class DownloadProgressContractTests(unittest.TestCase):
    def test_downloader_publishes_atomic_byte_progress(self):
        self.assertIn("publish_progress()", DOWNLOAD)
        self.assertIn('"percent":%s', DOWNLOAD)
        self.assertIn('"downloaded_bytes":%s', DOWNLOAD)
        self.assertIn('"total_bytes":%s', DOWNLOAD)
        self.assertIn('mv "$PROGRESS_TMP" "$R/progress.json"', DOWNLOAD)

    def test_download_progress_is_exposed_to_luci(self):
        self.assertIn("progress_raw = fs.readfile(RUNTIME + '/progress.json')", RPC)
        self.assertIn("status.download_percent = progress.percent", RPC)
        self.assertIn("status.downloaded_bytes = progress.downloaded_bytes", RPC)
        self.assertIn("status.total_bytes = progress.total_bytes", RPC)
        self.assertIn("s.download_percent", VIEW)
        self.assertIn("s.downloaded_bytes", VIEW)
        self.assertIn("s.total_bytes", VIEW)

    def test_download_workers_poll_cooperative_cancel_and_are_reaped(self):
        self.assertIn("cancelled()", DOWNLOAD)
        self.assertIn('if [ -e "$R/cancel" ]; then', DOWNLOAD)
        self.assertIn("stop_workers", DOWNLOAD)
        self.assertIn("for pid in $PIDS; do wait", DOWNLOAD)

    def test_parallel_download_validates_each_range_before_assembly(self):
        self.assertIn("WORKERS=4", DOWNLOAD)
        self.assertIn("content-range:", DOWNLOAD)
        self.assertIn('bytes $START-$END/$EXPECTED_SIZE', DOWNLOAD)
        self.assertIn('cat "$T/part.$i" >> "$T/file"', DOWNLOAD)
        self.assertIn('wc -c < "$T/file"', DOWNLOAD)

    def test_tmp_capacity_is_checked_before_firmware_download(self):
        self.assertIn("df -Pk /tmp", TASK)
        self.assertIn("NEED_KB=", TASK)
        self.assertIn("可用空间不足", TASK)

    def test_upgrade_runs_native_preflight_and_partition_guard(self):
        self.assertIn('sysupgrade -T "$R/firmware.bin"', TASK)
        self.assertIn("check-partition-layout.sh", TASK)
        self.assertIn("prepare-sysupgrade-backup.sh", TASK)
        self.assertLess(TASK.index('sysupgrade -T "$R/firmware.bin"'),
                        TASK.index("check-partition-layout.sh"))
        self.assertLess(TASK.rindex("check-partition-layout.sh"),
                        TASK.rindex("prepare-sysupgrade-backup.sh"))

    def test_manual_upload_persists_readable_version_metadata(self):
        self.assertIn("printf '%s\\n' \"$VERSION\" > \"$R/image-version\"", TASK)
        self.assertNotIn("printf '%s\\\\n' \"$VERSION\" > \"$R/image-version\"", TASK)
        self.assertIn('cat "$R/image-version"', TASK)

    def test_signed_manifest_is_verified_before_firmware_is_accepted(self):
        self.assertIn("verify-manifest.sh", TASK)
        self.assertIn("verify-image.sh", TASK)
        self.assertLess(TASK.index("verify-manifest.sh"),
                        TASK.index('"$LIBEXEC_DIR/github-download-asset.sh" "$OWNER" "$REPO" "$VIS" "$ASSET_ID"'))
        self.assertIn("image_verified", TASK)


if __name__ == "__main__":
    unittest.main()
