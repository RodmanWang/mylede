#!/bin/sh
set -eu
umask 077
[ "$#" -eq 1 ] && [ -r "$1" ] || exit 2
PROXY="$(cat "$1")"
case "$PROXY" in
	http://*|socks5://*) ;;
	*) printf '%s\n' '代理协议仅支持 http:// 或 socks5://' ; exit 2 ;;
esac
ERROR_FILE="${TMPDIR:-/tmp}/myupdate-proxy-curl-$$.err"
trap 'rm -f "$ERROR_FILE"' EXIT HUP INT TERM
CODE="$(curl --silent --show-error --fail --proxy "$PROXY" --connect-timeout 8 --max-time 20 --proto '=https' --tlsv1.2 -o /dev/null -w '%{http_code}' https://api.github.com/rate_limit 2>"$ERROR_FILE")" || {
	DETAIL="$(cat "$ERROR_FILE" 2>/dev/null || true)"
	[ -n "$DETAIL" ] || DETAIL='curl 未提供具体错误信息'
	printf 'GitHub API 代理连接失败：%s\n' "$DETAIL"
	exit 1
}
[ "$CODE" = 200 ] || {
	printf 'GitHub API 返回 HTTP %s\n' "$CODE"
	exit 1
}
printf '%s\n' '代理连接成功'
