# SPDX-License-Identifier: Apache-2.0
#
# Wire feed first (see openwrt-feed/README.md and feeds.conf.example):
#   ./scripts/feeds update luci packages usrmanage
#   ./scripts/feeds install luci-app-usrmanage

include $(TOPDIR)/rules.mk

LUCI_TITLE:=User Management
LUCI_DESCRIPTION:=Manage local UNIX users (readonly vs admin/wheel) with operational audit log
# Pin usrmanage so expected-reads 9-set lands with luci-app migrate (#156 skew).
# Version constraints belong in LUCI_EXTRA_DEPENDS (not LUCI_DEPENDS — breaks Kconfig).
LUCI_DEPENDS:=+luci-base +usrmanage +sudo
LUCI_EXTRA_DEPENDS:=usrmanage (>=0.1.18)
LUCI_PKGARCH:=all

PKG_VERSION:=0.1.18
PKG_RELEASE:=1

ifdef SOURCE_DATE_EPOCH
export SOURCE_DATE_EPOCH
endif

# luci.mk uses cp -pR for package sources. Canonicalize only the runtime trees
# so checkout umask/mtime differences cannot change package file metadata. Keep
# the executable bit from the source: rpcd and uci-defaults scripts need it.
# Minifiers can replace generated files after this hook; archive packers use
# SOURCE_DATE_EPOCH for their file timestamps.
define Build/Prepare/luci-app-usrmanage
	set -e; \
	epoch='$(if $(SOURCE_DATE_EPOCH),$(SOURCE_DATE_EPOCH),$(if $(PKG_SOURCE_DATE_EPOCH),$(PKG_SOURCE_DATE_EPOCH),0))'; \
	for tree in '$(PKG_BUILD_DIR)/htdocs' '$(PKG_BUILD_DIR)/root'; do \
		[ ! -d "$$$$tree" ] || { \
			find "$$$$tree" -type d -exec chmod 0755 {} +; \
			find "$$$$tree" -type f -exec sh -c 'for file do if [ -x "$$$$file" ]; then chmod 0755 "$$$$file"; else chmod 0644 "$$$$file"; fi; done' sh {} +; \
			find "$$$$tree" -exec touch -h -d "@$$$$epoch" {} +; \
		}; \
	done
endef

PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=Lucas Albers <lucas.b.albers@gmail.com>

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
