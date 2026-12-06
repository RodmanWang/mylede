#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
SCHEDULER="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh"
RPC="$ROOT/luci-app-myupdate/root/usr/share/rpcd/ucode/myupdate.uc"
TMP="$(mktemp -d)"
SCHED_PID=""
cleanup() {
	[ -z "$SCHED_PID" ] || { kill "$SCHED_PID" 2>/dev/null || true; wait "$SCHED_PID" 2>/dev/null || true; }
	rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM
mkdir -p "$TMP/bin" "$TMP/runtime" "$TMP/config"
cat > "$TMP/bin/uci" <<'EOF'
#!/bin/sh
case "$*" in
	*upgrade_mode*) printf '%s' manual ;;
	*) exit 1 ;;
esac
EOF
cat > "$TMP/bin/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/failing-task.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >> "$MYUPDATE_TEST_LOG"
printf '{"state":"running","action":"%s","message":"simulated task stage","busy":true}\n' "$1" > "$MYUPDATE_RUNTIME_DIR/status.json"
exit 17
EOF
chmod 0755 "$TMP/bin/"* "$TMP/failing-task.sh"
export PATH="$TMP/bin:$PATH"
export MYUPDATE_RUNTIME_DIR="$TMP/runtime"
export MYUPDATE_CONFIG_DIR="$TMP/config"
export MYUPDATE_SERVICE_DIR="$TMP/service"
export MYUPDATE_LAST_RUN_FILE="$TMP/config/last-run"
export MYUPDATE_TASK_SCRIPT="$TMP/failing-task.sh"
export MYUPDATE_TEST_LOG="$TMP/task.log"
sh "$SCHEDULER" &
SCHED_PID="$!"
mkdir "$MYUPDATE_RUNTIME_DIR/request.tmp"
printf '%s\n' check > "$MYUPDATE_RUNTIME_DIR/request.tmp/action"
mv "$MYUPDATE_RUNTIME_DIR/request.tmp" "$MYUPDATE_RUNTIME_DIR/request"
attempt=0
while [ "$attempt" -lt 12 ] && [ ! -s "$MYUPDATE_TEST_LOG" ]; do
	sleep 1
	attempt=$((attempt + 1))
done
[ -s "$MYUPDATE_TEST_LOG" ] || { echo "scheduler did not execute failing task" >&2; exit 1; }
[ "$(cat "$MYUPDATE_TEST_LOG")" = check ]
attempt=0
while [ "$attempt" -lt 12 ] && [ -d "$MYUPDATE_RUNTIME_DIR/task.lock" ]; do
	sleep 1
	attempt=$((attempt + 1))
done
[ ! -d "$MYUPDATE_RUNTIME_DIR/task.lock" ] || { echo "scheduler did not release failed task lock" >&2; exit 1; }
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-action" ]
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-owner" ]
grep -q '"state":"running"' "$MYUPDATE_RUNTIME_DIR/status.json"
grep -q "任务进程已结束" "$RPC"
echo "MyUpdate scheduled task failure cleanup and RPC status fallback passed."
