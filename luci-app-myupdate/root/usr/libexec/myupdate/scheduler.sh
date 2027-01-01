#!/bin/sh
set -eu
umask 077

R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
CONFIG_DIR="${MYUPDATE_CONFIG_DIR:-/etc/myupdate}"
SERVICE_DIR="${MYUPDATE_SERVICE_DIR:-/var/run/myupdate}"
LAST_RUN="${MYUPDATE_LAST_RUN_FILE:-$CONFIG_DIR/last-auto-upgrade-date}"
TASK_SCRIPT="${MYUPDATE_TASK_SCRIPT:-/usr/libexec/myupdate/task.sh}"
ensure_runtime() {
	# Keep the service heartbeat outside the user-clearable /tmp task directory.
	mkdir -p "$R" "$CONFIG_DIR" "$SERVICE_DIR"
	chmod 700 "$R" "$CONFIG_DIR" "$SERVICE_DIR"
	IFS=' ' read -r SCHEDULER_PID _ < /proc/self/stat
	printf '%s\n' "$SCHEDULER_PID" > "$SERVICE_DIR/scheduler.pid.tmp"
	chmod 600 "$SERVICE_DIR/scheduler.pid.tmp"
	mv -f "$SERVICE_DIR/scheduler.pid.tmp" "$SERVICE_DIR/scheduler.pid"
}
ensure_runtime
trap 'rm -f "$SERVICE_DIR/scheduler.pid" "$SERVICE_DIR/scheduler.pid.tmp"' EXIT
trap 'exit 143' HUP INT TERM

recover_stale_auto_transaction() {
	AUTO_LOCK="$SERVICE_DIR/auto-upgrade.lock"
	[ -d "$AUTO_LOCK" ] || return 0
	OWNER="$(cat "$AUTO_LOCK/owner" 2>/dev/null || true)"
	case "$OWNER" in
		''|*[!0-9]*) ;;
		*)
			if kill -0 "$OWNER" 2>/dev/null; then
				OWNER_CMD="$(tr '\000' ' ' < "/proc/$OWNER/cmdline" 2>/dev/null || true)"
				case "$OWNER_CMD" in *scheduler.sh*) return 0;; esac
			fi
			;;
	esac
	# If a child stage survived the scheduler, ask it to stop before it can
	# cross the irreversible sysupgrade commit point on its own.
	if [ -d "$R/task.lock" ]; then
		touch "$R/cancel"
	else
		rm -f "$R/cancel"
	fi
	rm -rf "$AUTO_LOCK"
	logger -t myupdate "清理已退出调度器遗留的自动升级事务锁"
}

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
					LEGACY_CMD="$(tr '\000' ' ' < "$proc/cmdline" 2>/dev/null || true)"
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
	if [ "$ACTION" = upgrade ] || [ "$ACTION" = reset ]; then
		case "$PID" in
			''|*[!0-9]*) return 0;;
			*) kill -0 "$PID" 2>/dev/null && return 0;;
		esac
	fi
	# The old scheduler disappeared. Ask any orphaned check/download process
	# to stop, then force cleanup only after its PID has exited.
	if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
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
	rm -rf "$R/task.lock" "$R/dispatch"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action" "$R/cancel" "$R/progress.json" "$R/progress.tmp"
	# Keep status.json when recovering a stale lock. It may contain a successful
	# terminal result (checked/current/downloaded) written just before the
	# scheduler or task exited. If it still says busy, myupdate.uc converts that
	# preserved last stage into an explicit error once the lock is gone.
	logger -t myupdate "清理已退出任务留下的锁和状态"
}

recover_stale_auto_transaction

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
	case "$REQUEST_ACTION" in
		check|download|upload|upgrade|reset) ;;
		*)
			rm -rf "$CLAIM_DIR"
			rm -f "$R/task-owner"
			rmdir "$R/task.lock" 2>/dev/null || true
			logger -t myupdate "丢弃无效的任务请求"
			return 0
			;;
	esac

	# Pass a selected tag only with this explicit manual download request.
	# Scheduled automatic downloads never inherit state from previous requests.
	REQUEST_TAG=''
	REQUEST_KEEP_CONFIG=1
	REQUEST_KEEP_PLUGIN=1
	if [ "$REQUEST_ACTION" = download ] && [ -s "$CLAIM_DIR/tag" ]; then
		REQUEST_TAG="$(cat "$CLAIM_DIR/tag")"
	fi
	if [ "$REQUEST_ACTION" = upgrade ]; then
		[ ! -s "$CLAIM_DIR/keep_config" ] || REQUEST_KEEP_CONFIG="$(cat "$CLAIM_DIR/keep_config")"
		[ ! -s "$CLAIM_DIR/keep_plugin" ] || REQUEST_KEEP_PLUGIN="$(cat "$CLAIM_DIR/keep_plugin")"
	fi
	case "$REQUEST_KEEP_CONFIG:$REQUEST_KEEP_PLUGIN" in 0:0|0:1|1:0|1:1) ;; *) REQUEST_KEEP_CONFIG=1; REQUEST_KEEP_PLUGIN=1;; esac
	# The request directory is atomically published by rpcd. The scheduler
	# owns the execution lock and task.sh reuses it for this dispatch.
	printf '%s\n' "$REQUEST_ACTION" > "$R/task-action"
	chmod 600 "$R/task-action"
	rm -rf "$CLAIM_DIR"
	logger -t myupdate "开始执行 LuCI 请求的任务：$REQUEST_ACTION"
	MYUPDATE_LOCK_HELD=1 "$TASK_SCRIPT" "$REQUEST_ACTION" "$REQUEST_TAG" "$REQUEST_KEEP_CONFIG" "$REQUEST_KEEP_PLUGIN" || logger -t myupdate "LuCI 请求的任务执行失败：$REQUEST_ACTION"
	rm -f "$R/task.pid" "$R/task-owner" "$R/task-action"
	rmdir "$R/task.lock" 2>/dev/null || true
}

wait_interval() {
	WAIT_SECONDS="$1"
	ELAPSED=0
	while [ "$ELAPSED" -lt "$WAIT_SECONDS" ]; do
		sleep 2
		ELAPSED=$((ELAPSED + 2))
		# Recreate volatile task state if /tmp/myupdate was cleared while
		# this supervised scheduler remained alive.
		ensure_runtime
		process_manual_request
	done
}

run_notify_check() {
	"$TASK_SCRIPT" check >/dev/null 2>&1 || logger -t myupdate "定时更新检查失败"
}

mark_auto_upgrade_cancelled() {
	MESSAGE="$1"
	printf '{"state":"cancelled","action":"auto-upgrade","message":"%s","busy":false}\n' "$MESSAGE" > "$R/status.json.tmp"
	chmod 600 "$R/status.json.tmp"
	mv -f "$R/status.json.tmp" "$R/status.json"
}

auto_upgrade_checkpoint() {
	# A manual request always takes priority over the unattended transaction.
	# Do not consume it here: the main scheduler loop will dispatch it after
	# the automatic transaction releases its lifecycle lock.
	if [ -e "$R/cancel" ]; then
		logger -t myupdate "自动升级收到停止请求，在阶段边界安全退出"
		mark_auto_upgrade_cancelled "自动升级已停止"
		return 1
	fi
	if [ -d "$R/request" ]; then
		logger -t myupdate "检测到手动任务排队，自动升级让出执行权"
		mark_auto_upgrade_cancelled "检测到手动任务排队，自动升级已让出执行权"
		return 1
	fi
	return 0
}

finish_auto_upgrade() {
	# The marker belongs to this transaction. Clear it only after the current
	# transaction has stopped; a queued manual request is deliberately retained.
	rm -f "$R/cancel"
	rm -rf "$SERVICE_DIR/auto-upgrade.lock"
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

	# Do not begin an unattended transaction when a user request is waiting.
	# Serialize transaction creation with stop_task() and manual request
	# publication. The gate is held only for this short state transition.
	if ! mkdir "$R/upgrade-commit.lock" 2>/dev/null; then
		return 0
	fi
	if ! auto_upgrade_checkpoint || ! mkdir "$SERVICE_DIR/auto-upgrade.lock" 2>/dev/null; then
		rmdir "$R/upgrade-commit.lock" 2>/dev/null || true
		return 0
	fi
	IFS=' ' read -r SCHEDULER_PID _ < /proc/self/stat
	printf '%s\n' "$SCHEDULER_PID" > "$SERVICE_DIR/auto-upgrade.lock/owner"
	chmod 600 "$SERVICE_DIR/auto-upgrade.lock/owner"
	rmdir "$R/upgrade-commit.lock" 2>/dev/null || true

	# Persist the daily guard only after this scheduler owns the transaction.
	printf '%s\n' "$TODAY" > "$LAST_RUN.tmp"
	chmod 600 "$LAST_RUN.tmp"
	mv "$LAST_RUN.tmp" "$LAST_RUN"

	# Defensive cleanup for runtime state left by older package versions.
	rm -f "$R/selected-tag"
	logger -t myupdate "开始每日自动升级事务（计划时间 $AUTO_TIME）"

	if ! auto_upgrade_checkpoint || ! MYUPDATE_AUTO_TRANSACTION=1 "$TASK_SCRIPT" check; then
		finish_auto_upgrade
		return 0
	fi
	if ! auto_upgrade_checkpoint; then
		finish_auto_upgrade
		return 0
	fi

	AVAILABLE="$(jsonfilter -i "$R/status.json" -e '@.update_available' 2>/dev/null || echo false)"
	if [ "$AVAILABLE" != true ]; then
		finish_auto_upgrade
		[ "$AVAILABLE" = false ] || logger -t myupdate "自动升级：无法读取更新检查结果"
		return 0
	fi

	if ! auto_upgrade_checkpoint || ! MYUPDATE_AUTO_TRANSACTION=1 "$TASK_SCRIPT" download ""; then
		logger -t myupdate "自动升级：下载失败或事务被取消，已跳过刷写"
		finish_auto_upgrade
		return 0
	fi
	if ! auto_upgrade_checkpoint; then
		finish_auto_upgrade
		return 0
	fi

	# task.sh performs one final request/cancel check while holding
	# upgrade-commit.lock, immediately before publishing state=upgrading.
	if ! MYUPDATE_AUTO_TRANSACTION=1 "$TASK_SCRIPT" upgrade; then
		logger -t myupdate "自动升级：刷写预检查失败或事务已让出执行权"
		finish_auto_upgrade
		return 0
	fi
	logger -t myupdate "自动升级任务已交给 sysupgrade"
	finish_auto_upgrade
}

while :; do
	ensure_runtime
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
