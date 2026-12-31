#!/usr/bin/env bash
# Inject the private files overlay, then run the same four-stage bd.sh pipeline.
set -Eeuo pipefail
set +x
umask 022
export GIT_TERMINAL_PROMPT=0
unset GIT_TRACE GIT_TRACE_SETUP GIT_TRACE_PACKET GIT_TRACE_PERFORMANCE GIT_CURL_VERBOSE

: "${GITHUB_WORKSPACE:?}"
: "${RUNNER_TEMP:?}"
: "${GH_TOKEN:?}"
: "${PRIVATE_REPO:?}"

BASE_DIR=/home/ubuntu
TOPDIR="$BASE_DIR/lede"
SCRIPT_DIR="$BASE_DIR/scripts"
TARGET_DIR="$TOPDIR/bin/targets/x86/64"
IMAGE="$TARGET_DIR/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
PRIVATE_CHECKOUT="$RUNNER_TEMP/private-direct-config"
GH_CONFIG_DIR="$RUNNER_TEMP/gh-private-config"
PRIVATE_BUILD_LOG="$RUNNER_TEMP/private-direct-build.log"
PRIVATE_REPO_URL="https://github.com/$PRIVATE_REPO"

log() { printf '[private-direct-test] %s\n' "$*"; }
fail() { echo "::error::$*" >&2; exit 1; }

cleanup() {
  local status=$?
  trap - EXIT
  rm -rf -- "$PRIVATE_CHECKOUT" "$GH_CONFIG_DIR"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

export GH_TOKEN GH_PROMPT_DISABLED=1 GH_CONFIG_DIR
mkdir -p "$GH_CONFIG_DIR"
gh auth setup-git --hostname github.com

[[ -s "$TOPDIR/Makefile" ]] || fail "全新 LEDE 源码树不存在。"
[[ -d "$BASE_DIR/files" ]] || fail "基础 files/ 目录不存在。"
[[ -s "$BASE_DIR/bd.sh" ]] || fail "bd.sh 不存在。"
[[ -s "$SCRIPT_DIR/04-configure.sh" ]] || fail "04-configure.sh 不存在。"

log "从私有仓库读取私人配置。"
git clone --depth=1 "$PRIVATE_REPO_URL.git" "$PRIVATE_CHECKOUT" >/dev/null 2>&1 || fail "无法克隆私人配置仓库。"
PRIVATE_COMMIT="$(git -C "$PRIVATE_CHECKOUT" rev-parse HEAD)"
if [[ -n "$GITHUB_OUTPUT" ]]; then echo "private_config_commit=$PRIVATE_COMMIT" >> "$GITHUB_OUTPUT"; fi
PRIVATE_FILES="$PRIVATE_CHECKOUT/files"
[[ -d "$PRIVATE_FILES" && ! -L "$PRIVATE_FILES" ]] || fail "私库中不存在普通目录 files/。"
find "$PRIVATE_FILES" -mindepth 1 -print -quit | grep -q . || fail "私库 files/ 目录为空。"

log "将私库 files/ 合并进全新工作树的 /home/ubuntu/files。"
cp -a "$PRIVATE_FILES/." "$BASE_DIR/files/"
PRIVATE_VERSION="$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)"
[[ "$PRIVATE_VERSION" =~ ^[0-9]{14}$ ]] || fail "无法生成有效的 14 位固件版本。"
mkdir -p "$BASE_DIR/files/etc/myupdate"
printf "%s\n" "$PRIVATE_VERSION" > "$BASE_DIR/files/etc/myupdate/build-version"
chmod 0644 "$BASE_DIR/files/etc/myupdate/build-version"
export PRIVATE_VERSION
if [[ -n "$GITHUB_OUTPUT" ]]; then echo "private_version=$PRIVATE_VERSION" >> "$GITHUB_OUTPUT"; fi
python3 "$GITHUB_WORKSPACE/.github/ci/capture-private-build-defaults.py" \
  "$TOPDIR/config/Config-images.in" \
  "$TOPDIR/package/base-files/files/bin/config_generate" \
  "$TOPDIR/target/linux/x86/Makefile" \
  "$RUNNER_TEMP/private-direct-upstream-defaults.json"
log "私人固件版本：$PRIVATE_VERSION；私人 files/ 已在 feeds、配置生成和编译之前注入。"

export BASE_DIR TOPDIR SCRIPT_DIR
export FILES_SRC="$BASE_DIR/files"
export DL_SRC="$BASE_DIR/dl"
export SMARTDNS_SRC="$BASE_DIR/smartdns"
export LUCI_SRC="$BASE_DIR/luci-app-smartdns"
export MYUPDATE_SRC="$BASE_DIR/luci-app-myupdate"
export MINISIGN_SRC="$BASE_DIR/minisign"
export KERNEL_VERSION="${KERNEL_VERSION:-}"
export KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-256}"
export ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-4096}"
export CHANGE_LAN_IP=true
export LAN_IP="${LAN_IP:-192.168.23.1}"
export JOBS="$(nproc)"
export MYLEDE_SOURCE_LOCK="$BASE_DIR/source-revisions.tsv"
export TOOLCHAIN_CACHE_HIT=false
unset TOOLCHAIN_CACHE_TOOLCHAIN TOOLCHAIN_CACHE_ASSET
export MYLEDE_FORCE_CORE_REBUILD=0

log "开始执行统一四阶段编译流程：bd.sh。"
if bash "$BASE_DIR/bd.sh" > "$PRIVATE_BUILD_LOG" 2>&1; then
  log "bd.sh 四阶段编译流程执行成功。"
else
  BUILD_STATUS=$?
  chmod 600 "$PRIVATE_BUILD_LOG" 2>/dev/null || true
  echo "::group::MyLEDE build failure (bd.sh)"
  echo "Exit code: $BUILD_STATUS"
  python3 - "$PRIVATE_BUILD_LOG" <<'PY'
import re
import sys
from pathlib import Path

lines = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").splitlines()
patterns = [
    (re.compile(r"(https?://)[^/@\s:]+:[^/@\s]+@"), r"\1[REDACTED]@"),
    (re.compile(r"(?i)((?:password|passwd|token|secret|authorization|private[_-]?key|api[_-]?key)\s*[:=]\s*)\S+"), r"\1[REDACTED]"),
    (re.compile(r"(?i)(Bearer\s+)\S+"), r"\1[REDACTED]"),
    (re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"), "[REDACTED]"),
]
def sanitize(line):
    for pattern, replacement in patterns:
        line = pattern.sub(replacement, line)
    return line

safe = [sanitize(line) for line in lines]
failure = re.compile(r"(?:fatal error:|\berror:|undefined reference|FAILED:|No rule to make target|No such file or directory|make(?:\[\d+\])?: \*\*\*)", re.I)
hits = [i for i, line in enumerate(safe) if failure.search(line)]
selected = set()
for index in hits[:20]:
    selected.update(range(max(0, index - 3), min(len(safe), index + 4)))
if selected:
    previous = -2
    for index in sorted(selected):
        if index > previous + 1:
            print("...")
        print(f"{index + 1}: {safe[index]}")
        previous = index
else:
    print("未识别到常见编译错误标记。")
print("----- Sanitized build log tail -----")
for index, line in enumerate(safe[-100:], start=max(1, len(safe) - 99)):
    print(f"{index}: {line}")
PY
  echo "::endgroup::"
  fail "bd.sh 编译流程失败，退出码：$BUILD_STATUS。"
fi

[[ -s "$IMAGE" ]] || fail "编译命令返回成功，但没有生成预期的 EFI 固件镜像。"
gzip -t "$IMAGE" || fail "生成的 EFI 固件镜像未通过 gzip 完整性检查。"
log "独立私人固件完整编译成功；固件交由后续签名步骤发布。"
UPSTREAM_KERNEL_VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["kernel_version"])' "$RUNNER_TEMP/private-direct-upstream-defaults.json")"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf "kernel_version=%s\\n" "$KERNEL_VERSION" >> "$GITHUB_OUTPUT"
  printf "upstream_kernel_version=%s\\n" "$UPSTREAM_KERNEL_VERSION" >> "$GITHUB_OUTPUT"
fi
