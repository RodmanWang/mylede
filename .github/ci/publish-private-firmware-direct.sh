#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 077
for name in GITHUB_WORKSPACE RUNNER_TEMP GH_TOKEN MINISIGN_SECRET_KEY PRIVATE_REPO PRIVATE_VERSION PRIVATE_CONFIG_COMMIT KERNEL_PARTSIZE ROOTFS_PARTSIZE LAN_IP KERNEL_VERSION UPSTREAM_KERNEL_VERSION; do
  [[ -n "$(printenv "$name" || true)" ]] || { echo "::error::缺少环境变量：$name" >&2; exit 1; }
done
TOPDIR=/home/ubuntu/lede
TARGET_DIR="$TOPDIR/bin/targets/x86/64"
IMAGE="$TARGET_DIR/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
LOCK_FILE="/home/ubuntu/source-revisions.tsv"
DEFAULTS_FILE="$RUNNER_TEMP/private-direct-upstream-defaults.json"
OUT="$RUNNER_TEMP/private-release"
KEY_FILE="$RUNNER_TEMP/private-minisign.key"
GH_CONFIG_DIR="$RUNNER_TEMP/gh-private-release-config"
fail() { echo "::error::$*" >&2; exit 1; }
cleanup() {
  local status=$?
  trap - EXIT
  rm -f "$KEY_FILE"
  exit "$status"
}
trap cleanup EXIT

[[ -s "$IMAGE" ]] || fail "独立编译没有生成 EFI 固件镜像。"
[[ -s "$TARGET_DIR/version.buildinfo" ]] || fail "缺少 version.buildinfo。"
[[ -s "$LOCK_FILE" ]] || fail "缺少本次独立构建生成的源码锁定清单。"
[[ -s "$DEFAULTS_FILE" ]] || fail "缺少修改前的 LEDE 上游默认值记录。"
gzip -t "$IMAGE" || fail "EFI 固件 gzip 完整性检查失败。"
[[ "$PRIVATE_VERSION" =~ ^[0-9]{14}$ ]] || fail "固件版本必须是 14 位数字。"
[[ "$KERNEL_PARTSIZE" =~ ^[1-9][0-9]*$ && "$ROOTFS_PARTSIZE" =~ ^[1-9][0-9]*$ ]] || fail "分区大小必须是正整数。"
export GH_TOKEN GH_PROMPT_DISABLED=1 GH_CONFIG_DIR
mkdir -p "$GH_CONFIG_DIR" "$OUT"
gh auth setup-git --hostname github.com
ROOTFS_COUNT="$(find "$TOPDIR/build_dir" -type f -name root.squashfs -print | wc -l)"
[[ "$ROOTFS_COUNT" == 1 ]] || fail "无法唯一定位本次构建的 root.squashfs。"
ROOTFS_IMAGE="$(find "$TOPDIR/build_dir" -type f -name root.squashfs -print -quit)"
UNSQUASHFS="$(command -v unsquashfs || find "$TOPDIR/staging_dir/host/bin" -maxdepth 1 -type f -name unsquashfs -print -quit)"
[[ -x "$UNSQUASHFS" ]] || fail "找不到 unsquashfs，拒绝发布未经验证的固件。"
ROOTFS_VERSION="$("$UNSQUASHFS" -cat "$ROOTFS_IMAGE" etc/myupdate/build-version 2>/dev/null)" || fail "生成的 rootfs 中缺少 MyUpdate 版本标记。"
[[ "$ROOTFS_VERSION" == "$PRIVATE_VERSION" ]] || fail "rootfs 中的 MyUpdate 版本与本次发布版本不一致。"
PLUGIN_SOURCE_VERIFICATION="$RUNNER_TEMP/private-plugin-source-verification.json"
python3 "$GITHUB_WORKSPACE/.github/ci/verify-plugin-source-archives.py" "$LOCK_FILE" /home/ubuntu/dl "$PLUGIN_SOURCE_VERIFICATION"
python3 - "$PLUGIN_SOURCE_VERIFICATION" <<'PY'
import json, sys
from pathlib import Path
results = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
verified = sum(bool(item.get("verified")) for item in results.values())
print(f"Private plugin source archives verified: {verified}/{len(results)}.")
PY
python3 - "$LOCK_FILE" "$DEFAULTS_FILE" "$TOPDIR/.config" "$TOPDIR/target/linux/x86/Makefile" "$OUT/build-meta.json" "$OUT/manifest.json" "$IMAGE" <<'PY'
import hashlib, json, os, re, sys
from pathlib import Path
lock_path, defaults_path, config_path, target_makefile, meta_path, manifest_path, image_path = map(Path, sys.argv[1:])
rows = {}
for line in lock_path.read_text(encoding="utf-8").splitlines():
    fields = line.split("\t")
    if len(fields) != 4:
        raise SystemExit(f"Invalid source lock row: {line!r}")
    name, url, ref, commit = fields
    if name in rows:
        raise SystemExit(f"Duplicate source lock entry: {name}")
    if name == "MINISIGN_RELEASE":
        if not re.fullmatch(r"[0-9a-f]{64}", commit):
            raise SystemExit("Invalid Minisign archive SHA-256")
        if not re.fullmatch(r"v?(0|[1-9][0-9]*)(?:\.(0|[1-9][0-9]*))+(?:\.(0|[1-9][0-9]*))*", ref):
            raise SystemExit("Invalid locked Minisign release version")
    elif not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise SystemExit(f"Invalid Git commit for {name}")
    rows[name] = {"url": url.rstrip("/").removesuffix(".git"), "ref": ref, "commit": commit}
required = {
    "lede": "LEDE", "packages": "feed:packages", "luci": "feed:luci",
    "openclash": "feed:OpenClash", "smartdns": "plugin:smartdns",
    "smartdns_webui": "plugin:smartdns_webui", "luci_app_smartdns": "plugin:luci_app_smartdns",
}
for label, key in required.items():
    if key not in rows:
        raise SystemExit(f"Missing required source lock entry: {key}")
if "MINISIGN_RELEASE" not in rows:
    raise SystemExit("Missing MINISIGN_RELEASE source lock entry")
config = {}
for line in config_path.read_text(encoding="utf-8").splitlines():
    match = re.fullmatch(r"CONFIG_TARGET_(KERNEL|ROOTFS)_PARTSIZE=(\d+)", line)
    if match:
        config[match.group(1)] = int(match.group(2))
if set(config) != {"KERNEL", "ROOTFS"}:
    raise SystemExit(f"Final .config has incomplete partition values: {config}")
for key in ("KERNEL", "ROOTFS"):
    requested = int(os.environ[key + "_PARTSIZE"])
    if config[key] != requested:
        raise SystemExit(f"Final .config {key} partition {config[key]} != requested {requested}")
makefile = target_makefile.read_text(encoding="utf-8")
features = re.search(r"(?m)^FEATURES\s*[:+?]=\s*(.*)$", makefile)
if not features or "boot-part" not in features.group(1).split():
    raise SystemExit("x86 target does not enable boot-part")
defaults = json.loads(defaults_path.read_text(encoding="utf-8"))
kernel_version = os.environ["KERNEL_VERSION"].strip()
upstream_kernel_version = os.environ["UPSTREAM_KERNEL_VERSION"].strip()
version_pattern = r"[0-9]+(?:\.[0-9]+)+"
if not re.fullmatch(version_pattern, kernel_version):
    raise SystemExit(f"Invalid selected kernel version: {kernel_version!r}")
if not re.fullmatch(version_pattern, upstream_kernel_version):
    raise SystemExit(f"Invalid upstream KERNEL_PATCHVER: {upstream_kernel_version!r}")
if defaults.get("kernel_version") != upstream_kernel_version:
    raise SystemExit("Captured upstream KERNEL_PATCHVER does not match build metadata")
for name in ("kernel_partsize_mib", "rootfs_partsize_mib"):
    if not isinstance(defaults.get(name), int) or defaults[name] <= 0:
        raise SystemExit(f"Invalid upstream default: {name}")
source_repositories = {
    label: {"url": rows[key]["url"], "ref": rows[key]["ref"], "commit": rows[key]["commit"]}
    for label, key in required.items()
}
sources = {}
for name, item in rows.items():
    if name == "MINISIGN_RELEASE":
        continue
    match = re.fullmatch(r"https://github\.com/([^/]+/[^/]+)", item["url"])
    if not match:
        raise SystemExit(f"Unsupported source repository URL: {item['url']}")
    sources[match.group(1)] = {
        "ref": item["ref"].removeprefix("refs/heads/") + " (fresh-build-locked)",
        "commit": item["commit"], "short_commit": item["commit"][:7],
    }
image = image_path
digest = hashlib.sha256(image.read_bytes()).hexdigest()
version = os.environ["PRIVATE_VERSION"]
tag = "mylede-v" + version
minisign = rows["MINISIGN_RELEASE"]
meta = {
    "version": version, "tag": tag,
    "lede_commit": rows["LEDE"]["commit"], "lede_ref": rows["LEDE"]["ref"],
    "mylede_commit": os.environ["GITHUB_SHA"], "mylede_repo": os.environ["GITHUB_REPOSITORY"],
    "private_config_commit": os.environ["PRIVATE_CONFIG_COMMIT"], "private_config_repo": os.environ["PRIVATE_REPO"],
    "sources": {label: rows[key]["commit"] for label, key in required.items() if label != "lede"},
    "source_repositories": source_repositories,
    "minisign_release": {"url": minisign["url"], "version": minisign["ref"], "sha256": minisign["commit"]},
    "kernel_version": kernel_version,
    "upstream_kernel_version": upstream_kernel_version,
    "partition_layout": {
        "kernel_partsize_mib": config["KERNEL"], "rootfs_partsize_mib": config["ROOTFS"],
        "uses_boot_part": True,
        "upstream_defaults_mib": {
            "kernel_partsize": defaults["kernel_partsize_mib"],
            "rootfs_partsize": defaults["rootfs_partsize_mib"],
        },
    },
    "lan_address": {"address": os.environ["LAN_IP"], "upstream_default": defaults["lan_ip"]},
    "build_target": "x86_64",
    "compatibility": {"target": "x86", "subtarget": "64", "arch": "x86_64"},
}
manifest = {
    "schema_version": 2, "version": version, "tag": tag, "channel": "stable",
    "sources": sources, "source_repositories": source_repositories,
    "minisign_release": meta["minisign_release"],
    "kernel_version": meta["kernel_version"],
    "upstream_kernel_version": meta["upstream_kernel_version"],
    "partition_layout": meta["partition_layout"], "lan_address": meta["lan_address"],
    "compatibility": {"target": "x86", "subtarget": "64", "arch": "x86_64", "device_policy": "target", "devices": []},
    "image": {"asset": image.name, "sha256": digest, "size": image.stat().st_size},
}
meta_path.write_text(json.dumps(meta, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"Private OTA metadata prepared: version={version}, image_size={image.stat().st_size}, locked_sources={len(rows)-1}")
PY
IMAGE_NAME="$(basename "$IMAGE")"
cp -f "$IMAGE" "$OUT/$IMAGE_NAME"
cp -f "$TARGET_DIR/version.buildinfo" "$OUT/version.buildinfo"
MINISIGN_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["minisign_release"]["version"])' "$OUT/manifest.json")"
MINISIGN_SHA="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["minisign_release"]["sha256"])' "$OUT/manifest.json")"
ARCHIVE="$RUNNER_TEMP/minisign-$MINISIGN_VERSION.tar.gz"
curl -fL --retry 2 --connect-timeout 10 --max-time 180 "https://github.com/jedisct1/minisign/archive/refs/tags/$MINISIGN_VERSION.tar.gz" -o "$ARCHIVE"
printf '%s  %s\n' "$MINISIGN_SHA" "$ARCHIVE" | sha256sum --check -
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends build-essential cmake libsodium-dev pkg-config ca-certificates
MINISIGN_SRC="$RUNNER_TEMP/minisign-source"
MINISIGN_BUILD="$RUNNER_TEMP/minisign-build"
MINISIGN_INSTALL="$RUNNER_TEMP/minisign-install"
mkdir -p "$MINISIGN_SRC"
tar -xzf "$ARCHIVE" --strip-components=1 -C "$MINISIGN_SRC"
cmake -S "$MINISIGN_SRC" -B "$MINISIGN_BUILD" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$MINISIGN_INSTALL" -DBUILD_STATIC_EXECUTABLES=OFF
cmake --build "$MINISIGN_BUILD" --parallel "$(nproc)"
cmake --install "$MINISIGN_BUILD"
MINISIGN_BIN="$MINISIGN_INSTALL/bin/minisign"
[[ -x "$MINISIGN_BIN" ]] || fail "Minisign 可执行文件构建失败。"
SMOKE="$RUNNER_TEMP/minisign-private-smoke"
mkdir -p "$SMOKE"
"$MINISIGN_BIN" -G -W -s "$SMOKE/test.key" -p "$SMOKE/test.pub"
printf 'MyLEDE private firmware signing smoke test\n' > "$SMOKE/message"
"$MINISIGN_BIN" -S -W -s "$SMOKE/test.key" -m "$SMOKE/message" -x "$SMOKE/message.minisig"
"$MINISIGN_BIN" -V -p "$SMOKE/test.pub" -m "$SMOKE/message" -x "$SMOKE/message.minisig"
rm -rf "$SMOKE"
printf '%s' "$MINISIGN_SECRET_KEY" | base64 --decode > "$KEY_FILE"
chmod 600 "$KEY_FILE"
"$MINISIGN_BIN" -S -W -s "$KEY_FILE" -m "$OUT/manifest.json" -x "$OUT/manifest.minisig" -t 'MyLEDE firmware release'
rm -f "$KEY_FILE"
python3 "$GITHUB_WORKSPACE/tests/ota/validate_release.py" "$OUT/manifest.json" "$OUT/$IMAGE_NAME"
VERSION="$PRIVATE_VERSION"
TAG="mylede-v$VERSION"
python3 - "$OUT/build-meta.json" "$OUT/release-notes.md" <<'PY'
import json, os, sys
from pathlib import Path
meta = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
lines = [
    "# MyLEDE x86-64 个人配置固件", "",
    f"- 固件版本：{meta['version']}",
    f"- MyLEDE 配置提交：[{meta['mylede_commit'][:7]}](https://github.com/{meta['mylede_repo']}/commit/{meta['mylede_commit']})",
    f"- 私库配置提交：[{meta['private_config_commit'][:7]}](https://github.com/{meta['private_config_repo']}/commit/{meta['private_config_commit']})",
    f"- LAN 地址：{meta['lan_address']['address']}",
    f"- 内核版本：{meta['kernel_version']}（LEDE KERNEL_PATCHVER 默认：{meta['upstream_kernel_version']}）",
    f"- 分区：Kernel {meta['partition_layout']['kernel_partsize_mib']} MiB / Rootfs {meta['partition_layout']['rootfs_partsize_mib']} MiB",
    "", "### 源码锁定",
]
for name, source in meta["source_repositories"].items():
    lines.append(f"- {name}: [{source['commit'][:7]}]({source['url']}/commit/{source['commit']})")
lines += ["", f"- Minisign：[{meta['minisign_release']['version']}](https://github.com/jedisct1/minisign/releases/tag/{meta['minisign_release']['version']})", ""]
Path(sys.argv[2]).write_text("\n".join(lines), encoding="utf-8")
PY
MANIFEST_B64="$(base64 < "$OUT/manifest.json" | tr -d '\n')"
SIGNATURE_B64="$(base64 < "$OUT/manifest.minisig" | tr -d '\n')"
[[ -n "$MANIFEST_B64" && -n "$SIGNATURE_B64" ]] || fail "无法编码 OTA Manifest 或签名。"
cat >> "$OUT/release-notes.md" <<EOF

<!-- MYLEDE_OTA_METADATA_V1
manifest.json.base64:$MANIFEST_B64
manifest.minisig.base64:$SIGNATURE_B64
-->
EOF
gh release create "$TAG" "$OUT/$IMAGE_NAME" --repo "$PRIVATE_REPO" --title "MyLEDE $VERSION" --notes-file "$OUT/release-notes.md" --latest
gh api "repos/$PRIVATE_REPO/releases/tags/$TAG" > "$RUNNER_TEMP/private-release-verify.json"
python3 - "$RUNNER_TEMP/private-release-verify.json" "$IMAGE_NAME" <<'PY'
import json, sys
release = json.load(open(sys.argv[1], encoding="utf-8"))
assets = release.get("assets") or []
if len(assets) != 1 or assets[0].get("name") != sys.argv[2]:
    raise SystemExit(f"Private Release must expose exactly one firmware asset: {[a.get('name') for a in assets]!r}")
body = release.get("body") or ""
if "<!-- MYLEDE_OTA_METADATA_V1" not in body or "manifest.json.base64:" not in body or "manifest.minisig.base64:" not in body:
    raise SystemExit("Private Release is missing the signed OTA metadata block")
if release.get("draft") or release.get("prerelease"):
    raise SystemExit("Private OTA Release must be published as a stable release")
print("Private Release contract verified: one firmware asset and embedded signed OTA metadata.")
PY
echo "[private-release] 私库固件已完成签名、OTA 校验并正式发布：$PRIVATE_REPO/releases/tag/$TAG"
rm -f "$KEY_FILE"
