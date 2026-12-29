#!/usr/bin/env bash
set -Eeuo pipefail

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
SCRIPT_DIR="${SCRIPT_DIR:-/home/ubuntu/scripts}"
OPENCLASH_FEED='src-git OpenClash https://github.com/vernesong/OpenClash.git;dev'
FEEDS_CONF="$TOPDIR/feeds.conf.default"
MAX_RETRIES=3
RETRY_DELAY=3

trap 'status=$?; echo "错误：feeds 更新脚本在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR
cd "$TOPDIR"
[[ -f "$FEEDS_CONF" ]] || { echo "错误：找不到 feeds 配置文件：$FEEDS_CONF" >&2; exit 1; }

run_feeds_update() {
    local attempt=1 status=0
    while (( attempt <= MAX_RETRIES )); do
        echo "========== feeds update -a：第 ${attempt}/${MAX_RETRIES} 次 =========="
        if ./scripts/feeds update -a; then
            return 0
        else
            status=$?
            echo "警告：feeds update -a 失败，退出码：$status" >&2
        fi
        if (( attempt < MAX_RETRIES )); then
            sleep "$RETRY_DELAY"
        fi
        ((attempt += 1))
    done
    return "$status"
}

echo "========== 第一次：同步 LEDE 原有 feeds =========="
run_feeds_update

echo "========== 添加 OpenClash dev feed =========="
python3 - "$FEEDS_CONF" "$OPENCLASH_FEED" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
entry = sys.argv[2].encode()
data = path.read_bytes()
lines = data.splitlines()
# Keep exactly one MyLEDE-managed OpenClash declaration.
lines = [line for line in lines if not line.lstrip().startswith(b"src-git OpenClash ")]
lines.append(entry)
path.write_bytes(b"\n".join(lines) + b"\n")
print("feeds.conf.default 已配置 OpenClash dev。")
PY

echo "========== 清理可能残留的旧 OpenClash feed 工作树 =========="
# feeds update does not switch an existing Git checkout to a newly configured
# branch: it runs git pull in the checkout's current branch. Remove the old
# checkout so the ;dev declaration is honored by a fresh --branch dev clone.
rm -rf -- "$TOPDIR/feeds/OpenClash"

echo "========== 第二次：同步包含 OpenClash dev 的全部 feeds =========="
run_feeds_update

echo "========== 校验 OpenClash 确实来自 dev 分支 =========="
OPENCLASH_DIR="$TOPDIR/feeds/OpenClash"
[[ -d "$OPENCLASH_DIR/.git" ]] || {
    echo "错误：OpenClash feed 未成功克隆：$OPENCLASH_DIR" >&2
    exit 1
}
OPENCLASH_BRANCH="$(git -C "$OPENCLASH_DIR" symbolic-ref --quiet --short HEAD || true)"
[[ "$OPENCLASH_BRANCH" == "dev" ]] || {
    echo "错误：OpenClash feed 分支错误，预期 dev，实际：${OPENCLASH_BRANCH:-detached HEAD}" >&2
    exit 1
}
OPENCLASH_VERSION="$(sed -n 's/^[[:space:]]*PKG_VERSION:=[[:space:]]*//p' "$OPENCLASH_DIR/luci-app-openclash/Makefile" | head -n 1)"
[[ -n "$OPENCLASH_VERSION" ]] || {
    echo "错误：无法从 OpenClash dev Makefile 读取 PKG_VERSION。" >&2
    exit 1
}
echo "OpenClash feed 校验通过：branch=$OPENCLASH_BRANCH version=$OPENCLASH_VERSION commit=$(git -C "$OPENCLASH_DIR" rev-parse HEAD)"

echo "========== 记录当前源码版本 =========="
SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"
bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$SOURCE_LOCK"

# Preserve the local-build lock-file contract and validate the generated rows.
while IFS=$'\t' read -r source_name source_url source_ref source_commit; do
    [[ -n "$source_name" && -n "$source_commit" ]] || continue
    echo "源码锁定：$source_name $source_commit ($source_ref)"
done < "$SOURCE_LOCK"

echo "========== 移除官方 feed 中重复的 OpenClash 和 SmartDNS =========="
for path in \
    "$TOPDIR/feeds/luci/applications/luci-app-openclash" \
    "$TOPDIR/feeds/luci/applications/luci-app-smartdns" \
    "$TOPDIR/feeds/packages/net/smartdns"; do
    if [[ -L "$path" ]]; then
        rm -- "$path"
    elif [[ -d "$path" ]]; then
        rm -rf -- "$path"
    elif [[ -e "$path" ]]; then
        echo "错误：官方源码路径不是目录：$path" >&2
        exit 1
    fi
done

echo "========== 删除源码后重新生成官方 feeds 索引 =========="
# Removing a package directory does not invalidate feeds/*.index. Rebuild
# these indexes before install -a, otherwise stale metadata can recreate
# links to package directories that have already been removed.
./scripts/feeds update -i luci packages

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

echo "========== 安装全部 feeds 软件包 =========="
./scripts/feeds install -a

echo "========== 强制将 OpenClash 安装来源指定为 OpenClash dev feed =========="
./scripts/feeds install -p OpenClash luci-app-openclash

echo "========== 校验最终安装的 OpenClash 包来源 =========="
OPENCLASH_PACKAGE="$TOPDIR/package/feeds/OpenClash/luci-app-openclash"
DUPLICATE_OPENCLASH_PACKAGE="$TOPDIR/package/feeds/luci/luci-app-openclash"
[[ ! -e "$DUPLICATE_OPENCLASH_PACKAGE" && ! -L "$DUPLICATE_OPENCLASH_PACKAGE" ]] || {
    echo "错误：LEDE luci feed 中仍存在重复的 OpenClash 安装项：$DUPLICATE_OPENCLASH_PACKAGE" >&2
    exit 1
}
[[ -L "$OPENCLASH_PACKAGE" ]] || {
    echo "错误：OpenClash dev feed 安装结果不是预期的软链接：$OPENCLASH_PACKAGE" >&2
    exit 1
}
EXPECTED_OPENCLASH_PATH="$(readlink -f "$OPENCLASH_DIR/luci-app-openclash")"
ACTUAL_OPENCLASH_PATH="$(readlink -f "$OPENCLASH_PACKAGE")"
[[ -n "$EXPECTED_OPENCLASH_PATH" && "$ACTUAL_OPENCLASH_PATH" == "$EXPECTED_OPENCLASH_PATH" ]] || {
    echo "错误：最终 OpenClash 包来源不正确。" >&2
    echo "预期：$EXPECTED_OPENCLASH_PATH" >&2
    echo "实际：$ACTUAL_OPENCLASH_PATH" >&2
    exit 1
}
INSTALLED_OPENCLASH_VERSION="$(sed -n 's/^[[:space:]]*PKG_VERSION:=[[:space:]]*//p' "$OPENCLASH_PACKAGE/Makefile" | head -n 1)"
[[ "$INSTALLED_OPENCLASH_VERSION" == "$OPENCLASH_VERSION" ]] || {
    echo "错误：最终 OpenClash 版本与 dev feed 不一致，预期：$OPENCLASH_VERSION，实际：${INSTALLED_OPENCLASH_VERSION:-未知}" >&2
    exit 1
}
echo "最终 OpenClash 包校验通过：feed=OpenClash source=$ACTUAL_OPENCLASH_PATH version=$INSTALLED_OPENCLASH_VERSION"

echo "========== feeds 两阶段更新、去重及软件包安装完成 =========="
