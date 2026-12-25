#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI firmware update for this build
LUCI_DESCRIPTION:=Checks the GitHub releases of this build, shows a notice on the Overview page \
	and installs a new release from LuCI (Build updates).
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-fs +ucode-mod-uci +curl +ca-bundle +FWUPDATE_SELF_UPDATE:usign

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

config FWUPDATE_MENU
	string "Top-level menu title"
	default ""
	help
	  Title of the build's own top-level LuCI menu that holds the update page
	  "Build updates" (admin/<id>), e.g. "Archer A5 / C50 v4". Empty: no menu
	  of its own, the page stays under System as admin/system/fwupdate.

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
	  The project's support page, shown as a line with a button on the update page
	  until a release.json names another one. Empty: no line.

config FWUPDATE_SELF_UPDATE
	bool "Updater takes the signed package of new releases"
	default y
	help
	  The router takes the updater package of a new release, checks its signature
	  and file hashes and runs its code instead of the built-in copy. Off: the
	  image installs no self-update module, no keys and no loader, and the
	  launchers and the page use the built-in code only.

config FWUPDATE_CACHE
	bool "Keep the verified updater package across reboots"
	default y
	depends on FWUPDATE_SELF_UPDATE
	help
	  The verified updater package is kept in the overlay and checked again at
	  boot, so a reboot without a connection keeps the active package. Off: the
	  package lives in /tmp only and a reboot returns to the built-in code.

config FWUPDATE_ROLLBACK_MIN
	string "Lowest release for rollback"
	default ""
	help
	  The oldest release tag rollback may offer when release.json names no
	  rollback_min, e.g. "v25.12.7-a5v4-r1" (vX.Y.Z-<id>-rN). Empty and no
	  rollback_min in release.json: no rollback is offered. The value also
	  goes into the updater package, for images whose build.json predates
	  this option.

config FWUPDATE_MEMCHECK
	bool "Memory test for low-RAM routers"
	default n
	help
	  Checks MemAvailable for the image plus 6 MiB after dropping the clean page
	  cache, waiting up to 60 s, instead of df's free space in /tmp (which is a
	  tmpfs of half the RAM on routers with 64 MiB). For updates and rollbacks.
	  Off: df, as before.

config FWUPDATE_PUBKEYS
	string "Public keys of the updater package"
	default ""
	help
	  At most two public keys (working and spare), separated by spaces, each the
	  base64 line of a usign -G .pub file. Empty: a warning, the image accepts no
	  updater package and runs its built-in code.
endef

PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=Dreyk <dreyksmail@gmail.com>
PKG_BUILD_DEPENDS:=usign/host
# A change of one of the build values reruns the prepare step (which writes build.json into
# the prepared tree) and rebuilds the package; luci.mk appends its own list to the second one.
PKG_PREPARED_DEPENDS:=CONFIG_FWUPDATE_NAME CONFIG_FWUPDATE_ID CONFIG_FWUPDATE_MENU \
	CONFIG_FWUPDATE_PROTECTED CONFIG_FWUPDATE_PACKAGES CONFIG_FWUPDATE_SUPPORT_URL \
	CONFIG_FWUPDATE_SELF_UPDATE CONFIG_FWUPDATE_CACHE CONFIG_FWUPDATE_MEMCHECK \
	CONFIG_FWUPDATE_ROLLBACK_MIN CONFIG_FWUPDATE_PUBKEYS
PKG_CONFIG_DEPENDS:=CONFIG_FWUPDATE_NAME CONFIG_FWUPDATE_ID CONFIG_FWUPDATE_MENU \
	CONFIG_FWUPDATE_PROTECTED CONFIG_FWUPDATE_PACKAGES CONFIG_FWUPDATE_SUPPORT_URL \
	CONFIG_FWUPDATE_SELF_UPDATE CONFIG_FWUPDATE_CACHE CONFIG_FWUPDATE_MEMCHECK \
	CONFIG_FWUPDATE_ROLLBACK_MIN CONFIG_FWUPDATE_PUBKEYS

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
FWUPDATE_FEAT_SELF:=$(if $(filter y,$(call qstrip,$(CONFIG_FWUPDATE_SELF_UPDATE))),true,false)
FWUPDATE_FEAT_CACHE:=$(if $(filter y,$(call qstrip,$(CONFIG_FWUPDATE_CACHE))),true,false)
FWUPDATE_FEAT_MEMCHECK:=$(if $(filter y,$(call qstrip,$(CONFIG_FWUPDATE_MEMCHECK))),true,false)
ifeq ($(FWUPDATE_FEAT_SELF),false)
FWUPDATE_FEAT_CACHE:=false
endif
FWUPDATE_SUPPORT:=$(call qstrip,$(CONFIG_FWUPDATE_SUPPORT_URL))
FWUPDATE_MENU:=$(call qstrip,$(CONFIG_FWUPDATE_MENU))
FWUPDATE_ROLLBACK_MIN:=$(call qstrip,$(CONFIG_FWUPDATE_ROLLBACK_MIN))
FWUPDATE_USIGN:=$(STAGING_DIR_HOST)/bin/usign
FWUPDATE_PUBKEYS_VAL:=$(call qstrip,$(CONFIG_FWUPDATE_PUBKEYS))

define Build/Prepare/luci-app-fwupdate
	$(INSTALL_DIR) $(PKG_BUILD_DIR)/root/usr/share/fwupdate
	@[ -n "$(call qstrip,$(CONFIG_FWUPDATE_ID))" ] || { \
		echo "luci-app-fwupdate: FWUPDATE_ID (CONFIG_FWUPDATE_ID) is empty; set the build's release id, the vX.Y.Z-<id>-rN part of the release tags." >&2; exit 1; }
	@printf '%s' "$(call qstrip,$(CONFIG_FWUPDATE_ID))" | grep -Eq '^[A-Za-z0-9_]+$$$$' || { \
		echo "luci-app-fwupdate: FWUPDATE_ID (CONFIG_FWUPDATE_ID) may only contain letters, digits and _." >&2; exit 1; }
	@[ -z "$(FWUPDATE_SUPPORT)" ] || printf '%s' "$(FWUPDATE_SUPPORT)" | grep -Eq '^https://[^[:space:]]+$$$$' || { \
		echo "luci-app-fwupdate: FWUPDATE_SUPPORT_URL (CONFIG_FWUPDATE_SUPPORT_URL) must be empty or an https:// URL." >&2; exit 1; }
	@[ -z "$(FWUPDATE_ROLLBACK_MIN)" ] || printf '%s' "$(FWUPDATE_ROLLBACK_MIN)" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+-$(call qstrip,$(CONFIG_FWUPDATE_ID))-r[0-9]+$$$$' || { \
		echo "luci-app-fwupdate: FWUPDATE_ROLLBACK_MIN (CONFIG_FWUPDATE_ROLLBACK_MIN) must be empty or a release tag vX.Y.Z-<id>-rN of this build." >&2; exit 1; }
	printf '{"name":"%s","id":"%s","protected":[%s],"api":1,"features":{"packages":%s,"self_update":%s,"cache":%s,"memcheck":%s},"support":"%s","rollback_min":"%s"}\n' \
		"$(call qstrip,$(CONFIG_FWUPDATE_NAME))" "$(call qstrip,$(CONFIG_FWUPDATE_ID))" \
		"$(FWUPDATE_PROT_JSON)" "$(FWUPDATE_FEAT_PACKAGES)" "$(FWUPDATE_FEAT_SELF)" "$(FWUPDATE_FEAT_CACHE)" "$(FWUPDATE_FEAT_MEMCHECK)" "$(FWUPDATE_SUPPORT)" "$(FWUPDATE_ROLLBACK_MIN)" \
		> $(PKG_BUILD_DIR)/root/usr/share/fwupdate/build.json
	@f=$(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/defaults.uc; \
	n=$$$$(grep -cx "export const rollback_min = '';" "$$$$f"); \
	[ "$$$$n" = 1 ] || { echo "luci-app-fwupdate: FWUPDATE_ROLLBACK_MIN: $$$$f must hold the line export const rollback_min = ''; exactly once (found $$$$n)." >&2; exit 1; }; \
	sed -i "s#export const rollback_min = '';#export const rollback_min = '$(FWUPDATE_ROLLBACK_MIN)';#" "$$$$f"
ifeq ($(FWUPDATE_FEAT_PACKAGES),false)
	rm -f $(PKG_BUILD_DIR)/root/usr/libexec/fwupdate-packages \
	      $(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/packages.uc \
	      $(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/cli_packages.uc \
	      $(PKG_BUILD_DIR)/root/usr/share/fwupdate/cmd/fwupdate-packages.uc \
	      $(PKG_BUILD_DIR)/htdocs/luci-static/resources/fwupdate/packages.js \
	      $(PKG_BUILD_DIR)/htdocs/luci-static/resources/preload/fwupdate.js \
	      $(PKG_BUILD_DIR)/root/etc/uci-defaults/90-fwupdate-packages \
	      $(PKG_BUILD_DIR)/root/lib/upgrade/keep.d/luci-app-fwupdate
	sed -i '/BEGIN PACKAGES/,/END PACKAGES/d' \
	      $(PKG_BUILD_DIR)/htdocs/luci-static/resources/fwupdate/common.js \
	      $(PKG_BUILD_DIR)/htdocs/luci-static/resources/fwupdate/page.js \
	      $(PKG_BUILD_DIR)/htdocs/luci-static/resources/fwupdate/notice.js
endif
	@for f in \
		$(PKG_BUILD_DIR)/root/usr/libexec/fwupdate \
		$(PKG_BUILD_DIR)/root/usr/libexec/fwupdate-packages \
		$(PKG_BUILD_DIR)/root/usr/libexec/fwupdate-daemon \
		$(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/*.uc \
		$(PKG_BUILD_DIR)/root/usr/share/fwupdate/cmd/*.uc \
		$(PKG_BUILD_DIR)/root/usr/share/rpcd/ucode/fwupdate.uc; do \
		if [ -f "$$$$f" ]; then sed -i 's#^[[:space:]]*//.*##' "$$$$f" || exit 1; fi; \
	done
ifeq ($(FWUPDATE_FEAT_SELF),true)
	sed -i '/BEGIN BUILTIN_ONLY/,/END BUILTIN_ONLY/d' \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/system/fwupdate.js \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/status/include/05_fwupdate.js
else
	sed -i '/BEGIN SELF_UPDATE/,/END SELF_UPDATE/d' \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/system/fwupdate.js \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/status/include/05_fwupdate.js
	rm -f $(PKG_BUILD_DIR)/htdocs/luci-static/resources/fwupdate/loader.js \
	      $(PKG_BUILD_DIR)/root/usr/share/ucode/fwupdate/selfupdate.uc
	rm -rf $(PKG_BUILD_DIR)/root/usr/share/fwupdate/keys
endif
	@menu="$(FWUPDATE_MENU)"; \
	if [ -n "$$$$menu" ]; then \
		if [ "$$$$(printf '%s' "$$$$menu" | wc -l)" -ne 0 ] || ! printf '%s' "$$$$menu" | grep -Eq '^[^"\\#&]*$$$$'; then \
			echo "luci-app-fwupdate: FWUPDATE_MENU (CONFIG_FWUPDATE_MENU) must not contain quotes, backslashes, # or &." >&2; exit 1; \
		fi; \
		sed -e "s#@ID@#$(call qstrip,$(CONFIG_FWUPDATE_ID))#g" -e "s#@MENU@#$$$$menu#g" \
			$(CURDIR)/menu.json.in > $(PKG_BUILD_DIR)/root/usr/share/luci/menu.d/luci-app-fwupdate.json || exit 1; \
	fi
ifeq ($(FWUPDATE_FEAT_SELF),true)
	@set -e; keys='$(FWUPDATE_PUBKEYS_VAL)'; \
	if [ -z "$$$$keys" ]; then \
		echo "WARNING: luci-app-fwupdate: FWUPDATE_PUBKEYS (CONFIG_FWUPDATE_PUBKEYS) is empty; the image accepts no updater package and runs its built-in code." >&2; \
	else \
		set -- $$$$keys; \
		if [ $$$$# -gt 2 ]; then \
			echo "luci-app-fwupdate: FWUPDATE_PUBKEYS (CONFIG_FWUPDATE_PUBKEYS) holds more than two keys." >&2; exit 1; \
		fi; \
		keydir=$(PKG_BUILD_DIR)/root/usr/share/fwupdate/keys; \
		mkdir -p "$$$$keydir"; \
		tmp=$(PKG_BUILD_DIR)/.fwupdate-key.pub; \
		for k in "$$$$@"; do \
			case "$$$$k" in \
			''|*[!A-Za-z0-9+/=]*) echo "luci-app-fwupdate: FWUPDATE_PUBKEYS (CONFIG_FWUPDATE_PUBKEYS) contains an invalid key." >&2; rm -f "$$$$tmp"; exit 1 ;; \
			esac; \
			printf 'untrusted comment: fwupdate\n%s\n' "$$$$k" > "$$$$tmp"; \
			fp=$$$$("$(FWUPDATE_USIGN)" -F -p "$$$$tmp") || { \
				echo "luci-app-fwupdate: FWUPDATE_PUBKEYS (CONFIG_FWUPDATE_PUBKEYS) contains an invalid key." >&2; rm -f "$$$$tmp"; exit 1; }; \
			printf '%s' "$$$$fp" | grep -Eq '^[0-9a-f]+$$$$' || { \
				echo "luci-app-fwupdate: FWUPDATE_PUBKEYS (CONFIG_FWUPDATE_PUBKEYS) contains an invalid key." >&2; rm -f "$$$$tmp"; exit 1; }; \
			cp "$$$$tmp" "$$$$keydir/$$$$fp"; \
		done; \
		rm -f "$$$$tmp"; \
	fi
endif
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
