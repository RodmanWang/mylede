#!/bin/sh
set -eu
umask 077
[ "$#" -eq 1 ] || exit 2
PROXY="$1"
case "$PROXY" in
	http://*|socks5://*) ;;
	*) printf '%s\n' '代理协议仅支持 http:// 或 socks5://' ; exit 2 ;;
esac
case "$PROXY" in *[!A-Za-z0-9._~:/@%\[\]-]*) printf '%s\n' '代理地址包含不支持的字符，请对用户名和密码中的特殊字符进行 URL 编码' ; exit 2 ;; esac
CODE="$(curl --proxy "$PROXY" --silent --show-error --fail --connect-timeout 8 --max-time 20 --proto '=https' --tlsv1.2 -o /dev/null -w '%{http_code}' https://api.github.com/rate_limit 2>/dev/null)" || {
	printf '%s\n' '无法通过代理连接 GitHub API；请检查代理地址、端口、用户名和密码'
	exit 1
}
[ "$CODE" = 200 ] || {
	printf 'GitHub API 返回 HTTP %s\n' "$CODE"
	exit 1
}
printf '%s\n' '代理连接成功'
