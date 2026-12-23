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

echo "========== 使用已安装并配置完成的 feeds 准备固件编译 =========="

# feeds 安装及源码配置完成后再次记录真实版本，供构建元数据和 Release 源码列表使用。
SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"
SCRIPT_DIR="${SCRIPT_DIR:-/home/ubuntu/scripts}"
bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$SOURCE_LOCK"

echo "========== 清理临时配置并重新生成 x86_64 编译配置 =========="

# 01 至 06 号准备脚本已经完成 feeds 和源码配置；这里清理旧临时配置，
# 先显式写入与上游 x86_64 generic 工作流一致的镜像目标，再交由 Kconfig
# 解析依赖并生成完整 .config。分区尺寸仍使用本次 Actions 输入值。
rm -rf -- "$TOPDIR/tmp"
rm -f -- "$TOPDIR/.config"

# 与上游 x86_64 generic 镜像选项一起，明确记录并写入本次 Actions 的分区输入。
echo "写入 Kconfig 初始配置：Kernel 分区 ${KERNEL_PARTSIZE} MiB，Rootfs 分区 ${ROOTFS_PARTSIZE} MiB。"

cat > "$TOPDIR/.config" <<EOF
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_DEVICE_generic=y
CONFIG_GRUB_IMAGES=y
CONFIG_GRUB_EFI_IMAGES=y
CONFIG_TARGET_IMAGES_GZIP=y
CONFIG_TARGET_ROOTFS_SQUASHFS=y
CONFIG_TARGET_KERNEL_PARTSIZE=$KERNEL_PARTSIZE
CONFIG_TARGET_ROOTFS_PARTSIZE=$ROOTFS_PARTSIZE
EOF

make defconfig
[[ -s "$TOPDIR/.config" ]] || {
    echo '错误：make defconfig 未生成 .config' >&2
    exit 1
}

# 按 Actions 输入设置实际分区大小。软件包选择已经由 04-configure.sh 写入
# target/linux/x86/Makefile 的 DEFAULT_PACKAGES，不在这里重复管理。
python3 - "$TOPDIR/.config" <<'PY'
from pathlib import Path
import sys

config = Path(sys.argv[1])
minimal_disabled = '# CONFIG_LIBSODIUM_MINIMAL is not set'
lines = config.read_text(encoding='utf-8').splitlines()
for index, line in enumerate(lines):
    if line.startswith('CONFIG_LIBSODIUM_MINIMAL=') or line == minimal_disabled:
        lines[index] = minimal_disabled
        break
else:
    lines.append(minimal_disabled)

config.write_text('\n'.join(lines) + '\n', encoding='utf-8')
print('已关闭 libsodium 最小化构建，以保留 minisign 所需的 scrypt API。')
PY

# 与 menuconfig 保存配置的非交互等价步骤：让 Kconfig 解析依赖、规范化并回写 .config。
# 后续必须校验最终配置，避免 Kconfig 因依赖/符号不可见而静默丢弃设置。
make defconfig

for entry in \
    "CONFIG_TARGET_x86=y" \
    "CONFIG_TARGET_x86_64=y" \
    "CONFIG_TARGET_x86_64_DEVICE_generic=y" \
    "CONFIG_GRUB_IMAGES=y" \
    "CONFIG_GRUB_EFI_IMAGES=y" \
    "CONFIG_TARGET_IMAGES_GZIP=y" \
    "CONFIG_TARGET_ROOTFS_SQUASHFS=y" \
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
    echo '========== feeds 与 .config 准备完成；正式 make 将从头构建全部依赖 =========='
    exit 0
fi

echo '========== 配置及主机工具检查通过，开始完整固件编译 =========='
JOBS="$(nproc)"
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
    echo "警告：无法读取有效的 Runner CPU 数量，回退到 -j1。" >&2
    JOBS=1
fi
echo "检测到 Runner 可用 CPU 数量：$JOBS，首次编译使用 -j$JOBS -l6。"

if make V=s -j"$JOBS" -l6; then
    echo "并行编译（-j$JOBS -l6）成功。"
else
    FIRST_STATUS=$?
    echo "::warning::并行编译（-j$JOBS -l6）失败，退出码：$FIRST_STATUS。保留以上完整日志，现自动使用 -j1 -l6 V=s 重试。"
    if make -j1 -l6 V=s; then
        echo '串行诊断编译（-j1 -l6 V=s）成功。'
    else
        RETRY_STATUS=$?
        echo "::error::串行诊断编译（-j1 -l6 V=s）也失败，退出码：$RETRY_STATUS。首次并行编译日志仍保留在本次工作流日志中。" >&2
        exit "$RETRY_STATUS"
    fi
fi
echo "固件输出目录：$TOPDIR/bin/targets/x86/64"
