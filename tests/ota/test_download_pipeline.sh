#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
DOWNLOADER="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/github-download-asset.sh"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM
mkdir -p "$TMP/bin" "$TMP/runtime" "$TMP/config"
PAYLOAD_SIZE=8388608
dd if=/dev/zero of="$TMP/payload" bs=1048576 count=8 2>/dev/null
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
HEADER_FILE=""
BODY_FILE=""
RANGE=""
URL=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-D) HEADER_FILE="$2"; shift 2 ;;
		-o) BODY_FILE="$2"; shift 2 ;;
		--range) RANGE="$2"; shift 2 ;;
		-w) shift 2 ;;
		*) URL="$1"; shift ;;
	esac
done
printf 'range=%s\n' "$RANGE" >> "$MYUPDATE_TEST_REQUESTS"
[ -n "$BODY_FILE" ] || exit 2
if [ "$URL" = "https://api.github.com/repos/owner/repo/releases/assets/123" ]; then
	printf 'HTTP/2 302\r\nLocation: https://release-assets.githubusercontent.com/assets/test-asset\r\n\r\n' > "$HEADER_FILE"
	: > "$BODY_FILE"
	printf '302'
	exit 0
fi
case "$RANGE" in
	0-0)
		printf 'HTTP/2 206\r\nContent-Range: bytes 0-0/8388608\r\n\r\n' > "$HEADER_FILE"
		printf 'x' > "$BODY_FILE"
		printf '206'
		;;
	[0-9]*-[0-9]*)
		START="${RANGE%-*}"
		END="${RANGE#*-}"
		COUNT=$((END - START + 1))
		printf 'HTTP/2 206\r\nContent-Range: bytes %s-%s/8388608\r\n\r\n' "$START" "$END" > "$HEADER_FILE"
		dd if="$MYUPDATE_TEST_PAYLOAD" of="$BODY_FILE" bs=1 skip="$START" count="$COUNT" 2>/dev/null
		printf '206'
		;;
	*)
		cp "$MYUPDATE_TEST_PAYLOAD" "$BODY_FILE"
		printf '200'
		;;
esac
EOF
chmod 0755 "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"
export MYUPDATE_RUNTIME_DIR="$TMP/runtime"
export MYUPDATE_CONFIG_DIR="$TMP/config"
export MYUPDATE_TEST_REQUESTS="$TMP/requests.log"
export MYUPDATE_TEST_PAYLOAD="$TMP/payload"
sh "$DOWNLOADER" owner repo public 123 "$MYUPDATE_RUNTIME_DIR/firmware.bin" "$PAYLOAD_SIZE"
[ "$(grep -c '^range=' "$MYUPDATE_TEST_REQUESTS")" -eq 10 ]
for range in 0-0 0-1048575 1048576-2097151 2097152-3145727 3145728-4194303 4194304-5242879 5242880-6291455 6291456-7340031 7340032-8388607; do
	grep -qx "range=$range" "$MYUPDATE_TEST_REQUESTS"
done
python3 - "$MYUPDATE_RUNTIME_DIR/progress.json" "$MYUPDATE_RUNTIME_DIR/firmware.bin" "$MYUPDATE_TEST_PAYLOAD" <<'PY'
import json
import pathlib
import sys
progress = json.loads(pathlib.Path(sys.argv[1]).read_text())
image = pathlib.Path(sys.argv[2]).read_bytes()
payload = pathlib.Path(sys.argv[3]).read_bytes()
assert progress["percent"] == 100, progress
assert progress["downloaded_bytes"] == len(payload), progress
assert progress["total_bytes"] == len(payload), progress
assert image == payload
PY
echo "MyUpdate built-in curl eight-range transfer/progress integration test passed."
