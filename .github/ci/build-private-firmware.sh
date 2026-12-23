#!/usr/bin/env bash
# Build and publish private-overlay firmware after public Release publication.
# Reuse the public build tree; only /home/ubuntu/files is replaced.
set -Eeuo pipefail
set +x
umask 077

# Private overlay content and generated logs must never be echoed to Actions.
export GIT_TERMINAL_PROMPT=0
unset GIT_TRACE GIT_TRACE_SETUP GIT_TRACE_PACKET GIT_TRACE_PERFORMANCE GIT_CURL_VERBOSE

log() { printf '[private-firmware] %s\n' "$*"; }
fail() { echo "::error::$*" >&2; exit 1; }
skip() { log "SKIP: $*"; exit 0; }

: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${GH_TOKEN:?PERSON_TOKEN is required}"
: "${MINISIGN_SECRET_KEY:?MINISIGN_SECRET_KEY is required}"
: "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"

readonly PRIVATE_REPO="RodmanWang/mylede-c"
readonly TOPDIR="/home/ubuntu/lede"
readonly FILES_DIR="/home/ubuntu/files"
readonly PUBLIC_INPUT="$GITHUB_WORKSPACE/release-input"
readonly PRIVATE_INPUT="$RUNNER_TEMP/private-release-input"
readonly PRIVATE_CHECKOUT="$RUNNER_TEMP/private-config-checkout"
readonly GH_CONFIG_DIR="$RUNNER_TEMP/gh-private-config"

[[ -s "$PUBLIC_INPUT/build-meta.json" ]] || fail "Missing public build metadata: $PUBLIC_INPUT/build-meta.json"
[[ -s "$PUBLIC_INPUT/version.buildinfo" ]] || fail "Missing public version.buildinfo"
PUBLIC_IMAGE="$PUBLIC_INPUT/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
[[ -s "$PUBLIC_IMAGE" ]] || fail "Missing already-staged public firmware image"
PUBLIC_IMAGE_SHA="$(sha256sum "$PUBLIC_IMAGE" | awk '{print $1}')"

[[ -d "$TOPDIR" && -s "$TOPDIR/.config" ]] || fail "LEDE build tree or final .config is missing"
PUBLIC_CONFIG_SHA="$(sha256sum "$TOPDIR/.config" | awk '{print $1}')"
[[ "$PUBLIC_CONFIG_SHA" =~ ^[0-9a-f]{64}$ ]] || fail "Could not fingerprint the public .config"
[[ -d "$FILES_DIR" ]] || fail "Shared files overlay directory is missing"
[[ -d "$TOPDIR/files" ]] || fail "LEDE files overlay link is missing"
[[ "$(readlink -f "$TOPDIR/files")" == "$(readlink -f "$FILES_DIR")" ]] || fail "LEDE files overlay does not point to $FILES_DIR"
TARGET_DIR="$TOPDIR/bin/targets/x86/64"
[[ -d "$TARGET_DIR" ]] || fail "LEDE x86/64 image output directory is missing"
PUBLIC_TARGET_IMAGE="$TARGET_DIR/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
PUBLIC_TARGET_VERSION="$TARGET_DIR/version.buildinfo"
[[ -s "$PUBLIC_TARGET_IMAGE" && -s "$PUBLIC_TARGET_VERSION" ]] || fail "Public target image/version.buildinfo is missing"
PUBLIC_TARGET_BACKUP="$RUNNER_TEMP/public-target-output-backup"
PUBLIC_FILES_BACKUP="$RUNNER_TEMP/public-files-overlay-backup"
mkdir -p "$PUBLIC_TARGET_BACKUP" "$PUBLIC_FILES_BACKUP"
cp -f "$PUBLIC_TARGET_IMAGE" "$PUBLIC_TARGET_BACKUP/firmware.img.gz"
cp -f "$PUBLIC_TARGET_VERSION" "$PUBLIC_TARGET_BACKUP/version.buildinfo"
cp -a "$FILES_DIR/." "$PUBLIC_FILES_BACKUP/"
KEY_FILE="$RUNNER_TEMP/private-minisign.key"
RESTORE_DONE=0
PRIVATE_BUILD_STARTED=0
TOKEN_TEST_REF=""
restore_public_outputs() {
  {
    mkdir -p "$TARGET_DIR"
    cp -f "$PUBLIC_TARGET_BACKUP/firmware.img.gz" "$PUBLIC_TARGET_IMAGE"
    cp -f "$PUBLIC_TARGET_BACKUP/version.buildinfo" "$PUBLIC_TARGET_VERSION"
    find "$FILES_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    cp -a "$PUBLIC_FILES_BACKUP/." "$FILES_DIR/"
  } >/dev/null 2>&1
}
cleanup_private_step() {
  local status=$?
  rm -f "$KEY_FILE"
  if [[ -n "$TOKEN_TEST_REF" ]]; then
    gh api --method DELETE "repos/$PRIVATE_REPO/git/refs/$TOKEN_TEST_REF" >/dev/null 2>&1 || true
  fi
  if [[ "$RESTORE_DONE" != 1 ]]; then
    if restore_public_outputs; then
      RESTORE_DONE=1
    else
      echo "::warning::Could not restore public image outputs after private full-build failure."
    fi
  fi
  # Keep the reused public build tree intact. Only restore the public image
  # and overlay; the runner is ephemeral and its workspace disappears afterward.
  # Remove private source, firmware, signing material and local build logs.
  rm -rf -- "$PRIVATE_CHECKOUT" "$PRIVATE_INPUT" "$GH_CONFIG_DIR" \
    "$RUNNER_TEMP/private-minisign-source" "$RUNNER_TEMP/private-minisign-build" \
    "$RUNNER_TEMP/private-minisign-install" "$RUNNER_TEMP/private-source-notes.md" \
    "$RUNNER_TEMP/private-preflight-report.md" "$RUNNER_TEMP/private-full-build.log" >/dev/null 2>&1 || true
  exit "$status"
}
trap cleanup_private_step EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

export GH_TOKEN GH_PROMPT_DISABLED=1 GH_CONFIG_DIR
mkdir -p "$GH_CONFIG_DIR"
gh auth setup-git --hostname github.com
GIT_TERMINAL_PROMPT=0 git clone --depth=1 "https://github.com/$PRIVATE_REPO.git" "$PRIVATE_CHECKOUT"

PRIVATE_COMMIT="$(git -C "$PRIVATE_CHECKOUT" rev-parse HEAD)"
PRIVATE_COMMIT_SHORT="${PRIVATE_COMMIT:0:12}"
[[ "$PRIVATE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "Invalid private configuration commit metadata"

# A read-only API check is insufficient for Release publishing. Create and
# immediately delete a disposable ref to prove PERSON_TOKEN has Contents: write.
TOKEN_TEST_REF="heads/myupdate-token-write-check-${GITHUB_RUN_ID}"
if ! gh api --method POST "repos/$PRIVATE_REPO/git/refs" \
    -f "ref=refs/$TOKEN_TEST_REF" -f "sha=$PRIVATE_COMMIT" >/dev/null; then
  fail "PERSON_TOKEN can read the private repository but cannot create refs; grant Contents: write on $PRIVATE_REPO."
fi
gh api --method DELETE "repos/$PRIVATE_REPO/git/refs/$TOKEN_TEST_REF" >/dev/null
TOKEN_TEST_REF=""

PRIVATE_FILES="$PRIVATE_CHECKOUT/files"
[[ -d "$PRIVATE_FILES" && ! -L "$PRIVATE_FILES" ]] || skip "Private repository has no files/ overlay yet; public firmware remains the only release."
if ! find "$PRIVATE_FILES" -mindepth 1 -print -quit 2>/dev/null | grep -q .; then
  skip "Private files/ overlay is empty; public firmware remains the only release."
fi

mapfile -t BUILD_VALUES < <(python3 - "$PUBLIC_INPUT/build-meta.json" <<'PY'
import json, re, sys
from pathlib import Path
meta = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
version = meta.get("version", "")
tag = meta.get("tag", "")
release = meta.get("minisign_release") or {}
if not re.fullmatch(r"[0-9]+", version):
    raise SystemExit(f"Public build version is not numeric: {version!r}")
if not tag or any(ch in tag for ch in "\r\n/"):
    raise SystemExit(f"Invalid public build tag: {tag!r}")
if release.get("url", "").rstrip("/").removesuffix(".git") != "https://github.com/jedisct1/minisign":
    raise SystemExit("Unexpected Minisign source repository in build metadata")
if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", release.get("version", "")):
    raise SystemExit("Invalid locked Minisign version")
if not re.fullmatch(r"[0-9a-f]{64}", release.get("sha256", "")):
    raise SystemExit("Invalid locked Minisign archive SHA-256")
print(version)
print(tag)
print(release["version"])
print(release["sha256"])
PY
)
(( ${#BUILD_VALUES[@]} == 4 )) || fail "Could not read the locked build metadata"
PUBLIC_VERSION="${BUILD_VALUES[0]}"
# Keep the exact 14-digit version/tag contract expected by the existing
# MyUpdate validator. Generate a later timestamp after the public build ends,
# so a public-to-personal OTA is detected as an available version.
PRIVATE_VERSION="$(TZ=Asia/Shanghai date +'%Y%m%d%H%M%S')"
[[ "$PRIVATE_VERSION" =~ ^[0-9]{14}$ && "$PRIVATE_VERSION" > "$PUBLIC_VERSION" ]] || fail "Private OTA version is not later than the public build version"
PRIVATE_TAG="mylede-v${PRIVATE_VERSION}"
MINISIGN_VERSION="${BUILD_VALUES[2]}"
MINISIGN_SHA256="${BUILD_VALUES[3]}"

# Replace, do not merge, the shared overlay: only the private repository's
# files/ tree is allowed into this rootfs. Preserve the standard LEDE overlay.
# Suppress filesystem diagnostics here: cp/find errors can contain private
# overlay filenames. Emit only a generic failure without paths or file content.
if ! {
  find "$FILES_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  cp -a "$PRIVATE_FILES/." "$FILES_DIR/"
  mkdir -p "$FILES_DIR/etc/myupdate"
  printf '%s\n' "$PRIVATE_VERSION" > "$FILES_DIR/etc/myupdate/build-version"
  chmod 0644 "$FILES_DIR/etc/myupdate/build-version"
} >/dev/null 2>&1; then
  fail "Could not stage private overlay; filesystem details are suppressed."
fi
chmod 700 "$FILES_DIR" "$PRIVATE_CHECKOUT" "$PRIVATE_INPUT" 2>/dev/null || true

log "Private overlay staged; file names and contents are not printed."
log "Verifying that the private build uses the exact public source revisions"
python3 - "$PUBLIC_INPUT/build-meta.json" "$TOPDIR" "$RUNNER_TEMP/private-preflight-report.md" <<'PY'
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlparse

meta = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
root = Path(sys.argv[2])
lock_path = Path("/home/ubuntu/source-revisions.tsv")
if not lock_path.is_file():
    raise SystemExit("Public source lock is missing")

def canonical_url(value):
    value = value.strip()
    if value.startswith("git@github.com:"):
        value = "https://github.com/" + value.split(":", 1)[1]
    parsed = urlparse(value)
    if parsed.scheme not in ("https", "http") or parsed.netloc.lower() not in ("github.com", "www.github.com"):
        raise SystemExit("Source lock contains an unsupported repository URL")
    path = parsed.path.strip("/").removesuffix(".git")
    if not re.fullmatch(r"[^/]+/[^/]+", path):
        raise SystemExit("Source lock contains an invalid GitHub repository URL")
    return "https://github.com/" + path.lower()

locked = {}
for line_number, line in enumerate(lock_path.read_text(encoding="utf-8").splitlines(), 1):
    fields = line.split("\t")
    if len(fields) != 4:
        raise SystemExit(f"Invalid source-lock record at line {line_number}")
    name, url, ref, commit = fields
    if not name or not ref or name in locked:
        raise SystemExit("Source lock contains an empty or duplicate record")
    if name == "MINISIGN_RELEASE":
        if not re.fullmatch(r"[0-9a-f]{64}", commit):
            raise SystemExit("Minisign source archive digest in source lock is invalid")
        locked[name] = (url, ref, commit)
    else:
        if not re.fullmatch(r"[0-9a-f]{40}", commit):
            raise SystemExit(f"Git commit in source lock is invalid for {name}")
        locked[name] = (canonical_url(url), ref, commit)

# The public build metadata independently records the seven source repositories
# exposed in its release manifest. Require exact agreement with the full lock.
metadata_repositories = meta.get("source_repositories")
if not isinstance(metadata_repositories, dict):
    raise SystemExit("Public build metadata has no source repository map")
metadata_to_lock = {
    "lede": "LEDE",
    "packages": "feed:packages",
    "luci": "feed:luci",
    "openclash": "feed:OpenClash",
    "smartdns": "plugin:smartdns",
    "smartdns_webui": "plugin:smartdns_webui",
    "luci_app_smartdns": "plugin:luci_app_smartdns",
}
for metadata_name, lock_name in metadata_to_lock.items():
    record = metadata_repositories.get(metadata_name)
    if not isinstance(record, dict) or lock_name not in locked:
        raise SystemExit(f"Public metadata or source lock is missing {metadata_name}")
    expected = (
        canonical_url(record.get("url", "")),
        record.get("ref", ""),
        record.get("commit", ""),
    )
    if locked[lock_name] != expected:
        raise SystemExit(f"Public metadata and source lock disagree for {metadata_name}")

if locked.get("LEDE", (None, None, None))[2] != meta.get("lede_commit"):
    raise SystemExit("LEDE commit in public metadata does not match the source lock")

# Enumerate every Git checkout under feeds/ and package/, following package
# symlinks to the external local source checkouts. Ignore build products and
# never print repository paths, filenames, or private overlay information.
checkouts = {}
visited = set()
for scan_root in (root / "feeds", root / "package"):
    if not scan_root.exists():
        raise SystemExit("A required source checkout root is missing")
    for current, dirs, files in os.walk(scan_root, topdown=True, followlinks=True):
        current_path = Path(current)
        try:
            real = current_path.resolve()
        except OSError:
            dirs[:] = []
            continue
        if real in visited:
            dirs[:] = []
            continue
        visited.add(real)
        dirs[:] = [d for d in dirs if d not in {".git", "build_dir", "staging_dir", "tmp", "dl"}]
        git_marker = current_path / ".git"
        if git_marker.exists():
            try:
                remote = subprocess.check_output(
                    ["git", "-C", str(current_path), "remote", "get-url", "origin"],
                    text=True, stderr=subprocess.DEVNULL,
                ).strip()
                head = subprocess.check_output(
                    ["git", "-C", str(current_path), "rev-parse", "HEAD"],
                    text=True, stderr=subprocess.DEVNULL,
                ).strip()
                remote_key = canonical_url(remote)
            except (subprocess.CalledProcessError, SystemExit):
                raise SystemExit("A source Git checkout could not be verified")
            if not re.fullmatch(r"[0-9a-f]{40}", head):
                raise SystemExit("A source Git checkout has an invalid HEAD")
            checkouts.setdefault(remote_key, []).append(head)

# Verify every feed in the source lock, not just the three feeds exposed in
# release metadata. Also verify every locked plugin repository when its Git
# checkout is present under the source/package trees.
for name, (url, ref, commit) in locked.items():
    if name in ("LEDE", "MINISIGN_RELEASE"):
        continue
    if name.startswith("feed:"):
        feed_name = name.split(":", 1)[1]
        feed_path = root / "feeds" / feed_name
        if not (feed_path / ".git").exists():
            raise SystemExit(f"Locked feed checkout is missing: {feed_name}")
        feed_remote = subprocess.check_output(
            ["git", "-C", str(feed_path), "remote", "get-url", "origin"],
            text=True, stderr=subprocess.DEVNULL,
        ).strip()
        if canonical_url(feed_remote) != url:
            raise SystemExit(f"Feed origin differs from the public source lock: {feed_name}")
        actual = subprocess.check_output(
            ["git", "-C", str(feed_path), "rev-parse", "HEAD"],
            text=True, stderr=subprocess.DEVNULL,
        ).strip()
        if actual != commit:
            raise SystemExit(f"Feed HEAD differs from the public source lock: {feed_name}")
    elif name.startswith("plugin:"):
        matching = checkouts.get(url, [])
        if matching and any(head != commit for head in matching):
            raise SystemExit(f"Plugin checkout HEAD differs from the public source lock: {name}")

# Confirm the LEDE checkout itself and all matching repositories discovered
# above. URL-based matching catches additional/custom feeds and plugin worktrees.
lede_remote = subprocess.check_output(
    ["git", "-C", str(root), "remote", "get-url", "origin"],
    text=True, stderr=subprocess.DEVNULL,
).strip()
if canonical_url(lede_remote) != locked["LEDE"][0]:
    raise SystemExit("LEDE origin differs from the public source lock")
actual_lede = subprocess.check_output(
    ["git", "-C", str(root), "rev-parse", "HEAD"],
    text=True, stderr=subprocess.DEVNULL,
).strip()
if actual_lede != locked["LEDE"][2]:
    raise SystemExit("LEDE HEAD differs from the public source lock")
for name, (url, ref, commit) in locked.items():
    if name == "MINISIGN_RELEASE":
        continue
    matching = checkouts.get(url, [])
    if matching and any(head != commit for head in matching):
        raise SystemExit(f"An upstream checkout differs from the public source lock: {name}")

# Verify the independent Minisign Release lock against public build metadata.
minisign = meta.get("minisign_release") or {}
minisign_lock = locked.get("MINISIGN_RELEASE")
expected_minisign = (
    canonical_url(minisign.get("url", "")),
    minisign.get("version", ""),
    minisign.get("sha256", ""),
)
if minisign_lock is None:
    raise SystemExit("Minisign Release source lock is missing")
actual_minisign = (canonical_url(minisign_lock[0]), minisign_lock[1], minisign_lock[2])
if actual_minisign != expected_minisign:
    raise SystemExit("Minisign Release version or SHA-256 differs from public build metadata")

# Produce a concise, safe-to-publish report. It contains upstream provenance
# only; never include private overlay paths, filenames, contents, or build logs.
report_path = Path(sys.argv[3])
git_lock_count = sum(1 for name in locked if name != "MINISIGN_RELEASE")
feed_items = sorted(
    (name.split(":", 1)[1], ref, commit)
    for name, (url, ref, commit) in locked.items()
    if name.startswith("feed:")
)
plugin_items = sorted(
    (name, url, ref, commit, checkouts.get(url, []))
    for name, (url, ref, commit) in locked.items()
    if name.startswith("plugin:")
)
scanned_worktrees = sum(len(heads) for heads in checkouts.values())
matched_plugin_count = sum(1 for _, _, _, commit, heads in plugin_items if heads)
missing_plugin_count = len(plugin_items) - matched_plugin_count

lines = [
    "### 发布前源码一致性检测",
    "",
    "| 检查项 | 结果 | 详情 |",
    "|---|---|---|",
    f"| 公版完整源码锁 | 通过 | 已读取并校验 {git_lock_count} 条 Git 源码锁记录 |",
    "| 七项上游版本映射 | 通过 | build-meta.json 与源码锁逐项一致（7/7） |",
    f"| LEDE 主源码 | 通过 | {locked['LEDE'][2][:12]}；仓库地址与 HEAD 均匹配 |",
    f"| feeds | 通过 | {len(feed_items)} 个锁定 feed 的仓库地址与 HEAD 均匹配 |",
    f"| package / 软链接工作树扫描 | 通过 | 扫描 {scanned_worktrees} 个 Git 工作树；锁定仓库的匹配项均无版本冲突 |",
    f"| 插件源码工作树 | {'通过' if missing_plugin_count == 0 else '有未验证项'} | {matched_plugin_count}/{len(plugin_items)} 个插件发现本地 Git 工作树并核对 HEAD；{missing_plugin_count} 个未发现工作树，未将其标记为 HEAD 已验证 |",
    f"| Minisign 独立 Release 锁 | 通过 | 版本 {minisign_lock[1]}；SHA-256 {minisign_lock[2]}，与公版元数据一致 |",
    "",
    "**锁定 feeds 明细**",
    "",
]
for name, ref, commit in feed_items:
    lines.append(f"- {name}：{commit[:12]}（{ref}）")
lines.extend(["", "**插件源码明细**", ""])
for name, url, ref, commit, heads in plugin_items:
    if heads:
        state = f"HEAD 已核对：{commit[:12]}"
    else:
        state = "未发现本地 Git 工作树（HEAD 未验证）"
    lines.append(f"- {name.split(':', 1)[1]}：{state}")
report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

print(f"Verified {git_lock_count} upstream Git source locks against the public build snapshot.")
print(f"Pre-release report written with {len(feed_items)} feeds, {len(plugin_items)} plugins and {scanned_worktrees} scanned Git worktrees.")
PY

# Reuse every generated product from the successful public build. Do not
# clean build_dir, staging_dir, toolchain, host tools, tmp, or dl. The overlay
# is the only intended input difference; keep the public .config byte-identical.
CURRENT_CONFIG_SHA="$(sha256sum "$TOPDIR/.config" | awk '{print $1}')"
[[ "$CURRENT_CONFIG_SHA" == "$PUBLIC_CONFIG_SHA" ]] || fail "The public .config changed before the private build"

# The LEDE package/install stamp does not include TOPDIR/files in its
# timestamp inputs. Invalidate only that stamp so package/install recopies the
# new overlay into TARGET_DIR. Do not clean packages, build_dir or staging_dir.
mapfile -t PACKAGE_INSTALL_STAMPS < <(
  find "$TOPDIR/staging_dir" -mindepth 3 -maxdepth 3 -type f \
    -path '*/stamp/.package_install' -print
)
(( ${#PACKAGE_INSTALL_STAMPS[@]} == 1 )) || fail "Could not identify exactly one package/install stamp for the active target"
rm -f -- "${PACKAGE_INSTALL_STAMPS[0]}"

log "Invalidated only the package/install stamp; existing package and toolchain products remain reusable."
log "Running make V=s -j$(nproc) -l6 against the reused public build products"
PRIVATE_BUILD_STARTED=1
PRIVATE_BUILD_LOG="$RUNNER_TEMP/private-full-build.log"
if ! make -C "$TOPDIR" V=s -j"$(nproc)" -l6 > "$PRIVATE_BUILD_LOG" 2>&1; then
  chmod 600 "$PRIVATE_BUILD_LOG" 2>/dev/null || true
  fail "Private firmware incremental build failed; detailed logs remain private on the ephemeral runner."
fi
chmod 600 "$PRIVATE_BUILD_LOG"
CURRENT_CONFIG_SHA="$(sha256sum "$TOPDIR/.config" | awk '{print $1}')"
[[ "$CURRENT_CONFIG_SHA" == "$PUBLIC_CONFIG_SHA" ]] || fail "The .config changed during the private full build"

mapfile -t PRIVATE_IMAGES < <(find "$TARGET_DIR" -maxdepth 1 -type f -name 'openwrt-x86-64-generic-squashfs-combined-efi.img.gz' -print | sort)
(( ${#PRIVATE_IMAGES[@]} == 1 )) || fail "Expected exactly one rebuilt private EFI image, found ${#PRIVATE_IMAGES[@]}"
rm -rf "$PRIVATE_INPUT"
mkdir -p "$PRIVATE_INPUT"
PRIVATE_IMAGE="$PRIVATE_INPUT/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
cp -f "${PRIVATE_IMAGES[0]}" "$PRIVATE_IMAGE"
[[ -s "$PRIVATE_IMAGE" ]] || fail "Private firmware image is empty"

# Verify the generated SquashFS itself, not merely the overlay staging tree.
# This proves the per-build private version marker survived rootfs assembly.
mapfile -t ROOTFS_IMAGES < <(
  find "$TOPDIR/build_dir" -type f -name 'root.squashfs' -print
)
(( ${#ROOTFS_IMAGES[@]} == 1 )) || fail "Could not identify exactly one generated root.squashfs for private verification"
UNSQUASHFS_BIN="$(command -v unsquashfs || true)"
if [[ -z "$UNSQUASHFS_BIN" || ! -x "$UNSQUASHFS_BIN" ]]; then
  UNSQUASHFS_BIN="$(find "$TOPDIR/staging_dir/host/bin" -maxdepth 1 -type f -name 'unsquashfs' -print -quit 2>/dev/null || true)"
fi
[[ -n "$UNSQUASHFS_BIN" && -x "$UNSQUASHFS_BIN" ]] || fail "unsquashfs is unavailable; refusing to publish an unverified private image"
ROOTFS_PRIVATE_VERSION="$("$UNSQUASHFS_BIN" -cat "${ROOTFS_IMAGES[0]}" etc/myupdate/build-version 2>/dev/null)" || fail "Private version marker is missing from the generated root filesystem"
[[ "$ROOTFS_PRIVATE_VERSION" == "$PRIVATE_VERSION" ]] || fail "Generated root filesystem does not contain the expected private version marker"

PRIVATE_IMAGE_SHA="$(sha256sum "$PRIVATE_IMAGE" | awk '{print $1}')"
[[ "$PRIVATE_IMAGE_SHA" != "$PUBLIC_IMAGE_SHA" ]] || fail "Private firmware image is byte-identical to the public firmware; refusing to publish"

cp -f "$PUBLIC_INPUT/version.buildinfo" "$PRIVATE_INPUT/version.buildinfo"
# Restore the original public image path; the public Release is already published.
restore_public_outputs
RESTORE_DONE=1

# The generic public image remains staged in release-input/. On normal public
# builds its artifact was uploaded before this script; private-only rebuilds skip
# that upload entirely. Verify the staged public image was not changed by the private full build.
[[ "$(sha256sum "$PUBLIC_IMAGE" | awk '{print $1}')" == "$PUBLIC_IMAGE_SHA" ]] || fail "Public staged firmware image changed during private full build"

python3 - "$PUBLIC_INPUT/build-meta.json" "$PRIVATE_INPUT/build-meta.json" "$PRIVATE_INPUT/manifest.json" "$PRIVATE_IMAGE" "$PRIVATE_VERSION" "$PRIVATE_TAG" <<'PY'
import hashlib, json, re, sys
from pathlib import Path

public_meta_path, private_meta_path, manifest_path, image_path = map(Path, sys.argv[1:5])
version, tag = sys.argv[5:7]
meta = json.loads(public_meta_path.read_text(encoding="utf-8"))
meta["version"] = version
meta["tag"] = tag
private_meta_path.write_text(json.dumps(meta, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

compatibility = meta.get("compatibility") or {}
target = compatibility.get("target", "")
subtarget = compatibility.get("subtarget", "")
arch = compatibility.get("arch", "")
if {"target": target, "subtarget": subtarget, "arch": arch} != {
    "target": "x86", "subtarget": "64", "arch": "x86_64"
}:
    raise SystemExit("Private image metadata is not x86/64")

sources = {}
for source in meta["source_repositories"].values():
    url = source["url"]
    match = re.fullmatch(r"https://github\.com/([^/]+/[^/]+?)(?:\.git)?", url)
    if not match:
        raise SystemExit(f"Invalid locked GitHub repository URL: {url!r}")
    repository = match.group(1)
    commit = source["commit"]
    ref = source["ref"]
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise SystemExit(f"Invalid full source commit SHA for {repository}: {commit!r}")
    display_ref = ref.removeprefix("refs/heads/") if ref.startswith("refs/heads/") else ref
    sources[repository] = {
        "ref": f"{display_ref} (preflight-locked)",
        "commit": commit,
        "short_commit": commit[:7],
    }

digest = hashlib.sha256()
with image_path.open("rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)

manifest = {
    "schema_version": 2,
    "version": version,
    "tag": tag,
    "channel": "stable",
    "sources": sources,
    "source_repositories": meta["source_repositories"],
    "minisign_release": meta["minisign_release"],
    "partition_layout": meta["partition_layout"],
    "lan_address": meta["lan_address"],
    "compatibility": {
        "target": target,
        "subtarget": subtarget,
        "arch": arch,
        "device_policy": "target",
        "devices": [],
    },
    "image": {
        "asset": image_path.name,
        "sha256": digest.hexdigest(),
        "size": image_path.stat().st_size,
    },
}
manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"Private OTA manifest: version={version}, tag={tag}, image_size={image_path.stat().st_size}")
PY

# Reuse the Minisign executable already built, smoke-tested and used to sign
# the public Release earlier in this same workflow.
MINISIGN_BIN="$(command -v minisign || true)"
[[ -n "$MINISIGN_BIN" && -x "$MINISIGN_BIN" ]] || fail "The verified public-build Minisign executable is unavailable"

printf '%s' "$MINISIGN_SECRET_KEY" | base64 --decode > "$KEY_FILE"
chmod 600 "$KEY_FILE"
"$MINISIGN_BIN" -S -W -s "$KEY_FILE" \
  -m "$PRIVATE_INPUT/manifest.json" \
  -x "$PRIVATE_INPUT/manifest.minisig" \
  -t 'MyLEDE firmware release'
rm -f "$KEY_FILE"

python3 "$GITHUB_WORKSPACE/tests/ota/validate_release.py" \
  "$PRIVATE_INPUT/manifest.json" "$PRIVATE_IMAGE"

# Match the public Release presentation and OTA contract: one downloadable
# firmware asset; signed manifest and signature embedded in the hidden body.
META="$(cat "$PRIVATE_INPUT/build-meta.json")"
LEDE_COMMIT="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["lede_commit"])' <<< "$META")"
PARTITION_VALUES="$(python3 - "$PRIVATE_INPUT/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
p = m["partition_layout"]
u = p["upstream_defaults_mib"]
for value in (p["kernel_partsize_mib"], p["rootfs_partsize_mib"], u["kernel_partsize"], u["rootfs_partsize"]):
    if not isinstance(value, int) or isinstance(value, bool) or value <= 0:
        raise SystemExit("Invalid partition layout in private manifest")
    print(value)
PY
)"
mapfile -t PARTITION_VALUES_ARRAY <<< "$PARTITION_VALUES"
(( ${#PARTITION_VALUES_ARRAY[@]} == 4 )) || fail "Invalid private manifest partition layout"
KERNEL_PARTSIZE="${PARTITION_VALUES_ARRAY[0]}"
ROOTFS_PARTSIZE="${PARTITION_VALUES_ARRAY[1]}"
UPSTREAM_KERNEL_PARTSIZE="${PARTITION_VALUES_ARRAY[2]}"
UPSTREAM_ROOTFS_PARTSIZE="${PARTITION_VALUES_ARRAY[3]}"

python3 - "$PRIVATE_INPUT/build-meta.json" "$RUNNER_TEMP/private-source-notes.md" <<'PY'
import json, sys
from pathlib import Path
meta = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
sources = meta["sources"]
repositories = meta["source_repositories"]
items = [
    ("LEDE", "lede", meta["lede_commit"]),
    ("Packages", "packages", sources["packages"]),
    ("LuCI", "luci", sources["luci"]),
    ("SmartDNS", "smartdns", sources["smartdns"]),
    ("SmartDNS WebUI", "smartdns_webui", sources["smartdns_webui"]),
    ("LuCI App SmartDNS", "luci_app_smartdns", sources["luci_app_smartdns"]),
    ("OpenClash", "openclash", sources["openclash"]),
]
with Path(sys.argv[2]).open("w", encoding="utf-8") as stream:
    for label, key, commit in items:
        url = repositories[key]["url"].rstrip("/").removesuffix(".git")
        stream.write(f"- {label}: [{commit[:7]}]({url}/commit/{commit})" + chr(10))
PY
cat > "$PRIVATE_INPUT/release-notes.md" <<EOF
MyLEDE x86-64 个人配置固件自动编译发布。

- 固件版本：${PRIVATE_VERSION}
- 固件文件：$(basename "$PRIVATE_IMAGE")
- 私有配置提交：[${PRIVATE_COMMIT_SHORT}](https://github.com/$PRIVATE_REPO/commit/$PRIVATE_COMMIT)

### 本次固件分区布局

- 本次固件内核分区大小：${KERNEL_PARTSIZE} MiB
- 本次固件根文件系统分区大小：${ROOTFS_PARTSIZE} MiB
- 上游源码默认值：内核 ${UPSTREAM_KERNEL_PARTSIZE} MiB，根文件系统 ${UPSTREAM_ROOTFS_PARTSIZE} MiB

### 本次编译使用的源码版本

EOF
cat "$RUNNER_TEMP/private-source-notes.md" >> "$PRIVATE_INPUT/release-notes.md"
printf '\n' >> "$PRIVATE_INPUT/release-notes.md"
cat "$RUNNER_TEMP/private-preflight-report.md" >> "$PRIVATE_INPUT/release-notes.md"
cat >> "$PRIVATE_INPUT/release-notes.md" <<EOF

### 私有固件产物检测

- LEDE .config：增量编译前后 SHA-256 一致。
- 私有 rootfs：已从生成的 SquashFS 中读取并匹配本次私有版本标记。
- 私有固件：SHA-256 与本轮公版固件不同。
- OTA Manifest：清单与固件镜像通过发布契约校验。
- Minisign：已为 OTA Manifest 生成签名文件。

EOF

MANIFEST_B64="$(base64 < "$PRIVATE_INPUT/manifest.json" | tr -d '\n')"
SIGNATURE_B64="$(base64 < "$PRIVATE_INPUT/manifest.minisig" | tr -d '\n')"
[[ -n "$MANIFEST_B64" && -n "$SIGNATURE_B64" ]] || fail "Could not encode private OTA manifest/signature"
cat >> "$PRIVATE_INPUT/release-notes.md" <<EOF

<!-- MYLEDE_OTA_METADATA_V1
manifest.json.base64:$MANIFEST_B64
manifest.minisig.base64:$SIGNATURE_B64
-->
EOF

if ! {
  if gh release view "$PRIVATE_TAG" --repo "$PRIVATE_REPO" >/dev/null 2>&1; then
    gh release upload "$PRIVATE_TAG" "$PRIVATE_IMAGE" --repo "$PRIVATE_REPO" --clobber
    gh release edit "$PRIVATE_TAG" --repo "$PRIVATE_REPO" \
      --title "MyLEDE ${PRIVATE_VERSION}" \
      --notes-file "$PRIVATE_INPUT/release-notes.md" \
      --latest
  else
    gh release create "$PRIVATE_TAG" "$PRIVATE_IMAGE" \
      --repo "$PRIVATE_REPO" \
      --title "MyLEDE ${PRIVATE_VERSION}" \
      --notes-file "$PRIVATE_INPUT/release-notes.md" \
      --latest
  fi
} >/dev/null 2>&1; then
  fail "Private Release publishing failed; command output is suppressed."
fi

# Assert the private Release exposes exactly one downloadable asset and keeps
# the OTA metadata block in its body. No private file is uploaded as an Actions
# artifact or to the public repository.
gh api "repos/$PRIVATE_REPO/releases/tags/$PRIVATE_TAG" > "$RUNNER_TEMP/private-release.json"
python3 - "$RUNNER_TEMP/private-release.json" "$(basename "$PRIVATE_IMAGE")" <<'PY'
import json, sys
release = json.load(open(sys.argv[1], encoding="utf-8"))
assets = release.get("assets") or []
expected = sys.argv[2]
if len(assets) != 1 or assets[0].get("name") != expected:
    raise SystemExit(f"Private Release must contain only {expected!r}; got {[a.get('name') for a in assets]!r}")
body = release.get("body") or ""
if "<!-- MYLEDE_OTA_METADATA_V1" not in body or "manifest.json.base64:" not in body or "manifest.minisig.base64:" not in body:
    raise SystemExit("Private Release body is missing the MyLEDE OTA metadata block")
if release.get("draft") or release.get("prerelease"):
    raise SystemExit("Private Release must be published and not a prerelease")
print("Private Release contract verified: one firmware asset and embedded signed OTA metadata.")
PY

[[ "$(sha256sum "$PUBLIC_IMAGE" | awk '{print $1}')" == "$PUBLIC_IMAGE_SHA" ]] || fail "Public staged firmware image changed before private job completion"
log "Private OTA Release published successfully."
log "Private firmware is not uploaded as an Actions artifact and is not published to the public repository."
