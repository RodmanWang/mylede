#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
SCHEDULER="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh"
TMP="$(mktemp -d)"
SCHED_PID=""

cleanup() {
	if [ -n "$SCHED_PID" ]; then
		kill "$SCHED_PID" 2>/dev/null || true
		wait "$SCHED_PID" 2>/dev/null || true
	fi
	rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$TMP/bin" "$TMP/runtime" "$TMP/config" "$TMP/service"
cat > "$TMP/bin/uci" <<'EOF'
#!/bin/sh
case "$*" in
	*upgrade_mode*) printf '%s' auto ;;
	*auto_upgrade_time*) printf '%s' 00:00 ;;
	*) exit 1 ;;
esac
EOF
cat > "$TMP/bin/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/bin/jsonfilter" <<'EOF'
#!/bin/sh
case "$*" in
	*@.update_available*) printf '%s' true ;;
	*) exit 1 ;;
esac
EOF
cat > "$TMP/fake-task.sh" <<'EOF'
#!/bin/sh
printf '%s|%s\n' "$1" "${MYUPDATE_AUTO_TRANSACTION:-0}" >> "$MYUPDATE_TEST_LOG"
if [ "${MYUPDATE_AUTO_TRANSACTION:-0}" = 1 ] && [ "$1" = check ]; then
	printf '%s\n' '{"state":"checked","action":"check","update_available":true,"busy":false}' > "$MYUPDATE_RUNTIME_DIR/status.json"
	touch "$MYUPDATE_TEST_STARTED"
	while [ ! -e "$MYUPDATE_TEST_RELEASE" ]; do sleep 1; done
fi
exit 0
EOF
chmod 0755 "$TMP/bin/"* "$TMP/fake-task.sh"

export PATH="$TMP/bin:$PATH"
export MYUPDATE_RUNTIME_DIR="$TMP/runtime"
export MYUPDATE_CONFIG_DIR="$TMP/config"
export MYUPDATE_SERVICE_DIR="$TMP/service"
export MYUPDATE_LAST_RUN_FILE="$TMP/config/last-run"
export MYUPDATE_TASK_SCRIPT="$TMP/fake-task.sh"
export MYUPDATE_TEST_LOG="$TMP/task.log"
export MYUPDATE_TEST_STARTED="$TMP/check-started"
export MYUPDATE_TEST_RELEASE="$TMP/release-check"

sh "$SCHEDULER" &
SCHED_PID="$!"

attempt=0
while [ "$attempt" -lt 15 ] && [ ! -e "$MYUPDATE_TEST_STARTED" ]; do
	sleep 1
	attempt=$((attempt + 1))
done
[ -e "$MYUPDATE_TEST_STARTED" ] || { echo "automatic transaction did not start its check stage" >&2; exit 1; }
[ -d "$MYUPDATE_SERVICE_DIR/auto-upgrade.lock" ] || { echo "automatic transaction lifecycle lock is missing" >&2; exit 1; }

# Publish a user action while the automatic check child owns its task stage.
mkdir "$MYUPDATE_RUNTIME_DIR/request.tmp"
printf '%s\n' check > "$MYUPDATE_RUNTIME_DIR/request.tmp/action"
mv "$MYUPDATE_RUNTIME_DIR/request.tmp" "$MYUPDATE_RUNTIME_DIR/request"
touch "$MYUPDATE_TEST_RELEASE"

attempt=0
while [ "$attempt" -lt 20 ] && [ "$(wc -l < "$MYUPDATE_TEST_LOG" | tr -d ' ')" -lt 2 ]; do
	sleep 1
	attempt=$((attempt + 1))
done
[ "$(wc -l < "$MYUPDATE_TEST_LOG" | tr -d ' ')" -eq 2 ] || {
	echo "manual request was not dispatched after automatic transaction yielded" >&2
	cat "$MYUPDATE_TEST_LOG" >&2 || true
	exit 1
}
[ "$(cat "$MYUPDATE_TEST_LOG")" = "$(printf 'check|1\ncheck|0')" ] || {
	echo "automatic transaction did not yield to the queued manual request" >&2
	cat "$MYUPDATE_TEST_LOG" >&2
	exit 1
}
[ ! -d "$MYUPDATE_SERVICE_DIR/auto-upgrade.lock" ] || { echo "automatic transaction lock was not released" >&2; exit 1; }
[ ! -e "$MYUPDATE_RUNTIME_DIR/request" ] || { echo "manual request was not consumed" >&2; exit 1; }
[ ! -d "$MYUPDATE_RUNTIME_DIR/task.lock" ] || { echo "manual task lock was not released" >&2; exit 1; }

echo "MyUpdate automatic transaction yielded safely to queued manual work."
