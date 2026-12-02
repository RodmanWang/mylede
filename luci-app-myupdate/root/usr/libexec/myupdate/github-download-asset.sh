#!/bin/sh
set -eu
umask 077
fail() { logger -t myupdate "$1"; exit 1; }
[ "$#" -ge 5 ] && [ "$#" -le 6 ] || exit 2
OWNER="$1"; REPO="$2"; VISIBILITY="$3"; ASSET_ID="$4"; OUTPUT="$5"; EXPECTED_SIZE="${6:-0}"
R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
CONFIG_DIR="${MYUPDATE_CONFIG_DIR:-${MYUPDATE_ETC_DIR:-/etc/myupdate}}"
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
	TOKEN="$(cat "$CONFIG_DIR/token")"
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
		DOWNLOAD_PHASE=downloading
		PROGRESS_MAX=0
		publish_progress() {
			DOWNLOADED="$1"
			# curl --retry truncates a failed output file before retrying it.
			# Keep the UI counter monotonic while the same chunk resumes.
			if [ "$DOWNLOADED" -lt "$PROGRESS_MAX" ]; then
				DOWNLOADED="$PROGRESS_MAX"
			else
				PROGRESS_MAX="$DOWNLOADED"
			fi
			PERCENT=$((DOWNLOADED * 100 / EXPECTED_SIZE))
			[ "$PERCENT" -le 99 ] || PERCENT=99
			PROGRESS_TMP="$R/progress.tmp"
			printf '{"percent":%s,"downloaded_bytes":%s,"total_bytes":%s,"phase":"%s"}\n' "$PERCENT" "$DOWNLOADED" "$EXPECTED_SIZE" "$DOWNLOAD_PHASE" > "$PROGRESS_TMP"
			chmod 600 "$PROGRESS_TMP"; mv "$PROGRESS_TMP" "$R/progress.json"
		}
		download_single() {
			DOWNLOAD_PHASE=downloading
			publish_progress 0
			rm -f "$T/file" "$T/single-code"
			curl --fail -sS --connect-timeout 10 --max-time 1800 --retry 2 --retry-delay 2 --retry-max-time 600 --proto '=https' --tlsv1.2 -o "$T/file" -w '%{http_code}' "$LOC" > "$T/single-code" &
			PIDS="$!"
			while kill -0 "$PIDS" 2>/dev/null; do
				cancelled
				DOWNLOADED="$(wc -c < "$T/file" 2>/dev/null | tr -d ' ' || echo 0)"
				case "$DOWNLOADED" in ''|*[!0-9]*) DOWNLOADED=0;; esac
				publish_progress "$DOWNLOADED"
				sleep 1
			done
			wait "$PIDS" || { PIDS=""; return 1; }
			PIDS=""
			[ "$(cat "$T/single-code" 2>/dev/null || true)" = 200 ]
		}
		download_parallel() {
			# Keep small assets on one connection. Probe Range support first so
			# an origin that ignores Range does not receive several full downloads.
			[ "$EXPECTED_SIZE" -ge 8388608 ] || return 1
			cancelled
			DOWNLOAD_PHASE=probing
			publish_progress 0
			curl -sS --connect-timeout 10 --max-time 1800 --retry 2 --retry-delay 2 --retry-max-time 600 --proto '=https' --tlsv1.2 --range 0-0 -D "$T/probe-headers" -o "$T/probe" -w '%{http_code}' "$LOC" > "$T/probe-code" &
			PIDS="$!"
			while kill -0 "$PIDS" 2>/dev/null; do
				cancelled
				sleep 1
			done
			if wait "$PIDS"; then PROBE_OK=1; else PROBE_OK=0; fi
			PIDS=""
			[ "$PROBE_OK" -eq 1 ] || return 1
			DOWNLOAD_PHASE=downloading
			publish_progress 0
			PROBE_CODE="$(cat "$T/probe-code" 2>/dev/null || true)"
			if [ "$PROBE_CODE" = 200 ] && [ "$(wc -c < "$T/probe" | tr -d ' ')" = "$EXPECTED_SIZE" ]; then
				mv "$T/probe" "$T/file"
				publish_progress "$EXPECTED_SIZE"
				return 0
			fi
			PROBE_RANGE="$(awk 'tolower($1)=="content-range:" { sub(/\r$/, "", $3); print tolower($2) " " $3 }' "$T/probe-headers")"
			[ "$PROBE_CODE" = 206 ] && [ "$PROBE_RANGE" = "bytes 0-0/$EXPECTED_SIZE" ] &&
				[ "$(wc -c < "$T/probe" | tr -d ' ')" = 1 ] || return 1
			rm -f "$T/probe"
			WORKERS=8
			CHUNK=$(( (EXPECTED_SIZE + WORKERS - 1) / WORKERS ))
			i=0
			while [ "$i" -lt "$WORKERS" ]; do
				START=$((i * CHUNK))
				END=$((START + CHUNK - 1))
				[ "$END" -lt "$EXPECTED_SIZE" ] || END=$((EXPECTED_SIZE - 1))
				if [ "$START" -lt "$EXPECTED_SIZE" ]; then
					CHUNK_LENGTH=$((END - START + 1))
					curl --fail -sS --connect-timeout 10 --max-time 1800 --retry 2 --retry-delay 2 --retry-max-time 600 --max-filesize "$CHUNK_LENGTH" --proto '=https' --tlsv1.2 --range "$START-$END" -D "$T/headers.$i" -o "$T/part.$i" -w '%{http_code}' "$LOC" > "$T/code.$i" &
					PIDS="$PIDS $!"
				fi
				i=$((i + 1))
			done
			while :; do
				cancelled
				DOWNLOADED=0
				i=0
				ALL_DONE=1
				while [ "$i" -lt "$WORKERS" ]; do
					START=$((i * CHUNK))
					[ "$START" -lt "$EXPECTED_SIZE" ] || break
					PART_SIZE="$(wc -c < "$T/part.$i" 2>/dev/null | tr -d ' ' || echo 0)"
					case "$PART_SIZE" in ''|*[!0-9]*) PART_SIZE=0;; esac
					DOWNLOADED=$((DOWNLOADED + PART_SIZE))
					PID="$(printf '%s' "$PIDS" | awk -v n="$i" '{ if (n < NF) print $(n+1) }')"
					if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
						ALL_DONE=0
					elif [ -n "$PID" ] && [ "$(cat "$T/code.$i" 2>/dev/null || true)" != 206 ]; then
						logger -t myupdate "Range worker $i failed (HTTP $(cat "$T/code.$i" 2>/dev/null || echo unknown)); abandoning parallel download"
						return 1
					fi
					i=$((i + 1))
				done
				publish_progress "$DOWNLOADED"
				[ "$ALL_DONE" -eq 0 ] || break
				sleep 1
			done
			RESULT=0
			for pid in $PIDS; do wait "$pid" || RESULT=1; done
			PIDS=""
			[ "$RESULT" -eq 0 ] || return 1
			i=0
			while [ "$i" -lt "$WORKERS" ]; do
				START=$((i * CHUNK))
				[ "$START" -lt "$EXPECTED_SIZE" ] || break
				END=$((START + CHUNK - 1))
				[ "$END" -lt "$EXPECTED_SIZE" ] || END=$((EXPECTED_SIZE - 1))
				[ "$(cat "$T/code.$i" 2>/dev/null || true)" = 206 ] || return 1
				RANGE="$(awk 'tolower($1)=="content-range:" { sub(/\r$/, "", $3); print tolower($2) " " $3 }' "$T/headers.$i")"
				[ "$RANGE" = "bytes $START-$END/$EXPECTED_SIZE" ] || return 1
				[ "$(wc -c < "$T/part.$i" | tr -d ' ')" = "$((END - START + 1))" ] || return 1
				i=$((i + 1))
			done
			: > "$T/file"
			i=0
			while [ "$i" -lt "$WORKERS" ]; do
				START=$((i * CHUNK))
				[ "$START" -lt "$EXPECTED_SIZE" ] || break
				cat "$T/part.$i" >> "$T/file"
				i=$((i + 1))
			done
			[ "$(wc -c < "$T/file" | tr -d ' ')" = "$EXPECTED_SIZE" ]
		}
		if ! download_parallel; then
			cancelled
			logger -t myupdate "Parallel range download failed validation; falling back to a single connection"
			stop_workers
			rm -f "$T/part."* "$T/headers."* "$T/code."* "$T/file"
			download_single || fail '资产下载失败（分块下载失败，单连接回退也未成功）'
		fi
		cancelled
		printf '{"percent":100,"downloaded_bytes":%s,"total_bytes":%s}\n' "$EXPECTED_SIZE" "$EXPECTED_SIZE" > "$R/progress.json"
		chmod 600 "$R/progress.json"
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
