#!/usr/bin/env bash
set -Eeuo pipefail
trap 'status=$?; echo "错误：主控脚本在第 \${LINENO} 行执行失败（退出码：\${status}），已停止后续操作。" >&2; exit "$status"' ERR

BASE_DIR="\${BASE_DIR:-/home/ubuntu}"
TOPDIR="\${TOPDIR:-$BASE_DIR/lede}"
SCRIPT_DIR="\${SCRIPT_DIR:-$BASE_DIR/scripts}"
SMARTDNS_SRC="\${SMARTDNS_SRC:-$BASE_DIR/smartdns}"
LUCI_SRC="\${LUCI_SRC:-$BASE_DIR/luci-app-smartdns}"
MYUPDATE_SRC="\${MYUPDATE_SRC:-$BASE_DIR/luci-app-myupdate}"
MINISIGN_SRC="\${MINISIGN_SRC:-$BASE_DIR/minisign}"
DL_SRC="\${DL_SRC:-$BASE_DIR/dl}"
FILES_SRC="\${FILES_SRC:-$BASE_DIR/files}"
JOBS="\${JOBS:-$(nproc)}"
KERNEL_VERSION="\${KERNEL_VERSION:-}"
CHANGE_LAN_IP="\${CHANGE_LAN_IP:-false}"
LAN_IP="\${LAN_IP:-192.168.1.1}"
KERNEL_PARTSIZE="\${KERNEL_PARTSIZE:-256}"
ROOTFS_PARTSIZE="\${ROOTFS_PARTSIZE:-4096}"
MYLEDE_SOURCE_LOCK="\${MYLEDE_SOURCE_LOCK:-$BASE_DIR/source-revisions.tsv}"

export BASE_DIR TOPDIR SCRIPT_DIR
export SMARTDNS_SRC LUCI_SRC MYUPDATE_SRC MINISIGN_SRC DL_SRC FILES_SRC
export JOBS KERNEL_VERSION CHANGE_LAN_IP LAN_IP KERNEL_PARTSIZE ROOTFS_PARTSIZE
export MYLEDE_SOURCE_LOCK

[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || {
    echo "错误：JOBS 必须是正整数，当前值：$JOBS" >&2
    exit 1
}

run_step() {
    local script="$1"
    local script_name
    script_name="$(basename "$script")"
    [[ -f "$script" ]] || {
        echo "错误：找不到阶段脚本：$script" >&2
        exit 1
    }
    echo
    echo "=================================================="
    echo "开始执行：$script_name"
    echo "=================================================="
    bash "$script"
    echo "完成：$script_name"
}

echo
echo "##################################################"
echo "#             MyLEDE 固件编译开始                #"
echo "##################################################"
echo "LEDE 目录：$TOPDIR"
echo "脚本目录：$SCRIPT_DIR"
echo "编译线程：$JOBS"
echo "源码锁定文件：$MYLEDE_SOURCE_LOCK"

run_step "$SCRIPT_DIR/01-check-env.sh"
run_step "$SCRIPT_DIR/02-update-source.sh"
run_step "$SCRIPT_DIR/03-update-feeds.sh"
run_step "$SCRIPT_DIR/04-configure.sh"

echo
echo "##################################################"
echo "#             MyLEDE 固件编译完成                #"
echo "##################################################"
echo "固件输出目录：$TOPDIR/bin/targets/x86/64"
echo "源码版本锁定文件：$MYLEDE_SOURCE_LOCK"
