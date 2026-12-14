include $(TOPDIR)/rules.mk

PKG_NAME:=rd450x-console
PKG_VERSION:=0.8.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT

include $(INCLUDE_DIR)/package.mk

# The binary is already stripped by the Go release build, and may be UPX-packed.
RSTRIP:=:

define Package/rd450x-console
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Lenovo RD450X remote console
endef

define Build/Compile
endef

define Package/rd450x-console/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) "$(RD450X_CONSOLE_BINARY)" $(1)/usr/bin/rd450x-console
endef

$(eval $(call BuildPackage,rd450x-console))
