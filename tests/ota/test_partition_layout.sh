#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
DEVICE="$ROOT/device"
DISK="$DEVICE/sys/devices/platform/test/block/sda"
mkdir -p "$DEVICE/proc" "$DEVICE/dev" "$DEVICE/sys/class/block" "$DISK/sda1" "$DISK/sda2"
printf '%s\n' '/dev/root /rom squashfs ro,relatime 0 0' > "$DEVICE/proc/mounts"
: > "$DEVICE/dev/root"
: > "$DEVICE/dev/sda2"
mkdir -p "$DEVICE/proc/self" "$DEVICE/sys/dev/block"
printf '%s\n' '31 20 8:2 / /rom ro,relatime - squashfs /dev/root ro' > "$DEVICE/proc/self/mountinfo"
printf '1\n' > "$DISK/sda1/partition"
printf '131072\n' > "$DISK/sda1/size"
printf '2\n' > "$DISK/sda2/partition"
printf '917504\n' > "$DISK/sda2/size"
ln -s "$DISK/sda1" "$DEVICE/sys/class/block/sda1"
ln -s "$DISK/sda2" "$DEVICE/sys/class/block/sda2"
ln -s "$DISK/sda2" "$DEVICE/sys/dev/block/8:2"

CHECK="$GITHUB_WORKSPACE/luci-app-myupdate/root/usr/libexec/myupdate/check-partition-layout.sh"
export MYUPDATE_ROOT="$DEVICE"

# Equal partition sizes are sufficient.
sh "$CHECK" 64 448

# The kernel partition is too small: reject.
if sh "$CHECK" 65 448; then
  echo "Undersized kernel partition was unexpectedly accepted." >&2
  exit 1
fi

# The rootfs partition is too small: reject.
if sh "$CHECK" 64 449; then
  echo "Undersized rootfs partition was unexpectedly accepted." >&2
  exit 1
fi

# The configured 256 MiB / 4096 MiB layout is accepted when the raw
# partition sector counts match the requested sizes exactly.
printf '524288\\n' > "$DISK/sda1/size"
printf '8388608\\n' > "$DISK/sda2/size"
sh "$CHECK" 256 4096

# A raw partition that is even one sector below the requested size is rejected;
# filesystem capacity shown by df(1) is deliberately not part of this check.
printf '524287\\n' > "$DISK/sda1/size"
if sh "$CHECK" 256 4096; then
  echo "Kernel partition below 256 MiB was unexpectedly accepted." >&2
  exit 1
fi
printf '524288\\n' > "$DISK/sda1/size"
printf '8388607\\n' > "$DISK/sda2/size"
if sh "$CHECK" 256 4096; then
  echo "Rootfs partition below 4096 MiB was unexpectedly accepted." >&2
  exit 1
fi

# Both target partitions smaller than the installed partitions are accepted.
printf '131072\\n' > "$DISK/sda1/size"
printf '917504\\n' > "$DISK/sda2/size"
sh "$CHECK" 32 256

echo "x86 partition capacity checks passed."
