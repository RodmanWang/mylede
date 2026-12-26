#!/usr/bin/env bash
# Diagnostic-only build: inject private files/ before configuration and build
# a complete firmware from a fresh LEDE checkout. Never build/copy public image.
set -Eeuo pipefail
set +x
umask 022  # LEDE's prerequisite check requires this exact build umask.
export GIT_TERMINAL_PROMPT=0
unset GIT_TRACE GIT_TRACE_SETUP GIT_TRACE_PACKET GIT_TRACE_PERFORMANCE GIT_CURL_VERBOSE

: "${GITHUB_WORKSPACE:?}"
: "${RUNNER_TEMP:?}"
: "${RUN_ID:?}"
: "${RUN_ATTEMPT:?}"
: "${GH_TOKEN:?}"
: "${PRIVATE_REPO:?}"

BASE_DIR=/home/ubuntu
TOPDIR="$BASE_DIR/lede"
PRIVATE_CHECKOUT="$RUNNER_TEMP/private-direct-config"
GH_CONFIG_DIR="$RUNNER_TEMP/gh-private-config"
BUILD_LOG="$RUNNER_TEMP/private-direct-build.log"
TARGET_DIR="$TOPDIR/bin/targets/x86/64"
IMAGE="$TARGET_DIR/openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
PRIVATE_BUILD_STARTED=0
PRIVATE_COMMIT=unknown
PRIVATE_REPO_URL="https://github.com/$PRIVATE_REPO"

log() { printf '[private-direct-test] %s\n' "$*"; }
fail() { echo "::error::$*" >&2; exit 1; }

# Capture all preparation and compilation output. The release helper redacts
# credentials and splits the complete log into ordered 2,500-line assets.
mkdir -p "$RUNNER_TEMP"
exec > >(tee -a "$BUILD_LOG") 2>&1

publish_results() {
  local status="$1"
  local tag="mylede-diagnostics-${RUN_ID}-${RUN_ATTEMPT}"
  local info="$RUNNER_TEMP/private-direct-build-info.txt"
  local checksum="$RUNNER_TEMP/private-direct-image.sha256"

  if [[ -s "$BUILD_LOG" ]]; then
    if bash "$GITHUB_WORKSPACE/.github/ci/publish-private-build-diagnostics.sh" \
      "$BUILD_LOG" "private-direct-full-build" "$status" "$RUN_ID" "$RUN_ATTEMPT" "$PRIVATE_REPO"; then
      log "完整脱敏分段日志已发布到私库 Release。"
    else
      echo "::warning::日志 Release 发布失败；原始构建退出码保持不变。"
      return 0
    fi
  fi

  if [[ -s "$IMAGE" && "${PRIVATE_PUBLISH_IMAGE:-true}" == "true" ]]; then
    gzip -t "$IMAGE" || { echo "::warning::生成镜像 gzip 校验失败，跳过镜像上传。"; return 0; }
    sha256sum "$IMAGE" > "$checksum"
    cat > "$info" <<EOF
Private direct-overlay diagnostic build
Workflow run: $RUN_ID
Attempt: $RUN_ATTEMPT
Private config repository: $PRIVATE_REPO
Private config commit: $PRIVATE_COMMIT
MyLEDE source commit: $(git -C "$GITHUB_WORKSPACE" rev-parse HEAD)
LEDE source commit: $(git -C "$TOPDIR" rev-parse HEAD)
Build exit code: $status
Firmware: $(basename "$IMAGE")
SHA-256: $(awk '{print $1}' "$checksum")
EOF
    if gh release upload "$tag" "$IMAGE" "$checksum" "$info" --repo "$PRIVATE_REPO" --clobber >/dev/null; then
      log "独立编译固件、SHA-256 和构建信息已上传到私库 Release：$tag"
    else
      echo "::warning::固件或构建信息上传私库 Release 失败。"
    fi
  elif [[ -s "$IMAGE" ]]; then
    log "正式发布模式：镜像交由签名发布步骤处理；诊断 Release 仅保留分段日志。"
  else
    log "本次未生成完整 EFI 镜像；私库 Release 仅保留诊断日志。"
  fi
}

cleanup() {
  local status=$?
  trap - EXIT
  if [[ "$PRIVATE_BUILD_STARTED" == 1 ]]; then
    publish_results "$status" || true
  fi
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
[[ -s "$GITHUB_WORKSPACE/scripts/08-compile.sh" ]] || fail "原始 08-compile.sh 不存在。"

log "从私有仓库读取私人配置。"
git clone --depth=1 "$PRIVATE_REPO_URL.git" "$PRIVATE_CHECKOUT" >/dev/null 2>&1 || fail "无法克隆私人配置仓库。"
PRIVATE_COMMIT="$(git -C "$PRIVATE_CHECKOUT" rev-parse HEAD)"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "private_config_commit=$PRIVATE_COMMIT" >> "$GITHUB_OUTPUT"; fi
PRIVATE_FILES="$PRIVATE_CHECKOUT/files"
[[ -d "$PRIVATE_FILES" && ! -L "$PRIVATE_FILES" ]] || fail "私库中不存在普通目录 files/。"
find "$PRIVATE_FILES" -mindepth 1 -print -quit | grep -q . || fail "私库 files/ 目录为空。"

# Start logging/publishing coverage before the first private file is injected.
PRIVATE_BUILD_STARTED=1
log "将私库 files/ 合并进全新工作树的 /home/ubuntu/files。"
cp -a "$PRIVATE_FILES/." "$BASE_DIR/files/"
PRIVATE_VERSION="$(TZ=Asia/Shanghai date +'%Y%m%d%H%M%S')"
[[ "$PRIVATE_VERSION" =~ ^[0-9]{14}$ ]] || fail "无法生成有效的 14 位固件版本。"
mkdir -p "$BASE_DIR/files/etc/myupdate"
printf '%s\n' "$PRIVATE_VERSION" > "$BASE_DIR/files/etc/myupdate/build-version"
chmod 0644 "$BASE_DIR/files/etc/myupdate/build-version"
export PRIVATE_VERSION
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "private_version=$PRIVATE_VERSION" >> "$GITHUB_OUTPUT"; fi
# Capture genuine upstream defaults before 04-configure.sh changes source Kconfig.
python3 - "$TOPDIR/config/Config-images.in" "$TOPDIR/package/base-files/files/bin/config_generate" "$RUNNER_TEMP/private-direct-upstream-defaults.json" <<'PY'
import json, re, sys
from pathlib import Path
config, lan_file, output = map(Path, sys.argv[1:])
lines = config.read_text(encoding="utf-8").splitlines()
def default(symbol):
    starts = [i for i, line in enumerate(lines) if re.fullmatch(r"\s*config\s+" + re.escape(symbol) + r"\s*", line)]
    if len(starts) != 1:
        raise SystemExit(f"{symbol}: expected one Kconfig definition, found {len(starts)}")
    start = starts[0] + 1
    end = next((i for i in range(start, len(lines)) if re.match(r"\s*(?:config|menuconfig)\s+", lines[i])), len(lines))
    values = []
    for line in lines[start:end]:
        match = re.fullmatch(r"default\s+([0-9]+)(?:\s+if\s+(.*))?", line.split("#", 1)[0].strip())
        if match:
            values.append((int(match.group(1)), match.group(2)))
    selected = next((v for v, cond in values if cond and "TARGET_x86" in cond.split()), None)
    if selected is None:
        selected = next((v for v, cond in values if cond is None), None)
    if selected is None or selected <= 0:
        raise SystemExit(f"Cannot resolve upstream default for {symbol}")
    return selected
lan_lines = [line.strip() for line in lan_file.read_text(encoding="utf-8").splitlines() if line.strip().startswith('lan) ipad=' + '

export TOPDIR FILES_SRC="$BASE_DIR/files"
export KERNEL_VERSION="${KERNEL_VERSION:-}"
export KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-256}"
export ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-4096}"
export CHANGE_LAN_IP=true
export LAN_IP="${LAN_IP:-192.168.23.1}"
export MYLEDE_SOURCE_LOCK="$RUNNER_TEMP/private-direct-source-lock.tsv"
# This is a truly fresh build: do not restore public build caches or force
# a special post-public core rebuild. 08-compile.sh performs the full make.
export TOOLCHAIN_CACHE_HIT=false
unset TOOLCHAIN_CACHE_TOOLCHAIN TOOLCHAIN_CACHE_ASSET
export MYLEDE_FORCE_CORE_REBUILD=0

cd "$BASE_DIR"
for stage in 01-check-env.sh 02-update-source.sh 03-update-feeds.sh 04-configure.sh 06-clean-build.sh; do
  log "开始准备阶段：$stage"
  bash "$BASE_DIR/scripts/$stage"
done

log "生成独立 x86_64 Kconfig；私人 files/ 已提前注入。"
bash "$BASE_DIR/scripts/07-build.sh" --prepare

log "开始唯一一次完整固件编译：原始 scripts/08-compile.sh。"
bash "$GITHUB_WORKSPACE/scripts/08-compile.sh"

[[ -s "$IMAGE" ]] || fail "编译命令返回成功，但没有生成预期的 EFI 固件镜像。"
gzip -t "$IMAGE" || fail "生成的 EFI 固件镜像未通过 gzip 完整性检查。"
log "独立私人固件完整编译成功；现在发布完整分段日志，正式镜像由后续签名步骤发布。"
 + '{ipaddr:-"')]
if len(lan_lines) != 1:
    raise SystemExit("Cannot uniquely read upstream LAN default")
match = re.search(r'lan\) ipad=\$\{ipaddr:-"([^"]+)"\}', lan_lines[0])
if not match:
    raise SystemExit("Cannot parse upstream LAN default")
data = {"kernel_partsize_mib": default("TARGET_KERNEL_PARTSIZE"),
        "rootfs_partsize_mib": default("TARGET_ROOTFS_PARTSIZE"),
        "lan_ip": match.group(1)}
output.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print("锁定 LEDE 上游默认值：" + json.dumps(data, ensure_ascii=False))
PY
log "私人固件版本：$PRIVATE_VERSION；私人 files/ 已在 feeds、配置生成和编译之前注入。"

export TOPDIR FILES_SRC="$BASE_DIR/files"
export KERNEL_VERSION="${KERNEL_VERSION:-}"
export KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-256}"
export ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-4096}"
export CHANGE_LAN_IP=true
export LAN_IP="${LAN_IP:-192.168.23.1}"
export MYLEDE_SOURCE_LOCK="$RUNNER_TEMP/private-direct-source-lock.tsv"
# This is a truly fresh build: do not restore public build caches or force
# a special post-public core rebuild. 08-compile.sh performs the full make.
export TOOLCHAIN_CACHE_HIT=false
unset TOOLCHAIN_CACHE_TOOLCHAIN TOOLCHAIN_CACHE_ASSET
export MYLEDE_FORCE_CORE_REBUILD=0

cd "$BASE_DIR"
for stage in 01-check-env.sh 02-update-source.sh 03-update-feeds.sh 04-configure.sh 06-clean-build.sh; do
  log "开始准备阶段：$stage"
  bash "$BASE_DIR/scripts/$stage"
done

log "生成独立 x86_64 Kconfig；私人 files/ 已提前注入。"
bash "$BASE_DIR/scripts/07-build.sh" --prepare

log "开始唯一一次完整固件编译：原始 scripts/08-compile.sh。"
bash "$GITHUB_WORKSPACE/scripts/08-compile.sh"

[[ -s "$IMAGE" ]] || fail "编译命令返回成功，但没有生成预期的 EFI 固件镜像。"
gzip -t "$IMAGE" || fail "生成的 EFI 固件镜像未通过 gzip 完整性检查。"
log "独立私人固件完整编译成功；现在发布镜像和完整分段日志。"
