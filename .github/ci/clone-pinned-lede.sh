#!/usr/bin/env bash
set -Eeuo pipefail
: "${LEDE_REF:?LEDE_REF must identify the upstream default branch}"
BASE_DIR=/home/ubuntu
TOPDIR="$BASE_DIR/lede"
LEDE_URL="https://github.com/coolsnowwolf/lede.git"
if [[ ! "$LEDE_REF" =~ ^refs/heads/.+ ]]; then
  echo "::error::LEDE_REF 必须是 refs/heads/ 下的分支引用：$LEDE_REF"
  exit 1
fi
LEDE_BRANCH="${LEDE_REF#refs/heads/}"
sudo mkdir -p "$BASE_DIR"
sudo chown "$USER":"$USER" "$BASE_DIR"
rm -rf "$TOPDIR"
git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
  clone --depth=1 --single-branch --branch "$LEDE_BRANCH" "$LEDE_URL" "$TOPDIR"
cd "$TOPDIR"
git remote set-url origin "$LEDE_URL"
echo "已克隆 LEDE 上游分支最新版本：$LEDE_BRANCH"
echo "origin 保持指向真实上游：$(git remote get-url origin)"
