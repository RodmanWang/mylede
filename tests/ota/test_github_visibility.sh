#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)"
API="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/github-api.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT HUP INT TERM
mkdir -p "$T/bin" "$T/runtime"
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
printf '%s\n' "$URL" >> "$MOCK_URL_LOG"
cat "$CFG" >> "$MOCK_CONFIG_LOG"
printf '\n---\n' >> "$MOCK_CONFIG_LOG"
printf '%s\n' '{"tag_name":"v1.0.0","assets":[]}' > "$OUT"
printf '200'
MOCK
chmod 0755 "$T/bin/curl"
cat > "$T/bin/uci" <<'MOCK'
#!/bin/sh
set -eu
[ "$*" = "-q get myupdate.main.github_token" ] || exit 1
printf '%s' 'github_pat_testtoken1234567890'
MOCK
chmod 0755 "$T/bin/uci"

# Public repositories must use anonymous access, even if a stale token exists.
MOCK_URL_LOG="$T/public.urls" MOCK_CONFIG_LOG="$T/public.config" \
PATH="$T/bin:$PATH" MYUPDATE_RUNTIME_DIR="$T/runtime" \
	"$API" OWNER REPO public stable
! grep -q 'Authorization: Bearer' "$T/public.config"
grep -q '/releases/latest' "$T/public.urls"
[ -s "$T/runtime/release.json" ]

# Private repositories must attach the configured token.
rm -rf "$T/runtime"
mkdir -p "$T/runtime"
MOCK_URL_LOG="$T/private.urls" MOCK_CONFIG_LOG="$T/private.config" \
PATH="$T/bin:$PATH" MYUPDATE_CONFIG_DIR="$T/config" MYUPDATE_RUNTIME_DIR="$T/runtime" \
	"$API" OWNER REPO private stable
grep -q 'Authorization: Bearer github_pat_testtoken1234567890' "$T/private.config"
grep -q '/releases/latest' "$T/private.urls"

echo "MyUpdate public/private GitHub API authentication tests passed."
