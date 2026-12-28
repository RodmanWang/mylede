#!/bin/sh
set -eu
umask 077
[ "$#" -eq 5 ] || exit 2
IMAGE="$1"; OWNER="$2"; REPO="$3"; VIS="$4"; CHANNEL="$5"
R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
LIBEXEC="${MYUPDATE_LIBEXEC_DIR:-/usr/libexec/myupdate}"
[ -s "$IMAGE" ] || { echo '上传固件文件不存在或为空' >&2; exit 1; }
LOCAL_SIZE="$(wc -c < "$IMAGE" | tr -d ' ')"
LOCAL_HASH="$(sha256sum "$IMAGE" | awk '{print $1}')"
"$LIBEXEC/github-api.sh" "$OWNER" "$REPO" "$VIS" "$CHANNEL" __list__ || {
	cat "$R/api-error" >&2
	exit 1
}
TAGS="$(jsonfilter -i "$R/releases.json" -e '@[*].tag_name' 2>/dev/null || true)"
RELEASES_COMPACT="$(tr -d '[:space:]' < "$R/releases.json")"
if [ "$RELEASES_COMPACT" != '[]' ] && [ -z "$TAGS" ]; then
	echo '无法解析配置仓库 Release 列表，拒绝跳过配置仓库固件识别' >&2
	exit 1
fi
INDEX=0
for TAG in $TAGS; do
	[ ! -e "$R/cancel" ] || { echo '手动固件识别任务已停止' >&2; exit 143; }
	case "$TAG" in ''|*[!A-Za-z0-9._+-]*) INDEX=$((INDEX + 1)); continue;; esac
	jsonfilter -i "$R/releases.json" -e "@[$INDEX].body" > "$R/release-body" 2>/dev/null || :
	jsonfilter -i "$R/releases.json" -e "@[$INDEX].assets[*].name" > "$R/asset-names" 2>/dev/null || :
	jsonfilter -i "$R/releases.json" -e "@[$INDEX].assets[*].id" > "$R/asset-ids" 2>/dev/null || :
	rm -f "$R/manifest.json" "$R/manifest.minisig"
	if ! sh "$LIBEXEC/extract-release-metadata.sh" "$R/release-body" "$R/manifest.json" "$R/manifest.minisig"; then
		if grep -q 'MYLEDE_OTA_METADATA_V1' "$R/release-body"; then
			echo "Release $TAG 的内嵌签名元数据格式无效" >&2
			exit 1
		fi
		MANIFEST_ID=''; SIGNATURE_ID=''
		while IFS= read -r name && IFS= read -r id <&3; do
			case "$id" in ''|*[!0-9]*) continue;; esac
			[ "$name" = manifest.json ] && MANIFEST_ID="$id"
			[ "$name" = manifest.minisig ] && SIGNATURE_ID="$id"
		done < "$R/asset-names" 3< "$R/asset-ids"
		if [ -n "$MANIFEST_ID" ] || [ -n "$SIGNATURE_ID" ]; then
			[ -n "$MANIFEST_ID" ] && [ -n "$SIGNATURE_ID" ] || { echo "Release $TAG 的 Manifest 或签名资产不完整" >&2; exit 1; }
			"$LIBEXEC/github-download-asset.sh" "$OWNER" "$REPO" "$VIS" "$MANIFEST_ID" "$R/manifest.json" || { echo "Release $TAG 的 Manifest 下载失败" >&2; exit 1; }
			"$LIBEXEC/github-download-asset.sh" "$OWNER" "$REPO" "$VIS" "$SIGNATURE_ID" "$R/manifest.minisig" || { echo "Release $TAG 的签名下载失败" >&2; exit 1; }
		fi
	fi
	if [ -s "$R/manifest.json" ] && [ -s "$R/manifest.minisig" ]; then
		HASH="$(jsonfilter -i "$R/manifest.json" -e '@.image.sha256' 2>/dev/null || true)"
		SIZE="$(jsonfilter -i "$R/manifest.json" -e '@.image.size' 2>/dev/null || true)"
		if [ "$HASH" = "$LOCAL_HASH" ] && [ "$SIZE" = "$LOCAL_SIZE" ]; then
			sh "$LIBEXEC/verify-manifest.sh" "$R/manifest.json" "$R/manifest.minisig" "$TAG" "$CHANNEL" || {
				echo '固件匹配配置仓库发布记录，但 Minisign 签名或设备兼容性验证失败' >&2
				exit 1
			}
			sh "$LIBEXEC/verify-image.sh" "$IMAGE" "$HASH" "$SIZE" >/dev/null || {
				echo '配置仓库固件 SHA256 或文件大小校验失败' >&2
				exit 1
			}
			VERSION="$(sed -n '1p' "$R/verified-manifest.txt")"
			ASSET="$(sed -n '3p' "$R/verified-manifest.txt")"
			cp "$IMAGE" "$R/firmware.bin"
			printf '%s\n' "$ASSET" > "$R/image-name"
			printf '%s\n' "$VERSION" > "$R/image-version"
			printf '%s\n' repository > "$R/image-type"
			printf '%s\n' "$TAG" > "$R/image-tag"
			chmod 600 "$R/firmware.bin" "$R/image-name" "$R/image-version" "$R/image-type" "$R/image-tag"
			echo "repository:$VERSION"
			exit 0
		fi
	fi
	INDEX=$((INDEX + 1))
done
command -v sysupgrade >/dev/null 2>&1 || { echo '系统没有 sysupgrade 命令' >&2; exit 1; }
sysupgrade -T "$IMAGE" || { echo '当前设备的 OpenWrt sysupgrade -T 检查未通过' >&2; exit 1; }
cp "$IMAGE" "$R/firmware.bin"
printf '%s\n' 'OpenWrt 兼容固件' > "$R/image-name"
printf '%s\n' standard > "$R/image-version"
printf '%s\n' standard > "$R/image-type"
chmod 600 "$R/firmware.bin" "$R/image-name" "$R/image-version" "$R/image-type"
echo 'standard'
