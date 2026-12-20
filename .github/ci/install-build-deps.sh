#!/usr/bin/env bash
set -Eeuo pipefail
sudo apt update -y
sudo DEBIAN_FRONTEND=noninteractive apt full-upgrade -y
PACKAGES=(
  ack antlr3 asciidoc autoconf automake autopoint binutils bison build-essential
  bzip2 ccache clang cmake cpio curl device-tree-compiler flex gawk gcc-multilib
  g++-multilib gettext genisoimage git gperf haveged help2man intltool libc6-dev-i386
  libelf-dev libfuse-dev libglib2.0-dev libgmp3-dev libltdl-dev libmpc-dev libmpfr-dev
  libncurses5-dev libncursesw5-dev libpython3-dev libreadline-dev libssl-dev libtool
  llvm lrzsz libnsl-dev ninja-build p7zip p7zip-full patch pkgconf python3
  python3-pyelftools python3-setuptools qemu-utils rsync scons squashfs-tools
  subversion swig texinfo uglifyjs upx-ucl unzip vim wget xmlto xxd xz-utils zlib1g-dev
  ca-certificates file libsodium-dev nodejs npm perl pkg-config python-is-python3 time xsltproc zstd
)
sudo DEBIAN_FRONTEND=noninteractive apt install -y --no-install-recommends "${PACKAGES[@]}"
sudo apt-get clean
sudo rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
echo '========== Ubuntu 24.04 / LEDE 编译依赖安装完成 =========='
git --version
python3 --version
