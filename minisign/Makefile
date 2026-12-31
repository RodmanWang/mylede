include $(TOPDIR)/rules.mk

PKG_NAME:=minisign
# The Actions preflight locks the latest stable upstream Release in this file's
# source-revisions.tsv. These defaults are retained for standalone/local builds.
MYLEDE_SOURCE_LOCK ?= /home/ubuntu/source-revisions.tsv
MINISIGN_LOCK_FILE ?= $(MYLEDE_SOURCE_LOCK)
MINISIGN_LOCK_VERSION := $(shell awk -F '\t' '$$1 == "MINISIGN_RELEASE" { print $$3; exit }' "$(MINISIGN_LOCK_FILE)" 2>/dev/null)
MINISIGN_LOCK_HASH := $(shell awk -F '\t' '$$1 == "MINISIGN_RELEASE" { print $$4; exit }' "$(MINISIGN_LOCK_FILE)" 2>/dev/null)

PKG_VERSION:=2.0.1
PKG_RELEASE:=1
# Fallback digest for local builds without an Actions source lock.
PKG_HASH:=7e3667e239d991f4741e2ad5471e789007fdd76bc753a20e9147c942ff47a6fb
# Apply the immutable preflight lock before deriving the source filename and URL.
ifneq ($(strip $(MINISIGN_LOCK_VERSION)),)
ifeq ($(strip $(MINISIGN_LOCK_HASH)),)
$(error Minisign release lock has a version but no SHA-256 digest)
endif
PKG_VERSION:=$(MINISIGN_LOCK_VERSION)
PKG_HASH:=$(MINISIGN_LOCK_HASH)
endif

# Keep a project-prefixed cache filename while downloading the exact upstream tag archive.
PKG_SOURCE:=minisign-$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://github.com/jedisct1/minisign/archive/refs/tags
PKG_SOURCE_URL_FILE:=$(PKG_VERSION).tar.gz

PKG_LICENSE:=ISC
PKG_LICENSE_FILES:=LICENSE
PKG_BUILD_DEPENDS:=libsodium
PKG_INSTALL:=1

include $(INCLUDE_DIR)/package.mk

# The CI runner's host Ninja installation is not reliable; use CMake's
# Unix Makefiles generator for this small package instead.
PKG_USE_NINJA:=0
include $(INCLUDE_DIR)/cmake.mk

define Package/minisign
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Simple tool to sign and verify files
  URL:=https://github.com/jedisct1/minisign
  DEPENDS:=+libsodium
endef

define Package/minisign/description
 Minisign is a simple tool to sign files and verify Ed25519 signatures.
endef

# LEDE's cmake.mk passes CMAKE_STRIP=:, but CMake treats ":" as an executable
# in POST_BUILD commands and generates an invalid ./:: invocation. An empty
# value disables upstream's optional POST_BUILD strip step; package stripping
# remains handled by the normal LEDE package pipeline.
CMAKE_OPTIONS += -DBUILD_STATIC_EXECUTABLES=OFF -DCMAKE_STRIP=

define Package/minisign/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_INSTALL_DIR)/usr/bin/minisign $(1)/usr/bin/minisign
endef

$(eval $(call BuildPackage,minisign))
