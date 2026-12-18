#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

: "${GH_TOKEN:?PERSON_TOKEN is required}"
: "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
: "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"

readonly PRIVATE_REPO="RodmanWang/mylede-c"
readonly LOCK_DIR="$GITHUB_WORKSPACE/source-lock"
readonly DOWNLOAD_DIR="$RUNNER_TEMP/private-smoke-dl"
readonly TEST_TAG="mylede-private-publish-smoke-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
readonly TEST_ASSET="$RUNNER_TEMP/private-release-smoke-test.txt"

export GH_TOKEN GH_PROMPT_DISABLED=1

cleanup() {
  local status=$?
  if gh release view "$TEST_TAG" --repo "$PRIVATE_REPO" >/dev/null 2>&1; then
    gh release delete "$TEST_TAG" --repo "$PRIVATE_REPO" --yes --cleanup-tag >/dev/null 2>&1 || true
  fi
  rm -f "$TEST_ASSET"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

PRIVATE_BUILD_SCRIPT="$GITHUB_WORKSPACE/.github/ci/build-private-firmware.sh"
grep -Fq 'MINISIGN_ARCHIVE="/home/ubuntu/dl/minisign-${MINISIGN_VERSION}.tar.gz"' "$PRIVATE_BUILD_SCRIPT" || {
  echo "::error::Private repack script does not use the verified /home/ubuntu/dl Minisign archive path."
  exit 1
}

# Verify that this test is using the exact Minisign archive locked by the
# earlier successful build, and put it at the path consumed by the fixed
# private-repack script.
python3 - "$LOCK_DIR" "$DOWNLOAD_DIR" <<'PY'
import hashlib
import re
import shutil
import sys
from pathlib import Path

lock_dir, download_dir = map(Path, sys.argv[1:])
lock = lock_dir / "source-revisions.tsv"
if not lock.is_file():
    raise SystemExit(f"Missing source lock manifest: {lock}")

entries = [
    line.split("\t")
    for line in lock.read_text(encoding="utf-8").splitlines()
    if line.startswith("MINISIGN_RELEASE\t")
]
if len(entries) != 1 or len(entries[0]) != 4:
    raise SystemExit("Expected exactly one locked MINISIGN_RELEASE entry")

_, _, version, expected = entries[0]
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", version):
    raise SystemExit(f"Invalid locked Minisign version: {version!r}")
if not re.fullmatch(r"[0-9a-f]{64}", expected):
    raise SystemExit("Invalid locked Minisign SHA-256")

archive = lock_dir / f"minisign-{version}.tar.gz"
if not archive.is_file() or archive.stat().st_size == 0:
    raise SystemExit(f"Missing Minisign archive in downloaded Actions artifact: {archive}")
actual = hashlib.sha256(archive.read_bytes()).hexdigest()
if actual != expected:
    raise SystemExit(f"Minisign SHA-256 mismatch: expected {expected}, got {actual}")

download_dir.mkdir(parents=True, exist_ok=True)
target = download_dir / archive.name
shutil.copyfile(archive, target)
target.chmod(0o644)
if hashlib.sha256(target.read_bytes()).hexdigest() != expected:
    raise SystemExit("Minisign archive verification failed after copying to /home/ubuntu/dl")

print(f"Verified locked Minisign {version} at {target}")
PY

gh repo view "$PRIVATE_REPO" --json nameWithOwner >/dev/null

cat > "$TEST_ASSET" <<EOF
MyLEDE private Release publishing smoke test
workflow_run_id=$GITHUB_RUN_ID
workflow_run_attempt=$GITHUB_RUN_ATTEMPT
source_run_id=${SOURCE_RUN_ID}
This temporary asset is not firmware and will be deleted after verification.
EOF

# Create a disposable prerelease and upload a small test asset. A published
# prerelease can be retrieved through the release-by-tag API used below; it is
# deleted immediately after verification and is not a firmware release.
gh release create "$TEST_TAG" "$TEST_ASSET" \
  --repo "$PRIVATE_REPO" \
  --title "Temporary private Release upload test" \
  --notes "Automated smoke test; this temporary prerelease is deleted by the workflow." \
  --prerelease

gh api "repos/$PRIVATE_REPO/releases/tags/$TEST_TAG" > "$RUNNER_TEMP/private-release-smoke.json"
python3 - "$RUNNER_TEMP/private-release-smoke.json" "$(basename "$TEST_ASSET")" <<'PY'
import json
import sys

release = json.load(open(sys.argv[1], encoding="utf-8"))
assets = release.get("assets") or []
expected = sys.argv[2]
if len(assets) != 1 or assets[0].get("name") != expected:
    raise SystemExit(f"Expected exactly one uploaded smoke-test asset {expected!r}; got {[a.get('name') for a in assets]!r}")
if release.get("draft") or not release.get("prerelease"):
    raise SystemExit("Smoke-test Release must be published and marked as prerelease")
print("Private Release API verification passed: draft Release created and test asset uploaded.")
PY

gh release delete "$TEST_TAG" --repo "$PRIVATE_REPO" --yes --cleanup-tag
trap - EXIT
rm -f "$TEST_ASSET"
echo "Private Release smoke test passed; temporary Release and tag were deleted."
