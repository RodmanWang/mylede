#!/bin/sh
set -eux

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
DOWNLOADER="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/github-download-asset.sh"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

mkdir -p "$TMP/bin" "$TMP/runtime" "$TMP/config"
printf '%s\n' 'job-test-001' > "$TMP/runtime/task-id"
printf '12345678' > "$TMP/payload"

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
		printf 'HTTP/2 206\r\nContent-Range: bytes 0-0/8\r\n\r\n' > "$HEADER_FILE"
		printf '1' > "$BODY_FILE"
		printf '206'
		;;
	[0-9]*-[0-9]*)
		START="${RANGE%-*}"
		END="${RANGE#*-}"
		COUNT=$((END - START + 1))
		printf 'HTTP/2 206\r\nContent-Range: bytes %s-%s/8\r\n\r\n' "$START" "$END" > "$HEADER_FILE"
		dd if="$MYUPDATE_TEST_PAYLOAD" of="$BODY_FILE" bs=1 skip="$START" count="$COUNT" 2>/dev/null
		sleep 0.1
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

sh -x "$DOWNLOADER" owner repo public 123 "$MYUPDATE_RUNTIME_DIR/firmware.bin" 8

[ "$(grep -c '^range=[0-9][0-9]*-[0-9][0-9]*$' "$MYUPDATE_TEST_REQUESTS")" -eq 9 ]
for range in 0-0 0-0 1-1 2-2 3-3 4-4 5-5 6-6 7-7; do
	grep -qx "range=$range" "$MYUPDATE_TEST_REQUESTS"
done

python3 - "$MYUPDATE_RUNTIME_DIR/progress.json" "$MYUPDATE_RUNTIME_DIR/firmware.bin" <<'PY'
import json
import pathlib
import sys

progress = json.loads(pathlib.Path(sys.argv[1]).read_text())
image = pathlib.Path(sys.argv[2]).read_bytes()
assert progress["task_id"] == "job-test-001", progress
assert progress["percent"] == 100, progress
assert progress["downloaded_bytes"] == 8, progress
assert progress["total_bytes"] == 8, progress
assert progress["estimated"] is False, progress
assert image == b"12345678", image
PY

echo "MyUpdate built-in curl eight-range transfer/progress integration test passed."
