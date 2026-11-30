#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
DOWNLOADER="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/github-download-asset.sh"
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

mkdir -p "$TMP/bin" "$TMP/runtime" "$TMP/config"
printf '%s\n' 'job-test-001' > "$TMP/runtime/task-id"

cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
HEADER_FILE=""
BODY_FILE=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-D) HEADER_FILE="$2"; shift 2 ;;
		-o) BODY_FILE="$2"; shift 2 ;;
		*) shift ;;
	esac
done
[ -n "$HEADER_FILE" ] && [ -n "$BODY_FILE" ] || exit 2
printf 'HTTP/2 302\r\nLocation: https://release-assets.githubusercontent.com/assets/test-asset\r\n\r\n' > "$HEADER_FILE"
: > "$BODY_FILE"
printf '302'
EOF

cat > "$TMP/bin/aria2c" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "$MYUPDATE_TEST_ARGS"
DIR=""
OUT=""
for arg in "$@"; do
	case "$arg" in
		--dir=*) DIR="${arg#--dir=}" ;;
		--out=*) OUT="${arg#--out=}" ;;
	esac
done
[ -n "$DIR" ] && [ -n "$OUT" ] || exit 2
printf '[#fixture 4B/8B(50%%) CN:8 DL:1KiB/s ETA:1s]\r'
sleep 2
printf '[#fixture 8B/8B(100%%) CN:8 DL:1KiB/s]\r'
printf 'complete\n'
printf '12345678' > "$DIR/$OUT"
EOF

chmod 0755 "$TMP/bin/curl" "$TMP/bin/aria2c"
export PATH="$TMP/bin:$PATH"
export MYUPDATE_RUNTIME_DIR="$TMP/runtime"
export MYUPDATE_CONFIG_DIR="$TMP/config"
export MYUPDATE_TEST_ARGS="$TMP/aria2-args"

sh "$DOWNLOADER" owner repo public 123 "$MYUPDATE_RUNTIME_DIR/firmware.bin" 8

grep -q -- '--split=8' "$MYUPDATE_TEST_ARGS"
grep -q -- '--max-connection-per-server=8' "$MYUPDATE_TEST_ARGS"
grep -q -- '--show-console-readout=true' "$MYUPDATE_TEST_ARGS"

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

echo "MyUpdate aria2 eight-connection transfer/progress integration test passed."
