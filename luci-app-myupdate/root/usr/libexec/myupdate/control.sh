#!/bin/sh
# Narrow, argument-validated control API for the MyUpdate LuCI page.
set -u
umask 077
R=/tmp/myupdate
CONFIG_DIR=/etc/myupdate
REQUEST="$R/request"
LOCK="$R/task.lock"
DISPATCH="$R/dispatch"
STATUS="$R/status.json"
TOKEN_FILE="$CONFIG_DIR/token"
. /usr/share/libubox/jshn.sh

reply_error() {
	json_init; json_add_boolean ok 0; json_add_string error "$1"; json_dump; exit 0
}
reply_ok() {
	json_init; json_add_boolean ok 1; json_add_string message "$1"; json_dump; exit 0
}
valid_upload_id() {
	case "$1" in u[0-9a-z]*-[0-9a-z]*) ;; *) return 1 ;; esac
	printf '%s' "$1" | grep -Eq '^u[0-9a-z]+-[0-9a-z]+$'
}
status_value() { jsonfilter -i "$STATUS" -e "$1" 2>/dev/null || true; }
process_command() {
	case "$1" in ''|*[!0-9]*) return 1 ;; esac
	[ -r "/proc/$1/cmdline" ] || return 1
	tr '\000' ' ' < "/proc/$1/cmdline" 2>/dev/null || true
}
process_is_sysupgrade() {
	CMD="$(process_command "$1" 2>/dev/null || true)"
	case "$CMD" in *sysupgrade*) return 0 ;; esac
	return 1
}
process_is_scheduler() {
	CMD="$(process_command "$1" 2>/dev/null || true)"
	case "$CMD" in *scheduler.sh*) return 0 ;; esac
	return 1
}
queue_task() {
	ACTION="$1"
	UPLOAD_ID="${2:-}"
	[ -d "$R" ] || mkdir -p "$R" || reply_error '无法创建 MyUpdate 运行目录'
	chmod 700 "$R" 2>/dev/null || true
	STATE="$(status_value '@.state')"
	TASK_PID="$(cat "$R/task.pid" 2>/dev/null || true)"
	TASK_ACTION="$(cat "$R/task-action" 2>/dev/null || status_value '@.action')"
	if [ "$STATE" = upgrading ] || process_is_sysupgrade "$TASK_PID"; then
		reply_error 'sysupgrade 正在执行，不能提交新的任务'
	fi
	if [ -d "$LOCK" ]; then
		if [ "$TASK_ACTION" = upgrade ] || [ "$STATE" = upgrading ]; then
			reply_error '升级任务正在执行，不能提交其他任务'
		fi
		reply_error '已有后台任务正在执行，请等待完成或先停止任务'
	fi
	SCHED_PID="$(cat "$R/scheduler.pid" 2>/dev/null || true)"
	if ! process_is_scheduler "$SCHED_PID"; then
		reply_error 'MyUpdate 后台服务未运行，请先启动服务'
	fi
	if [ -d "$REQUEST" ]; then
		QUEUED_ACTION="$(cat "$REQUEST/action" 2>/dev/null || true)"
		reply_error "已有任务（${QUEUED_ACTION:-未知}）正在排队，请等待后台服务接管或先停止任务"
	fi
	if [ "$ACTION" = upload ]; then
		valid_upload_id "$UPLOAD_ID" || reply_error '手动上传任务编号无效，请重新上传固件'
		[ -s "$R/manual-upload-$UPLOAD_ID.bin" ] || reply_error '上传的固件文件不存在或上传未完成，请重新上传'
	fi
	TMP_DIR=''
	N=0
	while [ "$N" -lt 8 ]; do
		N=$((N + 1))
		CANDIDATE="$R/request.$$.$N.$(date +%s)"
		if mkdir "$CANDIDATE" 2>/dev/null; then TMP_DIR="$CANDIDATE"; break; fi
	done
	[ -n "$TMP_DIR" ] || reply_error '无法创建任务请求目录'
	REQUEST_ID="${TMP_DIR##*/}"
	printf '%s\n' "$ACTION" > "$TMP_DIR/action" || { rm -rf "$TMP_DIR"; reply_error '无法写入任务类型'; }
	printf '%s\n' "$REQUEST_ID" > "$TMP_DIR/id" || { rm -rf "$TMP_DIR"; reply_error '无法写入任务编号'; }
	if [ "$ACTION" = upload ]; then
		printf '%s\n' "$UPLOAD_ID" > "$TMP_DIR/upload-id" || { rm -rf "$TMP_DIR"; reply_error '无法写入上传编号'; }
	fi
	chmod 600 "$TMP_DIR"/* 2>/dev/null || true
	if ! mv -T "$TMP_DIR" "$REQUEST" 2>/dev/null; then
		rm -rf "$TMP_DIR"
		reply_error '任务队列已被占用或无法发布请求，请稍后重试'
	fi
	json_init; json_add_boolean ok 1; json_add_boolean queued 1
	json_add_string task_id "$REQUEST_ID"
	json_add_string message '任务请求已排队，后台服务将在数秒内执行'
	json_dump
}
stop_task() {
	STATE="$(status_value '@.state')"
	TASK_PID="$(cat "$R/task.pid" 2>/dev/null || true)"
	TASK_ACTION="$(cat "$R/task-action" 2>/dev/null || cat "$DISPATCH/action" 2>/dev/null || cat "$REQUEST/action" 2>/dev/null || status_value '@.action')"
	TASK_ID="$(cat "$R/task-id" 2>/dev/null || cat "$DISPATCH/id" 2>/dev/null || cat "$REQUEST/id" 2>/dev/null || status_value '@.task_id')"
	if [ "$STATE" = upgrading ] || process_is_sysupgrade "$TASK_PID"; then
		reply_error '升级已经进入 sysupgrade 刷写阶段，不支持停止；请勿断电或重启设备'
	fi
	STATUS_BUSY="$(status_value '@.busy')"
	case "$STATE" in
		checked|current|downloaded|error|cancelled)
			[ "$STATUS_BUSY" = true ] || reply_error '当前任务已经结束，无需停止'
			;;
	esac
	if [ ! -d "$LOCK" ]; then
		if [ -d "$REQUEST" ] || [ -d "$DISPATCH" ]; then
			UPLOAD_ID="$(cat "$REQUEST/upload-id" 2>/dev/null || cat "$DISPATCH/upload-id" 2>/dev/null || true)"
			rm -rf "$REQUEST" "$DISPATCH"
			if [ "$TASK_ACTION" = upload ] && valid_upload_id "$UPLOAD_ID"; then
				rm -f "$R/manual-upload-$UPLOAD_ID.bin"
			fi
			rm -f "$R/progress.json" "$R/progress.tmp" "$R/cancel"
			TMP_STATUS="$R/status.tmp"
			json_init; json_add_string state cancelled; json_add_string action "$TASK_ACTION"
			json_add_string task_id "$TASK_ID"
			json_add_string message '排队任务已取消，可以重新发起操作'
			json_add_boolean busy 0
			json_dump > "$TMP_STATUS"
			chmod 600 "$TMP_STATUS"; mv -f "$TMP_STATUS" "$STATUS"
			json_init; json_add_boolean ok 1; json_add_boolean stopped 1
			json_add_string task_id "$TASK_ID"
			json_add_string message '排队任务已取消，可以重新发起操作'
			json_dump; exit 0
		fi
		reply_error '当前没有正在运行或排队的任务'
	fi
	GATE_HELD=0
	if [ "$TASK_ACTION" = upgrade ]; then
		GATE="$R/upgrade-gate"
		if ! mkdir "$GATE" 2>/dev/null; then
			GATE_PID="$(cat "$GATE/pid" 2>/dev/null || true)"
			case "$GATE_PID" in ''|*[!0-9]*) ;; *) kill -0 "$GATE_PID" 2>/dev/null && reply_error '升级正在切换到刷写阶段，请稍后重试停止操作' ;; esac
			rm -rf "$GATE"
			mkdir "$GATE" 2>/dev/null || reply_error '升级正在切换到刷写阶段，请稍后重试停止操作'
		fi
		printf '%s\n' "$$" > "$GATE/pid" || { rm -rf "$GATE"; reply_error '无法取得升级状态切换锁'; }
		GATE_HELD=1
		LATEST_STATE="$(status_value '@.state')"
		LATEST_PID="$(cat "$R/task.pid" 2>/dev/null || true)"
		if [ "$LATEST_STATE" = upgrading ] || process_is_sysupgrade "$LATEST_PID"; then
			rm -rf "$GATE"
			reply_error '升级已经进入 sysupgrade 刷写提交阶段，不支持停止；请勿断电或重启设备'
		fi
	fi
	if ! printf 'user requested stop\n' > "$R/cancel"; then
		[ "$GATE_HELD" -eq 0 ] || rm -rf "$R/upgrade-gate"
		reply_error '无法发送停止请求'
	fi
	chmod 600 "$R/cancel" 2>/dev/null || true
	[ "$GATE_HELD" -eq 0 ] || rm -rf "$R/upgrade-gate"
	json_init; json_add_boolean ok 1; json_add_boolean stopping 1
	json_add_string task_id "$TASK_ID"
	json_add_string message '已发送停止请求；后台任务退出并完成清理后才会显示已停止'
	json_dump
}
case "${1:-}" in
	start_check) queue_task check ;;
	start_download) queue_task download ;;
	start_upload) queue_task upload "${2:-}" ;;
	start_upgrade) queue_task upgrade ;;
	stop_task) stop_task ;;
	discard_upload)
		UPLOAD_ID="${2:-}"
		valid_upload_id "$UPLOAD_ID" || reply_error '上传文件编号无效'
		ACTIVE_UPLOAD_ID="$(cat "$REQUEST/upload-id" 2>/dev/null || cat "$DISPATCH/upload-id" 2>/dev/null || cat "$R/task-upload-id" 2>/dev/null || true)"
		[ "$ACTIVE_UPLOAD_ID" != "$UPLOAD_ID" ] || reply_error '上传文件已被后台任务接管，不能删除'
		rm -f "$R/manual-upload-$UPLOAD_ID.bin"
		reply_ok '上传文件已删除'
		;;
	set_token)
		TOKEN="${2:-}"
		[ -n "$TOKEN" ] || reply_error 'Token 内容为空'
		[ "${#TOKEN}" -le 512 ] || reply_error 'Token 长度超出限制'
		if printf '%s' "$TOKEN" | grep -q '[[:cntrl:]]'; then
			reply_error 'Token 不能包含控制字符或换行字符'
		fi
		mkdir -p "$CONFIG_DIR" || reply_error '无法创建 Token 配置目录'
		printf '%s\n' "$TOKEN" > "$TOKEN_FILE" || reply_error '无法保存 GitHub Token'
		chmod 600 "$TOKEN_FILE" || reply_error '无法设置 GitHub Token 权限'
		reply_ok 'GitHub Token 已保存'
		;;
	*) reply_error '不支持的 MyUpdate 操作' ;;
esac
