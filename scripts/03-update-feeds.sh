#!/usr/bin/env bash
set -Eeuo pipefail

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
SCRIPT_DIR="${SCRIPT_DIR:-/home/ubuntu/scripts}"

OPENCLASH_FEED='src-git OpenClash https://github.com/vernesong/OpenClash.git;dev'
OPENCLASH_REPO='https://github.com/vernesong/OpenClash.git'
OPENCLASH_BRANCH='dev'
OPENCLASH_DIR="$TOPDIR/feeds/OpenClash"

FEEDS_CONF="$TOPDIR/feeds.conf.default"
MAX_RETRIES=3
RETRY_DELAY=3

trap 'status=$?; echo "错误：feeds 更新脚本在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

cd "$TOPDIR"

[[ -f "$FEEDS_CONF" ]] || {
    echo "错误：找不到 feeds 配置文件：$FEEDS_CONF" >&2
    exit 1
}

for cmd in git python3 sleep sed head readlink awk; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "错误：缺少必要命令：$cmd" >&2
        exit 127
    }
done

[[ -x "$TOPDIR/scripts/feeds" ]] || {
    echo "错误：找不到可执行的 scripts/feeds。" >&2
    exit 1
}

# ------------------------------------------------------------
# 1. 更新 feeds.conf.default，确保 OpenClash 唯一指向 dev
# ------------------------------------------------------------

echo "========== 1. 配置 OpenClash dev feed =========="

python3 - "$FEEDS_CONF" "$OPENCLASH_FEED" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
entry = sys.argv[2]
lines = path.read_text(encoding="utf-8").splitlines()

def is_openclash_feed(line):
    fields = line.strip().split()
    return len(fields) >= 2 and fields[1] == "OpenClash"

# 删除所有旧的 OpenClash 声明，再添加唯一的 dev 声明。
lines = [line for line in lines if not is_openclash_feed(line)]
lines.append(entry)

path.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"feeds.conf.default 已配置唯一 OpenClash 声明：{entry}")
PY

# ------------------------------------------------------------
# 2. 清理所有 Git feed 工作树中的本地内容，再更新全部 feeds
# ------------------------------------------------------------

reset_all_feeds() {
    local feed_dir
    local feed_name
    local repo_root
    local real_dir

    echo "========== 清理所有 Git feeds 的本地修改 =========="

    [[ -d "$TOPDIR/feeds" ]] || return 0

    for feed_dir in "$TOPDIR"/feeds/*; do
        [[ -d "$feed_dir" ]] || continue
        [[ ! -L "$feed_dir" ]] || continue

        if ! git -C "$feed_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            continue
        fi

        repo_root="$(git -C "$feed_dir" rev-parse --show-toplevel)"
        real_dir="$(cd "$feed_dir" && pwd -P)"

        # 只处理 feeds 目录下的独立仓库，不处理嵌套仓库。
        [[ "$repo_root" == "$real_dir" ]] || continue

        feed_name="$(basename "$feed_dir")"
        echo "清理 feed：$feed_name"

        # 丢弃已跟踪文件修改、暂存修改。
        git -C "$feed_dir" reset --hard HEAD

        # 删除未跟踪文件、目录以及 .gitignore 忽略文件。
        git -C "$feed_dir" clean -fdx
    done

    echo "所有 Git feed 工作树清理完成。"
}

run_feeds_update() {
    local attempt=1
    local status=0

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

reset_all_feeds
run_feeds_update

# ------------------------------------------------------------
# 3. 校验 OpenClash 仓库地址、dev 分支和 PKG_VERSION
# ------------------------------------------------------------

verify_openclash_feed() {
    local actual_branch
    local actual_url
    local version_file
    local version
    local commit

    [[ -d "$OPENCLASH_DIR/.git" ]] || {
        echo "错误：OpenClash feed 未成功克隆：$OPENCLASH_DIR" >&2
        return 1
    }

    actual_url="$(git -C "$OPENCLASH_DIR" remote get-url origin 2>/dev/null || true)"
    [[ "$actual_url" == "$OPENCLASH_REPO" ||
       "$actual_url" == "git@github.com:vernesong/OpenClash.git" ]] || {
        echo "错误：OpenClash origin 地址不正确：${actual_url:-<empty>}" >&2
        return 1
    }

    actual_branch="$(git -C "$OPENCLASH_DIR" symbolic-ref --quiet --short HEAD || true)"
    [[ "$actual_branch" == "$OPENCLASH_BRANCH" ]] || {
        echo "错误：OpenClash 分支错误，预期 $OPENCLASH_BRANCH，实际：${actual_branch:-detached HEAD}" >&2
        return 1
    }

    version_file="$OPENCLASH_DIR/luci-app-openclash/Makefile"
    [[ -f "$version_file" ]] || {
        echo "错误：找不到 OpenClash Makefile：$version_file" >&2
        return 1
    }

    version="$(sed -n 's/^[[:space:]]*PKG_VERSION:=[[:space:]]*//p' "$version_file" | head -n 1)"
    [[ -n "$version" ]] || {
        echo "错误：无法读取 OpenClash PKG_VERSION。" >&2
        return 1
    }

    commit="$(git -C "$OPENCLASH_DIR" rev-parse HEAD)"

    echo "OpenClash feed 校验通过："
    echo "  仓库：$actual_url"
    echo "  分支：$actual_branch"
    echo "  版本：$version"
    echo "  Commit：$commit"
}

echo "========== 3. 校验 OpenClash feed =========="
verify_openclash_feed
OPENCLASH_VERSION="$(sed -n 's/^[[:space:]]*PKG_VERSION:=[[:space:]]*//p' "$OPENCLASH_DIR/luci-app-openclash/Makefile" | head -n 1)"

# ------------------------------------------------------------
# 保留 MyLEDE 原有源码版本锁定功能
# ------------------------------------------------------------

echo "========== 记录当前源码版本 =========="

SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"

bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$SOURCE_LOCK"

while IFS=$'\t' read -r source_name source_url source_ref source_commit; do
    [[ -n "$source_name" && -n "$source_commit" ]] || continue
    echo "源码锁定：$source_name $source_commit ($source_ref)"
done < "$SOURCE_LOCK"

# ------------------------------------------------------------
# 4. 删除 LEDE 自带的重复 OpenClash / SmartDNS 源码和旧链接
# ------------------------------------------------------------

echo "========== 4. 删除官方重复 OpenClash 和 SmartDNS =========="

UPSTREAM_OC="$TOPDIR/feeds/luci/applications/luci-app-openclash"
UPSTREAM_SMARTDNS_LUCI="$TOPDIR/feeds/luci/applications/luci-app-smartdns"
UPSTREAM_SMARTDNS="$TOPDIR/feeds/packages/net/smartdns"

UPSTREAM_OC_LINK="$TOPDIR/package/feeds/luci/luci-app-openclash"
UPSTREAM_SMARTDNS_LUCI_LINK="$TOPDIR/package/feeds/luci/luci-app-smartdns"
UPSTREAM_SMARTDNS_LINK="$TOPDIR/package/feeds/packages/smartdns"

for path in \
    "$UPSTREAM_OC" \
    "$UPSTREAM_SMARTDNS_LUCI" \
    "$UPSTREAM_SMARTDNS"; do
    if [[ -L "$path" ]]; then
        rm -- "$path"
    elif [[ -d "$path" ]]; then
        rm -rf -- "$path"
    elif [[ -e "$path" ]]; then
        echo "错误：官方源码路径不是目录：$path" >&2
        exit 1
    fi
done

for path in \
    "$UPSTREAM_OC_LINK" \
    "$UPSTREAM_SMARTDNS_LUCI_LINK" \
    "$UPSTREAM_SMARTDNS_LINK"; do
    if [[ -L "$path" ]]; then
        rm -- "$path"
    elif [[ -e "$path" ]]; then
        echo "错误：重复包安装路径不是软链接：$path" >&2
        exit 1
    fi
done

# ------------------------------------------------------------
# 5. 刷新受影响的官方 feed 索引
# ------------------------------------------------------------

echo "========== 5. 刷新 luci / packages feed 索引 =========="

./scripts/feeds update -i luci packages

# ------------------------------------------------------------
# 6. 安装全部 feeds，再单独安装 OpenClash
# ------------------------------------------------------------

echo "========== 6. 安装所有 feeds 软件包 =========="

./scripts/feeds install -a

echo "========== 单独安装 OpenClash dev feed =========="

./scripts/feeds install -p OpenClash luci-app-openclash

# ------------------------------------------------------------
# 7. 最终校验 OpenClash 和 SmartDNS 安装结果
# ------------------------------------------------------------

echo "========== 7. 最终校验 =========="

OPENCLASH_PACKAGE="$TOPDIR/package/feeds/OpenClash/luci-app-openclash"
DUPLICATE_OPENCLASH_PACKAGE="$TOPDIR/package/feeds/luci/luci-app-openclash"

# OpenClash dev feed 源码必须存在。
[[ -d "$OPENCLASH_DIR/luci-app-openclash" ]] || {
    echo "错误：OpenClash dev feed 软件包目录不存在。" >&2
    exit 1
}

# OpenClash 安装链接必须存在。
[[ -L "$OPENCLASH_PACKAGE" ]] || {
    echo "错误：OpenClash dev feed 安装链接不存在：$OPENCLASH_PACKAGE" >&2
    exit 1
}

EXPECTED_OPENCLASH_PATH="$(readlink -f "$OPENCLASH_DIR/luci-app-openclash")"
ACTUAL_OPENCLASH_PATH="$(readlink -f "$OPENCLASH_PACKAGE")"

[[ -n "$EXPECTED_OPENCLASH_PATH" &&
   "$ACTUAL_OPENCLASH_PATH" == "$EXPECTED_OPENCLASH_PATH" ]] || {
    echo "错误：OpenClash 安装链接来源不正确。" >&2
    echo "预期：$EXPECTED_OPENCLASH_PATH" >&2
    echo "实际：$ACTUAL_OPENCLASH_PATH" >&2
    exit 1
}

# 官方 OpenClash 安装链接必须不存在。
[[ ! -e "$DUPLICATE_OPENCLASH_PACKAGE" &&
   ! -L "$DUPLICATE_OPENCLASH_PACKAGE" ]] || {
    echo "错误：LEDE luci feed 中仍存在重复 OpenClash 安装链接。" >&2
    exit 1
}

# 官方 SmartDNS 两个安装链接必须不存在。
for path in \
    "$UPSTREAM_SMARTDNS_LUCI_LINK" \
    "$UPSTREAM_SMARTDNS_LINK"; do
    [[ ! -e "$path" && ! -L "$path" ]] || {
        echo "错误：官方 SmartDNS 安装链接仍然存在：$path" >&2
        exit 1
    }
done

# 最终再次校验 OpenClash 仓库地址、分支和版本。
verify_openclash_feed

INSTALLED_OPENCLASH_VERSION="$(sed -n 's/^[[:space:]]*PKG_VERSION:=[[:space:]]*//p' "$OPENCLASH_PACKAGE/Makefile" | head -n 1)"

[[ "$INSTALLED_OPENCLASH_VERSION" == "$OPENCLASH_VERSION" ]] || {
    echo "错误：最终 OpenClash 版本与 feed 版本不一致。" >&2
    echo "feed：$OPENCLASH_VERSION" >&2
    echo "安装：${INSTALLED_OPENCLASH_VERSION:-未知}" >&2
    exit 1
}

echo "最终 OpenClash 包校验通过："
echo "  来源：$ACTUAL_OPENCLASH_PATH"
echo "  版本：$INSTALLED_OPENCLASH_VERSION"

echo "官方重复安装链接检查通过："
echo "  官方 OpenClash：不存在"
echo "  官方 luci-app-smartdns：不存在"
echo "  官方 smartdns：不存在"

echo "========== feeds 同步、去重及软件包安装全部完成 =========="
