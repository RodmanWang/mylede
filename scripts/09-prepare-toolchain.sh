#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：工具链准备在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
TOOLCHAIN="${TOOLCHAIN:?TOOLCHAIN cache output is required}"
CACHE_HIT="${CACHE_HIT:-false}"
CACHE_VALID="${CACHE_VALID:-false}"
cd "$TOPDIR"

run_make_goal() {
    local goal="$1"
    echo "========== 准备构建依赖：$goal =========="
    make -j4 "$goal" || make -j1 V=s "$goal"
}

if [[ "$CACHE_HIT" == "true" && "$CACHE_VALID" == "true" ]]; then
    echo "host tools 与交叉工具链缓存已通过校验，跳过工具链构建。"
else
    echo "缓存未命中或未通过校验，按上游流程下载依赖并构建工具链。"
    run_make_goal tools/flock/compile
    run_make_goal tools/download
    run_make_goal toolchain/download
fi

# Package and target source archives are needed on cache hits as well.
run_make_goal package/download
run_make_goal target/download

if [[ "$CACHE_HIT" != "true" || "$CACHE_VALID" != "true" ]]; then
    stamp="$TOPDIR/staging_dir/$TOOLCHAIN/stamp/.toolchain_compile"
    JOBS="$(nproc)"
    if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
        echo "警告：无法读取有效的 Runner CPU 数量，回退到 -j1。" >&2
        JOBS=1
    fi
    echo "检测到 Runner 可用 CPU 数量：$JOBS，工具链 stamp 首次编译使用 -j$JOBS -l6。"

    if make -j"$JOBS" -l6 "$stamp"; then
        echo "工具链 stamp 并行编译（-j$JOBS -l6）成功。"
    else
        FIRST_STATUS=$?
        echo "::warning::工具链 stamp 并行编译（-j$JOBS -l6）失败，退出码：$FIRST_STATUS。保留以上完整日志，现自动使用 -j1 -l6 V=s 重试。"
        if make -j1 -l6 V=s "$stamp"; then
            echo "工具链 stamp 串行诊断编译（-j1 -l6 V=s）成功。"
        else
            RETRY_STATUS=$?
            echo "::error::工具链 stamp 串行诊断编译（-j1 -l6 V=s）也失败，退出码：$RETRY_STATUS。首次并行编译日志仍保留在本次工作流日志中。" >&2
            exit "$RETRY_STATUS"
        fi
    fi
fi

python3 "$GITHUB_WORKSPACE/.github/ci/toolchain-cache.py" validate
echo "========== host tools 与交叉编译工具链准备、验证完成 =========="
