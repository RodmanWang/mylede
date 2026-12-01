#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
SCHEDULER="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh"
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
	*upgrade_mode*) printf '%s' notify ;;
	*) exit 1 ;;
esac
EOF
cat > "$TMP/bin/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/bin/jsonfilter" <<'EOF'
#!/bin/sh
FILE=""
EXPR=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-i) FILE="$2"; shift 2 ;;
		-e) EXPR="$2"; shift 2 ;;
		*) shift ;;
	esac
done
case "$EXPR" in
	@.state) sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$FILE" ;;
	@.task_id) sed -n 's/.*"task_id":"\([^"]*\)".*/\1/p' "$FILE" ;;
esac
EOF
cat > "$TMP/failing-task.sh" <<'EOF'
#!/bin/sh
printf '{"state":"running","action":"%s","task_id":"%s","message":"simulated task stage","busy":true}\n' "$1" "${MYUPDATE_TASK_ID:-scheduled-test-001}" > "$MYUPDATE_RUNTIME_DIR/status.json"
exit 17
EOF
chmod 0755 "$TMP/bin/"* "$TMP/failing-task.sh"

export PATH="$TMP/bin:$PATH"
export MYUPDATE_RUNTIME_DIR="$TMP/runtime"
export MYUPDATE_CONFIG_DIR="$TMP/config"
export MYUPDATE_LAST_RUN_FILE="$TMP/config/last-run"
export MYUPDATE_TASK_SCRIPT="$TMP/failing-task.sh"

sh "$SCHEDULER" &
SCHED_PID="$!"

attempt=0
while [ "$attempt" -lt 12 ]; do
	STATE="$(sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$MYUPDATE_RUNTIME_DIR/status.json" 2>/dev/null || true)"
	[ "$STATE" = error ] && break
	sleep 1
	attempt=$((attempt + 1))
done

[ "$STATE" = error ] || {
	echo "unexpected scheduled task exit left a non-terminal status: $STATE" >&2
	exit 1
}
grep -q '"task_id":"scheduled-' "$MYUPDATE_RUNTIME_DIR/status.json"
grep -q '后台任务进程已退出' "$MYUPDATE_RUNTIME_DIR/status.json"

echo "MyUpdate scheduled task failure is finalized as an explicit error."
