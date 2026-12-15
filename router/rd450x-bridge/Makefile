include $(TOPDIR)/rules.mk

PKG_NAME:=rd450x-bridge
PKG_VERSION:=0.1.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Anton Musin <anton@musin.dev>

include $(INCLUDE_DIR)/package.mk

define Package/rd450x-bridge
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Lenovo RD450X console bridge (Lua)
  URL:=https://github.com/anton-musin/rd450x-console
  DEPENDS:=+lua +luasocket +luasec
endef

define Package/rd450x-bridge/description
  Pure-Lua bridge between a Lenovo RD450X AMI MegaRAC BMC (IVTP/ASPEED over TLS)
  and the browser (noVNC + JS decoder) over WebSocket. Browser decodes video.
endef

define Build/Compile
endef

define Package/rd450x-bridge/install
	$(INSTALL_DIR) $(1)/usr/bin $(1)/usr/lib/lua/rd450x $(1)/etc/init.d
	$(INSTALL_BIN) ./bin/rd450x-bridge $(1)/usr/bin/rd450x-bridge
	$(INSTALL_DATA) ./lua/rd450x/*.lua $(1)/usr/lib/lua/rd450x/
	$(INSTALL_BIN) ./init.d/rd450x $(1)/etc/init.d/rd450x
	$(INSTALL_DIR) $(1)/usr/share/rd450x/www
	$(CP) ./www/* $(1)/usr/share/rd450x/www/
endef

# Per-language noVNC locale packages (luci-i18n style). English needs no file;
# each ./locale/<lang>.json becomes rd450x-bridge-i18n-<lang> installed to
# app/locale/<lang>.json, fetched by the browser only for non-English locales.
LOCALES := $(patsubst %.json,%,$(notdir $(wildcard ./locale/*.json)))

# package-name-safe locale code: lowercase, '_' → '-' (pt_BR → pt-br)
i18n_pkg = $(subst _,-,$(shell printf '%s' '$(1)' | tr '[:upper:]' '[:lower:]'))

define I18nPackage
  define Package/rd450x-bridge-i18n-$(call i18n_pkg,$(1))
    SECTION:=utils
    CATEGORY:=Utilities
    TITLE:=RD450X console bridge ($(1) translation)
    DEPENDS:=+rd450x-bridge
  endef
  define Package/rd450x-bridge-i18n-$(call i18n_pkg,$(1))/install
    $$(INSTALL_DIR) $$(1)/usr/share/rd450x/www/app/locale
    $$(INSTALL_DATA) ./locale/$(1).json $$(1)/usr/share/rd450x/www/app/locale/$(1).json
    $$(INSTALL_DIR) $$(1)/usr/lib/lua/luci/i18n
    $$(INSTALL_DATA) ./luci-lmo/rd450x.$(call i18n_pkg,$(1)).lmo $$(1)/usr/lib/lua/luci/i18n/
  endef
endef

$(foreach l,$(LOCALES),$(eval $(call I18nPackage,$(l))))
$(foreach l,$(LOCALES),$(eval $(call BuildPackage,rd450x-bridge-i18n-$(call i18n_pkg,$(l)))))

$(eval $(call BuildPackage,rd450x-bridge))
