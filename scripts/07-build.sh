#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：编译在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-256}"
ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-4096}"

# Pin one compact UTC timestamp for the whole firmware build. The LuCI app
# and its generated zh-cn translation package must carry the same version.
MYUPDATE_PACKAGE_VERSION="${MYUPDATE_PACKAGE_VERSION:-$(date -u +%y%m%d%H%M%S)}"
[[ "$MYUPDATE_PACKAGE_VERSION" =~ ^[0-9]{12}$ ]] || {
    echo "错误：MYUPDATE_PACKAGE_VERSION 必须是 12 位 UTC 时间戳（YYMMDDHHMMSS）。" >&2
    exit 1
}
export MYUPDATE_PACKAGE_VERSION
echo "MyUpdate 软件包版本：$MYUPDATE_PACKAGE_VERSION（UTC）"

for entry in "KERNEL_PARTSIZE=$KERNEL_PARTSIZE" "ROOTFS_PARTSIZE=$ROOTFS_PARTSIZE"; do
    key="${entry%%=*}"
    value="${entry#*=}"
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || {
        echo "错误：$key 必须是大于 0 的整数 MB，当前值：$value" >&2
        exit 1
    }
done
cd "$TOPDIR"

echo "========== 个人配置完成后，最终同步并安装全部 feeds =========="
./scripts/feeds update -a
./scripts/feeds install -a
./scripts/feeds install -p OpenClash luci-app-openclash

# feeds 最终同步后再次记录真实版本，供构建元数据和 Release 源码列表使用。
SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"
SCRIPT_DIR="${SCRIPT_DIR:-/home/ubuntu/scripts}"
bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$SOURCE_LOCK"

# 移除上游 feeds 中与独立 OpenClash / SmartDNS 源重复的源码目录。
for path in \
  "$TOPDIR/feeds/luci/applications/luci-app-openclash" \
  "$TOPDIR/feeds/luci/applications/luci-app-smartdns" \
  "$TOPDIR/feeds/packages/net/smartdns"; do
  if [[ -L "$path" ]]; then
    rm -- "$path"
  elif [[ -d "$path" ]]; then
    rm -rf -- "$path"
  fi
done

# 同时移除 feeds install -a 创建的重复包链接。
for path in \
  "$TOPDIR/package/feeds/luci/luci-app-openclash" \
  "$TOPDIR/package/feeds/luci/luci-app-smartdns" \
  "$TOPDIR/package/feeds/packages/smartdns"; do
  if [[ -L "$path" ]]; then
    rm -- "$path"
  elif [[ -e "$path" ]]; then
    echo "错误：重复包安装路径不是软链接：$path" >&2
    exit 1
  fi
done

echo "========== 清理临时配置并重新生成 x86_64 编译配置 =========="

# bd.sh 已经按顺序执行完 feeds 和源码配置；这里仅负责正式固件构建前
# 清理旧临时配置、生成 .config、应用 Actions 输入的分区大小并启动完整编译。
rm -rf -- "$TOPDIR/tmp"
rm -f -- "$TOPDIR/.config"

make defconfig
[[ -s "$TOPDIR/.config" ]] || {
    echo '错误：make defconfig 未生成 .config' >&2
    exit 1
}

# 按 Actions 输入设置实际分区大小。软件包选择已经由 04-configure.sh 写入
# target/linux/x86/Makefile 的 DEFAULT_PACKAGES，不在这里重复管理。
python3 - "$TOPDIR/.config" "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" <<'PY'
from pathlib import Path
import re
import sys

config = Path(sys.argv[1])
kernel, rootfs = (value.strip() for value in sys.argv[2:4])
updates = {
    'CONFIG_TARGET_KERNEL_PARTSIZE': kernel,
    'CONFIG_TARGET_ROOTFS_PARTSIZE': rootfs,
}
data = config.read_text(encoding='utf-8')

for key, value in updates.items():
    pattern = re.compile(rf'^(?:# )?{re.escape(key)}(?:=.*| is not set)$', re.M)
    replacement = f'{key}={value}'
    if pattern.search(data):
        data = pattern.sub(replacement, data, count=1)
    else:
        data += f'\n{replacement}\n'

# minisign 0.11 uses libsodium's legacy scrypt API. The packages feed
# defaults LIBSODIUM_MINIMAL to y, which hides that API from sodium.h.
minimal_disabled = '# CONFIG_LIBSODIUM_MINIMAL is not set'
config_lines = data.splitlines()
for index, line in enumerate(config_lines):
    if line.startswith('CONFIG_LIBSODIUM_MINIMAL=') or line == minimal_disabled:
        config_lines[index] = minimal_disabled
        break
else:
    config_lines.append(minimal_disabled)
data = '\n'.join(config_lines) + '\n'

config.write_text(data, encoding='utf-8')
print(f'已设置内核分区：{kernel} MB')
print(f'已设置根文件系统分区：{rootfs} MB')
print('已关闭 libsodium 最小化构建，以保留 minisign 所需的 scrypt API。')
PY

# 与 menuconfig 保存配置的非交互等价步骤：让 Kconfig 解析依赖、规范化并回写 .config。
# 后续必须校验最终配置，避免 Kconfig 因依赖/符号不可见而静默丢弃设置。
make defconfig

for entry in \
    "CONFIG_TARGET_KERNEL_PARTSIZE=$KERNEL_PARTSIZE" \
    "CONFIG_TARGET_ROOTFS_PARTSIZE=$ROOTFS_PARTSIZE"; do
    grep -Fxq "$entry" .config || {
        echo "错误：当前 LEDE 配置未接受固定配置：$entry" >&2
        exit 1
    }
done

if ! grep -Fxq '# CONFIG_LIBSODIUM_MINIMAL is not set' .config; then
    echo '::error::libsodium 最小化构建仍处于启用状态，minisign 所需的 scrypt API 不可用。'
    exit 1
fi

echo "分区配置检查通过：Kernel=${KERNEL_PARTSIZE} MB，Rootfs=${ROOTFS_PARTSIZE} MB。"

if [[ "${1:-}" == "--prepare" ]]; then
    echo '========== feeds 与 .config 准备完成；等待工具链缓存恢复 =========='
    exit 0
fi

echo '========== 配置及主机工具检查通过，开始完整固件编译 =========='
make V=s -j"$(nproc)"

echo '========== 固件编译完成 =========='
echo "固件输出目录：$TOPDIR/bin/targets/x86/64"
