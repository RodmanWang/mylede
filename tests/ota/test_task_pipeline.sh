#!/bin/sh
set -eu
set -x

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
sh "$ROOT/tests/ota/test_release_metadata.sh"
TASK="$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/task.sh"
for SCRIPT in \
	"$TASK" \
	"$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/manual-upload.sh" \
	"$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/github-api.sh" \
	"$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/scheduler.sh" \
	"$ROOT/luci-app-myupdate/root/etc/uci-defaults/99-myupdate-hide-original-backup-update"; do
	sh -n "$SCRIPT"
done
TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

mkdir -p "$TMP/bin" "$TMP/libexec" "$TMP/runtime" "$TMP/config"
IMAGE="$TMP/source-firmware.bin"
printf 'myupdate-task-pipeline-fixture-v2\n' > "$IMAGE"
SIZE="$(wc -c < "$IMAGE" | tr -d ' ')"
HASH="$(sha256sum "$IMAGE" | awk '{print $1}')"
KEY="RW$(printf '%054d' 0 | tr '0' 'A')"
printf '%s\n' 'DISTRIB_RELEASE="1.0.0"' > "$TMP/openwrt_release"
printf '%s\n' '1.0.0' > "$TMP/config/build-version"

cat > "$TMP/bin/uci" <<'EOF'
#!/bin/sh
case "$*" in
	*repo_visibility*) printf '%s' public ;;
	*repo_url*) [ "${MYUPDATE_TEST_NO_REPO:-0}" = 1 ] && exit 1; printf '%s' https://github.com/owner/repo ;;
	*minisign_public_key*) printf '%s' "$MYUPDATE_TEST_KEY" ;;
	*allow_downgrade*) printf '%s' 0 ;;
	*) exit 1 ;;
esac
EOF

cat > "$TMP/bin/jsonfilter" <<'EOF'
#!/bin/sh
FILE=""
EXPR=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-i) FILE="$2"; shift 2 ;;
		-e) EXPR="$2"; shift 2 ;;
		*) shift ;;
	esac
done
case "$EXPR" in
	'@[*].tag_name'|*@.tag_name*) printf '%s\n' v2.0.0 ;;
	*@.image.sha256*) printf '%s\n' "$MYUPDATE_TEST_HASH" ;;
	*@.image.size*) printf '%s\n' "$MYUPDATE_TEST_SIZE" ;;
	*@*body*) cat "$MYUPDATE_RUNTIME_DIR/release-body-fixture" ;;
	*@*assets*name*) printf '%s\n' firmware.bin ;;
	*@*assets*id*) printf '%s\n' 103 ;;
	*@.state*) sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$FILE" ;;
	*@.valid*) printf '%s\n' true ;;
	*@.task_id*) sed -n 's/.*"task_id":"\([^"]*\)".*/\1/p' "$FILE" ;;
esac
EOF

MANIFEST_JSON="$(printf '{"image":{"sha256":"%s","size":%s}}' "$HASH" "$SIZE")"
MANIFEST_B64="$(printf '%s\n' "$MANIFEST_JSON" | base64 | tr -d '\n')"
SIGNATURE_B64="$(printf '%s\n' 'fixture-signature' | base64 | tr -d '\n')"
cat > "$TMP/libexec/github-api.sh" <<EOF
#!/bin/sh
[ "\${MYUPDATE_TEST_DELAY:-0}" = 0 ] || sleep "\$MYUPDATE_TEST_DELAY"
cat > "\$MYUPDATE_RUNTIME_DIR/release-body-fixture" <<BODY
<!-- MYLEDE_OTA_METADATA_V1
manifest.json.base64:$MANIFEST_B64
manifest.minisig.base64:$SIGNATURE_B64
-->
BODY
if [ "\${5:-}" = __list__ ]; then
	printf '%s\\n' '[{"tag_name":"v2.0.0","assets":[{"name":"firmware.bin","id":103}]}]' > "\$MYUPDATE_RUNTIME_DIR/releases.json"
else
	printf '%s\\n' '{"tag_name":"v2.0.0","assets":[{"name":"firmware.bin","id":103}]}' > "\$MYUPDATE_RUNTIME_DIR/release.json"
fi
EOF

cat > "$TMP/libexec/github-download-asset.sh" <<'EOF'
#!/bin/sh
case "$4" in
    103) cp "$MYUPDATE_TEST_IMAGE" "$5" ;;
    *) exit 2 ;;
esac
EOF

cp "$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/extract-release-metadata.sh" "$TMP/libexec/extract-release-metadata.sh"

cp "$ROOT/luci-app-myupdate/root/usr/libexec/myupdate/manual-upload.sh" "$TMP/libexec/manual-upload.sh"

cat > "$TMP/libexec/verify-manifest.sh" <<'EOF'
#!/bin/sh
printf '%s\n' \
	2.0.0 \
	fixture-device \
	firmware.bin \
	"$MYUPDATE_TEST_HASH" \
	"$MYUPDATE_TEST_SIZE" \
	1 \
	1 > "$MYUPDATE_RUNTIME_DIR/verified-manifest.txt"
EOF

cat > "$TMP/libexec/verify-image.sh" <<'EOF'
#!/bin/sh
ACTUAL_SIZE="$(wc -c < "$1" | tr -d ' ')"
ACTUAL_HASH="$(sha256sum "$1" | awk '{print $1}')"
[ "$ACTUAL_SIZE" = "$3" ] && [ "$ACTUAL_HASH" = "$2" ]
EOF

cat > "$TMP/libexec/check-partition-layout.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$TMP/libexec/prepare-sysupgrade-backup.sh" <<'EOF'
#!/bin/sh
exit 0
EOF

cat > "$TMP/bin/sysupgrade" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MYUPDATE_TEST_SYSUPGRADE_LOG"
case "$1" in
	-T) exit 0 ;;
	-v) exit 0 ;;
esac
EOF
cat > "$TMP/bin/firstboot" <<'EOF'
#!/bin/sh
printf '%s\\n' "$*" >> "$MYUPDATE_TEST_RESET_LOG"
EOF
cat > "$TMP/bin/reboot" <<'EOF'
#!/bin/sh
printf '%s\\n' reboot >> "$MYUPDATE_TEST_RESET_LOG"
EOF
cat > "$TMP/bin/ubus" <<'EOF'
#!/bin/sh
case "$2:$3" in
	system:validate_firmware_image)
		printf '%s\n' '{"valid":true,"forcable":true}'
		;;
	rpc-sys:upgrade_start)
		"$MYUPDATE_TEST_SYSUPGRADE_BIN" -v "$MYUPDATE_SYSUPGRADE_IMAGE" &
		printf '%s\n' "$!" > "$MYUPDATE_TEST_SYSUPGRADE_PID"
		;;
	*) exit 2 ;;
esac
EOF

chmod 0755 "$TMP/bin/"* "$TMP/libexec/"*
export PATH="$TMP/bin:$PATH"
export MYUPDATE_RUNTIME_DIR="$TMP/runtime"
export MYUPDATE_ETC_DIR="$TMP/config"
export MYUPDATE_OPENWRT_RELEASE_FILE="$TMP/openwrt_release"
export MYUPDATE_LIBEXEC_DIR="$TMP/libexec"
export MYUPDATE_TEST_IMAGE="$IMAGE"
export MYUPDATE_TEST_SIZE="$SIZE"
export MYUPDATE_TEST_HASH="$HASH"
export MYUPDATE_TEST_KEY="$KEY"
export MYUPDATE_TEST_SYSUPGRADE_LOG="$TMP/sysupgrade.log"
export MYUPDATE_SYSUPGRADE_IMAGE="$TMP/firmware.bin"
export MYUPDATE_SYSUPGRADE_BIN="$TMP/bin/sysupgrade"
export MYUPDATE_TEST_SYSUPGRADE_BIN="$TMP/bin/sysupgrade"
export MYUPDATE_TEST_SYSUPGRADE_PID="$TMP/sysupgrade.pid"
export MYUPDATE_TEST_RESET_LOG="$TMP/reset.log"

run_task() {
	MYUPDATE_TASK_ID="$2" sh "$TASK" "$1" || { cat "$MYUPDATE_RUNTIME_DIR/status.json" 2>/dev/null || true; return 1; }
}

# Check: request reaches the checked terminal state with its own task ID.
run_task check check-task-001
grep -q '"state":"checked"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]

# Download: asset retrieval, exact-size/hash validation and metadata publication.
run_task download download-task-001
grep -q '"state":"downloaded"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]
[ "$(cat "$MYUPDATE_RUNTIME_DIR/image-version")" = 2.0.0 ]
[ "$(sha256sum "$MYUPDATE_RUNTIME_DIR/firmware.bin" | awk '{print $1}')" = "$HASH" ]

# Manual upload: isolated upload ID is consumed and image-version has a real newline.
cp "$IMAGE" "$MYUPDATE_RUNTIME_DIR/manual-firmware.bin"
if ! MYUPDATE_TASK_ID=upload-task-001 sh "$TASK" upload; then
	cat "$MYUPDATE_RUNTIME_DIR/status.json" >&2 || true
	cat "$MYUPDATE_RUNTIME_DIR/manual-upload-result" >&2 || true
	exit 1
fi
grep -q '"state":"downloaded"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]
[ ! -e "$MYUPDATE_RUNTIME_DIR/manual-firmware.bin" ]
[ "$(cat "$MYUPDATE_RUNTIME_DIR/image-version")" = 2.0.0 ]

# Upgrade: all preflight checks run, gate is released, then sysupgrade is invoked.
run_task upgrade upgrade-task-001
grep -q '"state":"upgrading"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -d "$MYUPDATE_RUNTIME_DIR/upgrade-gate" ]
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]
grep -q '^-T ' "$MYUPDATE_TEST_SYSUPGRADE_LOG"
grep -q '^-v ' "$MYUPDATE_TEST_SYSUPGRADE_LOG"
rm -f "$MYUPDATE_TEST_SYSUPGRADE_PID" "$MYUPDATE_SYSUPGRADE_IMAGE"
# The fixture sysupgrade returns instead of rebooting, so emulate scheduler cleanup.
rm -rf "$MYUPDATE_RUNTIME_DIR/task.lock"
rm -f "$MYUPDATE_RUNTIME_DIR/task.pid" "$MYUPDATE_RUNTIME_DIR/task-owner" "$MYUPDATE_RUNTIME_DIR/task-action" "$MYUPDATE_RUNTIME_DIR/task-id"

# Standard OpenWrt upload bypasses the private repository path but must pass
# the platform-native sysupgrade test before becoming eligible for flashing.
rm -f "$MYUPDATE_RUNTIME_DIR/task.lock"
cp "$IMAGE" "$MYUPDATE_RUNTIME_DIR/manual-firmware.bin"
if ! MYUPDATE_TEST_NO_REPO=1 MYUPDATE_TASK_ID=standard-upload-001 sh "$TASK" upload; then
	cat "$MYUPDATE_RUNTIME_DIR/status.json" >&2 || true
	cat "$MYUPDATE_RUNTIME_DIR/manual-upload-result" >&2 || true
	exit 1
fi
[ "$(cat "$MYUPDATE_RUNTIME_DIR/image-type")" = standard ]
[ "$(cat "$MYUPDATE_RUNTIME_DIR/image-version")" = standard ]
grep -q '^-T ' "$MYUPDATE_TEST_SYSUPGRADE_LOG"
MYUPDATE_TEST_NO_REPO=1 MYUPDATE_TASK_ID=standard-upgrade-001 sh "$TASK" upgrade
grep -q '"state":"upgrading"' "$MYUPDATE_RUNTIME_DIR/status.json"
grep -q '^-v ' "$MYUPDATE_TEST_SYSUPGRADE_LOG"
rm -rf "$MYUPDATE_RUNTIME_DIR/task.lock"
rm -f "$MYUPDATE_RUNTIME_DIR/task.pid" "$MYUPDATE_RUNTIME_DIR/task-owner" "$MYUPDATE_RUNTIME_DIR/task-action" "$MYUPDATE_RUNTIME_DIR/task-id"

# Factory reset is a separate firstboot/jffs2reset path, never a sysupgrade.
MYUPDATE_TASK_ID=reset-task-001 sh "$TASK" reset
grep -q '"state":"resetting"' "$MYUPDATE_RUNTIME_DIR/status.json"
grep -q '^-y
# Early source failure must still publish an explicit error for this task.
MISSING_RELEASE="$TMP/no-openwrt-release"
if MYUPDATE_TASK_ID=early-failure-001 MYUPDATE_OPENWRT_RELEASE_FILE="$MISSING_RELEASE" sh "$TASK" check; then
	echo "task unexpectedly succeeded without the OpenWrt release file" >&2
	exit 1
fi
grep -q '"state":"error"' "$MYUPDATE_RUNTIME_DIR/status.json"

# A stop arriving while a helper is running must settle at cancelled, not busy/error.
rm -f "$MYUPDATE_RUNTIME_DIR/task.lock"
MYUPDATE_TEST_DELAY=2 MYUPDATE_TASK_ID=cancel-task-001 sh "$TASK" check &
TASK_PID="$!"
sleep 1
touch "$MYUPDATE_RUNTIME_DIR/cancel"
if wait "$TASK_PID"; then
	echo "cancelled task unexpectedly returned success" >&2
	exit 1
fi
grep -q '"state":"cancelled"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -e "$MYUPDATE_RUNTIME_DIR/cancel" ]
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]
[ ! -d "$MYUPDATE_RUNTIME_DIR/task.lock" ]

echo "MyUpdate task pipeline check/download/upload/upgrade-preflight/cancel lifecycle passed."
 "$MYUPDATE_TEST_RESET_LOG"
grep -q '^reboot
# Early source failure must still publish an explicit error for this task.
MISSING_RELEASE="$TMP/no-openwrt-release"
if MYUPDATE_TASK_ID=early-failure-001 MYUPDATE_OPENWRT_RELEASE_FILE="$MISSING_RELEASE" sh "$TASK" check; then
	echo "task unexpectedly succeeded without the OpenWrt release file" >&2
	exit 1
fi
grep -q '"state":"error"' "$MYUPDATE_RUNTIME_DIR/status.json"

# A stop arriving while a helper is running must settle at cancelled, not busy/error.
rm -f "$MYUPDATE_RUNTIME_DIR/task.lock"
MYUPDATE_TEST_DELAY=2 MYUPDATE_TASK_ID=cancel-task-001 sh "$TASK" check &
TASK_PID="$!"
sleep 1
touch "$MYUPDATE_RUNTIME_DIR/cancel"
if wait "$TASK_PID"; then
	echo "cancelled task unexpectedly returned success" >&2
	exit 1
fi
grep -q '"state":"cancelled"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -e "$MYUPDATE_RUNTIME_DIR/cancel" ]
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]
[ ! -d "$MYUPDATE_RUNTIME_DIR/task.lock" ]

echo "MyUpdate task pipeline check/download/upload/upgrade-preflight/cancel lifecycle passed."
 "$MYUPDATE_TEST_RESET_LOG"
rm -rf "$MYUPDATE_RUNTIME_DIR/task.lock"
rm -f "$MYUPDATE_RUNTIME_DIR/task.pid" "$MYUPDATE_RUNTIME_DIR/task-owner" "$MYUPDATE_RUNTIME_DIR/task-action" "$MYUPDATE_RUNTIME_DIR/task-id"

# Early source failure must still publish an explicit error for this task.
MISSING_RELEASE="$TMP/no-openwrt-release"
if MYUPDATE_TASK_ID=early-failure-001 MYUPDATE_OPENWRT_RELEASE_FILE="$MISSING_RELEASE" sh "$TASK" check; then
	echo "task unexpectedly succeeded without the OpenWrt release file" >&2
	exit 1
fi
grep -q '"state":"error"' "$MYUPDATE_RUNTIME_DIR/status.json"

# A stop arriving while a helper is running must settle at cancelled, not busy/error.
rm -f "$MYUPDATE_RUNTIME_DIR/task.lock"
MYUPDATE_TEST_DELAY=2 MYUPDATE_TASK_ID=cancel-task-001 sh "$TASK" check &
TASK_PID="$!"
sleep 1
touch "$MYUPDATE_RUNTIME_DIR/cancel"
if wait "$TASK_PID"; then
	echo "cancelled task unexpectedly returned success" >&2
	exit 1
fi
grep -q '"state":"cancelled"' "$MYUPDATE_RUNTIME_DIR/status.json"
[ ! -e "$MYUPDATE_RUNTIME_DIR/cancel" ]
[ ! -e "$MYUPDATE_RUNTIME_DIR/task-child.pid" ]
[ ! -d "$MYUPDATE_RUNTIME_DIR/task.lock" ]

echo "MyUpdate task pipeline check/download/upload/upgrade-preflight/cancel lifecycle passed."
