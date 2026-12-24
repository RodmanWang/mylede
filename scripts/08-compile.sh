#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：固件编译在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR
TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
cd "$TOPDIR"
echo '========== 配置及主机工具检查通过，开始完整固件编译 =========='
JOBS="$(nproc)"
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
    echo "警告：无法读取有效的 Runner CPU 数量，回退到 -j1。" >&2
    JOBS=1
fi
echo "检测到 Runner 可用 CPU 数量：$JOBS，首次编译使用 -j$JOBS -l6。"

# On a cache miss, prepare only the compatible host tools and cross toolchain
# before package builds add unrelated host tools or target libraries.
# Local VMware builds without the Actions cache environment keep the old path.
if [[ "${TOOLCHAIN_CACHE_HIT:-false}" != "true" \
      && -n "${TOOLCHAIN_CACHE_TOOLCHAIN:-}" \
      && -n "${TOOLCHAIN_CACHE_ASSET:-}" \
      && -n "${RUNNER_TEMP:-}" \
      && -n "${GITHUB_WORKSPACE:-}" ]]; then
    python3 "$GITHUB_WORKSPACE/.github/ci/lede-toolchain-cache.py" \
        stage "$TOOLCHAIN_CACHE_TOOLCHAIN" "$TOOLCHAIN_CACHE_ASSET"
fi

# The private build reuses the public build tree after regenerating .config/tmp.
# Rebuild the boot-critical userspace components against the current private
# configuration and staged toolchain before the full firmware make. This is
# opt-in so the public build path and local builds remain unchanged.
if [[ "${MYLEDE_FORCE_CORE_REBUILD:-0}" == "1" ]]; then
    echo "========== 强制重建私有固件启动核心组件（libubox / ubus / procd） =========="
    make -B V=s \
        package/libs/libubox/compile \
        package/system/ubus/compile \
        package/system/procd/compile
fi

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
