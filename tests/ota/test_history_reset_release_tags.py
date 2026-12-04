#!/usr/bin/env python3
"""Contract tests for cleanup of orphaned tags and expired releases."""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/manual-history-reset.yml"


class HistoryResetReleaseTagTests(unittest.TestCase):
    def test_orphan_firmware_tags_are_removed_before_release_retention(self):
        source = WORKFLOW.read_text(encoding="utf-8")
        release_inventory = 'gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" --jq \'[]?.tag_name\''
        tag_inventory = 'gh api --paginate "repos/$GITHUB_REPOSITORY/git/matching-refs/tags"'
        orphan_match = 'if tag.startswith("mylede-v") and tag not in release_tags:'
        orphan_delete = 'done < "$RUNNER_TEMP/orphan-release-tags.txt"'
        retention_inventory = 'gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" --jq \'.[] | [.tag_name, (.published_at // ""), (.prerelease | tostring)] | @tsv\''
        self.assertIn("existing-release-tags.txt", source)
        self.assertIn(tag_inventory, source)
        self.assertIn(orphan_match, source)
        self.assertIn("ORPHAN_TAG_DELETED", source)
        self.assertIn("toolchain-cache", source)
        self.assertLess(source.index("orphan-release-tags.txt"), source.index(retention_inventory))
        self.assertIn(orphan_delete, source)

    def test_expired_release_is_deleted_before_its_tag_ref(self):
        source = WORKFLOW.read_text(encoding="utf-8")
        release_delete = 'gh release delete "$tag" --repo "$GITHUB_REPOSITORY" --yes'
        tag_delete = 'gh api --method DELETE "repos/$GITHUB_REPOSITORY/git/refs/$encoded_ref"'
        self.assertIn(release_delete, source)
        self.assertIn(tag_delete, source)
        release_delete_at = source.index(release_delete)
        tag_delete_at = source.index(tag_delete, release_delete_at)
        self.assertLess(release_delete_at, tag_delete_at)
        self.assertNotIn("--cleanup-tag", source)

    def test_tag_ref_is_url_encoded_and_deletion_is_reported(self):
        source = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('urllib.parse.quote("tags/" + sys.argv[1], safe="")', source)
        self.assertIn('TAG_DELETED=$((TAG_DELETED + 1))', source)
        self.assertIn('echo "- 删除过期 Release 对应 Git 标签：$TAG_DELETED 个"', source)
        self.assertIn('echo "- 优先清理无对应 Release 的孤立固件标签：$ORPHAN_TAG_DELETED 个"', source)
        self.assertIn('echo "已删除 Release 及其对应 tag：$tag"', source)


if __name__ == "__main__":
    unittest.main()
