#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：环境检查在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

BASE_DIR="${BASE_DIR:-/home/ubuntu}"
SCRIPT_DIR="${SCRIPT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}"
TOPDIR="${TOPDIR:-$BASE_DIR/lede}"
SMARTDNS_SRC="${SMARTDNS_SRC:-$BASE_DIR/smartdns}"
LUCI_SRC="${LUCI_SRC:-$BASE_DIR/luci-app-smartdns}"
MYUPDATE_SRC="${MYUPDATE_SRC:-$BASE_DIR/luci-app-myupdate}"
MINISIGN_SRC="${MINISIGN_SRC:-$BASE_DIR/minisign}"
DL_SRC="${DL_SRC:-$BASE_DIR/dl}"
FILES_SRC="${FILES_SRC:-$BASE_DIR/files}"
MIN_FREE_GB="${MIN_FREE_GB:-20}"
MIN_FREE_MEMORY_MB="${MIN_FREE_MEMORY_MB:-1024}"

echo "========== 1. 检查编译环境 =========="

[[ -d "$BASE_DIR" && -w "$BASE_DIR" ]] || { echo "错误：基础工作目录不存在或不可写：$BASE_DIR" >&2; exit 1; }
[[ -d "$SCRIPT_DIR" ]] || { echo "错误：脚本目录不存在：$SCRIPT_DIR" >&2; exit 1; }
[[ -f "$TOPDIR/Makefile" ]] || { echo "错误：LEDE 源码目录不存在或缺少 Makefile：$TOPDIR" >&2; exit 1; }
[[ -w "$TOPDIR" ]] || { echo "错误：LEDE 源码目录不可写：$TOPDIR" >&2; exit 1; }

required_commands=(
    git python3 make gcc g++ curl sha256sum tar gzip patch rsync
    find sed awk grep sort head readlink nproc df free
)
for cmd in "${required_commands[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "错误：缺少必要命令：$cmd" >&2; exit 127; }
done

[[ -x "$TOPDIR/scripts/feeds" ]] || { echo "错误：LEDE feeds 管理脚本不存在或不可执行：$TOPDIR/scripts/feeds" >&2; exit 1; }

available_kb="$(df -Pk "$TOPDIR" | awk 'NR == 2 {print $4}')"
[[ "$available_kb" =~ ^[0-9]+$ ]] || { echo "错误：无法读取 LEDE 所在磁盘的可用空间。" >&2; exit 1; }
available_gb=$((available_kb / 1024 / 1024))
echo "LEDE 所在磁盘可用空间：${available_gb} GiB"
if (( available_gb < MIN_FREE_GB )); then
    echo "警告：可用磁盘空间低于建议值 ${MIN_FREE_GB} GiB。" >&2
fi

available_memory_mb="$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)"
if [[ "$available_memory_mb" =~ ^[0-9]+$ ]]; then
    echo "当前可用内存：${available_memory_mb} MiB"
    if (( available_memory_mb < MIN_FREE_MEMORY_MB )); then
        echo "警告：可用内存低于建议值 ${MIN_FREE_MEMORY_MB} MiB，建议降低 JOBS。" >&2
    fi
else
    echo "警告：无法读取可用内存信息。" >&2
fi

ensure_link() {
    local link="$1" target="$2" required="$3"
    if [[ ! -d "$target" ]]; then
        if [[ "$required" == yes ]]; then
            echo "错误：必需的本地源码目录不存在：$target" >&2
            exit 1
        fi
        echo "可选目录不存在，跳过：$target"
        return 0
    fi

    mkdir -p "$(dirname "$link")"
    if [[ -L "$link" ]]; then
        [[ "$(readlink -f "$link")" == "$(readlink -f "$target")" ]] || {
            echo "错误：软链接指向错误位置：$link" >&2
            echo "当前指向：$(readlink "$link")" >&2
            echo "预期指向：$target" >&2
            exit 1
        }
        echo "软链接正确：$link"
        return 0
    fi

    [[ ! -e "$link" ]] || { echo "错误：目标路径已存在且不是软链接：$link" >&2; exit 1; }
    ln -s "$target" "$link"
    echo "已创建软链接：$link -> $target"
}

echo "========== 2. 检查自定义软件包源码及软链接 =========="
ensure_link "$TOPDIR/package/smartdns" "$SMARTDNS_SRC" yes
ensure_link "$TOPDIR/package/lean/luci-app-smartdns" "$LUCI_SRC" yes
ensure_link "$TOPDIR/package/lean/luci-app-myupdate" "$MYUPDATE_SRC" yes
ensure_link "$TOPDIR/package/lean/minisign" "$MINISIGN_SRC" yes
ensure_link "$TOPDIR/dl" "$DL_SRC" no
ensure_link "$TOPDIR/files" "$FILES_SRC" no

echo "========== 1. 环境检查完成 =========="
