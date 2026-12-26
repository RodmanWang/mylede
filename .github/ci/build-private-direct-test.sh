#!/usr/bin/env bash
# Isolated diagnostic build: inject the private files/ overlay before any
# LEDE configuration or compilation, then perform one clean native build.
set -Eeuo pipefail
set +x
umask 077

: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${GH_TOKEN:?PERSON_TOKEN is required}"
: "${PRIVATE_REPO:?PRIVATE_REPO is required}"

BASE_DIR=/home/ubuntu
TOPDIR="$BASE_DIR/lede"
PRIVATE_CHECKOUT="$RUNNER_TEMP/private-direct-config"
FILES_DIR="$BASE_DIR/files"
BUILD_LOG="${PRIVATE_DIRECT_BUILD_LOG:-$RUNNER_TEMP/private-direct-build.log}"
IMAGE="$TOPDIR/bin/targets/x86/64/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
PRIVATE_BUILD_STARTED=0

# Capture every phase, not only make, into one complete diagnostic log.
if [[ "${PRIVATE_DIRECT_LOG_ACTIVE:-0}" != 1 ]]; then
  export PRIVATE_DIRECT_LOG_ACTIVE=1
  mkdir -p "$(dirname "$BUILD_LOG")"
  exec > >(tee -a "$BUILD_LOG") 2>&1
fi

log() { printf '[private-direct-test] %s\n' "$*"; }
fail() { echo "::error::$*" >&2; exit 1; }

cleanup() {
  local status=$?
  if [[ "$status" -ne 0 && "$PRIVATE_BUILD_STARTED" == 1 && -s "$BUILD_LOG" ]]; then
    if [[ -x "$GITHUB_WORKSPACE/.github/ci/publish-private-build-diagnostics.sh" ]] ||
       [[ -f "$GITHUB_WORKSPACE/.github/ci/publish-private-build-diagnostics.sh" ]]; then
      bash "$GITHUB_WORKSPACE/.github/ci/publish-private-build-diagnostics.sh" \
        "$BUILD_LOG" "private-direct-full-build" "$status" \
        "${GITHUB_RUN_ID:-local}" "${GITHUB_RUN_ATTEMPT:-1}" "$PRIVATE_REPO" \
        || echo "::warning::Could not publish private-direct diagnostic log; original exit code is preserved."
    fi
  fi
  rm -rf -- "$PRIVATE_CHECKOUT"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

[[ -d "$TOPDIR" && -s "$TOPDIR/Makefile" ]] || fail "Fresh LEDE source tree is missing."
[[ -d "$FILES_DIR" ]] || fail "Base files/ directory is missing."
[[ -x "$GITHUB_WORKSPACE/scripts/08-compile.sh" ]] || fail "Original compile script is missing."

# The private overlay is fetched and merged before 01-07 preparation. Thus
# package selection, Kconfig, rootfs staging and the final image all see it.
export GH_TOKEN GH_PROMPT_DISABLED=1
gh auth setup-git --hostname github.com
git clone --depth=1 "https://github.com/$PRIVATE_REPO.git" "$PRIVATE_CHECKOUT"   >/dev/null 2>&1 || fail "Could not clone the private configuration repository."
PRIVATE_FILES="$PRIVATE_CHECKOUT/files"
[[ -d "$PRIVATE_FILES" && ! -L "$PRIVATE_FILES" ]] || fail "Private repository has no regular files/ directory."
find "$PRIVATE_FILES" -mindepth 1 -print -quit | grep -q . || fail "Private files/ overlay is empty."

PRIVATE_BUILD_STARTED=1
log "Merging private files/ into the fresh base overlay before configuration."
cp -a "$PRIVATE_FILES/." "$FILES_DIR/"
log "Private overlay injection completed; no public firmware has been built or copied."

# The normal preparation scripts are retained, but are run exactly once on
# this fresh source tree with the private files already present.
export TOPDIR FILES_SRC="$FILES_DIR"
export KERNEL_VERSION="${KERNEL_VERSION:-}"
export KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-256}"
export ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-4096}"
export CHANGE_LAN_IP="${CHANGE_LAN_IP:-true}"
export LAN_IP="${LAN_IP:-192.168.23.1}"
export MYLEDE_SOURCE_LOCK="$RUNNER_TEMP/private-direct-source-lock.tsv"

cd "$BASE_DIR"
for item in 01-check-env.sh 02-update-source.sh 03-update-feeds.sh 04-configure.sh 06-clean-build.sh; do
  log "Starting preparation stage: $item"
  bash "$BASE_DIR/scripts/$item"
done

log "Preparing final x86_64 Kconfig with private files already injected."
bash "$BASE_DIR/scripts/07-build.sh" --prepare

# This is the only full compile invocation. Do not restore or copy any public
# build_dir, staging_dir, .config, host tools, or firmware image.
log "Starting isolated full firmware compilation."
PRIVATE_BUILD_STARTED=1
set -o pipefail
bash "$GITHUB_WORKSPACE/scripts/08-compile.sh"

[[ -s "$IMAGE" ]] || fail "Compilation returned success but the expected EFI firmware image is missing."
gzip -t "$IMAGE" || fail "The generated firmware image failed gzip integrity validation."
sha256sum "$IMAGE"
stat -c 'Private-direct image size: %s bytes' "$IMAGE"
log "Private-direct full compilation passed; image is ready for separate boot testing."
PRIVATE_BUILD_STARTED=0
