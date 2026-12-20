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

echo "========== 第二次：同步包含 OpenClash dev 的全部 feeds =========="
run_feeds_update

echo "========== 记录当前源码版本 =========="
SOURCE_LOCK="${MYLEDE_SOURCE_LOCK:-/home/ubuntu/source-revisions.tsv}"
bash "$SCRIPT_DIR/resolve-local-source-lock.sh" "$TOPDIR" "$SOURCE_LOCK"

# Preserve the local-build lock-file contract and validate the generated rows.
while IFS=
\\t' read -r source_name source_url source_ref source_commit; do
    [[ -n "$source_name" && -n "$source_commit" ]] || continue
    echo "源码锁定：$source_name $source_commit ($source_ref)"
done < "$SOURCE_LOCK"

echo "========== feeds 两阶段更新完成；软件包安装留待个人配置完成后执行 =========="
