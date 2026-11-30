#!/bin/sh
set -eu
umask 077
fail() { logger -t myupdate "$1"; exit 1; }
[ "$#" -ge 5 ] && [ "$#" -le 6 ] || exit 2
OWNER="$1"; REPO="$2"; VISIBILITY="$3"; ASSET_ID="$4"; OUTPUT="$5"; EXPECTED_SIZE="${6:-0}"
case "$EXPECTED_SIZE" in ''|*[!0-9]*) exit 2;; esac
case "$VISIBILITY" in public|private) ;; *) exit 2;; esac
case "$OWNER" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$REPO" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$ASSET_ID" in ''|*[!0-9]*) exit 2;; esac
case "$OUTPUT" in /tmp/myupdate/*) ;; *) exit 2;; esac
mkdir -p /tmp/myupdate; chmod 700 /tmp/myupdate
T="$(mktemp -d /tmp/myupdate/asset.XXXXXX)"
PIDS=""
cleanup() { rm -rf "$T"; }
stop_workers() {
	for pid in $PIDS; do kill "$pid" 2>/dev/null || true; done
	for pid in $PIDS; do wait "$pid" 2>/dev/null || true; done
	PIDS=""
}
cancelled() {
	if [ -e /tmp/myupdate/cancel ]; then
		stop_workers
		fail '下载任务已被新的操作取消'
	fi
}
trap cleanup EXIT
trap 'stop_workers; exit 143' HUP INT TERM
CFG="$T/curl.conf"
printf 'header = "Accept: application/octet-stream"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' > "$CFG"
if [ "$VISIBILITY" = private ]; then
	[ -s /etc/myupdate/token ] || fail '私有仓库未配置 Token'
	TOKEN="$(cat /etc/myupdate/token)"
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
	if [ "$EXPECTED_SIZE" -gt 0 ]; then
		[ -x /usr/bin/aria2c ] || command -v aria2c >/dev/null 2>&1 || fail '缺少 aria2c 下载器，请安装 aria2 软件包'
		DOWNLOAD_PHASE=downloading
		PROGRESS_MAX=0
		publish_progress() {
			DOWNLOADED="$1"
			# Keep the displayed byte count monotonic if aria2 retries a segment.
			if [ "$DOWNLOADED" -lt "$PROGRESS_MAX" ]; then
				DOWNLOADED="$PROGRESS_MAX"
			else
				PROGRESS_MAX="$DOWNLOADED"
			fi
			PERCENT=$((DOWNLOADED * 100 / EXPECTED_SIZE))
			[ "$PERCENT" -le 99 ] || PERCENT=99
			PROGRESS_TMP="/tmp/myupdate/progress.tmp"
			printf '{"percent":%s,"downloaded_bytes":%s,"total_bytes":%s,"phase":"%s"}\n' "$PERCENT" "$DOWNLOADED" "$EXPECTED_SIZE" "$DOWNLOAD_PHASE" > "$PROGRESS_TMP"
			chmod 600 "$PROGRESS_TMP"; mv "$PROGRESS_TMP" /tmp/myupdate/progress.json
		}
		publish_progress 0
		# aria2 manages the HTTP range requests, retries and assembly itself.
		# split=8 and max-connection-per-server=8 cap this asset at 8 concurrent
		# connections. If the server does not support ranges, aria2 uses one.
		aria2c \
			--dir="$T" --out=file \
			--split=8 --max-connection-per-server=8 --min-split-size=1M \
			--max-tries=5 --retry-wait=2 --connect-timeout=10 --timeout=30 \
			--max-redirect=5 --check-certificate=true \
			--file-allocation=none --allow-overwrite=true --auto-file-renaming=false \
			--show-console-readout=false --summary-interval=0 --quiet=true \
			--log="$T/aria2.log" --log-level=warn "$LOC" &
		PIDS="$!"
		while kill -0 "$PIDS" 2>/dev/null; do
			cancelled
			DOWNLOADED="$(wc -c < "$T/file" 2>/dev/null | tr -d ' ' || echo 0)"
			case "$DOWNLOADED" in ''|*[!0-9]*) DOWNLOADED=0;; esac
			[ "$DOWNLOADED" -le "$EXPECTED_SIZE" ] || DOWNLOADED="$EXPECTED_SIZE"
			publish_progress "$DOWNLOADED"
			sleep 1
		done
		if wait "$PIDS"; then DOWNLOAD_OK=1; else DOWNLOAD_OK=0; fi
		PIDS=""
		[ "$DOWNLOAD_OK" -eq 1 ] || {
			ERROR="$(tail -n 5 "$T/aria2.log" 2>/dev/null | tr '\n' ' ' || true)"
			logger -t myupdate "aria2 download failed: $ERROR"
			fail '固件下载失败（aria2c 多连接下载未完成）'
		}
		ACTUAL_SIZE="$(wc -c < "$T/file" | tr -d ' ')"
		[ "$ACTUAL_SIZE" = "$EXPECTED_SIZE" ] || fail "固件下载大小不匹配（期望 $EXPECTED_SIZE 字节，实际 $ACTUAL_SIZE 字节）"
		publish_progress "$EXPECTED_SIZE"
		printf '{"percent":100,"downloaded_bytes":%s,"total_bytes":%s}\n' "$EXPECTED_SIZE" "$EXPECTED_SIZE" > /tmp/myupdate/progress.json
		chmod 600 /tmp/myupdate/progress.json
	else
		cancelled
		curl --fail -sS --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 2 --retry-max-time 600 --proto '=https' --tlsv1.2 -o "$T/file" -w '%{http_code}' "$LOC" > "$T/single-code" &
		PIDS="$!"
		while kill -0 "$PIDS" 2>/dev/null; do
			cancelled
			sleep 1
		done
		wait "$PIDS" || fail '资产下载失败'
		PIDS=""
		[ "$(cat "$T/single-code")" = 200 ] || fail "资产下载 HTTP $(cat "$T/single-code")"
	fi;;
*) fail "GitHub 资产 API HTTP $CODE";;
esac
cancelled
[ -s "$T/file" ] || fail '下载文件为空'
mkdir -p "$(dirname "$OUTPUT")"; mv "$T/file" "$OUTPUT"; chmod 600 "$OUTPUT"
