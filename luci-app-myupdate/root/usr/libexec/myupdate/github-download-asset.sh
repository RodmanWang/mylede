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
command -v curl >/dev/null 2>&1 || fail '系统未安装 curl，无法下载固件'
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
	TOKEN="$(cat "$CONFIG_DIR/token")"
	case "$TOKEN" in ''|*[!A-Za-z0-9_]* ) fail 'Token 格式无效';; esac
	printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" >> "$CFG"
	unset TOKEN
fi
chmod 600 "$CFG"
URL="https://api.github.com/repos/$OWNER/$REPO/releases/assets/$ASSET_ID"
cancelled
curl -sS --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 2 --retry-max-time 600 --proto '=https' --tlsv1.2 --config "$CFG" -D "$T/api-headers" -o "$T/body" -w '%{http_code}' "$URL" > "$T/api-code" &
PIDS="$!"
while kill -0 "$PIDS" 2>/dev/null; do cancelled; sleep 1; done
wait "$PIDS" || fail '资产 API 请求失败'
PIDS=""
CODE="$(cat "$T/api-code" 2>/dev/null || true)"
case "$CODE" in
200) mv "$T/body" "$T/file";;
301|302|303|307|308)
	LOC="$(awk 'tolower($1)=="location:" { sub(/\r$/, "", $2); v=$2 } END { print v }' "$T/api-headers")"
	case "$LOC" in https://release-assets.githubusercontent.com/*|https://objects.githubusercontent.com/*|https://github.com/*) ;; *) fail '资产重定向地址不受信任';; esac
	DOWNLOAD_PHASE=downloading
	PROGRESS_MAX=0
	publish_progress() {
		DOWNLOADED="$1"
		if [ "$DOWNLOADED" -lt "$PROGRESS_MAX" ]; then DOWNLOADED="$PROGRESS_MAX"; else PROGRESS_MAX="$DOWNLOADED"; fi
		if [ "$EXPECTED_SIZE" -gt 0 ]; then
			PERCENT=$((DOWNLOADED * 100 / EXPECTED_SIZE))
			[ "$PERCENT" -le 99 ] || PERCENT=99
			TOTAL="$EXPECTED_SIZE"
		else PERCENT=0; TOTAL=0; fi
		TASK_ID="$(cat "$R/task-id" 2>/dev/null || true)"
		printf '{"task_id":"%s","percent":%s,"downloaded_bytes":%s,"total_bytes":%s,"phase":"%s","estimated":false}\n' "$TASK_ID" "$PERCENT" "$DOWNLOADED" "$TOTAL" "$DOWNLOAD_PHASE" > "$R/progress.tmp"
		chmod 600 "$R/progress.tmp"; mv "$R/progress.tmp" "$R/progress.json"
	}
	if [ "$EXPECTED_SIZE" -gt 0 ]; then
		# Probe byte ranges first. If the origin ignores Range, fall back to one
		# ordinary system-curl transfer instead of assembling invalid segments.
		curl -sS --connect-timeout 10 --max-time 60 --retry 2 --retry-delay 1 --proto '=https' --proto-redir '=https' --tlsv1.2 --location --range 0-0 -D "$T/probe-headers" -o "$T/probe" -w '%{http_code}' "$LOC" > "$T/probe-code" || true
		PROBE_CODE="$(cat "$T/probe-code" 2>/dev/null || true)"
		PROBE_RANGE="$(awk 'tolower($1)=="content-range:" { sub(/\r$/, "", $0); v="Content-Range: " $2 " " $3 } END { print v }' "$T/probe-headers" 2>/dev/null || true)"
		if [ "$PROBE_CODE" = 206 ] && [ "$PROBE_RANGE" = "Content-Range: bytes 0-0/$EXPECTED_SIZE" ] && [ "$(wc -c < "$T/probe" | tr -d ' ')" = 1 ]; then
			WORKERS=8
			[ "$EXPECTED_SIZE" -ge "$WORKERS" ] || WORKERS="$EXPECTED_SIZE"
			i=0
			while [ "$i" -lt "$WORKERS" ]; do
				START=$((i * EXPECTED_SIZE / WORKERS))
				END=$(((i + 1) * EXPECTED_SIZE / WORKERS - 1))
				curl -sS --fail --connect-timeout 10 --max-time 900 --retry 3 --retry-delay 2 --proto '=https' --proto-redir '=https' --tlsv1.2 --location --range "$START-$END" -D "$T/headers-$i" -o "$T/part-$i" -w '%{http_code}' "$LOC" > "$T/code-$i" &
				PIDS="$PIDS $!"
				i=$((i + 1))
			done
			while :; do
				ACTIVE=0
				for pid in $PIDS; do kill -0 "$pid" 2>/dev/null && ACTIVE=1 || true; done
				DOWNLOADED=0
				i=0
				while [ "$i" -lt "$WORKERS" ]; do
					if [ -f "$T/part-$i" ]; then
						PART_SIZE="$(wc -c < "$T/part-$i" | tr -d ' ')"
					else
						PART_SIZE=0
					fi
					case "$PART_SIZE" in ''|*[!0-9]*) PART_SIZE=0;; esac
					DOWNLOADED=$((DOWNLOADED + PART_SIZE))
					i=$((i + 1))
				done
				publish_progress "$DOWNLOADED"
				[ "$ACTIVE" -eq 1 ] || break
				cancelled
				sleep 1
			done
			FAILED=0
			for pid in $PIDS; do wait "$pid" || FAILED=1; done
			PIDS=""
			[ "$FAILED" -eq 0 ] || fail '固件分段下载失败'
			: > "$T/file"
			i=0
			while [ "$i" -lt "$WORKERS" ]; do
				START=$((i * EXPECTED_SIZE / WORKERS))
				END=$(((i + 1) * EXPECTED_SIZE / WORKERS - 1))
				EXPECTED_PART=$((END - START + 1))
				STATUS="$(cat "$T/code-$i" 2>/dev/null || true)"
				RANGE="$(awk 'tolower($1)=="content-range:" { sub(/\r$/, "", $0); v="Content-Range: " $2 " " $3 } END { print v }' "$T/headers-$i" 2>/dev/null || true)"
				ACTUAL_PART="$(wc -c < "$T/part-$i" | tr -d ' ')"
				[ "$STATUS" = 206 ] && [ "$RANGE" = "Content-Range: bytes $START-$END/$EXPECTED_SIZE" ] && [ "$ACTUAL_PART" = "$EXPECTED_PART" ] || fail "固件第 $((i + 1)) 段响应范围或大小不匹配"
				cat "$T/part-$i" >> "$T/file"
				i=$((i + 1))
			done
		else
			# Range is optional on some mirrors/proxies; retain compatibility.
			curl -sS --fail --connect-timeout 10 --max-time 1800 --retry 3 --retry-delay 2 --proto '=https' --proto-redir '=https' --tlsv1.2 --location -o "$T/file" "$LOC" &
			PIDS="$!"
			while kill -0 "$PIDS" 2>/dev/null; do
				cancelled
				DOWNLOADED="$(wc -c < "$T/file" 2>/dev/null | tr -d ' ' || echo 0)"
				case "$DOWNLOADED" in ''|*[!0-9]*) DOWNLOADED=0;; esac
				publish_progress "$DOWNLOADED"
				sleep 1
			done
			wait "$PIDS" || fail '固件下载失败'
			PIDS=""
		fi
	else
		curl -sS --fail --connect-timeout 10 --max-time 600 --retry 3 --retry-delay 2 --proto '=https' --proto-redir '=https' --tlsv1.2 --location -o "$T/file" "$LOC" || fail 'Release 元数据下载失败'
	fi
	;;
*) fail "GitHub 资产 API HTTP $CODE";;
esac
cancelled
[ -s "$T/file" ] || fail '下载文件为空'
ACTUAL_SIZE="$(wc -c < "$T/file" | tr -d ' ')"
if [ "$EXPECTED_SIZE" -gt 0 ]; then
	[ "$ACTUAL_SIZE" = "$EXPECTED_SIZE" ] || fail "固件下载大小不匹配（期望 $EXPECTED_SIZE 字节，实际 $ACTUAL_SIZE 字节）"
	TASK_ID="$(cat "$R/task-id" 2>/dev/null || true)"
	printf '{"task_id":"%s","percent":100,"downloaded_bytes":%s,"total_bytes":%s,"phase":"complete","estimated":false}\n' "$TASK_ID" "$EXPECTED_SIZE" "$EXPECTED_SIZE" > "$R/progress.tmp"
	chmod 600 "$R/progress.tmp"; mv "$R/progress.tmp" "$R/progress.json"
fi
mkdir -p "$(dirname "$OUTPUT")"; mv "$T/file" "$OUTPUT"; chmod 600 "$OUTPUT"
