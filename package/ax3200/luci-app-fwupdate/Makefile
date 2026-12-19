#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI firmware update for this build
LUCI_DESCRIPTION:=Checks the GitHub releases of this build, shows a notice on the Overview page \
	and installs a new release from LuCI (System -> Build updates).
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-fs +ucode-mod-uci +curl +ca-bundle

define Package/luci-app-fwupdate/config
config FWUPDATE_NAME
	string "Build name"
	default ""
	help
	  How the build is called in the menu entry, the page title and the Overview notice,
	  e.g. "AX3200 / AX6S". Empty: "Build updates" without a name.

config FWUPDATE_ID
	string "Release id"
	default ""
	help
	  The id in the release tag vX.Y.Z-<id>-rN and in the release file /etc/<id>_release:
	  letters, digits and _. Required: the build stops when it is empty or has other
	  characters.

config FWUPDATE_PROTECTED
	string "Packages never removed"
	default ""
	help
	  Space-separated packages of this build that "Keep my packages" never removes,
	  e.g. "luci-app-tuning".

config FWUPDATE_PACKAGES
	bool "Keep my packages"
	default y
	help
	  Installs the packages a user added back after an update and removes again the
	  packages they removed. Off: the package leaves out the files of this feature.

config FWUPDATE_SUPPORT_URL
	string "Support link"
	default ""
	help
	  The project's support page, shown as one line on the update page until a
	  release.json names another one. Empty: no line.
endef

PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=Dreyk <dreyksmail@gmail.com>
# A change of one of the build values reruns the prepare step (which writes build.json into
# the prepared tree) and rebuilds the package; luci.mk appends its own list to the second one.
PKG_PREPARED_DEPENDS:=CONFIG_FWUPDATE_NAME CONFIG_FWUPDATE_ID \
	CONFIG_FWUPDATE_PROTECTED CONFIG_FWUPDATE_PACKAGES CONFIG_FWUPDATE_SUPPORT_URL
PKG_CONFIG_DEPENDS:=CONFIG_FWUPDATE_NAME CONFIG_FWUPDATE_ID \
	CONFIG_FWUPDATE_PROTECTED CONFIG_FWUPDATE_PACKAGES CONFIG_FWUPDATE_SUPPORT_URL

# The build values /usr/share/fwupdate/build.json that the updater reads at run time, written
# into the prepared root tree right after luci.mk copied it (Build/Prepare/<name> is its hook);
# the standard LuCI install then ships the file. The build stops with a message when the
# repository or the id is empty: the updater cannot work without them.
# The protected list becomes a JSON array in make: the recipe runs twice through make
# expansions, and shell variables with dollar signs would not survive that.
FWUPDATE_PROT_JSON:=$(call qstrip,$(CONFIG_FWUPDATE_PROTECTED))
ifneq ($(FWUPDATE_PROT_JSON),)
FWUPDATE_PROT_JSON:=$(patsubst %,\"%\",$(subst $(space),$(comma),$(FWUPDATE_PROT_JSON)))
endif
FWUPDATE_FEAT_PACKAGES:=$(if $(filter y,$(call qstrip,$(CONFIG_FWUPDATE_PACKAGES))),true,false)
FWUPDATE_SUPPORT:=$(call qstrip,$(CONFIG_FWUPDATE_SUPPORT_URL))

define Build/Prepare/luci-app-fwupdate
	$(INSTALL_DIR) $(PKG_BUILD_DIR)/root/usr/share/fwupdate
	@[ -n "$(call qstrip,$(CONFIG_FWUPDATE_ID))" ] || { \
		echo "luci-app-fwupdate: FWUPDATE_ID (CONFIG_FWUPDATE_ID) is empty; set the build's release id, the vX.Y.Z-<id>-rN part of the release tags." >&2; exit 1; }
	@printf '%s' "$(call qstrip,$(CONFIG_FWUPDATE_ID))" | grep -Eq '^[A-Za-z0-9_]+$$$$' || { \
		echo "luci-app-fwupdate: FWUPDATE_ID (CONFIG_FWUPDATE_ID) may only contain letters, digits and _." >&2; exit 1; }
	@[ -z "$(FWUPDATE_SUPPORT)" ] || printf '%s' "$(FWUPDATE_SUPPORT)" | grep -Eq '^https://[^[:space:]]+$$$$' || { \
		echo "luci-app-fwupdate: FWUPDATE_SUPPORT_URL (CONFIG_FWUPDATE_SUPPORT_URL) must be empty or an https:// URL." >&2; exit 1; }
	printf '{"name":"%s","id":"%s","protected":[%s],"features":{"packages":%s},"support":"%s"}\n' \
		"$(call qstrip,$(CONFIG_FWUPDATE_NAME))" "$(call qstrip,$(CONFIG_FWUPDATE_ID))" \
		"$(FWUPDATE_PROT_JSON)" "$(FWUPDATE_FEAT_PACKAGES)" "$(FWUPDATE_SUPPORT)" \
		> $(PKG_BUILD_DIR)/root/usr/share/fwupdate/build.json
ifeq ($(FWUPDATE_FEAT_PACKAGES),false)
	rm -f $(PKG_BUILD_DIR)/root/usr/libexec/fwupdate-packages \
	      $(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/packages.uc \
	      $(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/packages_api.uc \
	      $(PKG_BUILD_DIR)/htdocs/luci-static/resources/fwupdate/packages.js \
	      $(PKG_BUILD_DIR)/root/etc/uci-defaults/90-fwupdate-packages \
	      $(PKG_BUILD_DIR)/root/lib/upgrade/keep.d/luci-app-fwupdate
endif
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
