#!/bin/sh
set -eu
umask 077

R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
CONFIG_DIR="${MYUPDATE_CONFIG_DIR:-/etc/myupdate}"
LAST_RUN="${MYUPDATE_LAST_RUN_FILE:-$CONFIG_DIR/last-auto-upgrade-date}"
TASK_SCRIPT="${MYUPDATE_TASK_SCRIPT:-/usr/libexec/myupdate/task.sh}"
task_is_sysupgrade() {
	PID_TO_CHECK="$1"
	case "$PID_TO_CHECK" in ''|*[!0-9]*) return 1;; esac
	[ -r "/proc/$PID_TO_CHECK/cmdline" ] || return 1
	PROCESS_CMD="$(tr '\000' ' ' < "/proc/$PID_TO_CHECK/cmdline" 2>/dev/null || true)"
	case "$PROCESS_CMD" in *sysupgrade*) return 0;; esac
	return 1
}
task_is_task_shell() {
	PID_TO_CHECK="$1"
	case "$PID_TO_CHECK" in ''|*[!0-9]*) return 1;; esac
	[ -r "/proc/$PID_TO_CHECK/cmdline" ] || return 1
	PROCESS_CMD="$(tr '\000' ' ' < "/proc/$PID_TO_CHECK/cmdline" 2>/dev/null || true)"
	case "$PROCESS_CMD" in *task.sh*) return 0;; esac
	return 1
}

write_task_error() {
	ERROR_ACTION="$1"
	ERROR_ID="$2"
	ERROR_MESSAGE="$3"
	ERROR_TMP="$R/status.tmp"
	printf '{"state":"error","action":"%s","task_id":"%s","message":"%s","busy":false,"updated_at":"%s"}\n' \
		"$ERROR_ACTION" "$ERROR_ID" "$ERROR_MESSAGE" "$(date -Iseconds 2>/dev/null || date)" > "$ERROR_TMP"
	chmod 600 "$ERROR_TMP"
	mv -f "$ERROR_TMP" "$R/status.json"
}

finish_task_if_incomplete() {
	FINISH_ACTION="$1"
	FINISH_ID="$2"
	FINISH_STATE="$(jsonfilter -i "$R/status.json" -e '@.state' 2>/dev/null || true)"
	case "$FINISH_STATE" in
		running|queued|downloading|verifying|upgrading|cancelling|'')
			if [ "$FINISH_STATE" = upgrading ]; then
				write_task_error "$FINISH_ACTION" "$FINISH_ID" 'sysupgrade 进程已退出，未确认设备重启；请先核对当前固件版本，再决定是否重试'
			else
				write_task_error "$FINISH_ACTION" "$FINISH_ID" '后台任务进程已退出，但没有写入完成状态；请检查日志后重新发起任务'
			fi
			;;
		esac
}
mkdir -p "$R" "$CONFIG_DIR"
chmod 700 "$R" "$CONFIG_DIR"
IFS=' ' read -r SCHEDULER_PID _ < /proc/self/stat
printf '%s\n' "$SCHEDULER_PID" > "$R/scheduler.pid"
chmod 600 "$R/scheduler.pid"
trap 'rm -f "$R/scheduler.pid"' EXIT
trap 'exit 143' HUP INT TERM

recover_stale_task() {
	[ -d "$R/task.lock" ] || return 0
	ACTION="$(cat "$R/task-action" 2>/dev/null || true)"
	OWNER="$(cat "$R/task-owner" 2>/dev/null || true)"
	PID="$(cat "$R/task.pid" 2>/dev/null || true)"
	STATE="$(jsonfilter -i "$R/status.json" -e '@.state' 2>/dev/null || true)"
	# Migrate locks left by pre-PID package versions. Only treat them as stale
	# when their persisted status says a non-upgrade task was active.
	if [ -z "$OWNER" ] && [ -z "$PID" ] && [ -z "$ACTION" ]; then
		case "$STATE" in
			running|downloading|verifying)
				LEGACY_PID=""
				for proc in /proc/[0-9]*; do
					LEGACY_CANDIDATE="${proc#/proc/}"
					LEGACY_CMD="$(tr '\\000' ' ' < "$proc/cmdline" 2>/dev/null || true)"
					case "$LEGACY_CMD" in *"/usr/libexec/myupdate/task.sh"*) LEGACY_PID="$LEGACY_CANDIDATE"; break;; esac
				done
				if [ -n "$LEGACY_PID" ]; then
					touch "$R/cancel"
					kill -TERM "$LEGACY_PID" 2>/dev/null || true
					i=0
					while kill -0 "$LEGACY_PID" 2>/dev/null && [ "$i" -lt 5 ]; do sleep 1; i=$((i + 1)); done
					kill -0 "$LEGACY_PID" 2>/dev/null && return 0
				fi
				;;
			*) return 0;;
		esac
	fi
	# A live scheduler owner means another instance still owns this task.
	case "$OWNER" in
		''|*[!0-9]*) ;;
		*)
			if kill -0 "$OWNER" 2>/dev/null; then
				OWNER_CMD="$(tr '\000' ' ' < "/proc/$OWNER/cmdline" 2>/dev/null || true)"
				case "$OWNER_CMD" in *scheduler.sh*|*task.sh*) return 0;; esac
			fi
			;;
	esac
	# An upgrade process is never cancelled. Its PID remains the task PID
	# after task.sh execs sysupgrade.
	if [ "$ACTION" = upgrade ] && { [ "$STATE" = upgrading ] || task_is_sysupgrade "$PID"; }; then
		return 0
	fi
	# The old scheduler disappeared. Ask any orphaned check/download process
	# to stop, then force cleanup only after its PID has exited.
	if task_is_task_shell "$PID"; then
		touch "$R/cancel"
		i=0
		while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 8 ]; do
			sleep 1
			i=$((i + 1))
		done
		if kill -0 "$PID" 2>/dev/null; then
			kill -TERM "$PID" 2>/dev/null || true
			sleep 2
		fi
		kill -0 "$PID" 2>/dev/null && return 0
	fi
# Capture the task identity before removing lock metadata; otherwise an
	# interrupted task loses the ID needed to publish its terminal error.
	STALE_ID="$(cat "$R/task-id" 2>/dev/null || jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	STALE_UPLOAD_ID="$(cat "$R/task-upload-id" 2>/dev/null || true)"
	if [ "$ACTION" = upload ] && printf '%s' "$STALE_UPLOAD_ID" | grep -Eq '^u[0-9a-z]+-[0-9a-z]+
		finish_task_if_incomplete "$ACTION" "$STALE_ID"
	fi
	rm -rf "$R/task.lock" "$R/dispatch"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/task-upload-id" "$R/cancel" "$R/progress.json" "$R/progress.tmp"
	logger -t myupdate "清理已退出任务留下的锁和状态"
}

process_manual_request() {
	recover_stale_task
	REQUEST_DIR="$R/request"
	[ -d "$REQUEST_DIR" ] || return 0
	# Clear a previous cancellation before acquiring a new task. Do not clear
	# it after publishing task.lock: a user stop request may arrive in that gap.
	rm -f "$R/cancel"
	# Acquire the execution lock before claiming the request. This closes
	# the gap in which rpcd could otherwise queue a second action while the
	# first request had been claimed but task.sh had not yet started.
	mkdir "$R/task.lock" 2>/dev/null || return 0
	IFS=' ' read -r SCHEDULER_PID _ < /proc/self/stat
	printf '%s\n' "$SCHEDULER_PID" > "$R/task-owner"
	chmod 600 "$R/task-owner"
	CLAIM_DIR="$R/dispatch"
	[ ! -e "$CLAIM_DIR" ] || rm -rf "$CLAIM_DIR"
	if ! mv "$REQUEST_DIR" "$CLAIM_DIR" 2>/dev/null; then
		rm -f "$R/task-owner"
		rmdir "$R/task.lock" 2>/dev/null || true
		return 0
	fi
	[ -f "$CLAIM_DIR/action" ] || {
		rm -rf "$CLAIM_DIR"
		rm -f "$R/task-owner"
		rmdir "$R/task.lock" 2>/dev/null || true
		logger -t myupdate "丢弃不完整的任务请求"
		return 0
	}

	REQUEST_ACTION="$(cat "$CLAIM_DIR/action" 2>/dev/null || true)"
	REQUEST_ID="$(cat "$CLAIM_DIR/id" 2>/dev/null || true)"
	REQUEST_UPLOAD_ID="$(cat "$CLAIM_DIR/upload-id" 2>/dev/null || true)"
	case "$REQUEST_ACTION" in
		check|download|upload|upgrade) ;;
		*)
			rm -rf "$CLAIM_DIR"
			rm -f "$R/task-owner"
			rmdir "$R/task.lock" 2>/dev/null || true
			logger -t myupdate "丢弃无效的任务请求"
			return 0
			;;
	esac
	if [ "$REQUEST_ACTION" = upload ] && ! printf '%s' "$REQUEST_UPLOAD_ID" | grep -Eq '^u[0-9a-z]+-[0-9a-z]+ The scheduler
	# owns the execution lock and task.sh reuses it for this dispatch.
	printf '%s\n' "$REQUEST_ACTION" > "$R/task-action"
	printf '%s\n' "$REQUEST_ID" > "$R/task-id"
	if [ "$REQUEST_ACTION" = upload ]; then
		printf '%s\n' "$REQUEST_UPLOAD_ID" > "$R/task-upload-id"
	else
		rm -f "$R/task-upload-id"
	fi
	chmod 600 "$R/task-action" "$R/task-id"
	[ ! -e "$R/task-upload-id" ] || chmod 600 "$R/task-upload-id"
	rm -rf "$CLAIM_DIR"
	logger -t myupdate "开始执行 LuCI 请求的任务：$REQUEST_ACTION"
	TASK_RC=0
	MYUPDATE_TASK_ID="$REQUEST_ID" MYUPDATE_UPLOAD_ID="$REQUEST_UPLOAD_ID" MYUPDATE_LOCK_HELD=1 "$TASK_SCRIPT" "$REQUEST_ACTION" || TASK_RC="$?"
	FINAL_ID="$REQUEST_ID"
	[ -n "$FINAL_ID" ] || FINAL_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$REQUEST_ACTION" "$FINAL_ID"
	[ "$TASK_RC" -eq 0 ] || logger -t myupdate "LuCI 请求的任务执行失败：$REQUEST_ACTION（退出码 $TASK_RC）"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/task-upload-id"
	rmdir "$R/task.lock" 2>/dev/null || true
}

wait_interval() {
	WAIT_SECONDS="$1"
	ELAPSED=0
	while [ "$ELAPSED" -lt "$WAIT_SECONDS" ]; do
		sleep 2
		ELAPSED=$((ELAPSED + 2))
		process_manual_request
	done
}

run_task() {
	RUN_ACTION="$1"
	"$TASK_SCRIPT" "$RUN_ACTION" &
	RUN_PID="$!"
	RUN_RC=0
	wait "$RUN_PID" || RUN_RC="$?"
	# task.sh normally removes its own lock and PID files in its EXIT trap.
	# Finalize from the persisted status regardless of whether those files
	# still exist; otherwise an unexpected exit can leave a permanent busy state.
	RUN_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$RUN_ACTION" "$RUN_ID"
	# Do not remove a lock that another manual request may have acquired after
	# task.sh released its own lock.
	if [ -d "$R/task.lock" ]; then
		RUN_OWNER="$(cat "$R/task-owner" 2>/dev/null || true)"
		if [ "$RUN_OWNER" = "$RUN_PID" ]; then
			rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/cancel"
			rmdir "$R/task.lock" 2>/dev/null || true
		fi
	fi
	return "$RUN_RC"
}

run_notify_check() {
	run_task check >/dev/null 2>&1 || logger -t myupdate "定时更新检查失败"
}

run_auto_upgrade() {
	TODAY="$(date +%F)"
	NOW="$(date +%H%M)"
	AUTO_TIME="$(uci -q get myupdate.main.auto_upgrade_time || echo 03:30)"
	case "$AUTO_TIME" in
		[01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
		*) AUTO_TIME=03:30 ;;
	esac
	AT="$(printf '%s' "$AUTO_TIME" | tr -d ':')"
	[ "$(cat "$LAST_RUN" 2>/dev/null || true)" != "$TODAY" ] || return 0
	awk -v now="$NOW" -v at="$AT" 'BEGIN { exit !(now + 0 >= at + 0) }' || return 0

	# Persist the daily guard before starting work. A reboot or scheduler restart
	# must not cause a second unattended flash on the same calendar day.
	printf '%s\n' "$TODAY" > "$LAST_RUN.tmp"
	chmod 600 "$LAST_RUN.tmp"
	mv "$LAST_RUN.tmp" "$LAST_RUN"

	logger -t myupdate "开始每日自动升级流程（计划时间 $AUTO_TIME）"
	if ! run_task check; then
		logger -t myupdate "自动升级：更新检查失败，今日不再重试"
		return 0
	fi

	AVAILABLE="$(jsonfilter -i "$R/status.json" -e '@.update_available' 2>/dev/null || echo false)"
	[ "$AVAILABLE" = true ] || {
		logger -t myupdate "自动升级：没有发现可用的新版本"
		return 0
	}

	if ! run_task download; then
		logger -t myupdate "自动升级：下载或固件验证失败，已取消刷写"
		return 0
	fi

	if ! run_task upgrade; then
		logger -t myupdate "自动升级：sysupgrade 预检查或刷写启动失败"
		return 0
	fi
	logger -t myupdate "自动升级任务已交给 sysupgrade"
}

while :; do
	process_manual_request
	MODE="$(uci -q get myupdate.main.upgrade_mode || echo manual)"
	# The recurring check cadence is fixed at one day; only the daily run time is configurable.
	INTERVAL=86400

	case "$MODE" in
		notify)
			run_notify_check
			wait_interval "$INTERVAL"
			;;
		auto)
			run_auto_upgrade
			wait_interval 1
			;;
		*)
			wait_interval 1
			;;
	esac
done
; then
		rm -rf "$CLAIM_DIR"
		rm -f "$R/task-owner"
		rmdir "$R/task.lock" 2>/dev/null || true
		logger -t myupdate "丢弃缺少有效文件编号的手动上传请求"
		return 0
	fi

	# The request directory is atomically published by rpcd. The scheduler
	# owns the execution lock and task.sh reuses it for this dispatch.
	printf '%s\n' "$REQUEST_ACTION" > "$R/task-action"
	printf '%s\n' "$REQUEST_ID" > "$R/task-id"
	chmod 600 "$R/task-action" "$R/task-id"
	rm -rf "$CLAIM_DIR"
	logger -t myupdate "开始执行 LuCI 请求的任务：$REQUEST_ACTION"
	TASK_RC=0
	MYUPDATE_TASK_ID="$REQUEST_ID" MYUPDATE_LOCK_HELD=1 "$TASK_SCRIPT" "$REQUEST_ACTION" || TASK_RC="$?"
	FINAL_ID="$REQUEST_ID"
	[ -n "$FINAL_ID" ] || FINAL_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$REQUEST_ACTION" "$FINAL_ID"
	[ "$TASK_RC" -eq 0 ] || logger -t myupdate "LuCI 请求的任务执行失败：$REQUEST_ACTION（退出码 $TASK_RC）"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id"
	rmdir "$R/task.lock" 2>/dev/null || true
}

wait_interval() {
	WAIT_SECONDS="$1"
	ELAPSED=0
	while [ "$ELAPSED" -lt "$WAIT_SECONDS" ]; do
		sleep 2
		ELAPSED=$((ELAPSED + 2))
		process_manual_request
	done
}

run_task() {
	RUN_ACTION="$1"
	"$TASK_SCRIPT" "$RUN_ACTION" &
	RUN_PID="$!"
	RUN_RC=0
	wait "$RUN_PID" || RUN_RC="$?"
	# task.sh normally removes its own lock and PID files in its EXIT trap.
	# Finalize from the persisted status regardless of whether those files
	# still exist; otherwise an unexpected exit can leave a permanent busy state.
	RUN_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$RUN_ACTION" "$RUN_ID"
	# Do not remove a lock that another manual request may have acquired after
	# task.sh released its own lock.
	if [ -d "$R/task.lock" ]; then
		RUN_OWNER="$(cat "$R/task-owner" 2>/dev/null || true)"
		if [ "$RUN_OWNER" = "$RUN_PID" ]; then
			rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/cancel"
			rmdir "$R/task.lock" 2>/dev/null || true
		fi
	fi
	return "$RUN_RC"
}

run_notify_check() {
	run_task check >/dev/null 2>&1 || logger -t myupdate "定时更新检查失败"
}

run_auto_upgrade() {
	TODAY="$(date +%F)"
	NOW="$(date +%H%M)"
	AUTO_TIME="$(uci -q get myupdate.main.auto_upgrade_time || echo 03:30)"
	case "$AUTO_TIME" in
		[01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
		*) AUTO_TIME=03:30 ;;
	esac
	AT="$(printf '%s' "$AUTO_TIME" | tr -d ':')"
	[ "$(cat "$LAST_RUN" 2>/dev/null || true)" != "$TODAY" ] || return 0
	awk -v now="$NOW" -v at="$AT" 'BEGIN { exit !(now + 0 >= at + 0) }' || return 0

	# Persist the daily guard before starting work. A reboot or scheduler restart
	# must not cause a second unattended flash on the same calendar day.
	printf '%s\n' "$TODAY" > "$LAST_RUN.tmp"
	chmod 600 "$LAST_RUN.tmp"
	mv "$LAST_RUN.tmp" "$LAST_RUN"

	logger -t myupdate "开始每日自动升级流程（计划时间 $AUTO_TIME）"
	if ! run_task check; then
		logger -t myupdate "自动升级：更新检查失败，今日不再重试"
		return 0
	fi

	AVAILABLE="$(jsonfilter -i "$R/status.json" -e '@.update_available' 2>/dev/null || echo false)"
	[ "$AVAILABLE" = true ] || {
		logger -t myupdate "自动升级：没有发现可用的新版本"
		return 0
	}

	if ! run_task download; then
		logger -t myupdate "自动升级：下载或固件验证失败，已取消刷写"
		return 0
	fi

	if ! run_task upgrade; then
		logger -t myupdate "自动升级：sysupgrade 预检查或刷写启动失败"
		return 0
	fi
	logger -t myupdate "自动升级任务已交给 sysupgrade"
}

while :; do
	process_manual_request
	MODE="$(uci -q get myupdate.main.upgrade_mode || echo manual)"
	# The recurring check cadence is fixed at one day; only the daily run time is configurable.
	INTERVAL=86400

	case "$MODE" in
		notify)
			run_notify_check
			wait_interval "$INTERVAL"
			;;
		auto)
			run_auto_upgrade
			wait_interval 1
			;;
		*)
			wait_interval 1
			;;
	esac
done
; then
		rm -f "$R/manual-upload-$STALE_UPLOAD_ID.bin"
	fi
	if [ -n "$ACTION" ]; then
		finish_task_if_incomplete "$ACTION" "$STALE_ID"
	fi
	rm -rf "$R/task.lock" "$R/dispatch"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/cancel" "$R/progress.json" "$R/progress.tmp"
	logger -t myupdate "清理已退出任务留下的锁和状态"
}

process_manual_request() {
	recover_stale_task
	REQUEST_DIR="$R/request"
	[ -d "$REQUEST_DIR" ] || return 0
	# Clear a previous cancellation before acquiring a new task. Do not clear
	# it after publishing task.lock: a user stop request may arrive in that gap.
	rm -f "$R/cancel"
	# Acquire the execution lock before claiming the request. This closes
	# the gap in which rpcd could otherwise queue a second action while the
	# first request had been claimed but task.sh had not yet started.
	mkdir "$R/task.lock" 2>/dev/null || return 0
	IFS=' ' read -r SCHEDULER_PID _ < /proc/self/stat
	printf '%s\n' "$SCHEDULER_PID" > "$R/task-owner"
	chmod 600 "$R/task-owner"
	CLAIM_DIR="$R/dispatch"
	[ ! -e "$CLAIM_DIR" ] || rm -rf "$CLAIM_DIR"
	if ! mv "$REQUEST_DIR" "$CLAIM_DIR" 2>/dev/null; then
		rm -f "$R/task-owner"
		rmdir "$R/task.lock" 2>/dev/null || true
		return 0
	fi
	[ -f "$CLAIM_DIR/action" ] || {
		rm -rf "$CLAIM_DIR"
		rm -f "$R/task-owner"
		rmdir "$R/task.lock" 2>/dev/null || true
		logger -t myupdate "丢弃不完整的任务请求"
		return 0
	}

	REQUEST_ACTION="$(cat "$CLAIM_DIR/action" 2>/dev/null || true)"
	REQUEST_ID="$(cat "$CLAIM_DIR/id" 2>/dev/null || true)"
	REQUEST_UPLOAD_ID="$(cat "$CLAIM_DIR/upload-id" 2>/dev/null || true)"
	case "$REQUEST_ACTION" in
		check|download|upload|upgrade) ;;
		*)
			rm -rf "$CLAIM_DIR"
			rm -f "$R/task-owner"
			rmdir "$R/task.lock" 2>/dev/null || true
			logger -t myupdate "丢弃无效的任务请求"
			return 0
			;;
	esac
	if [ "$REQUEST_ACTION" = upload ] && ! printf '%s' "$REQUEST_UPLOAD_ID" | grep -Eq '^u[0-9a-z]+-[0-9a-z]+ The scheduler
	# owns the execution lock and task.sh reuses it for this dispatch.
	printf '%s\n' "$REQUEST_ACTION" > "$R/task-action"
	printf '%s\n' "$REQUEST_ID" > "$R/task-id"
	chmod 600 "$R/task-action" "$R/task-id"
	rm -rf "$CLAIM_DIR"
	logger -t myupdate "开始执行 LuCI 请求的任务：$REQUEST_ACTION"
	TASK_RC=0
	MYUPDATE_TASK_ID="$REQUEST_ID" MYUPDATE_UPLOAD_ID="$REQUEST_UPLOAD_ID" MYUPDATE_LOCK_HELD=1 "$TASK_SCRIPT" "$REQUEST_ACTION" || TASK_RC="$?"
	FINAL_ID="$REQUEST_ID"
	[ -n "$FINAL_ID" ] || FINAL_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$REQUEST_ACTION" "$FINAL_ID"
	[ "$TASK_RC" -eq 0 ] || logger -t myupdate "LuCI 请求的任务执行失败：$REQUEST_ACTION（退出码 $TASK_RC）"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id"
	rmdir "$R/task.lock" 2>/dev/null || true
}

wait_interval() {
	WAIT_SECONDS="$1"
	ELAPSED=0
	while [ "$ELAPSED" -lt "$WAIT_SECONDS" ]; do
		sleep 2
		ELAPSED=$((ELAPSED + 2))
		process_manual_request
	done
}

run_task() {
	RUN_ACTION="$1"
	"$TASK_SCRIPT" "$RUN_ACTION" &
	RUN_PID="$!"
	RUN_RC=0
	wait "$RUN_PID" || RUN_RC="$?"
	# task.sh normally removes its own lock and PID files in its EXIT trap.
	# Finalize from the persisted status regardless of whether those files
	# still exist; otherwise an unexpected exit can leave a permanent busy state.
	RUN_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$RUN_ACTION" "$RUN_ID"
	# Do not remove a lock that another manual request may have acquired after
	# task.sh released its own lock.
	if [ -d "$R/task.lock" ]; then
		RUN_OWNER="$(cat "$R/task-owner" 2>/dev/null || true)"
		if [ "$RUN_OWNER" = "$RUN_PID" ]; then
			rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/cancel"
			rmdir "$R/task.lock" 2>/dev/null || true
		fi
	fi
	return "$RUN_RC"
}

run_notify_check() {
	run_task check >/dev/null 2>&1 || logger -t myupdate "定时更新检查失败"
}

run_auto_upgrade() {
	TODAY="$(date +%F)"
	NOW="$(date +%H%M)"
	AUTO_TIME="$(uci -q get myupdate.main.auto_upgrade_time || echo 03:30)"
	case "$AUTO_TIME" in
		[01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
		*) AUTO_TIME=03:30 ;;
	esac
	AT="$(printf '%s' "$AUTO_TIME" | tr -d ':')"
	[ "$(cat "$LAST_RUN" 2>/dev/null || true)" != "$TODAY" ] || return 0
	awk -v now="$NOW" -v at="$AT" 'BEGIN { exit !(now + 0 >= at + 0) }' || return 0

	# Persist the daily guard before starting work. A reboot or scheduler restart
	# must not cause a second unattended flash on the same calendar day.
	printf '%s\n' "$TODAY" > "$LAST_RUN.tmp"
	chmod 600 "$LAST_RUN.tmp"
	mv "$LAST_RUN.tmp" "$LAST_RUN"

	logger -t myupdate "开始每日自动升级流程（计划时间 $AUTO_TIME）"
	if ! run_task check; then
		logger -t myupdate "自动升级：更新检查失败，今日不再重试"
		return 0
	fi

	AVAILABLE="$(jsonfilter -i "$R/status.json" -e '@.update_available' 2>/dev/null || echo false)"
	[ "$AVAILABLE" = true ] || {
		logger -t myupdate "自动升级：没有发现可用的新版本"
		return 0
	}

	if ! run_task download; then
		logger -t myupdate "自动升级：下载或固件验证失败，已取消刷写"
		return 0
	fi

	if ! run_task upgrade; then
		logger -t myupdate "自动升级：sysupgrade 预检查或刷写启动失败"
		return 0
	fi
	logger -t myupdate "自动升级任务已交给 sysupgrade"
}

while :; do
	process_manual_request
	MODE="$(uci -q get myupdate.main.upgrade_mode || echo manual)"
	# The recurring check cadence is fixed at one day; only the daily run time is configurable.
	INTERVAL=86400

	case "$MODE" in
		notify)
			run_notify_check
			wait_interval "$INTERVAL"
			;;
		auto)
			run_auto_upgrade
			wait_interval 1
			;;
		*)
			wait_interval 1
			;;
	esac
done
; then
		rm -rf "$CLAIM_DIR"
		rm -f "$R/task-owner"
		rmdir "$R/task.lock" 2>/dev/null || true
		logger -t myupdate "丢弃缺少有效文件编号的手动上传请求"
		return 0
	fi

	# The request directory is atomically published by rpcd. The scheduler
	# owns the execution lock and task.sh reuses it for this dispatch.
	printf '%s\n' "$REQUEST_ACTION" > "$R/task-action"
	printf '%s\n' "$REQUEST_ID" > "$R/task-id"
	chmod 600 "$R/task-action" "$R/task-id"
	rm -rf "$CLAIM_DIR"
	logger -t myupdate "开始执行 LuCI 请求的任务：$REQUEST_ACTION"
	TASK_RC=0
	MYUPDATE_TASK_ID="$REQUEST_ID" MYUPDATE_LOCK_HELD=1 "$TASK_SCRIPT" "$REQUEST_ACTION" || TASK_RC="$?"
	FINAL_ID="$REQUEST_ID"
	[ -n "$FINAL_ID" ] || FINAL_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$REQUEST_ACTION" "$FINAL_ID"
	[ "$TASK_RC" -eq 0 ] || logger -t myupdate "LuCI 请求的任务执行失败：$REQUEST_ACTION（退出码 $TASK_RC）"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id"
	rmdir "$R/task.lock" 2>/dev/null || true
}

wait_interval() {
	WAIT_SECONDS="$1"
	ELAPSED=0
	while [ "$ELAPSED" -lt "$WAIT_SECONDS" ]; do
		sleep 2
		ELAPSED=$((ELAPSED + 2))
		process_manual_request
	done
}

run_task() {
	RUN_ACTION="$1"
	"$TASK_SCRIPT" "$RUN_ACTION" &
	RUN_PID="$!"
	RUN_RC=0
	wait "$RUN_PID" || RUN_RC="$?"
	# task.sh normally removes its own lock and PID files in its EXIT trap.
	# Finalize from the persisted status regardless of whether those files
	# still exist; otherwise an unexpected exit can leave a permanent busy state.
	RUN_ID="$(jsonfilter -i "$R/status.json" -e '@.task_id' 2>/dev/null || true)"
	finish_task_if_incomplete "$RUN_ACTION" "$RUN_ID"
	# Do not remove a lock that another manual request may have acquired after
	# task.sh released its own lock.
	if [ -d "$R/task.lock" ]; then
		RUN_OWNER="$(cat "$R/task-owner" 2>/dev/null || true)"
		if [ "$RUN_OWNER" = "$RUN_PID" ]; then
			rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/task-id" "$R/cancel"
			rmdir "$R/task.lock" 2>/dev/null || true
		fi
	fi
	return "$RUN_RC"
}

run_notify_check() {
	run_task check >/dev/null 2>&1 || logger -t myupdate "定时更新检查失败"
}

run_auto_upgrade() {
	TODAY="$(date +%F)"
	NOW="$(date +%H%M)"
	AUTO_TIME="$(uci -q get myupdate.main.auto_upgrade_time || echo 03:30)"
	case "$AUTO_TIME" in
		[01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
		*) AUTO_TIME=03:30 ;;
	esac
	AT="$(printf '%s' "$AUTO_TIME" | tr -d ':')"
	[ "$(cat "$LAST_RUN" 2>/dev/null || true)" != "$TODAY" ] || return 0
	awk -v now="$NOW" -v at="$AT" 'BEGIN { exit !(now + 0 >= at + 0) }' || return 0

	# Persist the daily guard before starting work. A reboot or scheduler restart
	# must not cause a second unattended flash on the same calendar day.
	printf '%s\n' "$TODAY" > "$LAST_RUN.tmp"
	chmod 600 "$LAST_RUN.tmp"
	mv "$LAST_RUN.tmp" "$LAST_RUN"

	logger -t myupdate "开始每日自动升级流程（计划时间 $AUTO_TIME）"
	if ! run_task check; then
		logger -t myupdate "自动升级：更新检查失败，今日不再重试"
		return 0
	fi

	AVAILABLE="$(jsonfilter -i "$R/status.json" -e '@.update_available' 2>/dev/null || echo false)"
	[ "$AVAILABLE" = true ] || {
		logger -t myupdate "自动升级：没有发现可用的新版本"
		return 0
	}

	if ! run_task download; then
		logger -t myupdate "自动升级：下载或固件验证失败，已取消刷写"
		return 0
	fi

	if ! run_task upgrade; then
		logger -t myupdate "自动升级：sysupgrade 预检查或刷写启动失败"
		return 0
	fi
	logger -t myupdate "自动升级任务已交给 sysupgrade"
}

while :; do
	process_manual_request
	MODE="$(uci -q get myupdate.main.upgrade_mode || echo manual)"
	# The recurring check cadence is fixed at one day; only the daily run time is configurable.
	INTERVAL=86400

	case "$MODE" in
		notify)
			run_notify_check
			wait_interval "$INTERVAL"
			;;
		auto)
			run_auto_upgrade
			wait_interval 1
			;;
		*)
			wait_interval 1
			;;
	esac
done
