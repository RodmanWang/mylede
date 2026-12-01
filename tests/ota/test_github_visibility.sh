#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)"
API="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/github-api.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/bin" "$T/config" "$T/runtime"
cat > "$T/bin/curl" <<'MOCK'
#!/bin/sh
set -eu
CFG=""
OUT=""
URL=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		--config) CFG="$2"; shift 2 ;;
		-o) OUT="$2"; shift 2 ;;
		-w) shift 2 ;;
		*) URL="$1"; shift ;;
	esac
done
case "$URL" in
	*/releases/latest)
		printf '{"tag_name":"v1.0.0","assets":[]}' > "$OUT"
		CODE=200
		;;
	*/repos/OWNER/REPO)
		if grep -q 'Authorization: Bearer' "$CFG"; then
			CODE=200
		elif [ "$MOCK_VISIBILITY" = public ]; then
			CODE=200
		else
			CODE=404
		fi
		printf '{"name":"REPO"}' > "$OUT"
		;;
	*) exit 90 ;;
esac
printf 'url=%s\nconfig=%s\n' "$URL" "$(cat "$CFG")" >> "$MOCK_CURL_LOG"
printf '%s' "$CODE"
MOCK
chmod 0755 "$T/bin/curl"
printf 'github_pat_testtoken1234567890\n' > "$T/config/token"
chmod 0600 "$T/config/token"

# A public repository must never receive a token, even when a stale token
# exists and the saved selector says "private".
MOCK_VISIBILITY=public MOCK_CURL_LOG="$T/public.log" \
PATH="$T/bin:$PATH" MYUPDATE_CONFIG_DIR="$T/config" MYUPDATE_RUNTIME_DIR="$T/runtime" \
	"$API" OWNER REPO private stable
[ "$(cat "$T/runtime/repo-visibility")" = public ]
! grep -q 'Authorization: Bearer' "$T/public.log"
grep -q '/releases/latest' "$T/public.log"

# A private repository is first probed anonymously, then retried with the
# configured token; subsequent Release access uses the authenticated config.
rm -rf "$T/runtime"
mkdir -p "$T/runtime"
MOCK_VISIBILITY=private MOCK_CURL_LOG="$T/private.log" \
PATH="$T/bin:$PATH" MYUPDATE_CONFIG_DIR="$T/config" MYUPDATE_RUNTIME_DIR="$T/runtime" \
	"$API" OWNER REPO public stable
[ "$(cat "$T/runtime/repo-visibility")" = private ]
[ "$(grep -c 'Authorization: Bearer' "$T/private.log")" -eq 2 ]
