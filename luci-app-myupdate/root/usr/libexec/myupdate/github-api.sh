#!/bin/sh
set -eu
umask 077

R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
CONFIG_DIR="${MYUPDATE_CONFIG_DIR:-/etc/myupdate}"
API_ERROR="$R/api-error"
fail() {
	logger -t myupdate "$1"
	printf '%s\\n' "$1" > "$API_ERROR"
	return 1
}
[ "$#" -eq 4 ] || exit 2
OWNER="$1"
REPO="$2"
CONFIG_VISIBILITY="$3"
CHANNEL="$4"
case "$OWNER" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$REPO" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$CONFIG_VISIBILITY" in public|private) ;; *) exit 2;; esac
case "$CHANNEL" in stable) ;; *) exit 2;; esac

mkdir -p "$R"
chmod 700 "$R"
: > "$API_ERROR"
chmod 600 "$API_ERROR"
TMP="$(mktemp -d "$R/api.XXXXXX")"
CURL_PID=""
cleanup() {
	[ -z "$CURL_PID" ] || { kill "$CURL_PID" 2>/dev/null || true; wait "$CURL_PID" 2>/dev/null || true; }
	rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 143' HUP INT TERM

API_ROOT="https://api.github.com/repos/$OWNER/$REPO"
BASE_CFG="$TMP/public.conf"
AUTH_CFG="$TMP/private.conf"
printf 'header = "Accept: application/vnd.github+json"\\nheader = "X-GitHub-Api-Version: 2022-11-28"\\n' > "$BASE_CFG"
chmod 600 "$BASE_CFG"

request_repo() {
	REQUEST_CFG="$1"
	curl --silent --show-error --connect-timeout 10 --max-time 45 --retry 1 --proto '=https' --tlsv1.2 --config "$REQUEST_CFG" -o "$TMP/repo.json" -w '%{http_code}' "$API_ROOT" > "$TMP/repo-code" &
	CURL_PID="$!"
	while kill -0 "$CURL_PID" 2>/dev/null; do
		[ ! -e "$R/cancel" ] || { kill "$CURL_PID" 2>/dev/null || true; wait "$CURL_PID" 2>/dev/null || true; CURL_PID=""; fail 'GitHub 仓库检查已取消'; return 1; }
		sleep 1
	done
	wait "$CURL_PID" || { CURL_PID=""; fail 'GitHub 仓库检查请求失败，请检查网络或 DNS'; return 1; }
	CURL_PID=""
	return 0
}

# Visibility is authoritative from GitHub, not from a possibly stale UCI
# selector. Probe anonymously first so public repositories never use tokens.
request_repo "$BASE_CFG" || exit 1
REPO_CODE="$(cat "$TMP/repo-code" 2>/dev/null || true)"
case "$REPO_CODE" in
	200)
		VISIBILITY=public
		REQUEST_CFG="$BASE_CFG"
		;;
	404)
		if [ ! -s "$CONFIG_DIR/token" ]; then
			fail '该仓库不是公开仓库，或仓库地址不存在。若仓库为私有，请切换为私有模式并配置 GitHub Token。'
			exit 1
		fi
		TOKEN="$(cat "$CONFIG_DIR/token")"
		case "$TOKEN" in ''|*[!A-Za-z0-9_]* ) fail 'GitHub Token 格式无效'; exit 1;; esac
		cp "$BASE_CFG" "$AUTH_CFG"
		printf 'header = "Authorization: Bearer %s"\\n' "$TOKEN" >> "$AUTH_CFG"
		unset TOKEN
		chmod 600 "$AUTH_CFG"
		request_repo "$AUTH_CFG" || exit 1
		AUTH_CODE="$(cat "$TMP/repo-code" 2>/dev/null || true)"
		[ "$AUTH_CODE" = 200 ] || { fail '仓库不存在，或 GitHub Token 无权访问该私有仓库'; exit 1; }
		VISIBILITY=private
		REQUEST_CFG="$AUTH_CFG"
		;;
	403)
		fail 'GitHub API 速率限制或访问被拒绝，稍后重试；不会将公开仓库误判为私有仓库'
		exit 1
		;;
	*)
		fail "GitHub 仓库检查返回 HTTP $REPO_CODE"
		exit 1
		;;
esac

printf '%s\\n' "$VISIBILITY" > "$R/repo-visibility"
chmod 600 "$R/repo-visibility"
RELEASE_URL="$API_ROOT/releases/latest"
curl --silent --show-error --connect-timeout 10 --max-time 120 --retry 2 --retry-delay 2 --retry-max-time 300 --proto '=https' --tlsv1.2 --config "$REQUEST_CFG" -o "$TMP/release.json" -w '%{http_code}' "$RELEASE_URL" > "$TMP/http-code" &
CURL_PID="$!"
while kill -0 "$CURL_PID" 2>/dev/null; do
	[ ! -e "$R/cancel" ] || { kill "$CURL_PID" 2>/dev/null || true; wait "$CURL_PID" 2>/dev/null || true; CURL_PID=""; fail 'GitHub Release 请求已取消'; exit 1; }
	sleep 1
done
wait "$CURL_PID" || { CURL_PID=""; fail 'GitHub API 请求失败，请检查网络连接或 DNS'; exit 1; }
CURL_PID=""
CODE="$(cat "$TMP/http-code" 2>/dev/null || true)"
case "$CODE" in
	200) ;;
	401) fail 'GitHub Token 无效或已过期，请检查 Token。'; exit 1;;
	403) fail 'GitHub API 拒绝访问：Token 权限不足，或已触发 API 速率限制。'; exit 1;;
	404) fail 'GitHub Release 不存在，或仓库尚未发布 latest Release。'; exit 1;;
	*) fail "GitHub API 返回 HTTP $CODE"; exit 1;;
esac
[ -s "$TMP/release.json" ] || { fail 'Release 响应为空'; exit 1; }
cp "$TMP/release.json" "$R/release.json"
: > "$R/selected-tag"
chmod 600 "$R/release.json" "$R/selected-tag"
