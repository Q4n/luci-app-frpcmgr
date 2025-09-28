# Copyright (C) 2016 Openwrt.org
#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for luci-app-frpcmgr
LUCI_DEPENDS:=frpc
LUCI_PKGARCH:=all
PKG_VERSION:=1.0
PKG_RELEASE:=20250928
PKG_MAINTAINER:=Q4n

define Package/luci-app-frpcmgr/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	if [ -x /etc/init.d/frpcmgr ]; then
		/etc/init.d/frpcmgr enable
	fi
}
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
