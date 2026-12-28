#!/bin/sh
set -eu
umask 077
R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
API_ERROR="$R/api-error"
fail() {
	logger -t myupdate "$1"
	printf '%s\n' "$1" > "$API_ERROR"
	return 1
}
[ "$#" -ge 4 ] && [ "$#" -le 5 ] || exit 2
OWNER="$1"; REPO="$2"; VISIBILITY="$3"; CHANNEL="$4"; SELECTED_TAG="${5:-}"
case "$OWNER" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$REPO" in ''|*[!A-Za-z0-9_.-]*) exit 2;; esac
case "$VISIBILITY" in public|private) ;; *) exit 2;; esac
case "$CHANNEL" in stable) ;; *) exit 2;; esac
mkdir -p "$R"; chmod 700 "$R"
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
if [ "$SELECTED_TAG" = "__list__" ]; then
	URL="https://api.github.com/repos/$OWNER/$REPO/releases?per_page=100"
elif [ -n "$SELECTED_TAG" ]; then
	case "$SELECTED_TAG" in *[!A-Za-z0-9._+-]*) fail 'Release Tag 格式无效'; exit 1;; esac
	URL="https://api.github.com/repos/$OWNER/$REPO/releases/tags/$SELECTED_TAG"
else
	URL="https://api.github.com/repos/$OWNER/$REPO/releases/latest"
fi
CFG="$TMP/curl.conf"
printf 'header = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n' > "$CFG"
if [ "$VISIBILITY" = private ]; then
	[ -n "$(uci -q get myupdate.main.github_token 2>/dev/null || true)" ] || { fail '私有仓库未配置 GitHub Token'; exit 1; }
	TOKEN="$(uci -q get myupdate.main.github_token 2>/dev/null || true)"
	case "$TOKEN" in ''|*[!A-Za-z0-9_]* ) fail 'Token 格式无效'; exit 1;; esac
	printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" >> "$CFG"
	unset TOKEN
fi
chmod 600 "$CFG"
curl --silent --show-error --connect-timeout 10 --max-time 120 --retry 2 --retry-delay 2 --retry-max-time 300 --proto '=https' --tlsv1.2 --config "$CFG" -o "$TMP/release.json" -w '%{http_code}' "$URL" > "$TMP/http-code" &
CURL_PID="$!"
while kill -0 "$CURL_PID" 2>/dev/null; do
	[ ! -e "$R/cancel" ] || { kill "$CURL_PID" 2>/dev/null || true; wait "$CURL_PID" 2>/dev/null || true; CURL_PID=""; fail 'GitHub API 请求已取消'; exit 1; }
	sleep 1
done
wait "$CURL_PID" || { CURL_PID=""; fail 'GitHub API 请求失败，请检查网络连接或 DNS'; exit 1; }
CURL_PID=""
CODE="$(cat "$TMP/http-code" 2>/dev/null || true)"
case "$CODE" in
	200) ;;
	401) fail 'GitHub Token 无效或已过期，请检查 Token。'; exit 1;;
	403) fail 'GitHub API 拒绝访问：Token 权限不足，或已触发 API 速率限制。'; exit 1;;
	404) fail 'GitHub 仓库不存在，或当前 Token 无权访问该私有仓库。'; exit 1;;
	*) fail "GitHub API 返回 HTTP $CODE"; exit 1;;
esac
[ -s "$TMP/release.json" ] || { fail 'Release 响应为空'; exit 1; }
if [ "$SELECTED_TAG" = "__list__" ]; then
	ALL="$TMP/releases.json"
	: > "$ALL"
	printf '[' > "$ALL"
	COUNT="$(jsonfilter -i "$TMP/release.json" -e '@[*].tag_name' 2>/dev/null | wc -l | tr -d ' ')"
	if [ "$COUNT" -gt 0 ]; then
		sed -e '1s/^\[//' -e '$s/\]$//' "$TMP/release.json" >> "$ALL"
	fi
	PAGE=2
	while [ "$COUNT" -eq 100 ] && [ "$PAGE" -le 100 ]; do
		PAGE_FILE="$TMP/page-$PAGE.json"
		PAGE_URL="https://api.github.com/repos/$OWNER/$REPO/releases?per_page=100&page=$PAGE"
		curl --silent --show-error --connect-timeout 10 --max-time 120 --retry 2 --retry-delay 2 --retry-max-time 300 --proto '=https' --tlsv1.2 --config "$CFG" -o "$PAGE_FILE" -w '%{http_code}' "$PAGE_URL" > "$TMP/page-code" &
		CURL_PID="$!"
		while kill -0 "$CURL_PID" 2>/dev/null; do
			[ ! -e "$R/cancel" ] || { kill "$CURL_PID" 2>/dev/null || true; wait "$CURL_PID" 2>/dev/null || true; CURL_PID=""; fail 'GitHub API 请求已取消'; exit 1; }
			sleep 1
		done
		wait "$CURL_PID" || { CURL_PID=""; fail 'GitHub Release 分页请求失败'; exit 1; }
		CURL_PID=""
		PAGE_CODE="$(cat "$TMP/page-code" 2>/dev/null || true)"
		[ "$PAGE_CODE" = 200 ] || { fail "GitHub Release 分页请求返回 HTTP $PAGE_CODE"; exit 1; }
		COUNT="$(jsonfilter -i "$PAGE_FILE" -e '@[*].tag_name' 2>/dev/null | wc -l | tr -d ' ')"
		[ "$COUNT" -gt 0 ] || break
		printf ',' >> "$ALL"
		sed -e '1s/^\[//' -e '$s/\]$//' "$PAGE_FILE" >> "$ALL"
		[ "$COUNT" -eq 100 ] || break
		PAGE=$((PAGE + 1))
	done
	printf ']' >> "$ALL"
	jsonfilter -i "$ALL" -e '@[*].tag_name' >/dev/null 2>&1 || { fail 'GitHub Release 分页结果不是有效 JSON'; exit 1; }
	cp "$ALL" "$R/releases.json"
else
	cp "$TMP/release.json" "$R/release.json"
fi
: > "$R/selected-tag"
chmod 600 "$R/selected-tag"
[ ! -f "$R/release.json" ] || chmod 600 "$R/release.json"
[ ! -f "$R/releases.json" ] || chmod 600 "$R/releases.json"
