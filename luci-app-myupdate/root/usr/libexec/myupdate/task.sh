#!/bin/sh
set -eu
umask 077
ACTION="\${1:-}"
case "$ACTION" in check|download|upload|upgrade) ;; *) exit 2;; esac
UPLOAD_ID="\${MYUPDATE_UPLOAD_ID:-}"
LOCAL_UPLOAD_IMAGE=""
R="\${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
if [ "$ACTION" = upload ]; then
	printf '%s' "$UPLOAD_ID" | grep -Eq '^u[0-9a-z]+-[0-9a-z]+$' || exit 2
	LOCAL_UPLOAD_IMAGE="$R/manual-upload-$UPLOAD_ID.bin"
fi
LIBEXEC="${MYUPDATE_LIBEXEC_DIR:-/usr/libexec/myupdate}"
ETC_DIR="${MYUPDATE_ETC_DIR:-/etc/myupdate}"
OPENWRT_RELEASE_FILE="${MYUPDATE_OPENWRT_RELEASE_FILE:-/etc/openwrt_release}"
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
	rm -f "$R/cancel"
fi
IFS=' ' read -r TASK_PID _ < /proc/self/stat
printf '%s\n' "$TASK_PID" > "$R/task.pid"
chmod 600 "$R/task.pid"
TASK_ID="${MYUPDATE_TASK_ID:-$(cat "$R/task-id" 2>/dev/null || true)}"
[ -n "$TASK_ID" ] || TASK_ID="local-$TASK_PID-$(date +%s)"
printf '%s\n' "$TASK_ID" > "$R/task-id"
chmod 600 "$R/task-id"
if [ -n "$UPLOAD_ID" ]; then printf '%s\n' "$UPLOAD_ID" > "$R/task-upload-id"; chmod 600 "$R/task-upload-id"; fi
rm -f "$R/progress.json"
CHILD_PIDS=""
cleanup_task() {
	for child in $CHILD_PIDS; do kill "$child" 2>/dev/null || true; done
	for child in $CHILD_PIDS; do wait "$child" 2>/dev/null || true; done
	[ -z "$LOCAL_UPLOAD_IMAGE" ] || rm -f "$LOCAL_UPLOAD_IMAGE"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/task-upload-id"
	rmdir "$LOCK" 2>/dev/null || true
}
trap cleanup_task EXIT
trap 'exit 143' HUP INT TERM
STATUS="$R/status.json"
. "$OPENWRT_RELEASE_FILE"
CFG() { uci -q get "myupdate.main.$1" 2>/dev/null || printf '%s' "$2"; }
json_escape() {
	printf '%s' "$1" | tr '\r\n\t' '   ' | tr -d '\001-\010\013\014\016-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'
}
write_status() {
	STATE="$1"; MSG="$2"; UPDATE="${3:-false}"; READY="${4:-false}"; VERIFIED="${5:-false}"; CURRENT="${6:-${CURRENT_VERSION:-}}"; LATEST="${7:-${LATEST:-}}"
	TMP="$R/status.tmp"
	printf '{"state":"%s","action":"%s","task_id":"%s","message":"%s","current_version":"%s","latest_version":"%s","update_available":%s,"image_ready":%s,"image_verified":%s,"busy":%s,"updated_at":"%s"}\n' \
		"$(json_escape "$STATE")" "$(json_escape "$ACTION")" "$(json_escape "$TASK_ID")" "$(json_escape "$MSG")" "$(json_escape "$CURRENT")" "$(json_escape "$LATEST")" \
		"$UPDATE" "$READY" "$VERIFIED" "$(case "$STATE" in running|downloading|verifying|upgrading|cancelling) echo true;; *) echo false;; esac)" \
		"$(date -Iseconds 2>/dev/null || date)" > "$TMP" || return 1
	chmod 600 "$TMP" || return 1
	mv -f "$TMP" "$STATUS" || { rm -f "$TMP"; return 1; }
}
cancel_if_requested() {
	[ ! -e "$R/cancel" ] || {
		rm -f "$R/cancel" "$R/progress.json"
		if [ "$ACTION" = upgrade ]; then write_status cancelled '升级任务已取消，尚未开始刷写' false false false; else write_status cancelled '任务已取消' false false false; fi
		exit 143
	}
}

# Track the currently awaited helper so a task-shell signal cannot leave
# curl/aria2 running after the task lock has been released.
run_child() {
	"$@" &
	CHILD_PIDS="$!"
	if wait "$CHILD_PIDS"; then
		CHILD_PIDS=""
		return 0
	else
		CHILD_STATUS="$?"
		CHILD_PIDS=""
		return "$CHILD_STATUS"
	fi
}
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
CURRENT_VERSION="$(cat "$ETC_DIR"/build-version 2>/dev/null || true)"
[ -n "$CURRENT_VERSION" ] || CURRENT_VERSION="${DISTRIB_RELEASE:-unknown}"
[ -n "$OWNER" ] && [ -n "$REPO" ] || {
	write_status error '未配置有效的 GitHub 仓库地址。请填写 https://github.com/OWNER/REPO 后再检查。' false false false
	exit 1
}
if [ "$VIS" = private ]; then
	[ -s "$ETC_DIR"/token ] || {
		write_status error '当前选择的是私有仓库，但尚未配置 GitHub Token。请填写 Token 并保存后再检查。' false false false
		exit 1
	}
	TOKEN_VALUE="$(cat "$ETC_DIR"/token)"
	case "$TOKEN_VALUE" in
		github_pat_?*|ghp_?*|gho_?*|ghu_?*|ghs_?*|ghr_?*) ;;
		*) write_status error 'GitHub Token 格式无效。请检查 Token 类型和内容。' false false false; exit 1;;
	esac
	case "$TOKEN_VALUE" in
		*[!A-Za-z0-9_]*) write_status error 'GitHub Token 含有无效字符，请检查是否粘贴了空格或其他多余内容。' false false false; exit 1;;
	esac
	unset TOKEN_VALUE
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
write_status running '正在查询 GitHub Release' false false false
if ! run_child "$LIBEXEC"/github-api.sh "$OWNER" "$REPO" "$VIS" "$CHANNEL"; then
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
MANIFEST_ID=''; SIGNATURE_ID=''
while IFS= read -r name && IFS= read -r id <&3; do
	case "$id" in ''|*[!0-9]*) continue;; esac
	[ "$name" = manifest.json ] && MANIFEST_ID="$id"
	[ "$name" = manifest.minisig ] && SIGNATURE_ID="$id"
done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$MANIFEST_ID" ] && [ -n "$SIGNATURE_ID" ] || { write_status error 'Release 缺少 manifest.json 或 manifest.minisig' "$UPDATE" false false; exit 1; }
write_status running 'Release 已获取，正在下载 Manifest' false false false
if ! run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$MANIFEST_ID" "$R/manifest.json"; then
	cancel_if_requested
	write_status error 'Manifest 下载失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
write_status running 'Manifest 已下载，正在下载签名' false false false
if ! run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$SIGNATURE_ID" "$R/manifest.minisig"; then
	cancel_if_requested
	write_status error 'Manifest 签名下载失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
write_status running 'Manifest 与签名已下载，正在验证签名和设备兼容性' false false false
if ! run_child "$LIBEXEC"/verify-manifest.sh "$R/manifest.json" "$R/manifest.minisig" "$TAG" "$CHANNEL"; then
	write_status error 'Manifest 验签或设备兼容性检查失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
VERSION="$(sed -n '1p' "$R/verified-manifest.txt")"
ASSET="$(sed -n '3p' "$R/verified-manifest.txt")"
HASH="$(sed -n '4p' "$R/verified-manifest.txt")"
SIZE="$(sed -n '5p' "$R/verified-manifest.txt")"
LATEST="$VERSION"
# Compare numeric dot-separated components, including the run number and attempt.
if [ "$CURRENT_VERSION" = unknown ] || [ "$CURRENT_VERSION" = "${DISTRIB_RELEASE:-}" ]; then
	UPDATE=true
elif [ "$LATEST" != "$CURRENT_VERSION" ]; then
	if awk -v a="$LATEST" -v b="$CURRENT_VERSION" 'BEGIN {
		na=split(a,x,"."); nb=split(b,y,"."); n=(na>nb?na:nb);
		for(i=1;i<=n;i++){ ax=x[i]+0; by=y[i]+0; if(ax>by) exit 0; if(ax<by) exit 1; }
		exit 1;
	}'; then
		UPDATE=true
	elif [ "$(CFG allow_downgrade 0)" = 1 ]; then
		UPDATE=true
	fi
fi
ASSET_ID=''
while IFS= read -r name && IFS= read -r id <&3; do [ "$name" = "$ASSET" ] && ASSET_ID="$id"; done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$ASSET_ID" ] || { write_status error 'Manifest 指定的固件资产不存在' "$UPDATE" false false; exit 1; }
if [ "$ACTION" = check ]; then
	if [ "$UPDATE" = true ]; then write_status checked "发现可用更新 $TAG；Manifest 签名和设备兼容性已验证" true false false; else write_status current "当前已是最新版本 $CURRENT_VERSION" false false false; fi
	exit 0
fi
[ "$UPDATE" = true ] || { write_status current '当前已经是最新版本，不需要重复刷写' false false false; exit 1; }
KERNEL_PARTSIZE="$(sed -n '6p' "$R/verified-manifest.txt")"
ROOTFS_PARTSIZE="$(sed -n '7p' "$R/verified-manifest.txt")"
# Download stores the image under /tmp/myupdate, so only /tmp capacity
# matters here. Partition layout is checked immediately before flashing.
if [ "$ACTION" = upload ]; then
	cancel_if_requested
	LOCAL_IMAGE="$LOCAL_UPLOAD_IMAGE"
	[ -s "$LOCAL_IMAGE" ] || { write_status error '没有找到手动上传的固件文件，请重新上传' true false false; exit 1; }
	LOCAL_SIZE="$(wc -c < "$LOCAL_IMAGE" | tr -d ' ')"
	[ "$LOCAL_SIZE" = "$SIZE" ] || {
		rm -f "$LOCAL_IMAGE"
		write_status error "手动上传固件大小不匹配：期望 $SIZE 字节，实际 $LOCAL_SIZE 字节" true false false
		exit 1
	}
	write_status verifying '手动固件已上传，正在校验 SHA256 和设备镜像格式' true false false
	run_child "$LIBEXEC"/verify-image.sh "$LOCAL_IMAGE" "$HASH" "$SIZE" >/dev/null || {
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
	write_status downloading "正在下载 $ASSET" true false false
	# Avoid filling tmpfs; sysupgrade needs working space while validating and flashing.
	FREE_KB="$(df -Pk /tmp | awk 'NR==2 {print $4}')"
	NEED_KB=$(( (SIZE + 1023) / 1024 + 32768 ))
	[ "$FREE_KB" -ge "$NEED_KB" ] || { write_status error ' /tmp 可用空间不足，无法安全下载和升级' true false false; exit 1; }
	rm -f "$R/progress.json"
	run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$ASSET_ID" "$R/firmware.bin" "$SIZE" || { cancel_if_requested; rm -f "$R/progress.json"; write_status error '固件下载失败' true false false; exit 1; }
	cancel_if_requested
	rm -f "$R/progress.json"
	cancel_if_requested
	write_status verifying '下载完成，正在校验固件大小和 SHA256' true false false
	run_child "$LIBEXEC"/verify-image.sh "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { rm -f "$R/firmware.bin"; write_status error '固件大小或 SHA256 校验失败' true false false; exit 1; }
	printf '%s\n' "$ASSET" > "$R/image-name"; printf '%s\n' "$VERSION" > "$R/image-version"
	chmod 600 "$R/image-name" "$R/image-version"
fi
if [ "$ACTION" = download ]; then
	write_status downloaded "版本 $VERSION 已下载，签名和 SHA256 校验通过；尚未刷写" true true true
	exit 0
fi
cancel_if_requested
# Require the downloaded image to be re-verified immediately before handing it to sysupgrade.
[ -s "$R/firmware.bin" ] && [ "$(cat "$R/image-version" 2>/dev/null || true)" = "$VERSION" ] || { write_status error '没有当前版本的已验证固件，请重新下载' true false false; exit 1; }
run_child "$LIBEXEC"/verify-image.sh "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { write_status error '刷写前固件复验失败' true false false; exit 1; }
command -v sysupgrade >/dev/null 2>&1 || { write_status error '系统没有 sysupgrade 命令' true true true; exit 1; }
cancel_if_requested
write_status running '正在执行 sysupgrade -T 镜像预检查' true true true
if ! run_child sysupgrade -T "$R/firmware.bin"; then
	write_status error 'LEDE sysupgrade 镜像预检查失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
# Partition layout matters for flashing, not for downloading to /tmp.
# Re-read sysfs immediately before sysupgrade.
run_child /bin/sh "$LIBEXEC"/check-partition-layout.sh "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" || {
	write_status error '刷写前再次检查发现分区容量不足，已取消升级' true true true
	exit 1
}
cancel_if_requested
if ! run_child /bin/sh "$LIBEXEC"/prepare-sysupgrade-backup.sh; then
	write_status error '自定义文件保留路径准备失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
write_status upgrading '预检查通过，正在执行保留系统配置及自定义文件的升级；设备将自动重启' true true true
# Recheck after publishing the no-cancel commit point: a stop request that
# raced with the final preflight check must still prevent sysupgrade.
cancel_if_requested
sync
exec sysupgrade -v "$R/firmware.bin"
 || exit 2
	R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
if [ "$ACTION" = upload ]; then
	printf '%s' "$UPLOAD_ID" | grep -Eq '^u[0-9a-z]+-[0-9a-z]+
LIBEXEC="${MYUPDATE_LIBEXEC_DIR:-/usr/libexec/myupdate}"
ETC_DIR="${MYUPDATE_ETC_DIR:-/etc/myupdate}"
OPENWRT_RELEASE_FILE="${MYUPDATE_OPENWRT_RELEASE_FILE:-/etc/openwrt_release}"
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
	rm -f "$R/cancel"
fi
IFS=' ' read -r TASK_PID _ < /proc/self/stat
printf '%s\n' "$TASK_PID" > "$R/task.pid"
chmod 600 "$R/task.pid"
TASK_ID="${MYUPDATE_TASK_ID:-$(cat "$R/task-id" 2>/dev/null || true)}"
[ -n "$TASK_ID" ] || TASK_ID="local-$TASK_PID-$(date +%s)"
printf '%s\n' "$TASK_ID" > "$R/task-id"
chmod 600 "$R/task-id"
rm -f "$R/progress.json"
CHILD_PIDS=""
cleanup_task() {
	for child in $CHILD_PIDS; do kill "$child" 2>/dev/null || true; done
	for child in $CHILD_PIDS; do wait "$child" 2>/dev/null || true; done
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id"
	rmdir "$LOCK" 2>/dev/null || true
}
trap cleanup_task EXIT
trap 'exit 143' HUP INT TERM
STATUS="$R/status.json"
. "$OPENWRT_RELEASE_FILE"
CFG() { uci -q get "myupdate.main.$1" 2>/dev/null || printf '%s' "$2"; }
json_escape() {
	printf '%s' "$1" | tr '\r\n\t' '   ' | tr -d '\001-\010\013\014\016-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'
}
write_status() {
	STATE="$1"; MSG="$2"; UPDATE="${3:-false}"; READY="${4:-false}"; VERIFIED="${5:-false}"; CURRENT="${6:-${CURRENT_VERSION:-}}"; LATEST="${7:-${LATEST:-}}"
	TMP="$R/status.tmp"
	printf '{"state":"%s","action":"%s","task_id":"%s","message":"%s","current_version":"%s","latest_version":"%s","update_available":%s,"image_ready":%s,"image_verified":%s,"busy":%s,"updated_at":"%s"}\n' \
		"$(json_escape "$STATE")" "$(json_escape "$ACTION")" "$(json_escape "$TASK_ID")" "$(json_escape "$MSG")" "$(json_escape "$CURRENT")" "$(json_escape "$LATEST")" \
		"$UPDATE" "$READY" "$VERIFIED" "$(case "$STATE" in running|downloading|verifying|upgrading|cancelling) echo true;; *) echo false;; esac)" \
		"$(date -Iseconds 2>/dev/null || date)" > "$TMP" || return 1
	chmod 600 "$TMP" || return 1
	mv -f "$TMP" "$STATUS" || { rm -f "$TMP"; return 1; }
}
cancel_if_requested() {
	[ ! -e "$R/cancel" ] || {
		rm -f "$R/cancel" "$R/progress.json"
		if [ "$ACTION" = upgrade ]; then write_status cancelled '升级任务已取消，尚未开始刷写' false false false; else write_status cancelled '任务已取消' false false false; fi
		exit 143
	}
}

# Track the currently awaited helper so a task-shell signal cannot leave
# curl/aria2 running after the task lock has been released.
run_child() {
	"$@" &
	CHILD_PIDS="$!"
	if wait "$CHILD_PIDS"; then
		CHILD_PIDS=""
		return 0
	else
		CHILD_STATUS="$?"
		CHILD_PIDS=""
		return "$CHILD_STATUS"
	fi
}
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
CURRENT_VERSION="$(cat "$ETC_DIR"/build-version 2>/dev/null || true)"
[ -n "$CURRENT_VERSION" ] || CURRENT_VERSION="${DISTRIB_RELEASE:-unknown}"
[ -n "$OWNER" ] && [ -n "$REPO" ] || {
	write_status error '未配置有效的 GitHub 仓库地址。请填写 https://github.com/OWNER/REPO 后再检查。' false false false
	exit 1
}
if [ "$VIS" = private ]; then
	[ -s "$ETC_DIR"/token ] || {
		write_status error '当前选择的是私有仓库，但尚未配置 GitHub Token。请填写 Token 并保存后再检查。' false false false
		exit 1
	}
	TOKEN_VALUE="$(cat "$ETC_DIR"/token)"
	case "$TOKEN_VALUE" in
		github_pat_?*|ghp_?*|gho_?*|ghu_?*|ghs_?*|ghr_?*) ;;
		*) write_status error 'GitHub Token 格式无效。请检查 Token 类型和内容。' false false false; exit 1;;
	esac
	case "$TOKEN_VALUE" in
		*[!A-Za-z0-9_]*) write_status error 'GitHub Token 含有无效字符，请检查是否粘贴了空格或其他多余内容。' false false false; exit 1;;
	esac
	unset TOKEN_VALUE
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
write_status running '正在查询 GitHub Release' false false false
if ! run_child "$LIBEXEC"/github-api.sh "$OWNER" "$REPO" "$VIS" "$CHANNEL"; then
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
MANIFEST_ID=''; SIGNATURE_ID=''
while IFS= read -r name && IFS= read -r id <&3; do
	case "$id" in ''|*[!0-9]*) continue;; esac
	[ "$name" = manifest.json ] && MANIFEST_ID="$id"
	[ "$name" = manifest.minisig ] && SIGNATURE_ID="$id"
done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$MANIFEST_ID" ] && [ -n "$SIGNATURE_ID" ] || { write_status error 'Release 缺少 manifest.json 或 manifest.minisig' "$UPDATE" false false; exit 1; }
write_status running 'Release 已获取，正在下载 Manifest' false false false
if ! run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$MANIFEST_ID" "$R/manifest.json"; then
	cancel_if_requested
	write_status error 'Manifest 下载失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
write_status running 'Manifest 已下载，正在下载签名' false false false
if ! run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$SIGNATURE_ID" "$R/manifest.minisig"; then
	cancel_if_requested
	write_status error 'Manifest 签名下载失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
write_status running 'Manifest 与签名已下载，正在验证签名和设备兼容性' false false false
if ! run_child "$LIBEXEC"/verify-manifest.sh "$R/manifest.json" "$R/manifest.minisig" "$TAG" "$CHANNEL"; then
	write_status error 'Manifest 验签或设备兼容性检查失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
VERSION="$(sed -n '1p' "$R/verified-manifest.txt")"
ASSET="$(sed -n '3p' "$R/verified-manifest.txt")"
HASH="$(sed -n '4p' "$R/verified-manifest.txt")"
SIZE="$(sed -n '5p' "$R/verified-manifest.txt")"
LATEST="$VERSION"
# Compare numeric dot-separated components, including the run number and attempt.
if [ "$CURRENT_VERSION" = unknown ] || [ "$CURRENT_VERSION" = "${DISTRIB_RELEASE:-}" ]; then
	UPDATE=true
elif [ "$LATEST" != "$CURRENT_VERSION" ]; then
	if awk -v a="$LATEST" -v b="$CURRENT_VERSION" 'BEGIN {
		na=split(a,x,"."); nb=split(b,y,"."); n=(na>nb?na:nb);
		for(i=1;i<=n;i++){ ax=x[i]+0; by=y[i]+0; if(ax>by) exit 0; if(ax<by) exit 1; }
		exit 1;
	}'; then
		UPDATE=true
	elif [ "$(CFG allow_downgrade 0)" = 1 ]; then
		UPDATE=true
	fi
fi
ASSET_ID=''
while IFS= read -r name && IFS= read -r id <&3; do [ "$name" = "$ASSET" ] && ASSET_ID="$id"; done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$ASSET_ID" ] || { write_status error 'Manifest 指定的固件资产不存在' "$UPDATE" false false; exit 1; }
if [ "$ACTION" = check ]; then
	if [ "$UPDATE" = true ]; then write_status checked "发现可用更新 $TAG；Manifest 签名和设备兼容性已验证" true false false; else write_status current "当前已是最新版本 $CURRENT_VERSION" false false false; fi
	exit 0
fi
[ "$UPDATE" = true ] || { write_status current '当前已经是最新版本，不需要重复刷写' false false false; exit 1; }
KERNEL_PARTSIZE="$(sed -n '6p' "$R/verified-manifest.txt")"
ROOTFS_PARTSIZE="$(sed -n '7p' "$R/verified-manifest.txt")"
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
	run_child "$LIBEXEC"/verify-image.sh "$LOCAL_IMAGE" "$HASH" "$SIZE" >/dev/null || {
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
	write_status downloading "正在下载 $ASSET" true false false
	# Avoid filling tmpfs; sysupgrade needs working space while validating and flashing.
	FREE_KB="$(df -Pk /tmp | awk 'NR==2 {print $4}')"
	NEED_KB=$(( (SIZE + 1023) / 1024 + 32768 ))
	[ "$FREE_KB" -ge "$NEED_KB" ] || { write_status error ' /tmp 可用空间不足，无法安全下载和升级' true false false; exit 1; }
	rm -f "$R/progress.json"
	run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$ASSET_ID" "$R/firmware.bin" "$SIZE" || { cancel_if_requested; rm -f "$R/progress.json"; write_status error '固件下载失败' true false false; exit 1; }
	cancel_if_requested
	rm -f "$R/progress.json"
	cancel_if_requested
	write_status verifying '下载完成，正在校验固件大小和 SHA256' true false false
	run_child "$LIBEXEC"/verify-image.sh "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { rm -f "$R/firmware.bin"; write_status error '固件大小或 SHA256 校验失败' true false false; exit 1; }
	printf '%s\n' "$ASSET" > "$R/image-name"; printf '%s\n' "$VERSION" > "$R/image-version"
	chmod 600 "$R/image-name" "$R/image-version"
fi
if [ "$ACTION" = download ]; then
	write_status downloaded "版本 $VERSION 已下载，签名和 SHA256 校验通过；尚未刷写" true true true
	exit 0
fi
cancel_if_requested
# Require the downloaded image to be re-verified immediately before handing it to sysupgrade.
[ -s "$R/firmware.bin" ] && [ "$(cat "$R/image-version" 2>/dev/null || true)" = "$VERSION" ] || { write_status error '没有当前版本的已验证固件，请重新下载' true false false; exit 1; }
run_child "$LIBEXEC"/verify-image.sh "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { write_status error '刷写前固件复验失败' true false false; exit 1; }
command -v sysupgrade >/dev/null 2>&1 || { write_status error '系统没有 sysupgrade 命令' true true true; exit 1; }
cancel_if_requested
write_status running '正在执行 sysupgrade -T 镜像预检查' true true true
if ! run_child sysupgrade -T "$R/firmware.bin"; then
	write_status error 'LEDE sysupgrade 镜像预检查失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
# Partition layout matters for flashing, not for downloading to /tmp.
# Re-read sysfs immediately before sysupgrade.
run_child /bin/sh "$LIBEXEC"/check-partition-layout.sh "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" || {
	write_status error '刷写前再次检查发现分区容量不足，已取消升级' true true true
	exit 1
}
cancel_if_requested
if ! run_child /bin/sh "$LIBEXEC"/prepare-sysupgrade-backup.sh; then
	write_status error '自定义文件保留路径准备失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
write_status upgrading '预检查通过，正在执行保留系统配置及自定义文件的升级；设备将自动重启' true true true
# Recheck after publishing the no-cancel commit point: a stop request that
# raced with the final preflight check must still prevent sysupgrade.
cancel_if_requested
sync
exec sysupgrade -v "$R/firmware.bin"
 || exit 2
	LOCAL_UPLOAD_IMAGE="$R/manual-upload-$UPLOAD_ID.bin"
fi
LIBEXEC="${MYUPDATE_LIBEXEC_DIR:-/usr/libexec/myupdate}"
ETC_DIR="${MYUPDATE_ETC_DIR:-/etc/myupdate}"
OPENWRT_RELEASE_FILE="${MYUPDATE_OPENWRT_RELEASE_FILE:-/etc/openwrt_release}"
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
	rm -f "$R/cancel"
fi
IFS=' ' read -r TASK_PID _ < /proc/self/stat
printf '%s\n' "$TASK_PID" > "$R/task.pid"
chmod 600 "$R/task.pid"
TASK_ID="${MYUPDATE_TASK_ID:-$(cat "$R/task-id" 2>/dev/null || true)}"
[ -n "$TASK_ID" ] || TASK_ID="local-$TASK_PID-$(date +%s)"
printf '%s\n' "$TASK_ID" > "$R/task-id"
chmod 600 "$R/task-id"
rm -f "$R/progress.json"
CHILD_PIDS=""
cleanup_task() {
	for child in $CHILD_PIDS; do kill "$child" 2>/dev/null || true; done
	for child in $CHILD_PIDS; do wait "$child" 2>/dev/null || true; done
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id"
	rmdir "$LOCK" 2>/dev/null || true
}
trap cleanup_task EXIT
trap 'exit 143' HUP INT TERM
STATUS="$R/status.json"
. "$OPENWRT_RELEASE_FILE"
CFG() { uci -q get "myupdate.main.$1" 2>/dev/null || printf '%s' "$2"; }
json_escape() {
	printf '%s' "$1" | tr '\r\n\t' '   ' | tr -d '\001-\010\013\014\016-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'
}
write_status() {
	STATE="$1"; MSG="$2"; UPDATE="${3:-false}"; READY="${4:-false}"; VERIFIED="${5:-false}"; CURRENT="${6:-${CURRENT_VERSION:-}}"; LATEST="${7:-${LATEST:-}}"
	TMP="$R/status.tmp"
	printf '{"state":"%s","action":"%s","task_id":"%s","message":"%s","current_version":"%s","latest_version":"%s","update_available":%s,"image_ready":%s,"image_verified":%s,"busy":%s,"updated_at":"%s"}\n' \
		"$(json_escape "$STATE")" "$(json_escape "$ACTION")" "$(json_escape "$TASK_ID")" "$(json_escape "$MSG")" "$(json_escape "$CURRENT")" "$(json_escape "$LATEST")" \
		"$UPDATE" "$READY" "$VERIFIED" "$(case "$STATE" in running|downloading|verifying|upgrading|cancelling) echo true;; *) echo false;; esac)" \
		"$(date -Iseconds 2>/dev/null || date)" > "$TMP" || return 1
	chmod 600 "$TMP" || return 1
	mv -f "$TMP" "$STATUS" || { rm -f "$TMP"; return 1; }
}
cancel_if_requested() {
	[ ! -e "$R/cancel" ] || {
		rm -f "$R/cancel" "$R/progress.json"
		if [ "$ACTION" = upgrade ]; then write_status cancelled '升级任务已取消，尚未开始刷写' false false false; else write_status cancelled '任务已取消' false false false; fi
		exit 143
	}
}

# Track the currently awaited helper so a task-shell signal cannot leave
# curl/aria2 running after the task lock has been released.
run_child() {
	"$@" &
	CHILD_PIDS="$!"
	if wait "$CHILD_PIDS"; then
		CHILD_PIDS=""
		return 0
	else
		CHILD_STATUS="$?"
		CHILD_PIDS=""
		return "$CHILD_STATUS"
	fi
}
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
CURRENT_VERSION="$(cat "$ETC_DIR"/build-version 2>/dev/null || true)"
[ -n "$CURRENT_VERSION" ] || CURRENT_VERSION="${DISTRIB_RELEASE:-unknown}"
[ -n "$OWNER" ] && [ -n "$REPO" ] || {
	write_status error '未配置有效的 GitHub 仓库地址。请填写 https://github.com/OWNER/REPO 后再检查。' false false false
	exit 1
}
if [ "$VIS" = private ]; then
	[ -s "$ETC_DIR"/token ] || {
		write_status error '当前选择的是私有仓库，但尚未配置 GitHub Token。请填写 Token 并保存后再检查。' false false false
		exit 1
	}
	TOKEN_VALUE="$(cat "$ETC_DIR"/token)"
	case "$TOKEN_VALUE" in
		github_pat_?*|ghp_?*|gho_?*|ghu_?*|ghs_?*|ghr_?*) ;;
		*) write_status error 'GitHub Token 格式无效。请检查 Token 类型和内容。' false false false; exit 1;;
	esac
	case "$TOKEN_VALUE" in
		*[!A-Za-z0-9_]*) write_status error 'GitHub Token 含有无效字符，请检查是否粘贴了空格或其他多余内容。' false false false; exit 1;;
	esac
	unset TOKEN_VALUE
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
write_status running '正在查询 GitHub Release' false false false
if ! run_child "$LIBEXEC"/github-api.sh "$OWNER" "$REPO" "$VIS" "$CHANNEL"; then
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
MANIFEST_ID=''; SIGNATURE_ID=''
while IFS= read -r name && IFS= read -r id <&3; do
	case "$id" in ''|*[!0-9]*) continue;; esac
	[ "$name" = manifest.json ] && MANIFEST_ID="$id"
	[ "$name" = manifest.minisig ] && SIGNATURE_ID="$id"
done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$MANIFEST_ID" ] && [ -n "$SIGNATURE_ID" ] || { write_status error 'Release 缺少 manifest.json 或 manifest.minisig' "$UPDATE" false false; exit 1; }
write_status running 'Release 已获取，正在下载 Manifest' false false false
if ! run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$MANIFEST_ID" "$R/manifest.json"; then
	cancel_if_requested
	write_status error 'Manifest 下载失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
write_status running 'Manifest 已下载，正在下载签名' false false false
if ! run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$SIGNATURE_ID" "$R/manifest.minisig"; then
	cancel_if_requested
	write_status error 'Manifest 签名下载失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
write_status running 'Manifest 与签名已下载，正在验证签名和设备兼容性' false false false
if ! run_child "$LIBEXEC"/verify-manifest.sh "$R/manifest.json" "$R/manifest.minisig" "$TAG" "$CHANNEL"; then
	write_status error 'Manifest 验签或设备兼容性检查失败' "$UPDATE" false false
	exit 1
fi
cancel_if_requested
VERSION="$(sed -n '1p' "$R/verified-manifest.txt")"
ASSET="$(sed -n '3p' "$R/verified-manifest.txt")"
HASH="$(sed -n '4p' "$R/verified-manifest.txt")"
SIZE="$(sed -n '5p' "$R/verified-manifest.txt")"
LATEST="$VERSION"
# Compare numeric dot-separated components, including the run number and attempt.
if [ "$CURRENT_VERSION" = unknown ] || [ "$CURRENT_VERSION" = "${DISTRIB_RELEASE:-}" ]; then
	UPDATE=true
elif [ "$LATEST" != "$CURRENT_VERSION" ]; then
	if awk -v a="$LATEST" -v b="$CURRENT_VERSION" 'BEGIN {
		na=split(a,x,"."); nb=split(b,y,"."); n=(na>nb?na:nb);
		for(i=1;i<=n;i++){ ax=x[i]+0; by=y[i]+0; if(ax>by) exit 0; if(ax<by) exit 1; }
		exit 1;
	}'; then
		UPDATE=true
	elif [ "$(CFG allow_downgrade 0)" = 1 ]; then
		UPDATE=true
	fi
fi
ASSET_ID=''
while IFS= read -r name && IFS= read -r id <&3; do [ "$name" = "$ASSET" ] && ASSET_ID="$id"; done < "$NAMES_FILE" 3< "$IDS_FILE"
[ -n "$ASSET_ID" ] || { write_status error 'Manifest 指定的固件资产不存在' "$UPDATE" false false; exit 1; }
if [ "$ACTION" = check ]; then
	if [ "$UPDATE" = true ]; then write_status checked "发现可用更新 $TAG；Manifest 签名和设备兼容性已验证" true false false; else write_status current "当前已是最新版本 $CURRENT_VERSION" false false false; fi
	exit 0
fi
[ "$UPDATE" = true ] || { write_status current '当前已经是最新版本，不需要重复刷写' false false false; exit 1; }
KERNEL_PARTSIZE="$(sed -n '6p' "$R/verified-manifest.txt")"
ROOTFS_PARTSIZE="$(sed -n '7p' "$R/verified-manifest.txt")"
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
	run_child "$LIBEXEC"/verify-image.sh "$LOCAL_IMAGE" "$HASH" "$SIZE" >/dev/null || {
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
	write_status downloading "正在下载 $ASSET" true false false
	# Avoid filling tmpfs; sysupgrade needs working space while validating and flashing.
	FREE_KB="$(df -Pk /tmp | awk 'NR==2 {print $4}')"
	NEED_KB=$(( (SIZE + 1023) / 1024 + 32768 ))
	[ "$FREE_KB" -ge "$NEED_KB" ] || { write_status error ' /tmp 可用空间不足，无法安全下载和升级' true false false; exit 1; }
	rm -f "$R/progress.json"
	run_child "$LIBEXEC"/github-download-asset.sh "$OWNER" "$REPO" "$VIS" "$ASSET_ID" "$R/firmware.bin" "$SIZE" || { cancel_if_requested; rm -f "$R/progress.json"; write_status error '固件下载失败' true false false; exit 1; }
	cancel_if_requested
	rm -f "$R/progress.json"
	cancel_if_requested
	write_status verifying '下载完成，正在校验固件大小和 SHA256' true false false
	run_child "$LIBEXEC"/verify-image.sh "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { rm -f "$R/firmware.bin"; write_status error '固件大小或 SHA256 校验失败' true false false; exit 1; }
	printf '%s\n' "$ASSET" > "$R/image-name"; printf '%s\n' "$VERSION" > "$R/image-version"
	chmod 600 "$R/image-name" "$R/image-version"
fi
if [ "$ACTION" = download ]; then
	write_status downloaded "版本 $VERSION 已下载，签名和 SHA256 校验通过；尚未刷写" true true true
	exit 0
fi
cancel_if_requested
# Require the downloaded image to be re-verified immediately before handing it to sysupgrade.
[ -s "$R/firmware.bin" ] && [ "$(cat "$R/image-version" 2>/dev/null || true)" = "$VERSION" ] || { write_status error '没有当前版本的已验证固件，请重新下载' true false false; exit 1; }
run_child "$LIBEXEC"/verify-image.sh "$R/firmware.bin" "$HASH" "$SIZE" >/dev/null || { write_status error '刷写前固件复验失败' true false false; exit 1; }
command -v sysupgrade >/dev/null 2>&1 || { write_status error '系统没有 sysupgrade 命令' true true true; exit 1; }
cancel_if_requested
write_status running '正在执行 sysupgrade -T 镜像预检查' true true true
if ! run_child sysupgrade -T "$R/firmware.bin"; then
	write_status error 'LEDE sysupgrade 镜像预检查失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
# Partition layout matters for flashing, not for downloading to /tmp.
# Re-read sysfs immediately before sysupgrade.
run_child /bin/sh "$LIBEXEC"/check-partition-layout.sh "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" || {
	write_status error '刷写前再次检查发现分区容量不足，已取消升级' true true true
	exit 1
}
cancel_if_requested
if ! run_child /bin/sh "$LIBEXEC"/prepare-sysupgrade-backup.sh; then
	write_status error '自定义文件保留路径准备失败，已取消刷写' true true true
	exit 1
fi
cancel_if_requested
write_status upgrading '预检查通过，正在执行保留系统配置及自定义文件的升级；设备将自动重启' true true true
# Recheck after publishing the no-cancel commit point: a stop request that
# raced with the final preflight check must still prevent sysupgrade.
cancel_if_requested
sync
exec sysupgrade -v "$R/firmware.bin"
