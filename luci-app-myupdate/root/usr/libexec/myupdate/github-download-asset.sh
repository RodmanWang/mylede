#!/bin/sh
set -eu
umask 077
fail() { logger -t myupdate "$1"; exit 1; }
[ "$#" -ge 5 ] && [ "$#" -le 6 ] || exit 2
OWNER="$1"; REPO="$2"; VISIBILITY="$3"; ASSET_ID="$4"; OUTPUT="$5"; EXPECTED_SIZE="${6:-0}"
R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
CONFIG_DIR="${MYUPDATE_CONFIG_DIR:-/etc/myupdate}"
case "$EXPECTED_SIZE" in ''|*[!0-9]*) exit 2;; esac
case "$VISIBILITY" in public|private) ;; *) exit 2;; esac
case "$OWNER" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$REPO" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$ASSET_ID" in ''|*[!0-9]*) exit 2;; esac
case "$OUTPUT" in "$R"/*) ;; *) exit 2;; esac
mkdir -p "$R"; chmod 700 "$R"
T="$(mktemp -d "$R/asset.XXXXXX")"
PIDS=""
cleanup() { rm -rf "$T"; }
stop_workers() {
	for pid in $PIDS; do kill "$pid" 2>/dev/null || true; done
	for pid in $PIDS; do wait "$pid" 2>/dev/null || true; done
	PIDS=""
}
cancelled() {
	if [ -e "$R/cancel" ]; then
		stop_workers
		fail '下载任务已被新的操作取消'
	fi
}
trap cleanup EXIT
trap 'stop_workers; exit 143' HUP INT TERM
CFG="$T/curl.conf"
printf 'header = "Accept: application/octet-stream"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' > "$CFG"
if [ "$VISIBILITY" = private ]; then
	[ -s "$CONFIG_DIR/token" ] || fail '私有仓库未配置 Token'
	TOKEN="$(cat "$CONFIG_DIR/token")
	case "$TOKEN" in ''|*[!A-Za-z0-9_]* ) fail 'Token 格式无效';; esac
	printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" >> "$CFG"
	unset TOKEN
fi
chmod 600 "$CFG"
URL="https://api.github.com/repos/$OWNER/$REPO/releases/assets/$ASSET_ID"
cancelled
curl -sS --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 2 --retry-max-time 600 --proto '=https' --tlsv1.2 --config "$CFG" -D "$T/headers" -o "$T/body" -w '%{http_code}' "$URL" > "$T/api-code" &
PIDS="$!"
while kill -0 "$PIDS" 2>/dev/null; do
	cancelled
	sleep 1
done
wait "$PIDS" || fail '资产 API 请求失败'
PIDS=""
CODE="$(cat "$T/api-code" 2>/dev/null || true)"
case "$CODE" in
200) mv "$T/body" "$T/file";;
301|302|303|307|308)
	LOC="$(awk 'tolower($1)=="location:" { sub(/\r$/, "", $2); v=$2 } END { print v }' "$T/headers")"
	case "$LOC" in https://release-assets.githubusercontent.com/*|https://objects.githubusercontent.com/*|https://github.com/*) ;; *) fail '资产重定向地址不受信任';; esac
	DOWNLOAD_PHASE=downloading
	PROGRESS_MAX=0
	publish_progress() {
		DOWNLOADED="$1"
		if [ "$DOWNLOADED" -lt "$PROGRESS_MAX" ]; then
			DOWNLOADED="$PROGRESS_MAX"
		else
			PROGRESS_MAX="$DOWNLOADED"
		fi
		if [ "$EXPECTED_SIZE" -gt 0 ]; then
			PERCENT=$((DOWNLOADED * 100 / EXPECTED_SIZE))
			[ "$PERCENT" -le 99 ] || PERCENT=99
			TOTAL="$EXPECTED_SIZE"
		else
			PERCENT=0
			TOTAL=0
		fi
		PROGRESS_TMP="$R/progress.tmp"
		TASK_ID="$(cat "$R/task-id" 2>/dev/null || true)"
		printf '{"task_id":"%s","percent":%s,"downloaded_bytes":%s,"total_bytes":%s,"phase":"%s","estimated":true}\n' "$TASK_ID" "$PERCENT" "$DOWNLOADED" "$TOTAL" "$DOWNLOAD_PHASE" > "$PROGRESS_TMP"
		chmod 600 "$PROGRESS_TMP"; mv "$PROGRESS_TMP" "$R/progress.json"
	}
	if [ "$EXPECTED_SIZE" -gt 0 ]; then publish_progress 0; fi
	# GitHub release assets support HTTP range requests. aria2 uses up to eight
	# parallel HTTPS connections, retries failed segments, and assembles one file.
	aria2c \
		--dir="$T" --out=file \
		--split=8 --max-connection-per-server=8 --min-split-size=1M \
		--max-tries=5 --retry-wait=2 --connect-timeout=10 --timeout=30 \
		--max-redirect=5 --check-certificate=true \
		--file-allocation=none --allow-overwrite=true --auto-file-renaming=false \
		--show-console-readout=true --summary-interval=1 --console-log-level=warn \
		--log="$T/aria2.log" --log-level=warn "$LOC" > "$T/aria2-console.log" 2>&1 &
	PIDS="$!"
	while kill -0 "$PIDS" 2>/dev/null; do
		cancelled
		if [ "$EXPECTED_SIZE" -gt 0 ]; then
			PERCENT="$(tail -c 4096 "$T/aria2-console.log" 2>/dev/null | tr '\\r' '\\n' | grep -Eo '[0-9]{1,3}%' | tail -n 1 | tr -d '%' || true)"
			case "$PERCENT" in ''|*[!0-9]*) PERCENT=0;; esac
			[ "$PERCENT" -le 99 ] || PERCENT=99
			DOWNLOADED=$((EXPECTED_SIZE * PERCENT / 100))
			publish_progress "$DOWNLOADED"
		fi
		sleep 1
	done
	if wait "$PIDS"; then DOWNLOAD_OK=1; else DOWNLOAD_OK=0; fi
	PIDS=""
	[ "$DOWNLOAD_OK" -eq 1 ] || {
		ERROR="$(tail -n 5 "$T/aria2.log" 2>/dev/null | tr '\n' ' ' || true)"
		logger -t myupdate "aria2 download failed: $ERROR"
		fail '固件下载失败（aria2c 八连接下载未完成）'
	}
	ACTUAL_SIZE="$(wc -c < "$T/file" | tr -d ' ')"
	if [ "$EXPECTED_SIZE" -gt 0 ]; then
		[ "$ACTUAL_SIZE" = "$EXPECTED_SIZE" ] || fail "固件下载大小不匹配（期望 $EXPECTED_SIZE 字节，实际 $ACTUAL_SIZE 字节）"
		TASK_ID="$(cat "$R/task-id" 2>/dev/null || true)"
		printf '{"task_id":"%s","percent":100,"downloaded_bytes":%s,"total_bytes":%s,"phase":"complete","estimated":false}\n' "$TASK_ID" "$EXPECTED_SIZE" "$EXPECTED_SIZE" > "$R/progress.tmp"
		chmod 600 "$R/progress.tmp"; mv "$R/progress.tmp" "$R/progress.json"
	fi;;
*) fail "GitHub 资产 API HTTP $CODE";;
esac
cancelled
[ -s "$T/file" ] || fail '下载文件为空'
mkdir -p "$(dirname "$OUTPUT")"; mv "$T/file" "$OUTPUT"; chmod 600 "$OUTPUT"
