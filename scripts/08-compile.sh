#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：固件编译在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR
TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
cd "$TOPDIR"
echo '========== 配置及主机工具检查通过，开始完整固件编译 =========='
make V=s -j"$(nproc)"
echo '========== 固件编译完成 =========='
echo "固件输出目录：$TOPDIR/bin/targets/x86/64"
