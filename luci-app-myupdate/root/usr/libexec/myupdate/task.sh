#!/bin/sh
set -eu
umask 077
ACTION="${1:-}"
KEEP_CONFIG="${3:-1}"
KEEP_PLUGIN="${4:-1}"
case "$KEEP_CONFIG:$KEEP_PLUGIN" in 0:0|0:1|1:0|1:1) ;; *) echo 'Invalid upgrade preservation options' >&2; exit 2;; esac
case "$ACTION" in check|download|upload|upgrade|reset) ;; *) exit 2;; esac
R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
ETC_DIR="${MYUPDATE_ETC_DIR:-${MYUPDATE_CONFIG_DIR:-/etc/myupdate}}"
LIBEXEC_DIR="${MYUPDATE_LIBEXEC_DIR:-/usr/libexec/myupdate}"
OPENWRT_RELEASE_FILE="${MYUPDATE_OPENWRT_RELEASE_FILE:-/etc/openwrt_release}"
BUILD_VERSION_FILE="${MYUPDATE_BUILD_VERSION_FILE:-$ETC_DIR/build-version}"
mkdir -p "$R"; chmod 700 "$R"
LOCK="$R/task.lock"
LOCK_HELD="${MYUPDATE_LOCK_HELD:-0}"
if [ "$LOCK_HELD" = 1 ]; then
	[ -d "$LOCK" ] || exit 1
else
	if ! mkdir "$LOCK" 2>/dev/null; then exit 1; fi
	printf '%s\n' "$ACTION" > "$R/task-action"
	IFS=' ' read -r TASK_PID _ < /proc/self/stat
	printf '%s\n' "$TASK_PID" > "$R/task-owner"
	chmod 600 "$R/task-action" "$R/task-owner"
	# An automatic multi-stage transaction owns cancellation across task.sh
	# invocations. Never clear a stop request at an individual stage boundary.
	if [ "${MYUPDATE_AUTO_TRANSACTION:-0}" != 1 ]; then
		rm -f "$R/cancel"
	fi
fi
IFS=' ' read -r TASK_PID _ < /proc/self/stat
printf '%s\n' "$TASK_PID" > "$R/task.pid"
chmod 600 "$R/task.pid"
rm -f "$R/progress.json"
trap 'rm -f "$R/task.pid" "$R/task-owner" "$R/task-action"; rmdir "$R/upgrade-commit.lock" 2>/dev/null || true; rmdir "$LOCK" 2>/dev/null || true' EXIT
STATUS="$R/status.json"
CFG() { uci -q get "myupdate.main.$1" 2>/dev/null || printf '%s' "$2"; }
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
write_status() {
	STATE="$1"; MSG="$2"; UPDATE="${3:-false}"; READY="${4:-false}"; VERIFIED="${5:-false}"; CURRENT="${6:-${CURRENT_VERSION:-}}"; LATEST="${7:-${LATEST:-}}"
	TMP="$R/status.tmp"
	printf '{"state":"%s","action":"%s","message":"%s","current_version":"%s","latest_version":"%s","update_available":%s,"image_ready":%s,"image_verified":%s,"busy":%s,"updated_at":"%s"}\n' \
		"$(json_escape "$STATE")" "$(json_escape "$ACTION")" "$(json_escape "$MSG")" "$(json_escape "$CURRENT")" "$(json_escape "$LATEST")" \
		"$UPDATE" "$READY" "$VERIFIED" "$(case "$STATE" in running|downloading|verifying|upgrading|resetting) echo true;; *) echo false;; esac)" \
		"$(date -Iseconds 2>/dev/null || date)" > "$TMP"
	chmod 600 "$TMP"; mv "$TMP" "$STATUS"
}

if [ "$ACTION" = reset ]; then
	# Serialize the irreversible reset transition with stop_task().
	if ! mkdir "$R/upgrade-commit.lock" 2>/dev/null; then
		write_status error '任务正在切换状态，请稍后重试恢复出厂设置' false false false
		exit 1
	fi
	if [ -e "$R/cancel" ]; then
		rmdir "$R/upgrade-commit.lock" 2>/dev/null || true
		write_status cancelled '恢复出厂设置已在不可逆阶段前取消' false false false
		exit 143
	fi
	RESET_CMD=''
	if command -v firstboot >/dev/null 2>&1; then RESET_CMD=firstboot
	elif command -v jffs2reset >/dev/null 2>&1; then RESET_CMD=jffs2reset
	else write_status error '系统未提供 firstboot 或 jffs2reset 恢复出厂设置工具' false false false; exit 1
	fi
	write_status resetting '正在恢复出厂设置，配置和 Overlay 中安装的软件将被清除，设备随后重启' false false false
	rmdir "$R/upgrade-commit.lock" 2>/dev/null || true
	sync
	"$RESET_CMD" -y || { write_status error '恢复出厂设置命令执行失败' false false false; exit 1; }
	sync
	reboot
	exit 0
fi

PROXY_ENABLED="$(CFG proxy_enabled 0)"
if [ "$PROXY_ENABLED" = 1 ]; then
	PROXY_URL="$(CFG proxy_url '')"
	case "$PROXY_URL" in
		http://*|socks5://*) ;;
		*) write_status error '已启用代理，但代理服务器地址无效；请重新测试并保存代理设置' false false false; exit 1;;
	esac
	export https_proxy="$PROXY_URL"
	export http_proxy="$PROXY_URL"
	export all_proxy="$PROXY_URL"
fi
if [ -r "$OPENWRT_RELEASE_FILE" ]; then
	. "$OPENWRT_RELEASE_FILE"
else
	write_status error '无法读取设备版本信息文件 /etc/openwrt_release，已取消任务' false false false
	exit 1
fi
cancel_if_requested() {
	if [ -e "$R/cancel" ]; then
		rm -f "$R/cancel" "$R/progress.json"
		write_status cancelled '任务已停止' false false false
		exit 143
	fi
	# A queued interactive action preempts an automatic transaction. Keep the
	# request directory intact; scheduler.sh will dispatch it after this stage
	# releases task.lock and the transaction releases auto-upgrade.lock.
	if [ "${MYUPDATE_AUTO_TRANSACTION:-0}" = 1 ] && [ -d "$R/request" ]; then
		rm -f "$R/progress.json"
		write_status cancelled '检测到手动任务排队，自动升级已让出执行权' false false false
		exit 143
	fi
}
handle_signal() {
	cancel_if_requested
	exit 143
}
trap 'handle_signal' HUP INT TERM
write_status running '任务正在初始化，读取设备版本信息' false false false
if [ "$ACTION" = upgrade ] && [ "$(cat "$R/image-type" 2>/dev/null || true)" = standard ]; then
	[ -s "$R/firmware.bin" ] || { write_status error '没有找到已验证的 OpenWrt 固件，请重新上传' false false false; exit 1; }
	cancel_if_requested
	command -v sysupgrade >/dev/null 2>&1 || { write_status error '系统没有 sysupgrade 命令' false true false; exit 1; }
	write_status running '正在执行 OpenWrt 原生镜像预检查' false true false
	sysupgrade -T "$R/firmware.bin" || { write_status error 'OpenWrt sysupgrade 镜像预检查失败，已取消刷写' false true false; exit 1; }
	cancel_if_requested
	if [ "$KEEP_CONFIG" = 1 ]; then
		/bin/sh "$LIBEXEC_DIR/prepare-sysupgrade-backup.sh" "$KEEP_CONFIG" "$KEEP_PLUGIN" || { write_status error '升级保留项目准备失败，已取消刷写' false true false; exit 1; }
	fi
	UPGRADE_ARGS='-n'
	if [ "$KEEP_CONFIG" = 1 ]; then UPGRADE_ARGS='-c'; fi
	if [ "$KEEP_CONFIG" = 0 ] && [ "$KEEP_PLUGIN" = 1 ]; then
		/bin/sh "$LIBEXEC_DIR/create-plugin-backup.sh" "$R/plugin-keep.tar.gz" || { write_status error '插件保留项目备份包创建失败，已取消刷写' false true false; exit 1; }
		if [ -s "$R/plugin-keep-files.list" ]; then UPGRADE_ARGS="-f $R/plugin-keep.tar.gz"; fi
	fi
	cancel_if_requested
	if ! mkdir "$R/upgrade-commit.lock" 2>/dev/null; then write_status error '无法取得升级提交锁；已取消刷写' false true false; exit 1; fi
	if [ -e "$R/cancel" ]; then rmdir "$R/upgrade-commit.lock" 2>/dev/null || true; cancel_if_requested; fi
	write_status upgrading 'OpenWrt 原生预检查通过，正在按所选配置保留方式升级；设备将自动重启' false true false
	rmdir "$R/upgrade-commit.lock" 2>/dev/null || true
	sync
	exec sysupgrade $UPGRADE_ARGS -v "$R/firmware.bin"
fi
VIS="$(CFG repo_visibility public)"; CHANNEL=stable
REPO_URL="$(CFG repo_url '')"
if [ -n "$REPO_URL" ]; then
	case "$REPO_URL" in
		https://github.com/*) REPO_PATH="${REPO_URL#https://github.com/}";;
		*) write_status error 'GitHub 仓库地址无效，请填写 https://github.com/所有者/仓库名' false false false; exit 1;;
	esac
	REPO_PATH="${REPO_PATH%/}"
	REPO_PATH="${REPO_PATH%.git}"
	case "$REPO_PATH" in
		*/*) OWNER="${REPO_PATH%%/*}"; REPO="${REPO_PATH#*/}";;
		*) write_status error 'GitHub 仓库地址必须包含所有者和仓库名' false false false; exit 1;;
	esac
	case "$REPO" in ''|*/*) write_status error 'GitHub 仓库地址路径无效' false false false; exit 1;; esac
	case "$OWNER" in ''|*[!A-Za-z0-9_.-]*) write_status error 'GitHub 仓库所有者格式无效' false false false; exit 1;; esac
	case "$REPO" in *[!A-Za-z0-9_.-]*) write_status error 'GitHub 仓库名称格式无效' false false false; exit 1;; esac
else
	# Backward compatibility with configurations created by older MyUpdate versions.
	OWNER="$(CFG repo_owner '')"
	REPO="$(CFG repo_name '')"
fi
CURRENT_VERSION="$(cat "$BUILD_VERSION_FILE" 2>/dev/null || true)"
[ -n "$CURRENT_VERSION" ] || CURRENT_VERSION="${DISTRIB_RELEASE:-unknown}"
if [ -z "$OWNER" ] || [ -z "$REPO" ]; then
	if [ "$ACTION" != upload ]; then
		write_status error '未配置有效的 GitHub 仓库地址。请填写 https://github.com/OWNER/REPO 后再检查。' false false false
		exit 1
	fi
	OWNER=''; REPO=''
fi
if [ "$VIS" = private ] && [ -n "$OWNER" ] && [ -n "$REPO" ]; then
	TOKEN_VALUE="$(uci -q get myupdate.main.github_token 2>/dev/null || true)"
	case "$TOKEN_VALUE" in
		github_pat_?*|ghp_?*|gho_?*|ghu_?*|ghs_?*|ghr_?*) ;;
		*) write_status error '私有仓库尚未配置有效的 GitHub Token。请在配置页面填写并保存。' false false false; exit 1;;
	esac
	case "$TOKEN_VALUE" in
		*[!A-Za-z0-9_]*) write_status error 'GitHub Token 含有无效字符，请检查是否粘贴了空格或其他多余内容。' false false false; exit 1;;
	esac
	unset TOKEN_VALUE
fi
if [ "$ACTION" = upload ]; then
	LOCAL_IMAGE="$R/manual-firmware.bin"
	[ -s "$LOCAL_IMAGE" ] || { write_status error '没有找到手动上传的固件文件，请重新上传' false false false; exit 1; }
	# Never leave a previously validated image eligible after a new upload fails.
	rm -f "$R/firmware.bin" "$R/image-name" "$R/image-version" "$R/image-type" "$R/image-tag" "$R/verified-manifest.txt"
	write_status verifying '正在识别手动固件类型并检查设备兼容性' false false false
	if [ -n "$OWNER" ] && [ -n "$REPO" ]; then
		sh "$LIBEXEC_DIR/manual-upload.sh" "$LOCAL_IMAGE" "$OWNER" "$REPO" "$VIS" "$CHANNEL" > "$R/manual-upload-result" 2>&1 || {
			cancel_if_requested
			MSG="$(tail -n 1 "$R/manual-upload-result" 2>/dev/null || true)"
			[ -n "$MSG" ] || MSG='手动固件验证失败'
			write_status error "$MSG" false false false
			exit 1
		}
	else
		command -v sysupgrade >/dev/null 2>&1 || { write_status error '系统没有 sysupgrade 命令' false false false; exit 1; }
		sysupgrade -T "$LOCAL_IMAGE" || { write_status error 'OpenWrt sysupgrade -T 镜像预检查失败' false false false; exit 1; }
		cp "$LOCAL_IMAGE" "$R/firmware.bin"
		printf '%s\n' 'OpenWrt 兼容固件' > "$R/image-name"
		printf '%s\n' standard > "$R/image-version"
		printf '%s\n' standard > "$R/image-type"
		chmod 600 "$R/firmware.bin" "$R/image-name" "$R/image-version" "$R/image-type"
	fi
	cancel_if_requested
	rm -f "$LOCAL_IMAGE"
	IMAGE_TYPE="$(cat "$R/image-type" 2>/dev/null || true)"
	if [ "$IMAGE_TYPE" = repository ]; then
		write_status downloaded '配置仓库固件已通过 Minisign、设备兼容性和 SHA256 验证；尚未刷写' true true true
	else
		write_status downloaded 'OpenWrt 固件已通过设备原生 sysupgrade -T 兼容性检查；尚未刷写' true true false
	fi
	exit 0
fi
MINISIGN_KEY="$(uci -q get myupdate.main.minisign_public_key 2>/dev/null || true)"
[ -n "$MINISIGN_KEY" ] || {
	write_status error '尚未配置 Minisign 公钥。请填写与发布签名密钥配对的公钥后再检查。' false false false
	exit 1
}
printf '%s\n' "$MINISIGN_KEY" | grep -Eq '^RW[A-Za-z0-9+/]{54}$' || {
	write_status error 'Minisign 公钥格式无效。请填写 56 位 Base64 公钥主体，或使用“识别并转换”处理 minisign.pub。' false false false
	exit 1
}
cancel_if_requested
SELECTED_TAG=''
if [ "$ACTION" = download ]; then SELECTED_TAG="${2:-}"; fi
if [ "$ACTION" = upgrade ] && [ "$(cat "$R/image-type" 2>/dev/null || true)" = repository ]; then SELECTED_TAG="$(cat "$R/image-tag" 2>/dev/null || true)"; fi
write_status running '正在查询 GitHub Release' false false false
if ! "$LIBEXEC_DIR/github-api.sh" "$OWNER" "$REPO" "$VIS" "$CHANNEL" "$SELECTED_TAG"; then
	cancel_if_requested
	API_ERROR="$(cat "$R/api-error" 2>/dev/null || true)"
	write_status error "${API_ERROR:-查询 GitHub Release 失败}" false false false
	exit 1
fi
cancel_if_requested
REL="$R/release.json"
TAG="$(jsonfilter -i "$REL" -e '@.tag_name' 2>/dev/null || true)"
[ -n "$TAG" ] || { write_status error 'Release 中没有可用版本' false false false; exit 1; }
# The Release tag is an opaque identifier. The signed manifest is the
# authoritative source of the numeric firmware version.
UPDATE=false
ASSET_NAMES="$(jsonfilter -i "$REL" -e '@.assets[*].name' 2>/dev/null || true)"
ASSET_IDS="$(jsonfilter -i "$REL" -e '@.assets[*].id' 2>/dev/null || true)"
NAMES_FILE="$R/names"; IDS_FILE="$R/ids"
printf '%s\n' "$ASSET_NAMES" > "$NAMES_FILE"; printf '%s\n' "$ASSET_IDS" > "$IDS_FILE"

# OTA metadata is embedded in a hidden HTML comment in the Release body so
# the firmware image remains the only downloadable Release asset.
jsonfilter -i "$REL" -e '@.body' > "$R/release-body" 2>/dev/null || {
	write_status error '无法读取 Release 中的 OTA 元数据' "$UPDATE" false false
	exit 1
}
if sh "$LIBEXEC_DIR/extract-release-metadata.sh" "$R/release-body" "$R/manifest.json" "$R/manifest.minisig"; then
	write_status running 'Release 内嵌元数据已获取，正在验证签名和设备兼容性' false false false
else
	# Backward compatibility for Releases published before metadata was moved
	# into the hidden Release-body block.
	MANIFEST_ID=''; SIGNATURE_ID=''
	while IFS= read -r name && IFS= read -r id <&3; do
		case "$id" in ''|*[!0-9]*) continue;; esac
		[ "$name" = manifest.json ] && MANIFEST_ID="$id"
		[ "$name" = manifest.minisig ] && SIGNATURE_ID="$id"
	done < "$NAMES_FILE" 3< "$IDS_FILE"
	[ -n "$MANIFEST_ID" ] && [ -n "$SIGNATURE_ID" ] || {
		write_status error 'Release 缺少有效的 OTA Manifest 或签名元数据' "$UPDATE" false false
		exit 1
	}
	write_status running '旧版 Release 元数据已定位，正在下载 Manifest 和签名' false false false
	"$LIBEXEC_DIR/github-download-asset.sh" "$OWNER" "$REPO" "$VIS" "$MANIFEST_ID" "$R/manifest.json" &
	MANIFEST_PID=$!
	"$LIBEXEC_DIR/github-download-asset.sh" "$OWNER" "$REPO" "$VIS" "$SIGNATURE_ID" "$R/manifest.minisig" &
	SIGNATURE_PID=$!
	MANIFEST_OK=0; SIGNATURE_OK=0
	if wait "$MANIFEST_PID"; then MANIFEST_OK=1; fi
	if wait "$SIGNATURE_PID"; then SIGNATURE_OK=1; fi
	cancel_if_requested
	[ "$MANIFEST_OK" -eq 1 ] || { write_status error 'Manifest 下载失败' "$UPDATE" false false; exit 1; }
	[ "$SIGNATURE_OK" -eq 1 ] || { write_status error 'Manifest 签名下载失败' "$UPDATE" false false; exit 1; }
	write_status running '旧版 Manifest 与签名已下载，正在验证签名和设备兼容性' false false false
fi
cancel_if_requested
"$LIBEXEC_DIR/verify-manifest.sh" "$R/manifest.json" "$R/manifest.minisig" "$TAG" "$CHANNEL" || { write_status error 'Manifest 验签或设备兼容性检查失败' "$UPDATE" false false; exit 1; }
cancel_if_requested
VERSION="$(sed -n '1p' "$R/verified-manifest.txt")"
ASSET="$(sed -n '3p' "$R/verified-manifest.txt")"
HASH="$(sed -n '4p' "$R/verified-manifest.txt")"
SIZE="$(sed -n '5p' "$R/verified-manifest.txt")"
LATEST="$VERSION"
# A different signed manifest version is available; version ordering never blocks a valid image.
if [ "$CURRENT_VERSION" = unknown ] || [ "$LATEST" != "$CURRENT_VERSION" ]; then
	UPDATE=true
fi

ASSET_ID=''
while IFS= read -r name && IFS= read -r id <&3; do [ "$name" = "$ASSET" ] && ASSET_ID="$id"; done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$ASSET_ID" ] || { write_status error 'Manifest 指定的固件资产不存在' "$UPDATE" false false; exit 1; }
if [ "$ACTION" = check ]; then
	if [ "$UPDATE" = true ]; then write_status checked "发现可用更新 $TAG；Manifest 签名和设备兼容性已验证" true false false; else write_status current "当前已是最新版本 $CURRENT_VERSION" false false false; fi
	exit 0
fi
if [ "$ACTION" = check ] && [ "$UPDATE" != true ]; then write_status current "当前已是最新版本 $CURRENT_VERSION" false false false; exit 0; fi
KERNEL_PARTSIZE="$(sed -n '6p' "$R/verified-manifest.txt")"
ROOTFS_PARTSIZE="$(sed -n '7p' "$R/verified-manifest.txt")"
USES_BOOT_PART="$(sed -n '8p' "$R/verified-manifest.txt")"
# Download stores the image under /tmp/myupdate, so only /tmp capacity
# matters here. Partition layout is checked immediately before flashing.
if [ "$ACTION" = upload ]; then
	cancel_if_requested
	LOCAL_IMAGE="$R/manual-firmware.bin"
	[ -s "$LOCAL_IMAGE" ] || { write_status error '没有找到手动上传的固件文件，请重新上传' true false false; exit 1; }
	LOCAL_SIZE="$(wc -c < "$LOCAL_IMAGE" | tr -d ' ')"
	[ "$LOCAL_SIZE" = "$SIZE" ] || {
		rm -f "$LOCAL_IMAGE"
		write_status error "手动上传固件大小不匹配：期望 $SIZE 字节，实际 $LOCAL_SIZE 字节" true false false
		exit 1
	}
	write_status verifying '手动固件已上传，正在校验 SHA256 和设备镜像格式' true false false
	"$LIBEXEC_DIR/verify-image.sh" "$LOCAL_IMAGE" "$HASH" "$SIZE" >/dev/null || {
		rm -f "$LOCAL_IMAGE"
		write_status error '手动上传固件 SHA256 或文件大小校验失败' true false false
		exit 1
	}
	cancel_if_requested
	mv "$LOCAL_IMAGE" "$R/firmware.bin"
	printf '%s\n' "$ASSET" > "$R/image-name"
	printf '%s\n' "$VERSION" > "$R/image-version"
	chmod 600 "$R/firmware.bin" "$R/image-name" "$R/image-version"
	write_status downloaded "手动固件版本 $VERSION 已通过 SHA256 和签名清单校验；尚未刷写" true true true
	exit 0
fi
if [ "$ACTION" = download ]; then
	cancel_if_requested
	rm -f "$R/firmware.bin" "$R/image-name" "$R/image-version" "$R/image-type" "$R/image-tag" "$R/verified-manifest.txt"
	write_status downloading "正在下载 $ASSET" true false false
	# Avoid filling tmpfs; sysupgrade needs working space while validating and flashing.
	FREE_KB="$(df -Pk /tmp | awk 'NR==2 {print $4}')"
	NEED_KB=$(( (SIZE + 1023) / 1024 + 32768 ))
	[ "$FREE_KB" -ge "$NEED_KB" ] || { write_status error ' /tmp 可用空间不足，无法安全下载和升级' true false false; exit 1; }
	rm -f "$R/progress.json"
	"$LIBEXEC_DIR/github-download-asset.sh" "$OWNER" "$REPO" "$VIS" "$ASSET_ID" "$R/firmware.bin" "$SIZE" || { cancel_if_requested; rm -f "$R/progress.json"; write_status error '固件下载失败' true false false; exit 1; }
	cancel_if_requested
	rm -f "$R/progress.json"
	cancel_if_requested
	write_status verifying '下载完成，正在校验固件大小和 SHA256' true false false
	"$LIBEXEC_DIR/verify-image.sh" "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { rm -f "$R/firmware.bin"; write_status error '固件大小或 SHA256 校验失败' true false false; exit 1; }
	printf '%s\n' "$ASSET" > "$R/image-name"; printf '%s\n' "$VERSION" > "$R/image-version"
	printf '%s\n' private > "$R/image-type"; printf '%s\n' "$TAG" > "$R/image-tag"
	chmod 600 "$R/image-name" "$R/image-version" "$R/image-type" "$R/image-tag"
fi
if [ "$ACTION" = download ]; then
	write_status downloaded "版本 $VERSION 已下载，签名和 SHA256 校验通过；尚未刷写" true true true
	exit 0
fi
cancel_if_requested
# Require the downloaded image to be re-verified immediately before handing it to sysupgrade.
[ -s "$R/firmware.bin" ] && [ "$(cat "$R/image-version" 2>/dev/null || true)" = "$VERSION" ] || { write_status error '没有当前版本的已验证固件，请重新下载' true false false; exit 1; }
"$LIBEXEC_DIR/verify-image.sh" "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { write_status error '刷写前固件复验失败' true false false; exit 1; }
command -v sysupgrade >/dev/null 2>&1 || { write_status error '系统没有 sysupgrade 命令' true true true; exit 1; }
cancel_if_requested
write_status running '正在执行 sysupgrade -T 镜像预检查' true true true
if ! sysupgrade -T "$R/firmware.bin"; then
	write_status error 'LEDE sysupgrade 镜像预检查失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
# Partition layout matters for flashing, not for downloading to /tmp.
# Re-read sysfs immediately before sysupgrade.
if [ "$USES_BOOT_PART" = true ]; then
	/bin/sh "$LIBEXEC_DIR/check-partition-layout.sh" "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" || {
		write_status error '刷写前再次检查发现分区容量不足，已取消升级' true true true
		exit 1
	}
fi
cancel_if_requested
cancel_if_requested
if [ "$KEEP_CONFIG" = 1 ]; then
	/bin/sh "$LIBEXEC_DIR/prepare-sysupgrade-backup.sh" "$KEEP_CONFIG" "$KEEP_PLUGIN" || { write_status error '升级保留项目准备失败，已取消刷写' true true true; exit 1; }
fi
cancel_if_requested
UPGRADE_ARGS='-n'
if [ "$KEEP_CONFIG" = 1 ]; then UPGRADE_ARGS='-c'; fi
if [ "$KEEP_CONFIG" = 0 ] && [ "$KEEP_PLUGIN" = 1 ]; then
	/bin/sh "$LIBEXEC_DIR/create-plugin-backup.sh" "$R/plugin-keep.tar.gz" || { write_status error '插件保留项目备份包创建失败，已取消升级' true true true; exit 1; }
	if [ -s "$R/plugin-keep-files.list" ]; then UPGRADE_ARGS="-f $R/plugin-keep.tar.gz"; fi
fi
# Atomically arbitrate the final transition with stop_task().
if ! mkdir "$R/upgrade-commit.lock" 2>/dev/null; then
	write_status error '无法取得升级提交锁；为安全起见已取消刷写' true true true
	exit 1
fi
if [ -e "$R/cancel" ]; then
	rmdir "$R/upgrade-commit.lock" 2>/dev/null || true
	cancel_if_requested
fi
# Recheck queued manual work while holding the same gate used by start_task()
# when publishing requests. This closes the last pre-sysupgrade race window.
cancel_if_requested
write_status upgrading '预检查通过，正在按所选配置保留方式执行升级；设备将自动重启' true true true
rmdir "$R/upgrade-commit.lock" 2>/dev/null || true
sync
exec sysupgrade $UPGRADE_ARGS -v "$R/firmware.bin"
