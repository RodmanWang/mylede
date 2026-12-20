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
    make -j24 "$goal" || make -j1 V=s "$goal"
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
    make -j"$(nproc)" -l"$(($(nproc) + 2))" "$stamp" || make -j1 V=s "$stamp"
fi

python3 "$GITHUB_WORKSPACE/.github/ci/toolchain-cache.py" validate
echo "========== host tools 与交叉编译工具链准备、验证完成 =========="
