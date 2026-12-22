#!/usr/bin/env bash
# Build and publish the private-overlay firmware after the public Release is
# published. This script never writes to release-input/.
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
  # After a private build, remove generated private build products and leave
  # only the already-published public image/version in the workspace.
  if [[ "$PRIVATE_BUILD_STARTED" == 1 && "$RESTORE_DONE" == 1 ]]; then
    if {
      rm -rf -- "$TOPDIR/build_dir" "$TOPDIR/staging_dir" "$TOPDIR/tmp" "$TOPDIR/bin"
      mkdir -p "$TARGET_DIR"
      cp -f "$PUBLIC_TARGET_BACKUP/firmware.img.gz" "$PUBLIC_TARGET_IMAGE"
      cp -f "$PUBLIC_TARGET_BACKUP/version.buildinfo" "$PUBLIC_TARGET_VERSION"
    } >/dev/null 2>&1; then
      :
    else
      echo "::warning::Private build workspace cleanup was incomplete; details are suppressed."
    fi
  fi
  # Remove private source, firmware, signing material and local build logs.
  rm -rf -- "$PRIVATE_CHECKOUT" "$PRIVATE_INPUT" "$GH_CONFIG_DIR" \
    "$RUNNER_TEMP/private-minisign-source" "$RUNNER_TEMP/private-minisign-build" \
    "$RUNNER_TEMP/private-minisign-install" "$RUNNER_TEMP/private-source-notes.md" \
    "$RUNNER_TEMP/private-full-build.log" >/dev/null 2>&1 || true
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
python3 - "$PUBLIC_INPUT/build-meta.json" "$TOPDIR" <<'PY'
import json, subprocess, sys
from pathlib import Path

meta = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
root = Path(sys.argv[2])
lock_path = Path("/home/ubuntu/source-revisions.tsv")
if not lock_path.is_file():
    raise SystemExit(f"Public source lock is missing: {lock_path}")
locked = {}
for line in lock_path.read_text(encoding="utf-8").splitlines():
    fields = line.split("\t")
    if len(fields) != 4:
        raise SystemExit(f"Invalid source-lock row: {line!r}")
    name, url, ref, commit = fields
    if name in locked:
        raise SystemExit(f"Duplicate source-lock entry: {name}")
    locked[name] = commit

expected_lock = {
    "LEDE": meta["lede_commit"],
    "feed:packages": meta["sources"]["packages"],
    "feed:luci": meta["sources"]["luci"],
    "feed:OpenClash": meta["sources"]["openclash"],
    "plugin:smartdns": meta["sources"]["smartdns"],
    "plugin:smartdns_webui": meta["sources"]["smartdns_webui"],
    "plugin:luci_app_smartdns": meta["sources"]["luci_app_smartdns"],
}
for name, expected in expected_lock.items():
    actual = locked.get(name)
    if actual != expected:
        raise SystemExit(f"{name}: source lock mismatch: expected {expected}, got {actual}")
    print(f"{name}: {actual}")

# Confirm that the main source and installed feeds still point at the exact
# commits recorded in the public build metadata. Custom package source commits
# are checked through the immutable source lock above; their folders are not
# necessarily Git worktrees.
checkout_checks = [
    ("LEDE", root, meta["lede_commit"]),
    ("packages feed", root / "feeds/packages", meta["sources"]["packages"]),
    ("LuCI feed", root / "feeds/luci", meta["sources"]["luci"]),
    ("OpenClash feed", root / "feeds/OpenClash", meta["sources"]["openclash"]),
]
for label, path, expected in checkout_checks:
    if not (path / ".git").exists():
        raise SystemExit(f"{label}: source checkout is missing: {path}")
    actual = subprocess.check_output(
        ["git", "-C", str(path), "rev-parse", "HEAD"], text=True
    ).strip()
    if actual != expected:
        raise SystemExit(f"{label}: checked-out revision changed: expected {expected}, got {actual}")
PY

# Keep the public configuration byte-for-byte identical. Clear only generated
# build outputs so the following make rebuilds host tools, toolchain, packages,
# kernel and image from the same checked-out sources and the same .config.
CURRENT_CONFIG_SHA="$(sha256sum "$TOPDIR/.config" | awk '{print $1}')"
[[ "$CURRENT_CONFIG_SHA" == "$PUBLIC_CONFIG_SHA" ]] || fail "The public .config changed before the private build"
rm -rf -- "$TOPDIR/build_dir" "$TOPDIR/staging_dir" "$TOPDIR/bin" "$TOPDIR/tmp"
[[ -s "$TOPDIR/.config" ]] || fail "The public .config was removed while cleaning generated build outputs"
CURRENT_CONFIG_SHA="$(sha256sum "$TOPDIR/.config" | awk '{print $1}')"
[[ "$CURRENT_CONFIG_SHA" == "$PUBLIC_CONFIG_SHA" ]] || fail "The public .config changed while cleaning generated build outputs"

log "Starting a complete private firmware build with the unchanged public .config"
PRIVATE_BUILD_STARTED=1
PRIVATE_BUILD_LOG="$RUNNER_TEMP/private-full-build.log"
if ! bash /home/ubuntu/scripts/08-compile.sh > "$PRIVATE_BUILD_LOG" 2>&1; then
  chmod 600 "$PRIVATE_BUILD_LOG" 2>/dev/null || true
  fail "Complete private firmware build failed; detailed logs remain private on the ephemeral runner."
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

# Rebuild Minisign from the exact source archive locked and verified by
# source_check. This mirrors the public Release signing toolchain.
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libsodium-dev
MINISIGN_ARCHIVE="/home/ubuntu/dl/minisign-${MINISIGN_VERSION}.tar.gz"
[[ -s "$MINISIGN_ARCHIVE" ]] || fail "Missing locked Minisign source archive: $MINISIGN_ARCHIVE"
printf '%s  %s\n' "$MINISIGN_SHA256" "$MINISIGN_ARCHIVE" | sha256sum --check -
MINISIGN_SOURCE="$RUNNER_TEMP/private-minisign-source"
MINISIGN_BUILD="$RUNNER_TEMP/private-minisign-build"
MINISIGN_INSTALL="$RUNNER_TEMP/private-minisign-install"
mkdir -p "$MINISIGN_SOURCE"
tar -xzf "$MINISIGN_ARCHIVE" --strip-components=1 -C "$MINISIGN_SOURCE"
python3 - "$MINISIGN_SOURCE/CMakeLists.txt" "$MINISIGN_VERSION" <<'PY'
import re, sys
from pathlib import Path
source = Path(sys.argv[1]).read_text(encoding="utf-8")
fields = {}
for name in ("MAJOR", "MINOR", "PATCH"):
    prefix = f'set(CPACK_PACKAGE_VERSION_{name} "'
    line = next((item for item in source.splitlines() if item.startswith(prefix)), None)
    if line is None:
        raise SystemExit(f"Minisign source lacks version field {name}")
    value = line[len(prefix):].split('"', 1)[0]
    if not re.fullmatch(r"[0-9]+", value):
        raise SystemExit(f"Invalid Minisign version field {name}: {value!r}")
    fields[name.lower()] = value
source_version = ".".join(fields[name] for name in ("major", "minor", "patch"))
if ".".join(source_version.split(".")[:2]) != ".".join(sys.argv[2].split(".")[:2]):
    raise SystemExit(f"Minisign source version mismatch: {source_version}")
PY
cmake -S "$MINISIGN_SOURCE" -B "$MINISIGN_BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$MINISIGN_INSTALL" \
  -DBUILD_STATIC_EXECUTABLES=OFF
cmake --build "$MINISIGN_BUILD" --parallel "$(nproc)"
cmake --install "$MINISIGN_BUILD"
MINISIGN_BIN="$MINISIGN_INSTALL/bin/minisign"
[[ -x "$MINISIGN_BIN" ]] || fail "Locked Minisign build did not produce an executable"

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
