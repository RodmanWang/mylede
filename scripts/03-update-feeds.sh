#!/usr/bin/env bash
set -Eeuo pipefail

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
SCRIPT_DIR="${SCRIPT_DIR:-/home/ubuntu/scripts}"
DL_SRC="${DL_SRC:-$TOPDIR/dl}"
MYLEDE_SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"

OPENCLASH_FEED='src-git OpenClash https://github.com/vernesong/OpenClash.git;dev'
OPENCLASH_REPO='https://github.com/vernesong/OpenClash.git'
OPENCLASH_BRANCH='dev'
OPENCLASH_DIR="$TOPDIR/feeds/OpenClash"
FEEDS_CONF="$TOPDIR/feeds.conf.default"
MAX_RETRIES=3
RETRY_DELAY=3

trap 'status=$?; echo "错误：feeds 更新阶段在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

cd "$TOPDIR"
[[ -f "$FEEDS_CONF" ]] || { echo "错误：找不到 feeds 配置文件：$FEEDS_CONF" >&2; exit 1; }
[[ -x "$TOPDIR/scripts/feeds" ]] || { echo "错误：找不到可执行的 scripts/feeds。" >&2; exit 1; }

for cmd in git python3 sleep sed head readlink awk find rm; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "错误：缺少必要命令：$cmd" >&2; exit 127; }
done

reset_all_feeds() {
    local feed_dir repo_root real_dir feed_name
    echo "========== 1. 清理全部 Git feeds 工作树 =========="
    [[ -d "$TOPDIR/feeds" ]] || { echo "feeds 目录尚不存在，跳过旧工作树清理。"; return 0; }
    for feed_dir in "$TOPDIR"/feeds/*; do
        [[ -d "$feed_dir" && ! -L "$feed_dir" ]] || continue
        git -C "$feed_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || continue
        repo_root="$(git -C "$feed_dir" rev-parse --show-toplevel)"
        repo_root="$(cd "$repo_root" && pwd -P)"
        real_dir="$(cd "$feed_dir" && pwd -P)"
        [[ "$repo_root" == "$real_dir" ]] || continue
        feed_name="$(basename "$feed_dir")"
        echo "清理 feed：$feed_name"
        git -C "$feed_dir" reset --hard HEAD
        git -C "$feed_dir" clean -fdx
    done
    echo "Git feeds 工作树清理完成。"
}

configure_openclash_feed() {
    echo "========== 2. 配置唯一的 OpenClash dev Feed =========="
    python3 - "$FEEDS_CONF" "$OPENCLASH_FEED" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
entry = sys.argv[2]
lines = path.read_text(encoding="utf-8").splitlines()
def is_openclash_feed(line):
    fields = line.strip().split()
    return len(fields) >= 2 and fields[1] == "OpenClash"
lines = [line for line in lines if not is_openclash_feed(line)]
lines.append(entry)
path.write_text("\n".join(lines) + "\n", encoding="utf-8")
matches = [line.strip() for line in lines
           if len(line.strip().split()) >= 2 and line.strip().split()[1] == "OpenClash"]
if matches != [entry]:
    raise SystemExit(f"OpenClash Feed 配置不唯一或不正确：{matches!r}")
print(f"已设置：{entry}")
PY
    # 强制从唯一的 dev 声明重新克隆，避免 feeds update 沿用旧 checkout 分支。
    if [[ -e "$OPENCLASH_DIR" || -L "$OPENCLASH_DIR" ]]; then
        echo "删除旧 OpenClash feed checkout，确保按 dev 分支重新克隆。"
        rm -rf -- "$OPENCLASH_DIR"
    fi
}

cleanup_duplicate_packages() {
    local path
    echo "========== 清理官方重复 OpenClash / SmartDNS 软件包 =========="
    local source_paths=(
        "$TOPDIR/feeds/luci/applications/luci-app-openclash"
        "$TOPDIR/feeds/luci/applications/luci-app-smartdns"
        "$TOPDIR/feeds/packages/net/smartdns"
    )
    local link_paths=(
        "$TOPDIR/package/feeds/luci/luci-app-openclash"
        "$TOPDIR/package/feeds/luci/luci-app-smartdns"
        "$TOPDIR/package/feeds/packages/smartdns"
    )
    for path in "${source_paths[@]}"; do
        if [[ -L "$path" ]]; then rm -- "$path"
        elif [[ -d "$path" ]]; then rm -rf -- "$path"
        elif [[ -e "$path" ]]; then echo "错误：官方重复软件包路径不是目录：$path" >&2; return 1
        fi
    done
    for path in "${link_paths[@]}"; do
        if [[ -L "$path" ]]; then rm -- "$path"
        elif [[ -e "$path" ]]; then echo "错误：重复软件包安装路径不是软链接，拒绝删除：$path" >&2; return 1
        fi
    done
    for path in \
        "$TOPDIR/package/smartdns" \
        "$TOPDIR/package/lean/luci-app-smartdns" \
        "$TOPDIR/package/lean/luci-app-myupdate" \
        "$TOPDIR/package/lean/minisign"; do
        [[ -L "$path" && -d "$path" ]] || { echo "错误：本地自定义软件包链接缺失或无效：$path" >&2; return 1; }
    done
}

clean_old_build_artifacts() {
    local root path
    local -a paths=()
    echo "========== 4. 清理 SmartDNS / LuCI / MyUpdate / Minisign 旧产物 =========="
    for root in "$TOPDIR/build_dir" "$TOPDIR/staging_dir"; do
        [[ -d "$root" ]] || continue
        paths=()
        mapfile -d '' -t paths < <(
            find "$root" \
                \( -type d -o -type l \) \
                \( -name 'smartdns' -o -name 'smartdns-*' \
                   -o -name 'luci-app-smartdns' -o -name 'luci-app-smartdns-*' \
                   -o -name 'luci-app-myupdate' -o -name 'luci-app-myupdate-*' \
                   -o -name 'minisign' -o -name 'minisign-*' \) \
                -prune -print0
        )
        for path in "${paths[@]}"; do
            echo "删除构建残留：$path"
            rm -rf -- "$path"
        done
    done
    if [[ -d "$TOPDIR/bin" ]]; then
        find "$TOPDIR/bin" -type f \
            \( -name 'smartdns_*.ipk' -o -name 'luci-app-smartdns_*.ipk' \
               -o -name 'luci-app-myupdate_*.ipk' -o -name 'minisign_*.ipk' \
               -o -name 'minisign-*.ipk' \) -print -delete
    fi
    echo "========== 清理 dl 中对应的软件包下载文件 =========="
    if [[ -d "$DL_SRC" ]]; then
        find "$DL_SRC" -maxdepth 1 -type f \
            \( -name 'smartdns*' -o -name 'luci-app-smartdns*' \
               -o -name 'luci-app-myupdate*' -o -name 'minisign*' \) \
            -print -delete
    else
        echo "下载缓存目录不存在，跳过：$DL_SRC"
    fi
}

run_feeds_update() {
    local attempt=1 status=1
    while (( attempt <= MAX_RETRIES )); do
        echo "========== ./scripts/feeds update -a：第 ${attempt}/${MAX_RETRIES} 次 =========="
        if ./scripts/feeds update -a; then return 0
        else status=$?; echo "警告：feeds update -a 失败，退出码：$status" >&2
        fi
        if (( attempt < MAX_RETRIES )); then
            echo "${RETRY_DELAY} 秒后重试..." >&2
            sleep "$RETRY_DELAY"
        fi
        ((attempt += 1))
    done
    echo "错误：feeds update -a 连续失败三次。" >&2
    return "$status"
}

verify_openclash_feed() {
    local actual_url actual_branch commit version_file version
    [[ -d "$OPENCLASH_DIR/.git" ]] || { echo "错误：OpenClash Feed 未成功克隆：$OPENCLASH_DIR" >&2; return 1; }
    actual_url="$(git -C "$OPENCLASH_DIR" remote get-url origin 2>/dev/null || true)"
    [[ "$actual_url" == "$OPENCLASH_REPO" || "$actual_url" == "git@github.com:vernesong/OpenClash.git" ]] || {
        echo "错误：OpenClash origin 地址不正确：${actual_url:-<empty>}" >&2; return 1;
    }
    actual_branch="$(git -C "$OPENCLASH_DIR" symbolic-ref --quiet --short HEAD || true)"
    [[ "$actual_branch" == "$OPENCLASH_BRANCH" ]] || {
        echo "错误：OpenClash 分支不是 dev，实际：${actual_branch:-detached HEAD}" >&2; return 1;
    }
    version_file="$OPENCLASH_DIR/luci-app-openclash/Makefile"
    [[ -f "$version_file" ]] || { echo "错误：找不到 OpenClash Makefile：$version_file" >&2; return 1; }
    version="$(sed -n 's/^[[:space:]]*PKG_VERSION:=[[:space:]]*//p' "$version_file" | head -n 1)"
    [[ -n "$version" ]] || { echo "错误：无法读取 OpenClash PKG_VERSION。" >&2; return 1; }
    commit="$(git -C "$OPENCLASH_DIR" rev-parse HEAD)"
    echo "OpenClash 校验通过：branch=$actual_branch version=$version commit=$commit"
}

write_source_lock() {
    echo "========== 7. 生成源码版本锁定文件 =========="
    [[ -f "$SCRIPT_DIR/resolve-local-source-lock.sh" ]] || { echo "错误：找不到 resolve-local-source-lock.sh。" >&2; return 1; }
    bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$MYLEDE_SOURCE_LOCK"
    [[ -s "$MYLEDE_SOURCE_LOCK" ]] || { echo "错误：源码版本锁定文件不存在或为空：$MYLEDE_SOURCE_LOCK" >&2; return 1; }
    python3 - "$MYLEDE_SOURCE_LOCK" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
rows = {}
for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
    fields = line.split("\t")
    if len(fields) != 4 or not all(fields):
        raise SystemExit(f"源码锁定文件第 {number} 行格式错误")
    if fields[0] in rows:
        raise SystemExit(f"源码锁定文件存在重复项目：{fields[0]}")
    rows[fields[0]] = fields
required = {"LEDE", "feed:OpenClash", "plugin:smartdns",
            "plugin:smartdns_webui", "plugin:luci_app_smartdns", "MINISIGN_RELEASE"}
missing = sorted(required - rows.keys())
if missing:
    raise SystemExit("源码锁定文件缺少关键项目：" + ", ".join(missing))
print(f"源码锁定校验通过：共 {len(rows)} 项")
PY
    while IFS=$'\t' read -r source_name source_url source_ref source_commit; do
        [[ -n "$source_name" && -n "$source_commit" ]] || continue
        echo "源码锁定：$source_name $source_commit ($source_ref)"
    done < "$MYLEDE_SOURCE_LOCK"
}

reset_all_feeds
configure_openclash_feed
cleanup_duplicate_packages
clean_old_build_artifacts
run_feeds_update

# Feed 更新可能重新检出官方重复软件包，因此更新完成后再清理一次。
cleanup_duplicate_packages
verify_openclash_feed
write_source_lock

echo "========== feeds 更新、清理和源码锁定全部完成 =========="
