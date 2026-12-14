include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-rd450x
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Anton Musin <anton@musin.dev>

LUCI_TITLE:=RD450X Console (BMC profiles)
LUCI_DEPENDS:=+luci-compat +rpcd +ubus +rd450x-console
LUCI_PKGARCH:=all

define Package/luci-app-rd450x/conffiles
/etc/config/rd450x
endef

include $(TOPDIR)/feeds/luci/luci.mk
