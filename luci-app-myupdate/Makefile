#
# Copyright (c) 2026 RodmanWang
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
#
include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI MyUpdate Firmware Manager
LUCI_DESCRIPTION:=GitHub Release based firmware update manager
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +curl +ca-bundle +jsonfilter +coreutils +coreutils-base64 +coreutils-sha256sum +minisign
LUCI_PKGARCH:=all
LUCI_LANG.zh_Hans:=简体中文

# Use a compact UTC build timestamp (YYMMDDHHMMSS) so OPKG sees every
# later MyUpdate build as a newer package without a manually bumped release.
MYUPDATE_PACKAGE_VERSION := $(if $(strip $(MYUPDATE_PACKAGE_VERSION)),$(MYUPDATE_PACKAGE_VERSION),$(shell date -u +%y%m%d%H%M%S))
# Validate the timestamp in the build entry-point scripts before invoking make.
# Keep this package recipe free of shell-based validation during Kconfig dumps.
PKG_VERSION:=$(MYUPDATE_PACKAGE_VERSION)
PKG_RELEASE:=1
# LuCI translation IPKs use PKG_PO_VERSION instead of PKG_VERSION.
# Keep the zh-cn package version identical to the application package.
PKG_PO_VERSION:=$(PKG_VERSION)-r$(PKG_RELEASE)

PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=MyUpdate

# Create the initial UCI file only when it does not already exist. Keeping the
# config out of the package payload prevents opkg from creating .opkg backups
# when an administrator's existing configuration differs from the package
# default. Existing settings are left untouched during install and upgrade.

# Normalize package-owned file modes after live installation. Some generated
# IPKs have arrived with world-writable files, which is unsafe and can break
# services that enforce strict file permissions.
define Package/luci-app-myupdate/postinst
#!/bin/sh

# Normalize permissions in the target root during offline image installation
# and in the live root during a normal package installation.
ROOT="$${IPKG_INSTROOT}"
[ -n "$$ROOT" ] || ROOT=""

chmod 0755 "$$ROOT/etc/init.d/myupdate" || exit 1
[ ! -e "$$ROOT/etc/uci-defaults/90-myupdate" ] || chmod 0755 "$$ROOT/etc/uci-defaults/90-myupdate" || exit 1
[ ! -e "$$ROOT/etc/uci-defaults/99-myupdate-hide-original-backup-update" ] || chmod 0755 "$$ROOT/etc/uci-defaults/99-myupdate-hide-original-backup-update" || exit 1
chmod 0644 "$$ROOT/usr/share/rpcd/ucode/myupdate.uc" || exit 1
chmod 0644 "$$ROOT/usr/share/rpcd/acl.d/luci-app-myupdate.json" || exit 1

if [ ! -e "$$ROOT/etc/config/myupdate" ]; then
	printf "\n    config myupdate 'main'\n    option github_token ''\n    option minisign_public_key ''\n    option repo_owner ''\n    option repo_name ''\n" > "$$ROOT/etc/config/myupdate" || exit 1
elif [ ! -f "$$ROOT/etc/config/myupdate" ]; then
	echo "Refusing to replace non-regular /etc/config/myupdate" >&2
	exit 1
fi
chmod 0600 "$$ROOT/etc/config/myupdate" || exit 1

for script in "$$ROOT"/usr/libexec/myupdate/*.sh; do
	[ -f "$$script" ] || continue
	chmod 0755 "$$script" || exit 1
done

# Image construction only needs the file modes normalized. Runtime migration
# and service management must run only on the live router.
[ -n "$${IPKG_INSTROOT}" ] && exit 0

# Migrate the legacy standalone GitHub Token into the protected UCI config.
if [ -f /etc/myupdate/token ]; then
	if [ -z "$(uci -q get myupdate.main.github_token 2>/dev/null)" ]; then
		LEGACY_TOKEN="$(cat /etc/myupdate/token)" || exit 1
		case "$LEGACY_TOKEN" in ''|*[!A-Za-z0-9_]*) echo "Invalid legacy GitHub Token; leaving it untouched" >&2; exit 1;; esac
		printf "set myupdate.main.github_token='%s'\\ncommit myupdate\\n" "$LEGACY_TOKEN" | uci batch || exit 1
		unset LEGACY_TOKEN
	fi
	rm -f /etc/myupdate/token || exit 1
	rmdir /etc/myupdate 2>/dev/null || true
	chmod 0600 /etc/config/myupdate || exit 1
fi

# Migrate the previous package default (6 hours) to the new default (1 day).
# Preserve any non-default interval explicitly chosen by the administrator.
if [ "$(uci -q get myupdate.main.check_interval 2>/dev/null)" = "21600" ]; then
	uci set myupdate.main.check_interval='86400' && uci commit myupdate || exit 1
fi

# Remove the obsolete downgrade toggle; firmware eligibility is determined by validation, not version ordering.
if uci -q get myupdate.main.allow_downgrade >/dev/null 2>&1; then
	uci -q delete myupdate.main.allow_downgrade && uci commit myupdate || exit 1
fi

# Move the previous package default (04:00) to the new default (03:30).
# Preserve any other schedule explicitly selected by the administrator.
if [ "$(uci -q get myupdate.main.auto_upgrade_time 2>/dev/null)" = "04:00" ]; then
	uci set myupdate.main.auto_upgrade_time='03:30' && uci commit myupdate || exit 1
fi
chmod 0600 /etc/config/myupdate || exit 1

if [ -x /etc/init.d/rpcd ]; then
	/etc/init.d/rpcd restart
fi

# MyUpdate's resident scheduler also consumes queued LuCI task requests.
if [ -x /etc/init.d/myupdate ]; then
	/etc/init.d/myupdate enable || exit 1
	/etc/init.d/myupdate restart || exit 1
fi
exit 0
endef

# This package is kept under package/lean rather than feeds/luci/applications.
# Use TOPDIR so the include resolves correctly from the local package directory.
include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
