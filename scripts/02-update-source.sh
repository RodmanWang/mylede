
#!/usr/bin/env bash
set -Eeuo pipefail

trap 'status=$?; echo "错误：源码更新在第 ${LINENO} 行执行失败（退出码：${status}）。" >&2; exit "$status"' ERR

TOPDIR="${TOPDIR:-/home/ubuntu/lede}"
SMARTDNS_SRC="${SMARTDNS_SRC:-/home/ubuntu/smartdns}"
LUCI_SRC="${LUCI_SRC:-/home/ubuntu/luci-app-smartdns}"
MYUPDATE_SRC="${MYUPDATE_SRC:-/home/ubuntu/luci-app-myupdate}"
DL_SRC="${DL_SRC:-/home/ubuntu/dl}"
FILES_SRC="${FILES_SRC:-/home/ubuntu/files}"

cd "$TOPDIR"

# 04-configure.sh deliberately edits these upstream files and they are reset
# by the next source sync. Refuse to overwrite any other tracked local changes.
check_tracked_modifications() {
    local path
    local -a changed=()
    local allowed=(
        "include/target.mk"
        "target/linux/x86/Makefile"
        "config/Config-images.in"
        "package/base-files/files/bin/config_generate"
    )

    mapfile -t changed < <({ git diff --name-only; git diff --cached --name-only; } | sort -u)
    for path in "${changed[@]}"; do
        case "$path" in
            "include/target.mk"|"target/linux/x86/Makefile"|"config/Config-images.in"|"package/base-files/files/bin/config_generate")
                ;;
            *)
                echo "错误：LEDE 主仓库存在非构建脚本生成的本地修改，拒绝自动覆盖：$path" >&2
                git status --short >&2
                return 1
                ;;
        esac
    done
}

check_tracked_modifications

retry_git() {
    local max_retries=2
    local max_attempts=$((max_retries + 1))
    local delay_seconds=3
    local attempt=1
    local status=0

    while (( attempt <= max_attempts )); do
        echo "Git 操作第 ${attempt}/${max_attempts} 次：$*"

        if "$@"; then
            return 0
        else
            status=$?
            echo "警告：Git 操作失败（退出码：${status}）。" >&2
        fi

        if (( attempt < max_attempts )); then
            echo "${delay_seconds} 秒后重试..." >&2
            sleep "$delay_seconds"
        fi

        ((attempt += 1))
    done

    echo "错误：Git 操作连续尝试 ${max_attempts} 次：$*" >&2
    return "$status"
}

ensure_link() {
    local link="$1"
    local target="$2"
    local required="$3"

    if [[ ! -d "$target" ]]; then
        if [[ "$required" == "yes" ]]; then
            echo "错误：必需的本地源码目录不存在：$target" >&2
            exit 1
        fi

        echo "可选目录不存在，跳过：$target"
        return 0
    fi

    mkdir -p "$(dirname "$link")"

    if [[ -L "$link" ]]; then
        if [[ "$(readlink -f "$link")" == "$target" ]]; then
            echo "软链接正确：$link"
            return 0
        fi

        echo "错误：软链接指向错误位置：$link" >&2
        echo "当前指向：$(readlink "$link")" >&2
        echo "预期指向：$target" >&2
        exit 1
    fi

    if [[ -e "$link" ]]; then
        echo "错误：目标路径已存在，但不是软链接：$link" >&2
        exit 1
    fi

    ln -s "$target" "$link"
    echo "已创建软链接：$link -> $target"
}

echo "========== 2/7 更新 LEDE 主源码 =========="

if ! retry_git git pull; then
    LEDE_UPSTREAM="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
    if [[ -n "$LEDE_UPSTREAM" ]]; then
        LEDE_REMOTE="${LEDE_UPSTREAM%%/*}"
        LEDE_REMOTE_BRANCH="${LEDE_UPSTREAM#*/}"
    else
        LEDE_REMOTE="origin"
        LEDE_REMOTE_HEAD="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
        if [[ -n "$LEDE_REMOTE_HEAD" ]]; then
            LEDE_REMOTE_BRANCH="${LEDE_REMOTE_HEAD#origin/}"
        else
            LEDE_REMOTE_BRANCH="$(git ls-remote --symref "$LEDE_REMOTE" HEAD 2>/dev/null | awk '$1 == "ref:" && $3 == "HEAD" {sub("refs/heads/", "", $2); print $2; exit}')"
            if [[ -z "$LEDE_REMOTE_BRANCH" ]]; then
                LEDE_REMOTE_BRANCH="$(git branch --show-current)"
            fi
        fi
    fi
    [[ -n "$LEDE_REMOTE" && -n "$LEDE_REMOTE_BRANCH" ]] || {
        echo "错误：无法从配置的上游或远程 HEAD 确定 LEDE 同步分支。" >&2
        exit 1
    }
    LEDE_REMOTE_REF="$LEDE_REMOTE/$LEDE_REMOTE_BRANCH"
    echo "警告：git pull 失败，将尝试同步到 $LEDE_REMOTE_REF。"
    echo "注意：git reset --hard 会丢弃 LEDE Git 跟踪文件中的本地未提交修改。"
    echo "注意：git clean -df 会清理未跟踪文件/目录（指定目录已设置排除项）。"

    if retry_git git fetch "$LEDE_REMOTE"; then
        :
    else
        FETCH_STATUS=$?
        echo "错误：初次尝试及 2 次重试后仍无法获取 LEDE 远程仓库。" >&2
        exit "$FETCH_STATUS"
    fi

    git rev-parse --verify "$LEDE_REMOTE_REF" >/dev/null || {
        echo "错误：找不到 $LEDE_REMOTE_REF，停止操作。" >&2
        exit 1
    }

    git reset --hard "$LEDE_REMOTE_REF"

    git clean -df \
        -e /files \
        -e /dl \
        -e /package/smartdns \
        -e /package/lean/luci-app-smartdns \
        -e /package/lean/luci-app-myupdate \
        -e /package/lean/minisign

    ensure_link "$TOPDIR/package/smartdns" "$SMARTDNS_SRC" yes
    ensure_link "$TOPDIR/package/lean/luci-app-smartdns" "$LUCI_SRC" yes
    ensure_link "$TOPDIR/dl" "$DL_SRC" no
    ensure_link "$TOPDIR/files" "$FILES_SRC" no
fi

# 无论 git pull 成功还是执行回退同步，都确保自定义插件软链接存在。
ensure_link "$TOPDIR/package/lean/luci-app-myupdate" "$MYUPDATE_SRC" yes

echo "========== 2/7 LEDE 主源码更新完成 =========="
