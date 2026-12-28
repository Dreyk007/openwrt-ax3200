# Upgrading to a New OpenWrt Release

This document describes how to move the `xq-25.12` branch of this repository to a new OpenWrt release:

* [Minor release](#2-minor-release-eg-25126--25127) — a new point release of the same series (e.g. 25.12.6 → 25.12.7). Done by **merging** the new upstream tag.
* [Major release](#3-major-release-eg-2512--26xx) — a new release series (e.g. 25.12 → 26.xx). Done by creating a **new branch** from the new upstream tag and **porting** (cherry-picking) the fork's commits.

The procedures were validated on 2026-10-20 with `git merge-tree` simulations against the real upstream history (see [Appendix A](#appendix-a-simulating-a-merge-without-touching-the-working-tree)).

Before an update, go through [1.3](#13-carried-until-upstream-has-it): the fork's copies to drop once upstream has the fix.

**Contents:** [1. What the branch consists of](#1-what-the-branch-consists-of) ([1.3 Carried until upstream has it](#13-carried-until-upstream-has-it)) · [2. Minor release](#2-minor-release-eg-25126--25127) · [3. Major release](#3-major-release-eg-2512--26xx) · [Appendix A](#appendix-a-simulating-a-merge-without-touching-the-working-tree) · [Appendix B](#appendix-b-kernel-configuration-parity-check) · [Appendix C](#appendix-c-on-device-verification)

---

## 0. Prerequisites

```bash
# Remotes: origin = this fork, upstream = official OpenWrt
git remote -v
git remote add upstream https://github.com/openwrt/openwrt.git   # only if it is missing

# Start from a clean working tree
git status

# git >= 2.38 is needed for "git merge-tree --write-tree" (Appendix A)
git --version
```

Release tags of this build follow the scheme `v<openwrt-version>-ax3200-r<N>`, e.g. `v25.12.6-ax3200-r1`.

---

## 1. What the Branch Consists Of

`xq-25.12` = upstream release tag **+** patches from the `remittor` tree **+** this build's own commits.

```bash
BASE=v25.12.7                                                 # upstream tag the branch is based on
git log --oneline --no-merges $BASE..xq-25.12 --author=Dreyk  # this build's commits
git log --oneline --no-merges $BASE..xq-25.12 --author=remittor --author='David Härdeman'
```

### 1.1. Patches from the `remittor` tree

| Commit subject | Files | Needed for AX3200? |
|---|---|---|
| Add support for using vermagic the same as in the official firmware | `scripts/getvermagic.sh`, `include/kernel-defaults.mk`, `include/feeds.mk`, `vermagic_update.sh` | **Required** (official kmods) |
| Add support for change default wireless settings | `package/kernel/mac80211/Makefile` (Kconfig options), `package/base-files/Makefile`, `package/base-files/files/etc/uci-defaults/77_wireless` | **Required** (Wi-Fi defaults from `ax3200.config`) |
| Add output build date to LuCI WEB header | `include/version.mk` (`%z`), `package/base-files/files/etc/banner`, `package/base-files/files/etc/openwrt_release` | Recommended |
| include: image: Add check squashfs images after creation | `include/image.mk` | Recommended |
| Add user hook for prepare_rootfs | `include/rootfs.mk` | Optional |
| scripts: Fix install feeds with same names of sub-directories | `scripts/metadata.pm` | Recommended |
| package-metadata.pl: improve transitive dependencies / provides/depends fix (David Härdeman) | `scripts/package-metadata.pl` | Recommended — check first whether the new upstream release already contains them |
| uboot-mediatek: UBI-Cleaner for Asus RT-AX59U / TUF-AX4200 / TUF-AX6000 / ZenWiFi-BT8, `__weak board_init`, UBI cleaner configs, copy all DTB files | `package/boot/uboot-mediatek/…` | No (other devices) |
| mediatek: filogic: Asus TRX images, large images, Xiaomi NVRAM patching | `target/linux/mediatek/filogic…`, `target/linux/mediatek/image/…` | No (Filogic devices) |
| qualcommax: Asus RT-AX89X large images | `target/linux/qualcommax/…` | No |
| ramips: ZyXEL Keenetic Giga III | `target/linux/ramips/…` | No |
| ipq806x: Xiaomi Mi Router HD (R3D) | `target/linux/ipq806x/…`, `uboot-envtools` | No |

### 1.2. This build's commits

Each row says what a file is for, what to look for in a conflict, and when to drop it. Why a default is what it is: [RESEARCH.md](RESEARCH.md). Changes sent upstream: [1.3](#13-carried-until-upstream-has-it).

**New files** (cannot conflict with upstream):

| File | Purpose |
|---|---|
| `ax3200.config` | Seed configuration (generated with `scripts/diffconfig.sh`) |
| `build.sh` | Automated build. Applies `feeds-patches/<feed>/*.patch` to `feeds/<feed>` after `scripts/feeds update`; installs `clang` and `llvm`, the host BPF toolchain that `bridger` needs (`CONFIG_BPF_TOOLCHAIN_HOST=y` in the seed); writes `files/etc/ax3200_release` for the update check (the release tag from `AX3200_RELEASE`, empty for a local build; the repository from `AX3200_REPO` or the `origin` remote; the commit). `--ccache` turns on `CONFIG_CCACHE` (the seed has `CONFIG_DEVEL=y`, without which it is dropped). `--qemu` builds the seed for `armsr/armv8`, the twin of `tests/qemu/bench.sh`: the target lines are replaced, `ALL_KMODS` is dropped, `kmod-mac80211-hwsim` and the AX3200 Wi-Fi firmware are added, and `kmod-dummy` and `tree` are built as packages (`=m`), which the bench installs as a user would; the vermagic sync and the `factory.bin` check are skipped; the router's `sha256sums` stays unchanged |
| `tests/qemu/bench.sh` | QEMU bench of the `--qemu` image: a LAN client and an ISP in network namespaces, the base checks and the groups PPPoE, Wi-Fi (`mac80211_hwsim`), L2TP, DoH (the image's four https-dns-proxy instances against impersonated services on the WAN side, the reboot leak of feed patch `0005` with its control, and failover to the backup resolvers), Update (the updater against a release server and the build's package repositories, *Keep my packages*, sysupgrade with kept settings; needs a twin built with `AX3200_RELEASE`), Self (the updater's self-update: signed test packages built from a copy of the tree with a throwaway usign key under `tmp/qemu-bench/fwu-self/`, refusal codes including a hard link entry, a settings reload keeping the active package, two parallel checks taking a package once, crash fallback and bad marks, the flash cache, a flash through the package's code, deterministic archives) and Downgrade (with `--prev-image`, the twin of an earlier release, served next to `release.json`: flash it with kept settings through plain sysupgrade, the earlier release's first boot and its own updater, back to this twin with *Keep my packages*); `--ui` keeps the twin and a served release up for the update page (with helpers for another tag, the support link, a waiting restore, the updater test packages and stopping the release server) and forwards its LuCI to TCP 127.0.0.1:18080 of the bench's namespace, for a browser through a tunnel. How to run it: `AGENTS.md`, *QEMU first* |
| `vermagic-mediatek-mt7622-<version>.list` | Official kernel vermagic of the release (generated by `vermagic_update.sh`); currently `25.12.7` with `6.12.122-1-30e4de7b4a725a404b096d4b90611e62` |
| `files/etc/modules.conf` | `mt7915e wed_enable=Y` |
| `files/etc/sysctl.d/99-bbr.conf` | Network / VM sysctl tuning, RFS table |
| `files/etc/uci-defaults/99-custom-settings` | One-time defaults (`ax3200.defaults.applied`): HFO, firewall, packet steering mode 2, zram, procd, DoH, collectd, DDNS autostart off while no DDNS service is enabled. Under their own markers, once per configuration and only over an untouched package default: `bridger` off; steering mode 1 of earlier builds moved to 2 unless SQM is on (`steering`); the cleanup of the https-dns-proxy backup bug (`doh_backup`, see `0002` below; only the dnsmasq instances that `https-dns-proxy.config.dnsmasq_config_update` selects (`*`, names or indexes) or that have `doh_*` options of their own are cleaned, and with the marker only one whose own `doh_backup_server` holds a proxy address, as after a rollback to R15 and back); unfiltered Quad9 and AdGuard as DoH backups on ports 5055 and 5056 (`doh_providers`, [RESEARCH.md section 18](RESEARCH.md#18-doh-backups-unfiltered-quad9-and-adguard)); ACS presets for channel `auto` (`acs`, section 16); watchcat restarting `wan` instead of a reboot (`watchcat`, section 17); two time servers by address, for a clock that is behind at boot (`ntp_address`, section 18); the router's NTP server announced to the LAN as DHCP option 42 (`dhcp.lan.dhcp_option` `42,0.0.0.0`, `ntp_dhcp`; dnsmasq takes `0.0.0.0` as its own address and sends the option only to clients that ask for it; only while the service would serve the LAN: `system.ntp.enabled` (default on) and `enable_server` true in their UCI boolean spellings, `sysntpd` enabled in `/etc/rc.d`, and `system.ntp.interface` empty, `lan` or the device of `lan`). On every flash it appends the release from `/etc/ax3200_release` to `OPENWRT_RELEASE` (the firmware version on the Overview page) and takes the group and others write permissions away from `/etc/dropbear/authorized_keys`, which root's key login refuses since `6a86e76c4d` (below), and from `/etc/dropbear`, which it has always refused. The option names it relies on: [3.6](#36-re-validate-every-assumption-of-this-build) item 8 |
| `files/etc/init.d/luci-themes` | On every boot: registers the image's LuCI themes missing from `/etc/config/luci` (e.g. after restoring a backup made on another firmware) by re-running their `/rom/etc/uci-defaults/30_luci-theme-*`, drops themes that are not installed, replaces a missing active theme with Footstrap |
| `files/etc/hotplug.d/net/20-firewall-wifi` | When a Wi-Fi interface is recreated (`wifi down`/`up`) and missing from the fw4 flowtable once it is bridged, reloads the firewall (the kernel drops a vanished device from a flowtable and does not add it back) |
| `feeds-patches/luci/000[12]-luci-app-ddns-*.patch` | `luci-app-ddns`: the DDNS status looks up the registered IP in the background instead of holding up LuCI's Overview for 10 s per service without DNS; a service without `enabled` is shown as disabled |
| `feeds-patches/luci/0003-luci-mod-network-auto-channel-dfs-and-ch12-13.patch` | The 2.4 GHz channels 12–13 checkbox under *Network → Wireless → Edit → General Setup* for mac80211 radios, shown with `Channel` `auto` (`retain = true`, so other saves keep the presets): toggles `channels` between `'1-13'` and `'1-11'` (a custom list stays, with a note). LuCI's own 5 GHz *Exclude DFS channels* flag (`acs_exclude_dfs`, openwrt/luci#9295, in the 25.12.7 pin `4574ce50db`) is used as it is; the patch fills in its Russian label and description in `luci-base/po/ru/base.po` until LuCI's `ru` catalogue has them, and carries the Russian strings of the 12–13 checkbox. The 160 MHz rule stays in `hostapd.uc` (row below) |
| `feeds-patches/packages/0001-xl2tpd-build-as-C17.patch` | `xl2tpd` built with `-std=gnu17`: under GCC 15, which compiles C23 by default, its handler table no longer matches the type of its function pointers |
| `feeds-patches/packages/0002-https-dns-proxy-keep-the-backup-of-an-empty-dnsmasq-server-list.patch` | `https-dns-proxy` (from the Archer A5 v4 build, `385cf4fa52`): the backup of an empty dnsmasq server list was taken for a missing backup, so the next start backed up the proxy addresses and canary domains, and a stop put them into dnsmasq for good (on the owner's router this kept iCloud Private Relay and Firefox's DoH off). With a test of the package |
| `feeds-patches/packages/0003-https-dns-proxy-update-to-2026.10.19.patch` | `https-dns-proxy` 2026.10.19-r1 (upstream `e83e0b6118` instead of `0ba0525fa7`): while the upstream connection was down, the old daemon exited every few seconds (`c-ares needed more IO event handler`, [RESEARCH.md section 15](RESEARCH.md#15-pppoe-through-the-router-lab)); the init script options are unchanged. Applies after `0002` |
| `feeds-patches/packages/0004-xl2tpd-do-not-start-at-boot.patch` | `boot() { return 0; }` in `xl2tpd.init`: `/lib/netifd/proto/l2tp.sh` starts it on demand, so it does not stay in RAM without an L2TP interface |
| `feeds-patches/packages/0005-https-dns-proxy-keep-the-DoH-servers-of-dnsmasq-across-a-reboot.patch` | `https-dns-proxy`: while the service is enabled, `shutdown()` leaves the dnsmasq settings alone, so after a reboot no query goes to the ISP's DNS before the proxies run (about 9 s before, [RESEARCH.md section 18](RESEARCH.md#18-doh-backups-unfiltered-quad9-and-adguard)). With tests. Applies after `0003` |
| `package/ax3200/luci-app-tuning/` | LuCI page *AX3200 / Redmi AX6S → Operating mode* (the menu nodes are in `root/usr/share/luci/menu.d/`, with the old `admin/system/tuning` kept as a hidden alias) and the `tuning` command: modes that set flow offloading, WED (`/etc/modules.conf`), bridger, packet steering, the CPU governor and SQM together ([RESEARCH.md section 13](RESEARCH.md#13-packet-steering-mode-2-and-the-operating-modes)). SQM goes on `network.wan.device`, also with PPPoE ([section 15](RESEARCH.md#15-pppoe-through-the-router-lab)). Among several queues a mode takes that of the WAN (on this device, on a device below it (the parent from the `device` section of a `8021q`/`8021ad` device, also stacked, else the name without its `.N` suffix) or on a protocol device of interface `wan` that this image's protocols make: `ppp-wan`, `pppoe-wan`, `l2tp-wan`), without one the example of `sqm-scripts` or a new section, and leaves one queue on for the WAN; queues of other interfaces are only shown. While SQM stays on, a mode keeps the qdisc, the script and the rates set in *SQM QoS*; the rates saved in `/etc/config/tuning` only fill in where the queue has none of the user's. `status` returns a checksum of the settings a mode changes (the two SQM rates saved by the page included), and the page sends back with `apply` the one it showed: when they have changed on another page since, nothing is written and the page asks again; the `tuning` command does not check. The mode table is in the rpcd ucode plugin `luci.tuning` (`root/usr/share/rpcd/ucode/tuning.uc`). The page also shows the support link that `luci.tuning` `status` reads itself from `/tmp/fwupdate/status.json` and `/usr/share/fwupdate/build.json`, validated the same way (no dependency on `luci-app-fwupdate`). The governor and the `schedutil` `rate_limit_us` (10 ms) are kept in `/etc/config/cpufreq` and applied by `/etc/init.d/cpufreq`, taken over from the former `luci-app-cpufreq`. Builds with `feeds/luci/luci.mk` |
| `package/ax3200/luci-app-fwupdate/` | LuCI page *AX3200 / Redmi AX6S → Build updates* (with `CONFIG_FWUPDATE_MENU` its `menu.d` adds the top-level *AX3200 / Redmi AX6S* menu `admin/<id>`, the node that `luci-app-tuning` names as `admin/ax3200`, and keeps `admin/system/fwupdate` as a hidden alias for older links; without the option the page stays under *System*), a notice on the Overview page and the self-updating updater package, generic for an OpenWrt build that publishes its releases on GitHub: the module is shared with other builds, so nothing in it names a device and the differences are options. `CONFIG_FWUPDATE_NAME`, `_MENU`, `_ID`, `_PROTECTED`, `_PACKAGES`, `_SUPPORT_URL`, `_SELF_UPDATE`, `_CACHE`, `_ROLLBACK_MIN`, `_MEMCHECK` and `_PUBKEYS` set the build's name, the title of its own menu, the release id (`vX.Y.Z-<id>-rN`, `/etc/<id>_release`), the packages *Keep my packages* never removes, that feature, the project's support link (one line under the description of the update page and of *Operating mode* until a `release.json` names another one; empty: no line), the self-update and its flash cache, the lowest release rollback offers when `release.json` names none, the memory test for routers with little RAM (off here: `df` counts), and up to two public usign keys (space-separated base64 lines of usign `.pub` files, or empty with a warning); the build stops when `ID` is empty, `SUPPORT_URL` is neither empty nor `https://…`, `ROLLBACK_MIN` is neither empty nor a tag of this id, or `PUBKEYS` has more than two or an invalid key, and writes the values plus `api: 1` to `/usr/share/fwupdate/build.json`, the only place the updater reads them from. The updater is split into a core in the image (the launchers `/usr/libexec/fwupdate` and `/usr/libexec/fwupdate-packages`, the self-contained `onoff.uc`, the plain-script `selfupdate.uc`, the rpcd plugin and ACL, `menu.d`, the preload class `preload/fwupdate.js`, the loader view `view/system/fwupdate.js`, loader include `view/status/include/05_fwupdate.js` and `loader.js`) and updater code that stays as a built-in copy and comes as a signed package with each release (`common`, `build`, `defaults`, `fetch`, `rollback`, `release`, `image`, `packages`, `cli_fwupdate`, `cli_packages` in `/usr/share/ucode/fwupdate/`; `/usr/share/fwupdate/cmd/fwupdate.uc` and `fwupdate-packages.uc`; `fwupdate/page.js`, `notice.js`, `common.js`, `packages.js`). The launchers check the switch first, run the active verified package's command entry with `ucode -L <package>/ucode` under the command's deadline (check 180 s, selftest 30 s, rpc 20 s; killed with its process group on deadline), and on exit 100 or more log `updater <tag> failed in <cmd>: exit <code>`, mark the tag bad and deactivate it, then run the built-in code in the same call; after a successful check the core runs `selfupdate.take()` (`release.json` saved as `/tmp/fwupdate/release.json`), which downloads the `updater` package of `release.json` with `fetch.uc`, checks size/SHA256, the archive listing (only regular files and dirs, no entry with a link target, under `ucode/`, `cmd/`, `htdocs/`, `i18n/` plus `manifest.json`/`manifest.sig`), unpacks only the manifest pair into a fresh stage, verifies the usign signature, then compares the listing with the signed manifest, unpacks the rest and checks the exact file list and hashes (`lstat`, no links followed), that no core file is named, tag/API level/min_release, and the package selftest, then activates it at `/tmp/fwupdate/updater/` without a gap (old aside, stage in, old deleted). `take`, `boot`, `drop` and `crash` serialize on the directory lock `/tmp/fwupdate/updater.lock/` (owner file, stale after 300 s); `take` skips when another process holds it, the launchers look up the package command under the lock, and a package replaced while its command ran is not marked bad. A refused step logs `updater <tag> refused: <code>` and leaves nothing of the attempt, a failed selftest or a crash marks the tag bad (marks in `/usr/lib/fwupdate/bad.json` with the cache, else `/tmp/fwupdate/bad.json`; a newer tag clears older marks). With `CONFIG_FWUPDATE_CACHE` the verified archive, its tag/SHA256/size and the bad marks are kept in `/usr/lib/fwupdate/` and `/etc/init.d/fwupdate` starts `fwupdate updater boot` as a one-shot instance, which runs the same checks against the recorded SHA256 and activates the package without a connection, but does nothing when the cached tag is already active (a settings reload starts the instance again and leaves the package alone); any failure deletes the cache, logs `updater <tag> cache refused: <code>` and leaves the built-in code. The plugin's `source {path}` serves `htdocs/` and `i18n/` files of the active package's manifest, `call {method, args}` runs `fwupdate rpc` through the launcher under its deadline, and `status` carries `updater: {active, image, error, bad}`; `fwupdate updater status` and `status.updater` tell which updater code runs (the page shows no row for it). An open update page opens itself again, once per package, when another updater package becomes active, unless a dialog is open, something runs or the user has unsaved changes on it. With `CONFIG_FWUPDATE_SELF_UPDATE` off the image installs no `selfupdate.uc`, no keys and no `loader.js`, the launchers run the built-in code only, the page and Overview load the built-in modules directly, `source` answers `{"error":"disabled"}` and the page offers no rollback (`call` stays: the page starts the download through it). The switch `fwupdate.settings.disabled` (`onoff.uc`, ubus `module`) turns the whole module off: the init script starts no instance (daemon, updater boot, restore), `fwupdate check`/`download`/`selftest`/`rpc`/`updater boot` and `fwupdate-packages restore`/`retry`/`save`/`request` log `build updates are off` and exit 1, every ubus method but `status` and `module` answers `{"error":"off"}`, `/tmp/fwupdate` and the cache archive/metadata are removed (bad marks stay) and `ax3200-update.sh` exits 2; turning off sets `enabled` and `notify` to 0, a requested restore of an older release turns the module on again at boot, and a package crash never bypasses the switch. The rest of the update check, *Keep my packages*, the support link and `ax3200-update.sh` are as before: `release.json` and the image are downloaded with `curl` (https may only redirect to https; curl's own timeouts and speed limit; `changed` when the release or upgrade method changed; a verified image for the same tag and SHA256 is reused); the page asks before the download and installs the image as soon as it is verified, and its Cancel stops the download (`download_start`, `download_cancel` of the updater code through `call`); `download.json` goes from `downloading` (`checking` while `release.json` is read again; `verifying: true` with `done` = size while the image is validated, state still `downloading` so the core treats the check as busy) to `ready`; the page shows the verifying step at 100 % with a progress bar that never goes back, reads `verifying` when the core's `status()` reports `done` 0 for `downloading` after `firmware.part` is renamed, takes a missing `download.json` during a download for `changed`, and hides the *Updates* section when the last check found no release; a failed restore's `error` (the page's *Details*) names the repositories that failed and each distinct apk message once, whole lines, at most 600 characters; while the restore `waiting` (no internet) the update page, the Overview and every other LuCI page (preload class `htdocs/luci-static/resources/preload/fwupdate.js`, installed with the image package, not in the self-updated archive) show one yellow warning box (heading *Your packages* on the Overview and other pages, the text that the router installs the packages itself and restarts once and this page will be locked, the spinning connection check while `phase` is `connecting`, the attempts line, *Try again now* / *Install later*; no modal), the preload class reads status at start and on page changes and polls every 5 s only while the restore is `pending`, `waiting` or `running` or `rebootPending` (silent on the login page), and as soon as the restore runs the modal blocks every page through the update page/Overview code or the preload's `createRestoreModal(refresh)` (pending with a countdown on the router's uptime, connecting, running, the restart; *Install later* only while pending); a restore that ended without some of the packages (`failed`, `partial`) shows a yellow notice with their names on the Overview, before the notice of a new release; `status` drops a package from that result once the user has installed it (`done` when nothing is left), and closing the notice sets `closed` in `restore.json` (`packages_close` through `call`), so it stays away while the update page keeps the result until *Hide*; after an install or a restore the page waits until the router stops answering and then until it answers again, and opens the update page (a sysupgrade that exits within 180 s is shown as an error); the package list and `restore.json` live in `/etc/fwupdate` (kept by `/lib/upgrade/keep.d/luci-app-fwupdate`), and `ax3200-update.sh` fetches the launchers and the modules they import from the target tag and runs them with `ucode -L`. With `CONFIG_FWUPDATE_PACKAGES` off the package installs neither `fwupdate-packages`, `packages.uc`/`cli_packages.uc`, `cmd/fwupdate-packages.uc`, `packages.js`, the preload class, the uci-defaults script nor the keep.d entry, the blocks between `BEGIN PACKAGES` and `END PACKAGES` are cut from `page.js`, `notice.js` and `common.js`, and `packages*` methods answer disabled. The Makefile empties the whole-line comments of the installed ucode and keeps the lines, so the line numbers of an error on a router are those of the source. Rollback to an earlier release (the *Roll back to an earlier version…* button in *Installed firmware*): `check()` writes `status.rollback.releases` (older releases with tag, date, url and upgrade, newest first: at least `rollback_min` of the latest `release.json`, without that field `CONFIG_FWUPDATE_ROLLBACK_MIN` from `build.json`, and on an image whose `build.json` predates the option the same value from `defaults.uc` of the updater package; with none of them no release is offered; a release is dropped when any entry strictly between the installed and that release has `upgrade` not `auto`, an unknown one counting as `manual`), the page lists them, and the updater code's `rpc` methods do the work through the core's `call` without a core change (the archive carries `rollback.uc`): `rollback_start {tag}` checks the target against the list, writes `download.json` with `rollback: true`, `tag` and `checking` (so the core's busy checks hold) and starts `fwupdate rollback <tag>` in the background (`setsid`, pidfile `/tmp/fwupdate/rollback.pid`); that command fetches the tag's own `<prefix>/<tag>/release.json` (the prefix from `/releases/download/` of the latest sysupgrade URL, else the GitHub repository of the installed release; HTTP 404 answers `release_missing`), requires its `tag`, `releases[]`, sysupgrade URL under the prefix, 64-hex SHA256 and positive size, checks free space, downloads with the same curl limits and size/SHA256 checks and acceptance checks as an update (`verifying: true`, `valid`, `allow_backup`), leaves no part or image on failure and writes `ready` with `rollback: true` and `tag`; `rollback_cancel` waits up to 1 s for the pidfile (else writes a cancel marker), kills the process group, removes part, image and target release and writes `error: cancelled`; the page asks before the download here too; `rollback_install {tag, packages}` accepts only a ready verified rollback image for a still offered target (SHA256 checked again; `changed` otherwise, `not_ready` when not ready), saves the packages with `fwupdate-packages request <tag>` (or forgets them without the feature) and starts `sysupgrade` without `-n` after 1 s, so the target image's own `90-fwupdate-packages` restores them; the page maps `release_missing`, `cancelled` and `not_allowed`, keeps the settings, says what happens to the packages and that the older release offers the update again (it can be skipped), offers a backup of the settings, and waits for the restart to open the update page. The generator's optional `--min-target` writes `rollback_min` (a full tag) into `release.json`; without it the output is byte-identical. `README.md` in the package documents adoption, the package format, keys and API level 1. What it relies on: [3.6](#36-re-validate-every-assumption-of-this-build) item 21 |
| `ax3200-update.sh` | One-command updater (`curl … \| sh`) for releases without a working update page (R6–R9 have none; the `uclient-fetch` of R10–R14 stalls on GitHub's long header lines): runs `fwupdate` and `fwupdate-packages` of the latest release tag — and, when those scripts import them, the ucode modules under `root/usr/share/ucode/fwupdate/` at the same tag — with `curl` in place of `uclient-fetch`, shows changes, settings and packages, saves the package request and runs `sysupgrade`. It takes the repository from `REPO` of `/etc/ax3200_release`; only images before R10, which have no `REPO` line, fall back to this project's repository, and an image with an empty `REPO` (a local build) has nothing to update from. The messages name the page *AX3200 / Redmi AX6S → Build updates* (before R18: *System → Build updates*). What it relies on: [3.6](#36-re-validate-every-assumption-of-this-build) item 21 |
| `.github/workflows/build-ax3200.yml`, `.github/scripts/fwupdate-release-json.py`, `.github/scripts/fwupdate-updater.py`, `.github/scripts/fwupdate-package.sh`, `.github/workflows/fwupdate-sign-test.yml` | Release workflow (the generator serves any OpenWrt build that publishes its releases on GitHub: `--id` is the build's id in the tags): the `upgrade` input description and the `release.json` row of the release notes name the update page *AX3200 / Redmi AX6S → Build updates* (before R18: *System → Build updates*); the tag is chosen before the build and passed to `build.sh`; after the firmware build `.github/scripts/fwupdate-package.sh` builds and signs `fwupdate-<tag>.tar.gz` with the builder (deterministic archive, `manifest.json` with schema/tag/api/min_release/files, usign signature, `po` catalogues as `i18n/<lang>.json`) with the secret `FWUPDATE_SIGN_KEY` and verifies the signature against the `CONFIG_FWUPDATE_PUBKEYS` read from `ax3200.config` with `sed`; without the secret, without keys or when verification fails a `::warning::` says which and the release goes out without the package and without `updater` in `release.json`; the generator's `--updater` adds `updater` (tag, url, size, sha256), without the option its output is byte-identical; the package is published with the release. The `workflow_dispatch`-only `fwupdate-sign-test.yml` runs the same build/verify steps for a test tag without a firmware build, uploads the package as an artifact kept 3 days and creates no tag or release; both sign with the usign of the commit `package/system/usign/Makefile` pins (`staging_dir/host/bin/usign` after a build, else a cmake build of that commit). Every release gets `release.json` (tag, sysupgrade image with SHA256 and size, the last 20 releases with their changes and upgrade method `auto`/`reset`/`manual`, carried over from the previous `release.json`; `--support-url` writes `support.url` with the build's support link, empty hides the line, without the option there is no field); the workflow's `workflow_dispatch` input `rollback_min` (default `v25.12.6-ax3200-r15`) passes `--min-target <tag>` to the generator, which validates the full tag and writes `rollback_min`; an empty input omits the option and the field. `.ccache` is kept between runs with `actions/cache`, per runner image |
| `.github/scripts/check-config.py` | Checks of the configuration: `build.sh` compares `.config` after `make defconfig` with every option of `ax3200.config` and stops when one did not apply (a renamed or removed package, a lost dependency; the twin leaves out the target and `ALL_KMODS`); the release workflow compares the kernel configuration with the official SDK's ([2.7](#27-check-kernel-configuration-parity-with-the-official-build)) |
| `README.ru.md`, `BUILDING.md`, `BUILDING.ru.md`, `FORKING.md`, `FORKING.ru.md`, `UPGRADING.md`, `RESEARCH.md` | Documentation |
| `AGENTS.md`, `CLAUDE.md` | Guidance for coding agents; `CLAUDE.md` only imports `AGENTS.md` for Claude Code |

**Edits of upstream and remittor files** (possible conflict points):

| File | Change |
|---|---|
| `target/linux/mediatek/mt7622/config-6.12` | `schedutil` as the default CPU frequency governor |
| `vermagic_update.sh` | Added by the remittor vermagic patch; rewritten here: atomic download, validation, kernel version check |
| `target/linux/mediatek/patches-6.12/970-net-ethernet-mediatek-preserve-PPE-flow-accounting.patch` | `736-06` of openwrt/openwrt#26107, rebased on OpenWrt's `generic/pending-6.12/736-03`/`736-04` as changed by Linux 6.12.120 (`34cc22a9ce6a`, preserve sibling PPE bindings): a flow's PPE counters are saved before it is detached or bound again, the whole bucket is checked before a bind, flows bound to other slots of a bucket stay attached, a total never decreases ([RESEARCH.md section 3](RESEARCH.md#3-traffic-accounting-with-hardware-offloading)); merged with 25.12.7 (6.12.122). #26107's head `602fd24a69` has the same `bound`/`mtk_flow_entry_detach()` result for 6.18 |
| `target/linux/generic/pending-6.12/705-net-dsa-tag_mtk-add-padding-for-tx-packets.patch` | Main's `9492d0fb9e` applied to 6.12's `705`: `if (__skb_put_padto(skb, ETH_ZLEN, false)) return NULL;` instead of ignoring the result of `eth_skb_pad()`, which frees the skb on failure; hunk header `@@ -29,6 +29,14 @@` |
| `target/linux/mediatek/patches-6.12/988-net-ethernet-mtk_eth_soc-invalidate-untracked-PPE-bindings.patch` | Port of #27361's `pending-6.18/736-07` (head `2e7d500190`) to 6.12 on top of our `970`: invalidate the slot a flow leaves when it is rebound and every untracked slot of its bucket bound with its tuple when it is destroyed; the checks run before `mtk_flow_entry_detach()` clears `entry->hash` |
| `target/linux/mediatek/patches-6.12/989-netfilter-flowtable-do-not-clear-the-offload-bit-twice.patch` | Backport of `8147f6e61e16` (net-next) via OpenWrt main `e8dd3e1e15` (`707-v7.5`): clear `IPS_OFFLOAD_BIT` only in the one-time `NF_FLOW_TEARDOWN` transition, so a repeated teardown of an expired hardware flow cannot clear a replacement flow's offload bit and create duplicate flowtable entries for one conntrack; applied after `986`, where 6.12's `flow_offload_fixup_ct()` takes `flow`. Drop it when the kernel has `8147f6e61e16` |
| `target/linux/mediatek/patches-6.12/990-net-bridge-treat-NTF_USE-as-a-learned-frame.patch` | Port of openwrt/openwrt#27552 (head `bba4be13ef3c8eef649a6976c7c09b618225b49a`, 2026-12-22, open) to 6.12: NTF_USE refreshes the FDB entry as a learned frame without `BR_FDB_ADDED_BY_USER`, so switchdev is notified of the next move and bridger's refresh no longer leaves the MT7531 stale; it refreshes one entry only (VID 0 or the PVID), and a VLAN-filtered port without a PVID rejects the request |
| `target/linux/generic/pending-6.12/991-netfilter-flowtable-tear-down-direct-xmit-flows-when.patch`, `992-netfilter-flowtable-restore-ieee80211-forward-path.patch`, `package/kernel/mac80211/patches/subsys/007-netfilter-flowtable-restore-ieee80211-forward-path.patch` | A download stopped when its client changed the band: the PPE entry stayed bound to the radio that the client had left. `991` is OpenWrt main's `279704475c` with `09fe0f8140`, `992` and `007` are Linux `3ae37eafd366` (main's `d014acb494`); a Wi-Fi client needs all three, see [RESEARCH.md section 3](RESEARCH.md#3-traffic-accounting-with-hardware-offloading). In 6.12 the path discovery is in `nft_flow_offload.c`. Kept as the official modules expect them: `dev_fill_forward_path()` (a second function takes the context), the size and offsets of `struct nf_flow_route`, and the package's `PKG_RELEASE`. They are generic patches so that the QEMU twin has them |
| `target/linux/mediatek/patches-6.12/971-netfilter-flowtable-fetch-hardware-counters-before-removing-a-flow.patch` | New kernel patch for `net/netfilter/nf_flow_table_offload.c`: fetch the hardware counters of a flow once more before its hardware entries are removed; since 6.12.113 sets `NF_FLOW_HW_DEAD` at the end of `flow_offload_work_del()`, the `set_bit()` stays the last line in the removed and the added copy |
| `target/linux/mediatek/patches-6.12/972-…975-*.patch` | Backports from Chad Monroe's SmartRG tree ([target-cascade](https://github.com/cmonroe/target-cascade), `cascade/patches-6.18/990-08-03`, `-04`, `-07`, `-14`), not upstream: flush the hardware flows before the flowtable block is unbound (a firewall reload left PPE entries behind), replace a stale driver entry on a cookie collision (`mtk_flow_entry_match()` made non-static), 64-bit `nf_ct_acct_add()`, poll the hardware counters on their own interval. `975` is written against `971` |
| `target/linux/mediatek/patches-6.12/978-net-skbuff-don-t-BUG-on-bad-arguments-to-pskb_expand_head.patch` | Backport of `c7d8bc3dd511` (net-next, 2026-10-07, not marked for stable): `pskb_expand_head()` returns `-EINVAL` instead of `BUG()` for a shared skb or a negative headroom, with `WARN_ON_ONCE()` (the original's `DEBUG_NET_WARN_ON_ONCE()` does nothing without `CONFIG_DEBUG_NET`). NFQUEUE reinjection (`nfqws` of zapret) made the router panic ([openwrt/openwrt#26151](https://github.com/openwrt/openwrt/issues/26151)) |
| `target/linux/mediatek/patches-6.12/983-pppoe-optimize-hash-with-word-access.patch` | pppoe hash with 16-bit word access (`ff393252f99f`), from Linux mainline, not in 6.12 stable (rechecked on 6.12.122); `979` (`406bf2dc8d6d`), `980` (`b5b8c81836e2`), `981` (`e7b01bc0202a`, `generic/backport-6.12/625-v7.4-…` from `b945499b4f`) and `982` (`1e860f42f41c`) came with 25.12.7 (6.12.117–6.12.122 and 625) and were dropped |
| `target/linux/mediatek/patches-6.12/984-net-pppoe-update-GRO-to-the-merged-GRO-GSO-version.patch` | Turns OpenWrt's `generic/pending-6.12/650-net-pppoe-implement-GRO-support.patch` (Felix Fietkau's first version) into the version merged in Linux v7.2 (`55a5d8fca836`; OpenWrt main has it as `backport-6.18/650-v7.2-…`). Written against `650`: if OpenWrt changes `650`, rebuild it; drop both on a kernel that has `55a5d8fca836` |
| `target/linux/mediatek/patches-6.12/985-…987-*.patch` | Flowtable fixes from Linux 6.14 and mainline: `985` `d9d7b489416d` (clear the TCP MAXACK flag when a connection leaves the fast path), `986` `fdbaf5163331` (CLOSING state: a FIN or RST no longer sends the flow back to the slow path, closed connections get the 10 s CLOSE timeout), `987` `baa3c65435fb` (`skb_pull_rcsum()` when the software fast path pops a VLAN or PPPoE header). `985` and `986` are written in mainline's order after the 6.12.113 timeout rework (`03428ca5cee9`, with fix `53b3e60edb67`) that 25.12.7 brings: in 6.12 `nf_ct_refresh()` takes two arguments and `flow_offload_teardown()` uses `test_and_set_bit`; `986` keeps `NF_FLOW_CLOSING` at the end of `enum nf_flow_flags` so official kmods built against the 6.12 headers see every flag at its usual bit. Drop `985` and `986` on 6.14 or newer, `987` once the kernel has it. Not taken: `edd51a233438` (6.12 keeps no `dst` for direct-xmit flows such as PPPoE through the PPE) |
| `package/network/services/ppp/Makefile`, `package/network/services/ppp/patches/` | ppp 2.5.5 as in OpenWrt main (`dd72c4c198`, `b928103e17`, `b25d90b7e4`; PPPoA plugin without libatm, `ad18024862`), **without** main's ujail for pppd (`USERID`, `pppd.capabilities`, `pppd_acl.json`, `ppp-net-init`, `50-ppp-*-mode.sh`, the `postinst`): pppd runs as root with the credentials on its command line, as in 25.12. 2.5.3–2.5.5 fix out-of-bounds writes and reads in packet handling and tighten the permissions of scripts and secrets files. On a merge that updates ppp in 25.12, take upstream's version if it is 2.5.5 or newer and re-apply `ppp6-up` below |
| `package/network/services/ppp/files/ppp.sh` | Cherry-pick (`-x`) of main's `d6934586b6`: `reqprefix` and `ip6table` passed to pppd quoted, so a value with whitespace no longer turns into a stray pppd argument |
| `package/network/services/ppp/files/lib/netifd/ppp6-up` | With `ipv6 auto`, no `<iface>_6` when an enabled interface with `proto dhcpv6` already uses `@<iface>` or the PPP device (e.g. wan6 on `@wan`): both odhcp6c named their ubus object after the device, and netifd restarted the second about five times a second (GitHub issue #1). Checked at the next connect |
| `package/network/config/netifd/patches/000[1-6]-*.patch`, `PKG_RELEASE` in its `Makefile` | The netifd commits of 2026-10 from netifd 2026-10-28 in OpenWrt main (`1595cd7b25`, `8da363f546`, `edfe9877ee`, `1816971a93`, `e4b847c71b` with its `interface.h` context adjusted, `2922ee8232`): when netifd stops, it sends SIGTERM to pppd, udhcpc and odhcp6c instead of SIGKILL and waits for them, so a sysupgrade ends the PPPoE session with Terminate-Request and PADT and the DHCP clients release their leases |
| `package/network/services/bridger/patches/100-device-set-the-offload-device-before-attaching.patch`, `PKG_RELEASE` in its `Makefile` | After a crash or `kill -9` the flower rule of the old bridger instance stayed on `eth0` and kept forwarding a client that moved to another port; the startup cleanup now reaches the offload device |
| `package/libs/uclient/patches/10[1-2]-uclient-http-*.patch`, `PKG_RELEASE` in its `Makefile` | A response header line had to fit into uclient's 4 KiB read buffer; github.com sends a 4.4 KiB `Content-Security-Policy` line, so the update pages of the images up to R16 could not download from GitHub (their `fwupdate` downloads with `uclient-fetch`; the modular updater downloads with `curl`). Upstream now has `patches/001-…-16-KiB.patch` (openwrt/uclient#30), so our `100` (32 KiB) was dropped; `101` and `102` stay, refreshed on top of `001`: they add `UCLIENT_ERROR_INVALID_RESPONSE` (exit code 7) and fail at once on an invalid chunk length (which hung forever) and on a header line longer than the buffer. `PKG_RELEASE` 3 (upstream 2) |
| `package/network/services/bridger/Makefile` | bridger updated from Git HEAD 2025-10-23 to 2026-10-27 (`4b63ed4`): the 25.12 version offloads nothing on this router (VLAN check on a bridge without VLAN filtering, switch port refusals taken for success); `76dbaa8` removes a client's offloaded flows as soon as its FDB entry goes away or moves. On a conflict take the newer version if it contains `de7e00a`, `7a0d64f`, `2a2d126` and `76dbaa8` |
| `target/linux/generic/backport-6.12/722-03-v7.2-net-dsa-mt7530-error-out-on-failed-reads-in-ATC-VTCR.patch` | Main's `b814fe75f9` backport of Linux 7.2 `ed9adac35b8f` (main has it as `backport-6.18/721-03`): `mt7530_fdb_cmd()` and `mt7530_vlan_cmd()` poll with `regmap_read_poll_timeout()` and return the read error instead of treating a failed MDIO read as `0`; only the hunk context is adapted to 6.12, after `722-01`/`722-02` |
| `target/linux/generic/backport-6.12/799-0[1-7]-…-net-dsa-mt7530-….patch` | Backport of the upstream `mt7530` `.get_stats64` series (Linux 6.16) and its fix `07d995873960` (7.1): the switch's hardware port counters as the statistics of `wan` and `lan1`–`lan3`. Refreshed by `make target/linux/refresh` for 6.12.122 and again after `722-03`; only hunk headers moved |
| `package/network/services/dnsmasq/Makefile`, `package/network/services/dnsmasq/patches/` | `PKG_RELEASE` 7 (upstream 6); the Makefile and every upstream patch (`001`–`036`, `100`, `200`) are upstream's, as the merge brought the cherry-picked security fixes and the `2.94` series. The fork change is only `files/dnsmasq.init` below |
| `package/network/services/dnsmasq/files/dnsmasq.init` | One change of this build on top of the upstream file (`2cac72feed` reworks the same area, see [3.6](#36-re-validate-every-assumption-of-this-build) item 27): `dnsmasq_stop()` keeps `nameserver 127.0.0.1` (and `::1`) in `/tmp/resolv.conf` when the instance has `noresolv=1` instead of linking the ISP's `resolv.conf.auto`. With `noresolv` dnsmasq is told not to use the resolv file (the `https-dns-proxy` setup), yet the stop handed the router's own lookups to the ISP in every stop window. A procd jail with its own mount namespace and the host's network binds `/etc/resolv.conf` when it starts, so a service (re)started in such a window keeps the ISP's resolver file for its whole life: the NTP client, which retries while its servers do not resolve, then sends everything it resolves to the ISP long after dnsmasq is back. Now a jail created in a window binds the local resolver, and the lookups fail at once. A setup without `noresolv` (the default) keeps the fallback to the ISP's servers (see [3.6](#36-re-validate-every-assumption-of-this-build) item 27). Checked by the QEMU bench (`doh` and `update` groups) |
| `toolchain/gcc/Config.version`, `toolchain/gcc/common.mk`, `toolchain/gcc/patches-1[345].x/…` | GCC 15.3.0 from OpenWrt main: cherry-picks (`-x`) of `d8458334a7`, `59c07e6053` and `97424f9c86`, in this order (the last one alone conflicts). 15.3 fixes 15.2 regressions that match this build (aarch64, `-O2`, C23 by default). On a new series, drop them when its GCC 15 is 15.3 or newer |
| `target/linux/mediatek/mt7622/base-files/etc/init.d/bootcount` | `xiaomi,redmi-router-ax6s` case: NVRAM anti-brick flags; writes a flag only after `fw_printenv` listed the environment and stderr has no `Bad CRC`/`default environment` warning (`fw_setenv` would otherwise save its built-in default over the vendor's on a bad CRC), checks every write and reads the value back, logs `nvram verified` only then, and an error that names the keys with exit status 1 otherwise |
| `package/kernel/mt76/patches/0300`–`0421`, `PKG_RELEASE` in `package/kernel/mt76/Makefile` | 46 fixes on top of 25.12.7's mt76 (Git HEAD 2026-03-19, the fixes from Linux 6.18.55 and upstream's `0300` RX search fix): our `0300`–`0318`, `0320`–`0328`, `0330`–`0344` and `0346` are 44 commits of `openwrt/mt76` master up to 2026-11-20, `0329` from the Archer A5 v4 build (fair ACS survey) and our `0345` (RX reordering with MT7622 WED v1, which offloads TX only; `0346` needs it). What they fix and what was left out: [RESEARCH.md section 10](RESEARCH.md#10-wi-fi-driver-fixes-from-mt76-master). Each patch names its upstream commit; an adapted one says how in brackets (`0331` and `0339` keep `phy->tx_lock`, as our tree lacks `9571590b`; `0339` drops the `mt7996` hunk; `0346` refreshes context after `0342`; `0305` and the patches that edit code after upstream's `0300` insertions are rebased on 25.12.7). `0347`–`0421` are 62 later fixes for the two chips, on the same driver version ([RESEARCH.md section 10](RESEARCH.md#10-wi-fi-driver-fixes-from-mt76-master)). `PKG_RELEASE` 10 (upstream 4). Dropping them on an mt76 update: [2.2](#22-merge-the-new-tag) |
| `package/network/services/hostapd/patches/471-acs_survey_fallback_one_log.patch`, `472-acs_scan_duration.patch`, `923-AP-ignore-a-Deauth-Disassoc-TX-status-after-its-call.patch`, `PKG_RELEASE` in `package/network/services/hostapd/Makefile` | From the Archer A5 v4 build: `471` extends `470-survey_data_fallback.patch` to log one summary per missing survey field per ACS run; `472` adds `acs_scan_duration` (`0`–`1000` ms) so software-scan drivers without `SET_SCAN_DWELL` (`mt7615`, `mt7915`) honour the ACS dwell. From OpenWrt main: `923` (`e8e130a85f`) stops a delayed Deauth/Disassoc TX status from removing a station that has associated again. `PKG_RELEASE` 12 (upstream 11); the `src/ap/ucode.c` fix (`5b24069798`) came with 25.12.7 (`3c6af93e2b`), no fork edit |
| `package/network/config/wifi-scripts/files-ucode/usr/share/ucode/wifi/hostapd.uc`, `PKG_RELEASE` in `package/network/config/wifi-scripts/Makefile` | At 160 MHz on 5 GHz (`VHT160`, `HE160`, `EHT160`), deletes `acs_exclude_dfs` only when none of hostapd's three blocks (36–64, 100–128, 149–177) has all eight channels enabled, allowed at 160 MHz, without NO-IR and without radar detection. It mirrors hostapd's ACS: self-managed radios such as ath11k can keep a DFS-free block, while a radio with only DFS blocks starts after CAC instead of failing. It also runs before the hostapd configuration is generated: on 2.4 and 5 GHz it checks the configured channel and width against the radio's channel flags and hostapd's block layout. A forbidden channel starts at `auto`; a forbidden width at the next narrower allowed width (or `auto` at that width), without writing the UCI configuration. Allowed settings are unchanged, radios whose channel follows a station or mesh are skipped (`data.channel_follow` on main, `data.ap_start_disabled` on 25.12), the change is one log line with the country, and automatic selection keeps to the `channels` list, at a narrower width when its channels need one; after a fallback from a fixed channel a list without any allowed channel is left out of that start. The Japanese channels at 4.9 GHz (184 to 196) are left alone when they are allowed. With automatic selection, `acs_exclude_dfs` and a width below 160 MHz, a block with a radar channel does not count; when nothing is left at 20 MHz the result stays as before, and a width narrowed for that reason is logged as `acs_exclude_dfs excludes the radar channels`, not as a country limit |
| `package/network/config/wifi-scripts/files-ucode/lib/netifd/wireless/mac80211.sh` | Cherry-pick (`-x`) of main's `56d466a75d`: `setup_phy()` uses `config.country_code` for `iw reg set`, so the configured country applies before `hostapd.uc` reads the radio's channel flags. `wait_country()` waits up to about a second until the kernel reports that country, because `iw reg set` returns earlier ([openwrt/openwrt#27935](https://github.com/openwrt/openwrt/pull/27935), as the fallback below) |
| `package/kernel/linux/modules/netsupport.mk` | `kmod-l2tp` and `kmod-pppol2tp` without `AUTOLOAD`: `l2tp_ppp`/`l2tp_core` load on demand via `net-pf-24-proto-1` when `xl2tpd` opens a PPPoL2TP socket |
| `package/base-files/Makefile` | `CONFIG_PACKAGE_MAC80211_*` in `PKG_CONFIG_DEPENDS` (on top of the remittor patch) |
| `package/base-files/files/etc/uci-defaults/77_wireless` | Band-aware radio defaults (file added by the remittor patch), only for the untouched network of `wifi config` (from Deci8BelioS/openwrt-ax3200 `4fdbd72156`) and only without kept settings: the script exits while `/sysupgrade.tgz` is there, which `/etc/init.d/done` deletes after `uci-defaults` have run |
| `package/base-files/files/bin/config_generate` | `system.ntp.enable_server='1'` |
| `.gitignore` | `/files` removed, so that the rootfs overlay is tracked |
| `.github/ISSUE_TEMPLATE/bug-report.yml`, `.github/ISSUE_TEMPLATE/config.yml` | Short issue form for this build instead of OpenWrt's: description, release (from `/etc/ax3200_release`), model, how it was installed, steps, additional info; the device's wiki page instead of OpenWrt's feature request forum; label `bug` only |
| `.github/FUNDING.yml` | An upstream file that this build changes: lists the build's support page (`custom: [ 'https://dreyk007.github.io/support/' ]`), so GitHub shows the Sponsor button |
| `README.md` | Completely rewritten |

### 1.3. Carried until upstream has it

The changes of this fork that were sent upstream, or that upstream fixed in its own way. Rows marked *(Archer)* come from the Archer A5 v4 build, which submits them itself. Check this table on every update, minor or major. When one is upstream, replace our copy with the upstream version:
* take the newer package or feed revision that has it, or cherry-pick the upstream commit;
* drop our patch;
* adapt what depends on it here: defaults in `99-custom-settings`, translations, README.

The upstream version can behave differently from ours, so compare the behaviour, not only whether it applies. Status as of 2026-12-20; update a row when its status changes.

| Here | Upstream | Replace or drop when |
|---|---|---|
| `970` PPE flow accounting | [openwrt/openwrt#26107](https://github.com/openwrt/openwrt/pull/26107) (Alexander Goodkind), `736-06` carries our counter saving; our #26081 was closed in its favour | The release carries `736-06` of #26107 or another fix of the PPE accounting |
| `705` tag_mtk padding check | Main `9492d0fb9e` (2026-12-13, for 6.18): return `NULL` when `__skb_put_padto()` fails instead of sending the freed skb; applied here to 6.12's `705` | `openwrt-25.12` updates its `705` to `__skb_put_padto()` with the check, or the tagger gains the same early return; then drop our edit |
| `722-03` MT7530 ATC/VTCR read error | Main `b814fe75f9` backport of Linux 7.2 `ed9adac35b8f` (as `backport-6.18/721-03`); here as `backport-6.12/722-03` after `722-01`/`722-02` | `openwrt-25.12` carries the same fix (or `721-01`–`721-03` move to 6.12); then drop ours |
| `988` PPE untracked bindings | [openwrt/openwrt#27361](https://github.com/openwrt/openwrt/pull/27361) (Brien Oberstein), `pending-6.18/736-07` at head `2e7d500190` (2026-12-11), open; ported here to 6.12 on `970` | Upstream or #26107 carries `736-07` (or a 6.12 version); replace ours with it |
| `989` flowtable: do not clear the offload bit twice | Linux `8147f6e61e16` (net-next; OpenWrt main `e8dd3e1e15` as `707-v7.5`) | The kernel has `8147f6e61e16` |
| `990` bridge NTF_USE as a learned frame | [openwrt/openwrt#27552](https://github.com/openwrt/openwrt/pull/27552) (Andrea Pesaresi) at head `bba4be13ef3c8eef649a6976c7c09b618225b49a` (2026-12-22), open; no upstream commit | Upstream takes #27552 or the bridge carries the fix |
| `991`, `992` and mac80211 `007`: a flow follows its client to another bridge port | OpenWrt main `279704475c`, `09fe0f8140`, `d014acb494`; Linux `3ae37eafd366`. The `991` part is not merged in Linux (Julius Bairaktaris, nf-next v12 `20261219112730.2589380-1-julius@bairaktaris.de`) | A 6.18 series: main has them as `706-01`, `706-02`, `708` and mac80211 `007` |
| `971` flowtable: hardware counters before a flow is removed | Superseded by Pablo Neira Ayuso's "netfilter: flowtable: retrieve stats on flow deletion" ([nf-next v4](https://lore.kernel.org/netfilter-devel/20261029122749.196486-1-pablo@netfilter.org/)), which needs a backport with its mtk_ppe part adapted to `736-03`/`736-04`; #26107 carries `971` as `708` meanwhile | The kernel or #26107 has it |
| bridger update to `4b63ed4` | `[25.12]` [openwrt/openwrt#26484](https://github.com/openwrt/openwrt/pull/26484): bridger `8c0806b` as in main, without the client bridge build (`4ebd95bbb0`) | 25.12 has #26484 (bridger past `4b63ed4`) |
| bridger `patches/100-…` | [nbd168/bridger#17](https://github.com/nbd168/bridger/pull/17) | Upstream bridger attaches a port after it sets `dev->offload_dev` |
| uclient `patches/10[1-2]-…` | Our [openwrt/uclient#22](https://github.com/openwrt/uclient/pull/22) and [openwrt/uclient#20](https://github.com/openwrt/uclient/pull/20) are closed: uclient fixed the long header lines itself. `openwrt-25.12` carries the 16 KiB buffer as `001-…-16-KiB.patch` (openwrt/uclient#30) since 25.12.7, so `100` is dropped. `102` corresponds to uclient's `33d346a888` (in main, not in 25.12), `101` to the open [openwrt/uclient#33](https://github.com/openwrt/uclient/pull/33); each stays until `PKG_SOURCE_VERSION` contains its counterpart |
| `feeds-patches/luci/000[12]` (DDNS status) | [openwrt/luci#9154](https://github.com/openwrt/luci/pull/9154), in LuCI master since 2026-10-30 (`967b74154a`, `377df0286d`), not yet in `openwrt-25.12` | The LuCI feed revision has them |
| `feeds-patches/packages/0001` (xl2tpd as C17) *(Archer)* | Fixed another way: xl2tpd 1.3.20 ([openwrt/packages#31377](https://github.com/openwrt/packages/pull/31377)), master since 2026-11-21, not in `openwrt-25.12` | The feed has 1.3.20, or xl2tpd builds with GCC 15 as it is |
| `feeds-patches/packages/0002` (https-dns-proxy backup) *(Archer)* | [openwrt/packages#31416](https://github.com/openwrt/packages/pull/31416), closed on 2026-11-26 in favour of the same fix in [mossdef-org/https-dns-proxy#13](https://github.com/mossdef-org/https-dns-proxy/pull/13), open | The package version has either (`dhcp_backup()` tests that `doh_backup_server` exists). The `doh_backup` cleanup of `99-custom-settings` stays |
| `feeds-patches/packages/0003` (https-dns-proxy daemon 2026.10.19) | [mossdef-org/https_dns_proxy#1](https://github.com/mossdef-org/https_dns_proxy/pull/1) was closed on 2026-12-03: the package's maintainer wants it to build aarond10's daemon again, and the package update to `e83e0b6118` (2026.10.19) waits for the maintainer's consent. The init script's reload fix [mossdef-org/https-dns-proxy#14](https://github.com/mossdef-org/https-dns-proxy/pull/14) is not carried here | The package builds a daemon with `63c49b4` (aarond10 `e83e0b6118` or newer) |
| `feeds-patches/packages/0005` (https-dns-proxy, reboot) | [mossdef-org/https-dns-proxy#16](https://github.com/mossdef-org/https-dns-proxy/pull/16), merged on 2026-12-09 (`1793616ba9`) | The packages feed has it |
| netifd `patches/000[1-6]` | [openwrt/netifd#116](https://github.com/openwrt/netifd/pull/116), cherry-picks for netifd's `openwrt-25.12` branch; the `[25.12]` package update follows | The release's netifd (`PKG_SOURCE_VERSION`) contains `2922ee8232` |
| `ppp6-up` | [openwrt/openwrt#26998](https://github.com/openwrt/openwrt/pull/26998) (main), there as a check in `ppp.sh`, because main's jailed pppd cannot read the configuration; the `[25.12]` cherry-pick follows the merge | 25.12 has it: replace ours with it |
| `hostapd.uc` 160 MHz DFS rule | [openwrt/openwrt#26996](https://github.com/openwrt/openwrt/pull/26996) (main), open: reworked after an ath11k test by the author of [#26398](https://github.com/openwrt/openwrt/pull/26398), which touches the same spot; that author also tested it on ath10k and ath11k; the `[25.12]` cherry-pick follows the merge | `openwrt-25.12` carries it |
| `hostapd.uc` channel and width fallback | [openwrt/openwrt#27935](https://github.com/openwrt/openwrt/pull/27935) (main), open; it touches the same spot as #26996 and #26398, and a `[25.12]` cherry-pick follows the merge. It falls back to `auto` or a narrower width when the country forbids the configured channel or width. Main's version skips radios by `data.channel_follow` instead of `data.ap_start_disabled`. The PR also carries `wait_country()` in `mac80211.sh` | `openwrt-25.12` carries it |
| `mac80211.sh` `country_code` | In main as `56d466a75d` (Felix Fietkau), not in `openwrt-25.12` | `openwrt-25.12` has it |
| mt76 `0345` (RX reordering with WED v1) | Sent to linux-wireless (`[PATCH mt76]`, 2026-11-28) and taken unchanged the same day into Felix Fietkau's `mt76` branch ([nbd168/wireless `e65c6a4e5b1e`](https://github.com/nbd168/wireless/commit/e65c6a4e5b1e)); in openwrt/mt76 as `eca8d9cd0d`, in OpenWrt main's mt76 since 2026-12-08 (`a09ffc456d`), not in `openwrt-25.12` | 25.12's mt76 has it |
| mt76 `0329` *(Archer)* | [openwrt/mt76#1191](https://github.com/openwrt/mt76/pull/1191), open | mt76 `PKG_SOURCE_VERSION` contains it ([2.2](#22-merge-the-new-tag)) |
| hostapd `923` (`e8e130a85f`) | In main only | `openwrt-25.12` carries it |
| hostapd `471`, `472` *(Archer)* | Not submitted | On a new series, check `470` first: main removed it in `4fccf6885a`, and `471` extends it |
| mt76 `0347`–`0421` | 62 fixes from `openwrt/mt76`, the `mt76` branch of `nbd168/wireless` and [openwrt/openwrt#26409](https://github.com/openwrt/openwrt/pull/26409) | mt76 `PKG_SOURCE_VERSION` contains them; compare by subject ([2.2](#22-merge-the-new-tag)) |

---

## 2. Minor Release (e.g. 25.12.6 → 25.12.7)

Expected effort: few conflicts. The 25.12.6 → 25.12.7 merge had 10, all in files this branch had cherry-picked ahead of the release (the Makefiles of mt76, uclient, wifi-scripts, dnsmasq, dropbear, hostapd, ppp and ca-certificates, and dnsmasq's patches `100` and `200`). A simulation that replayed the whole 25.12 cycle (v25.12.0 → v25.12.6, 598 upstream commits, 1367 files) against this branch produced **0 conflicts**; the 15 files changed on both sides were merged automatically.

Below, `NEW=25.12.7` and `OLD=25.12.6`.

### 2.1. Preview the merge (does not change anything)

```bash
git fetch upstream --tags
git merge-tree --write-tree --name-only HEAD v$NEW
echo $?        # 0 = clean merge; 1 = conflicts, the conflicted files are listed after the first line
```

### 2.2. Merge the new tag

The branch is published, so merge instead of rebasing:

```bash
git switch xq-25.12
git tag backup/pre-v$NEW                                   # local safety point
git merge --no-ff v$NEW -m "Merge tag 'v$NEW' into xq-25.12"
```

If a conflict happens anyway:

* `README.md` — keep ours (`git checkout --ours README.md`); upstream only has the generic OpenWrt README.
* `.github/FUNDING.yml` — keep ours: it lists the build's support page.
* Makefiles / scripts — keep both changes: take upstream's version and re-apply the fork's lines (see [1.2](#12-this-builds-commits)).
* Files this branch cherry-picked ahead of the release (a minor release brings them itself) — take upstream's version, keep the fork's lines, and set the package's `PKG_RELEASE` one above its previous value in this branch (or one above upstream's, whichever is higher), so the packages with our changes differ from the official ones: mt76 (also refresh the `03xx` patches that the new release's patches touch; hunk headers and context only), uclient (upstream's `001`, our `101`/`102` on top), dnsmasq (upstream's patches, our `dnsmasq.init`), dropbear (upstream's), hostapd (upstream's Makefile and patches, our `471`, `472`, `923` applied on top), wifi-scripts (our `hostapd.uc` rules and `mac80211.sh` change), ppp (our 2.5.5), ca-certificates (upstream's update).
* `git add <file>` for each resolved file, then `git commit`.

If the new release changed `package/kernel/mt76` (a new Git HEAD or more fixes cherry-picked from Linux stable), drop the `package/kernel/mt76/patches/03xx-*.patch` that it now contains: compare their `Subject:` lines with the new upstream patches and, after a Git HEAD update, check with `git -C <mt76 clone> merge-base --is-ancestor <commit> <new PKG_SOURCE_VERSION>` (each `03xx` patch names its upstream commit). If the new release adds patches that change code our `03xx` patches edit, refresh those patches too (hunk headers and context only; say how in brackets in the patch, as for `0331`/`0339`). Then run `make package/kernel/mt76/{clean,compile} V=s` and make sure every remaining `03xx` patch still applies without offsets or fuzz.

Check the version: `grep -nF '$(VERSION_NUMBER),$(VERSION_NUMBER),' include/version.mk` must show the new version number.

### 2.3. Update the feeds

The release commit pins new feed revisions in `feeds.conf.default`:

```bash
./scripts/feeds update -a
./scripts/feeds install -a
```

`build.sh` runs the same commands and in between applies `feeds-patches/<feed>/*.patch`; when running them by hand, apply the patches too (`git -C feeds/luci apply "$PWD"/feeds-patches/luci/*.patch`). A pinned feed is not updated once cloned, so `build.sh` first restores the files the patches touch; a feed whose `^commit` pin moved in `feeds.conf.default` keeps its old clone until `feeds/<name>` (with `feeds/<name>.*`) is removed, then `./scripts/feeds update -a` clones the new revision. If a patch no longer applies to a new feed revision, the feed probably has the fix already: look for its `Subject:` in the feed's `git log` and delete the patch. Then go through the feed patches in [1.3](#13-carried-until-upstream-has-it).

### 2.4. Update the official vermagic

Every release has a new kernel vermagic. The official kmods of the new release must already be published on `downloads.openwrt.org` (the script falls back to the official mirrors in `VERMAGIC_MIRRORS` when it does not answer), otherwise the script fails (on purpose) and keeps the old list:

```bash
./vermagic_update.sh mediatek mt7622     # creates vermagic-mediatek-mt7622-$NEW.list, removes the old list
cat vermagic-mediatek-mt7622-$NEW.list   # e.g. 6.12.xxx-1-<32 hex digits>
git add -A vermagic-mediatek-mt7622-*.list
```

If the kernel version of the release changed, the script also checks that the official repository has kmods for exactly this kernel.

### 2.5. Re-validate the seed configuration

```bash
cp ax3200.config .config && make defconfig
./scripts/diffconfig.sh > /tmp/ax3200.config.new
diff ax3200.config /tmp/ax3200.config.new
```

No output means nothing changed. Otherwise review the difference (renamed/removed packages or options), then `cp /tmp/ax3200.config.new ax3200.config`. Never edit the seed by hand.

### 2.6. Build

```bash
./build.sh
```

The build stops if there is no vermagic list for the release: when neither `downloads.openwrt.org` nor its mirrors answer, `build.sh` warns and uses the committed list of the release, since a released version keeps its vermagic. With `CONFIG_ALL_KMODS=y` all ~1100 kmods are built, so the first build after a release update takes longer. If an optional (`=m`) kmod fails to build, exclude it in the seed (as done for `kmod-rtl8812au-ct`) instead of ignoring the error. If a kernel patch no longer applies after a kernel version bump (e.g. `970-...preserve-PPE-flow-accounting` or `971-netfilter-flowtable-...`), refresh it with `make target/linux/refresh` and review the result. If OpenWrt itself backports the `mt7530` `.get_stats64` commits, the `799-0*` patches no longer apply: drop ours.

### 2.7. Check kernel configuration parity with the official build

Official kmods only work if our kernel configuration matches the official one (see README, section 7). Compare it with the `.config` from the official SDK of the new release — see [Appendix B](#appendix-b-kernel-configuration-parity-check). Only these differences are acceptable:

* compiler: `CONFIG_GCC_VERSION`, `CONFIG_CC_VERSION_TEXT`, `CONFIG_CC_HAS_*`, `CONFIG_LD_ORPHAN_WARN_LEVEL`, `CONFIG_WERROR`;
* `CONFIG_RUSTC_*`: the Rust compiler of the build host, which Kconfig records even with `CONFIG_RUST` off (the GitHub runner has one, the official build does not); only Rust code in the kernel uses them;
* `CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL` / `..._ONDEMAND`;
* `CONFIG_ZRAM_BACKEND_*`, `CONFIG_ZRAM_DEF_COMP*`.

Anything else (especially networking options) must be fixed before flashing the image.

The release workflow makes the same comparison after its build (`.github/scripts/check-config.py kernel`) and publishes nothing when another option differs; when the official SDK cannot be downloaded it only warns.

### 2.8. Flash and verify on the device

```bash
# on the router
sysupgrade -T /tmp/openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb   # dry run
sysupgrade    /tmp/openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb
```

Then run the checks from [Appendix C](#appendix-c-on-device-verification), in particular the **official kmod load test**.

### 2.9. Update the documentation and publish

```bash
grep -rn "$OLD" README.md README.ru.md BUILDING.md BUILDING.ru.md UPGRADING.md   # version numbers, vermagic hash (README section 7)
# edit, then:
git add -A && git commit -m "Update to OpenWrt $NEW"
git push origin xq-25.12
git tag -d backup/pre-v$NEW
```

Then run *Actions → Build AX3200 firmware → Run workflow* on `xq-25.12` with an empty release tag: it builds the firmware and publishes the release `v$NEW-ax3200-r1` (see [BUILDING.md](BUILDING.md#build-and-release-with-github-actions)).

---

## 3. Major Release (e.g. 25.12 → 26.xx)

### 3.1. Do not merge the new series into `xq-25.12`

A simulation of merging upstream `main` into `xq-25.12` produced **1093 conflicted files**, of which only **10** are files touched by this fork. The rest are conflicts between the 25.12 stable branch (backports, version bumps) and `main` — upstream never merges these branches either. Instead, a new branch is created from the new release tag and the fork's commits are ported on top of it.

### 3.2. Choose the base

* If the `remittor` tree publishes a branch for the new series, base on it: its patches are then already ported and only this build's commits have to be cherry-picked (skip [3.4](#34-port-the-remittor-patches)).
* Otherwise base on the upstream release tag:

```bash
git fetch upstream --tags
git switch -c xq-26.xx v26.xx.0
```

### 3.3. Collect the commits to port

```bash
OLDBASE=v25.12.6
git log --reverse --no-merges --format='%h %an | %s' $OLDBASE..xq-25.12
```

### 3.4. Port the remittor patches

Cherry-pick the **required** and **recommended** patches from [1.1](#11-patches-from-the-remittor-tree), oldest first. Skip the patches for other devices: they are the biggest source of conflicts and are not used by the AX3200 build.

```bash
git log v26.xx.0 --oneline --grep "improve transitive dependencies" --grep "provides/depends fix"  # already upstream?
git cherry-pick -x <commit>
```

### 3.5. Port this build's commits

```bash
git cherry-pick -x $(git log --reverse --no-merges --author=Dreyk --format=%h $OLDBASE..xq-25.12)
```

Known conflict points and how to resolve them:

| File | Resolution |
|---|---|
| `target/linux/mediatek/mt7622/config-6.12` | The kernel version of a new series usually changes, and the file becomes `config-<new kernel>`; git reports *modify/delete*. Re-apply the change to the new file: `CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y` and `# CONFIG_CPU_FREQ_DEFAULT_GOV_ONDEMAND is not set` (the other `DEFAULT_GOV_*` options stay unset), then `git rm` the old file. |
| `.../mt7622/base-files/etc/init.d/bootcount` | Re-add the `xiaomi,redmi-router-ax6s)` case; check that upstream did not add its own handling for this board. |
| `package/base-files/Makefile` | Re-add the `CONFIG_PACKAGE_MAC80211_*` symbols to `PKG_CONFIG_DEPENDS` (needs the remittor Wi-Fi defaults patch). |
| `package/base-files/files/bin/config_generate` | Re-apply `enable_server='1'` in the `system.ntp` block. |
| `.gitignore` | Remove the `/files` line again. |
| `README.md` | Keep ours. |
| `vermagic-mediatek-mt7622-25.12.6.list` | Delete; it is regenerated in [3.7](#37-build-flash-verify-and-publish). |

During a cherry-pick: resolve, `git add <files>`, `git cherry-pick --continue`; `git cherry-pick --skip` drops a commit that is no longer needed.

### 3.6. Re-validate every assumption of this build

A new series can change any of the underlying facts. Check each item before building:

1. **Toolchain:** the default GCC version of the new series. If it already is the version selected in the seed, drop `CONFIG_TOOLCHAINOPTS` / `CONFIG_GCC_USE_VERSION_*` from the seed.
2. **Seed configuration:** run [2.5](#25-re-validate-the-seed-configuration); review renamed/removed packages and `KERNEL_*` options.
3. **Kernel config parity:** keep `CONFIG_ALL_KMODS=y` and `# CONFIG_KERNEL_KALLSYMS is not set` and re-run [Appendix B](#appendix-b-kernel-configuration-parity-check) against the new SDK. Re-check excluded kmods (`kmod-rtl8812au-ct` may build again; other kmods may fail).
4. **Vermagic infrastructure:** `include/kernel-defaults.mk` still calls `scripts/getvermagic.sh`, and `include/feeds.mk` still adds the kmods repository line for both apk and opkg variants.
5. **Flash layout:** `DEVICE_COMPAT_VERSION` of `xiaomi_redmi-router-ax6s` in `target/linux/mediatek/image/mt7622.mk`. If it changed, sysupgrade with kept settings is refused and the README installation section needs an update.
6. **Wi-Fi / WED / HFO:** the `wed_enable` parameter of `mt7915e`, `kmod-nft-offload`, the `flow_offloading*` firewall options.
7. **Packet steering:** `package/network/config/netifd/files/usr/libexec/network/packet-steering.uc` still pins threaded NAPI and only sets the per-queue `rps_flow_cnt` (then `rps_sock_flow_entries` in `99-bbr.conf` is still needed); the decision against `irqbalance` still holds.
8. **Defaults script:** option names used by `99-custom-settings` (`https-dns-proxy` `force_dns`; for the announced NTP server `dhcp.lan.dhcp_option`, and that `man dnsmasq` (`--dhcp-option`) still names `0.0.0.0` as the address of the system running dnsmasq; for the option 42 decision check that `sysntpd` has `enabled` default 1 and `enable_server` default 0, that `/etc/rc.d/S??sysntpd` marks it enabled, and that the device of `lan` is `network.lan.device` (or `br-lan` for an old `type bridge` section, else `network.lan.ifname`); for the `doh_backup` cleanup the dnsmasq options `doh_backup_server`, `doh_backup_noresolv` and `doh_server`, the canary domains and the proxy addresses as `/etc/init.d/https-dns-proxy` derives them: `listen_addr`, and `listen_port` or 5053 counting up, and that the service selects its dnsmasq instances by `dnsmasq_config_update` (`*`, a section name or an index, default `*`); `luci_statistics` plugin sections, `system.@system[0].zram_*`, procd `system.@service[0].respawn_*`, `dropbear` `Interface`; for watchcat its package default in `/rom/etc/config/watchcat`, the options `mode`, `interface`, `period`, `pingperiod` and the list `pinghosts`, and that `watchcat.sh` in `restart_iface` mode resolves `@wan` once when it starts, to the L3 device for `ping -I` (none while `wan` is down, then it pings through the default route) and to the interface `wan` for `ifup`, and counts a check as passed when any host answers), and the LuCI theme logic (`99-custom-settings`, `files/etc/init.d/luci-themes`): themes are detected by `/usr/share/ucode/luci/template/themes/<name>/header.ut` (the check LuCI itself does in `luci-base/ucode/runtime.uc`), each theme package must still register itself in `30_luci-theme-<name>` as `/luci-static/<name>` without changing an existing active theme, and `luci-theme-footstrap` must still be available.
9. **Sysctl names** in `99-bbr.conf` (`sysctl -a` on the device after flashing).
10. **NVRAM anti-brick:** the U-Boot variables used by `bootcount` are still the right ones. The `fw_printenv`/`fw_setenv` of the image warn on a bad CRC and fall back to their built-in default environment, and `fw_setenv` would write that default over the vendor's environment: the script writes nothing when the read fails or when stderr says `Bad CRC` or `default environment` (check that message with each new `u-boot-tools`; any other warning does not stop it), checks every write and reads the value back. The QEMU bench covers the logic with mocked tools on a file; the router's own binary was tried on files in the twin.
11. **PPE accounting patch (`970-...`, `736-06` of openwrt/openwrt#26107):** drop it once the release carries `736-06` from #26107 or another fix of the PPE accounting; otherwise check that `generic/pending-*/736-03`/`736-04` still exist and refresh it; verify with a large download through the router that `nlbw -c show` grows by the downloaded amount and never jumps by ~4 GB, and with the bucket test of [RESEARCH.md section 3](RESEARCH.md#3-traffic-accounting-with-hardware-offloading) that a flow keeps counting when another flow binds in its PPE bucket.
12. **Flowtable teardown patch (`971-...`):** check whether upstream `flow_offload_work_del()` in `net/netfilter/nf_flow_table_offload.c` now fetches the flow stats itself; drop the patch then, otherwise refresh it. It works together with the MIB read in `970-...`: after a TCP FIN the PPE unbinds the entry by itself, so the final poll has to read the hardware counter of an unbound entry. Verify with downloads that close their connection right after the transfer (e.g. `curl -o /dev/null` of a 300 MiB file, and 30 x 10 MiB on separate connections): after ~40 s (`nlbwmon` refresh interval) `nlbw -c show` must have grown by the downloaded amount plus ~5% headers, not by 50-85% (300 MiB) or ~4% (10 MiB) of it.
13. **`mt7530` port counters backport (`generic/backport-6.12/799-0*`):** kernels from 6.16 on have `.get_stats64`, so drop `799-01`…`799-06`. Keep `799-07` (or drop it too) depending on whether the new kernel already has `07d995873960` ("net: dsa: mt7530: fix .get_stats64 sleeping in atomic context", Linux 7.1, likely backported to 6.18.y stable): without it reading `/proc/net/dev` logs "BUG: sleeping function called from invalid context". Verify that `cat /sys/class/net/wan/statistics/rx_bytes` grows by the downloaded amount during an offloaded download and that `dmesg` stays clean.
14. **mt76 fixes (`package/kernel/mt76/patches/03xx-*.patch`):** a new series builds a newer mt76, so most of them are included already; drop those as described in [2.2](#22-merge-the-new-tag). After flashing, check `cat /sys/kernel/debug/ieee80211/wl0/mt76/radio` a few times: on a busy 2.4 GHz channel the sensitivity must move away from `ofdm=-98 cck=-110` (SCS working).
15. **Feed patches (`feeds-patches/<feed>/*.patch`):** the new series pins newer feeds; drop the patches they contain ([1.3](#13-carried-until-upstream-has-it)). `build.sh` stops at a patch that does not apply ([2.3](#23-update-the-feeds)).
16. **SmartRG flowtable patches (`972`–`975`):** check whether upstream or OpenWrt took them or an equivalent (compare with the current `990-08-*` patches of the SmartRG tree) and drop or refresh them; `975` must follow `971`. Verify with the firewall reload test of [RESEARCH.md section 3](RESEARCH.md#3-traffic-accounting-with-hardware-offloading): an offloaded flow keeps counting across `/etc/init.d/firewall reload` and leaves no entry in `/sys/kernel/debug/ppe0/bind`.
17. **Wi-Fi flowtable hotplug (`20-firewall-wifi`):** check whether the new kernel adds a returning device to a flowtable by itself (`nf_tables_flowtable_event()` in `net/netfilter/nf_tables_api.c` handling `NETDEV_REGISTER`); drop the script then. Verify: after `wifi down; wifi up`, `nft list flowtable inet fw4 ft` lists the `wl*-ap0` devices again within ~10 s.
18. **bridger:** bridger stays in the image but off by default, on only in the *Maximum throughput* mode ([RESEARCH.md section 12](RESEARCH.md#12-several-wi-fi-clients-latency-and-wed)); re-run those tests if a new mt76 or WED version changes the hardware path. Drop the bridger update and `patches/100-…` as in [1.3](#13-carried-until-upstream-has-it); the 25.12.7 base carries the L2 subflow fix (`736-06`). Verify with [RESEARCH.md section 11](RESEARCH.md#11-wi-fi--lan-throughput-and-bridger): two transfers from a wired PC to a 5 GHz client one after the other, both at ~10 % router CPU, with the `Sent hardware` counter in `tc -s filter show dev eth0 ingress` growing during both; after `kill -9 $(pidof bridger)` during a transfer, the restarted bridger replaces the rule (its counter starts from 0).
19. **BPF toolchain:** the seed sets `CONFIG_BPF_TOOLCHAIN_HOST=y`, so bridger's BPF program is compiled with the build host's `clang`/`llvm` (installed by `build.sh --install-deps`) and the flags of `include/bpf.mk`. The kernel verifier checks it when bridger loads it, so a bad compiler shows up at once as a bridger that does not start. OpenWrt 25.12's LLVM 21.1.6 is that of Ubuntu 26.04 (the default runner); LLVM 18 also works but gives a different object. Building LLVM from source (`CONFIG_BPF_TOOLCHAIN_BUILD_LLVM=y`) takes tens of minutes on 24 threads, hours on a 4-core runner, and several GB. For a new series, check that the host `clang` is at least `CLANG_MIN_VER` of `include/bpf.mk` and that `bpf.mk` finds `llc`, `opt`, `llvm-dis` and `llvm-strip` without a version suffix.
20. **Operating modes (`luci-app-tuning`):** the page and the `tuning` command write `firewall` `flow_offloading`/`flow_offloading_hw`, `network.globals.packet_steering`, `cpufreq.settings.governor` (`/etc/init.d/cpufreq` then also writes `cpufreq.settings.rate_limit_us` to `policy*/schedutil/rate_limit_us`; check that the tunable still exists per policy), the `sqm` `queue` of the WAN (`enabled`, `interface`, `download`, `upload`, `qdisc`, `script`), `options mt7915e wed_enable` in `/etc/modules.conf`, and enable or disable `/etc/init.d/bridger`. Check these names and the init scripts (`firewall`, `packet_steering`, `sqm`) in the new series, and that the modes of `tuning.uc` still match the measurements (re-run the tests of RESEARCH.md sections 9, 11–13 when the hardware path, mac80211 or the packet steering script change). After flashing: `tuning set lowlatency`, `reboot`, `tuning status` shows `lowlatency` with `wed_running` false; `tuning set balanced`, `reboot`. The page leaves the SQM rate fields empty while SQM is off and the configuration has the example rates of `sqm-scripts` (`interface` `eth1`, `download` 85000, `upload` 10000 in `/etc/config/sqm`), and the SQM mode takes this example over when the WAN has no queue: check that the values are still these. Footstrap replaces the page's lists with its own, which follow the values the page sets. The governors on offer are those of `scaling_available_governors`; a kernel without frequency scaling (the QEMU twin) gets the two of the modes. For the queue of the WAN the names netifd gives the protocol devices of the image (`ppp.sh`: `<proto>-wan` for `ppp`/`pppoe`, `xl2tpd`: `l2tp-<interface>`) and the network `device` sections (`8021q`/`8021ad`, `name`, `ifname`) are assumptions; check them when a protocol package or netifd changes.
21. **Firmware updates (`luci-app-fwupdate` and `ax3200-update.sh`):**
    * "Keep my packages" relies on apk 3 as in 25.12: the world format (`name><hash` for a package added from a file, `!name` conflicts), `apk add` without arguments applying an edited world, `--simulate`, `--wait`, the text `OK: N distinct packages available` after `apk update`, `/lib/apk/db/installed` and `/lib/apk/packages/<name>.list`; on sysupgrade keeping `/lib/upgrade/keep.d/*` and running `/etc/uci-defaults` on the first boot; on netifd reading protocol handlers only when it starts. Test it by restoring a package set with a replacement (`dnsmasq-full`), a removal, a disabled service, a protocol (`luci-proto-wireguard`) and a package from a file.
    * The update check relies on `curl` following GitHub's redirects over https (an https URL may only redirect to https), `ubus call system validate_firmware_image` and `sysupgrade -T`/`-n` as in 25.12, and on the tag format `v<OpenWrt version>-ax3200-r<N>`, which the router compares; the `uclient-fetch` wrapper of `ax3200-update.sh` serves the scripts of the tags up to R16. If a release cannot be installed over the previous one with kept settings (flash layout, `DEVICE_COMPAT_VERSION`, settings), run the workflow with `upgrade: manual` or `reset` and the notes.
    * Every image records the repository it checks (a fork built by its own workflow records the fork; from R10 on `Dreyk007/openwrt-ax3200`, R9 and older have no update check). After a rename, routers find new releases only through GitHub's redirect from the old name, and only while the image URLs in `release.json` start with the old name: keep them so until those routers have updated. Create a new repository under the old name only when no image in use records it, and first point the links in older release notes to the new name. Attestations name the repository a release was built in (`gh attestation verify --repo`, `gh release verify`).
    * `ax3200-update.sh` runs the current `fwupdate` and `fwupdate-packages` on builds back to R6. It relies on: its raw URL with `HEAD` (`https://raw.githubusercontent.com/<repo>/HEAD/ax3200-update.sh`, so the default branch must serve the current script); the `.tag` of `release.json` existing as a git tag, so the raw URLs of `package/ax3200/luci-app-fwupdate/root/usr/libexec/fwupdate` and `fwupdate-packages` resolve — and, when those scripts import ucode modules (`fwupdate.<name>`), of the modules under `package/ax3200/luci-app-fwupdate/root/usr/share/ucode/fwupdate/` at the same tag and of the modules they import in turn, which the script downloads and runs with `ucode -L` first (a release whose scripts import nothing, R16, runs as before; on an image without `/usr/share/fwupdate/build.json` the script writes the ax3200 values there first — the `AX3200_UPDATE_RAW` environment variable replaces `https://raw.githubusercontent.com` for tests); the commands and state files of `fwupdate` (`check`, `download`, `/tmp/fwupdate/{status,download}.json`, `/tmp/fwupdate/firmware.bin`) and `fwupdate-packages` (`list`, `request <tag>`, `forget`); the `release.json` schema (`tag`, `latest`/`releases` with `date`, `url`, `upgrade`, `note`, `note_url`, `changes`, `sysupgrade`); `fwupdate` of the tags up to R16 calling `uclient-fetch -T <seconds> -O <file> <url>` through the shell, which the `curl` wrapper replaces (exit `0`; `HTTP error <code>` and exit `8`; exit `4`; the modular scripts call `curl` directly); `/tmp/sysinfo/board_name` (`xiaomi,redmi-router-ax6s`), `curl`, `ucode`, `jsonfilter`, and `keep.d` keeping `/etc/fwupdate/`. `render.uc` in the script has a text for every `error` of `download.json` (since R17 also `changed` and `release`): a new error code needs one there.
    * So both scripts must work with the `ucode`, ucode modules and files of every build back to R6: a newer `ucode`, another module or a file only the new image has breaks the update command for R6–R14. Whenever `fwupdate` or `fwupdate-packages` changes, test `ax3200-update.sh` once from R9 before publishing the release.
    * **Updater core and package compatibility (API level 1):** the level is `api` in `build.json` (1). Level 1 is the launchers' commands, arguments, deadlines and exit codes; the exports of `fwupdate.onoff` and `fwupdate.selfupdate` that the updater code may use; the plugin's methods and answers; the files under `/tmp/fwupdate` (including `updater.lock/`, `updater.old/` and `updater.new/`) and `/etc/fwupdate`; `build.json`; the uci options; and what the loaders pass to the page and notice code. A change to any of these raises the level. The manifest's `api` lists the levels the package works with: a core of another level refuses it, and its built-in code still installs a new image. The updater code is written for the ucode and LuCI of the oldest image with a core, R17; from R18 on each new package is run on an R17 twin before release. Check for a module or a command before using it rather than comparing versions. State files gain fields: readers tolerate unknown ones and existing fields keep their meaning. `restore.json` keeps its format: package rN writes it and the built-in code of rN's image reads it after the flash. The support window is R16 and newer: nothing of the self-update goes into `/etc/fwupdate/`, so R16 sees no new file of it after a return. A package must never name a core file (`ucode/fwupdate/onoff.uc`, `ucode/fwupdate/selfupdate.uc` or a loader). No module reached from `/usr/libexec/fwupdate` or `/usr/libexec/fwupdate-packages` by `ax3200-update.sh` imports `fwupdate.selfupdate`; the launchers load it with `require()` only when the file exists.
22. **zapret users (README section *zapret*):** Zapret Manager rewrites the line `meta l4proto { tcp, udp } flow offload @ft;` of `/usr/share/firewall4/templates/ruleset.uc` into `... ct original packets ge 30 flow offload @ft;`; without it zapret misses the connections of wired clients. Check that firewall4 still has that line. The seed has `ip-full` instead of the default `ip-tiny`: Steer of Zapret Manager depends on `ip-full`, which conflicts with an `ip-tiny` in the image's world ([RESEARCH.md section 14](RESEARCH.md#14-zapret-and-flow-offloading)).
23. **uclient (`package/libs/uclient/patches/10[1-2]-…`, on top of upstream's `001`):** drop them as in [1.3](#13-carried-until-upstream-has-it). On the router, `uclient-fetch -O /dev/null https://github.com/` must complete: GitHub's longest response header line is over 4 KiB (`curl -sS --http1.1 -D - -o /dev/null https://github.com/ | awk '{ if (length > m) m = length } END { print m }'`).
24. **PPPoE (`983`–`987`, ppp, `ppp6-up`, netifd patches):** a 6.18 series has `55a5d8fca836` (drop `984` with `650`) and the 6.14 flowtable fixes (drop `985`, `986`); check each of `983` and `987` against the new kernel (`979`–`982` came with 25.12.7). `986` adds `NF_FLOW_CLOSING` at the end of `enum nf_flow_flags` only for kmod ABI; upstream's order is fine once the official kmods are built with it. Keep ppp without ujail unless the series' ppp needs it. `ppp6-up` relies on odhcp6c naming its ubus object `odhcp6c.<device>` (`src/ubus.c`); drop the check if odhcp6c stops doing that. Drop the netifd patches once the series' netifd has them. Verify on the PPPoE bench: a sysupgrade with a session up sends Terminate-Request and PADT before the reboot.
25. **160 MHz DFS exclusion (`hostapd.uc`):** on a new `wireless-regdb`, check `db.txt` again to verify that no country has a DFS-free 160 MHz block next to one with DFS. If one appears, dropping `acs_exclude_dfs` for `VHT160`/`HE160`/`EHT160`/`EHT320` drops a useful exclusion there.
26. **Changes carried until upstream has them:** go through [1.3](#13-carried-until-upstream-has-it) and replace the ones that moved upstream with the upstream version.
27. **dnsmasq `resolv.conf` rework (`2cac72feed`):** the commit (2026-11-02, on `upstream/main` only; `upstream/openwrt-25.12` does not have it, and the 25.12.7 merge needed no change) is "dnsmasq: replace resolv.conf.d/resolv.conf atomically": `/tmp/resolv.conf` points at `$RESOLVCONF` (`/tmp/resolv.conf.d/resolv.conf`), written atomically, and the stop links that file to `resolv.conf.auto` through `dnsmasq_resolvconf_link()`. A series from main after it, or a 25.12 release that backports it, brings the rework; this build's change in `dnsmasq_stop()` (keep `127.0.0.1` under `noresolv`, [section 1.2](#12-this-builds-commits)) is written against the old form, so the merge conflicts. Re-apply it in the reworked stop: write `nameserver 127.0.0.1` (and `::1`) into `$RESOLVCONF.$cfg` instead of linking `resolv.conf.auto`, then `mv` and `dnsmasq_resolvconf_link` as the file does. Check with the QEMU bench that the `doh` group's `0005` capture and the `update` group's flash capture show no DNS lookup from the router to `192.0.2.1`, that the jailed-resolver check passes, and that the control still shows its LAN leak. If 25.12 or upstream takes the change itself, drop ours.
28. **Channel and width fallback (`hostapd.uc`):** the check reads the nl80211 channel flags in the radio's `freq_ranges` and hostapd's 5 GHz block starts (36/149 alignment). On a new kernel, `wireless-regdb` or `wifi-scripts`, run the `wifi` group of the QEMU bench (`BO` channel, `BO` with channels `52-64` and `165` and `acs_exclude_dfs`, `SV` width, `PA` unchanged); if a country's flags differ from `db.txt` (`iw phy`, `iw reg get`), check that hostapd's `bw_80`/`bw_160` tables and the block layout still match.

29. **Bridge NTF_USE (`990`):** a refresh with `NTF_USE` (`bridge fdb replace … master use dynamic`) without a VLAN updates one entry, VID 0 or on a bridge with VLAN filtering the PVID, and fails with `EINVAL` on a filtered port without a PVID. bridger names the VLAN of an entry that has one (`bridger_nl_fdb_refresh()`). Check on a new kernel: learn an address on one bridge port, refresh it, move it to a second port; switchdev gets the deletion and the addition, with and without VLAN filtering. Drop with [openwrt/openwrt#27552](https://github.com/openwrt/openwrt/pull/27552).

30. **Flows that follow their client (`991`, `992`, mac80211 `007`):** a 6.18 series brings its own versions, drop ours. The `roam` group of the QEMU bench has to pass. On the router: start a download on 5 GHz with hardware offloading, change to 2.4 GHz and back; it has to go on both times, and `/sys/kernel/debug/ppe0/bind` must not keep an entry of the download while the client is on 2.4 GHz.

### 3.7. Build, flash, verify and publish

1. Generate the vermagic list: `./vermagic_update.sh mediatek mt7622` (needs published official kmods of the new release), commit it.
2. Build with `./build.sh`, check kernel parity ([Appendix B](#appendix-b-kernel-configuration-parity-check)).
3. Flash. When moving between series, start with `sysupgrade -T` and read the compatibility message; a clean flash (`sysupgrade -n`) is the safe default for a major upgrade. Keep a configuration backup (`sysupgrade -b`).
4. Run the full [Appendix C](#appendix-c-on-device-verification) checklist.
5. Update the README and BUILDING files (versions, the branch name in `git clone -b xq-25.12 …` in BUILDING, vermagic hash, any changed facts) and this document.
6. Publish the new branch and a release tag:

```bash
git push -u origin xq-26.xx
```

   Make `xq-26.xx` the default branch on GitHub (*Settings → General → Default branch*), so that the workflow and the README links point to it, then run *Actions → Build AX3200 firmware → Run workflow* on `xq-26.xx`; it publishes the release `v26.xx.0-ax3200-r1`. Check that the OpenWrt CI workflows that came with the new release branch are disabled.

---

## Appendix A: Simulating a Merge Without Touching the Working Tree

`git merge-tree` performs a merge in memory and lists the conflicted files; the branch and the working tree are not modified.

```bash
# Real merge of an upstream ref into the current branch
git merge-tree --write-tree --name-only HEAD v25.12.7

# Proxy for a future update of a similar size: replay an older upstream range in reverse.
# Conflicts appear exactly where those upstream changes overlap with the fork's changes.
git merge-tree --write-tree --name-only --merge-base=v25.12.6 HEAD v25.12.5   # size of one point release
git merge-tree --write-tree --name-only --merge-base=v25.12.6 HEAD v25.12.0   # whole series so far
```

The first output line is a tree ID; with exit code 1 the following lines are the conflicted files.

## Appendix B: Kernel Configuration Parity Check

1. Get the kernel `.config` of the official build from the SDK of the release (the archive is ~250 MB; only one file is extracted):

```bash
VER=25.12.7
URL=https://downloads.openwrt.org/releases/$VER/targets/mediatek/mt7622
SDK=$(curl -fsS $URL/ | grep -oE 'openwrt-sdk-[^"]+\.tar\.zst' | head -1)
mkdir -p /tmp/sdk && curl -fsS "$URL/$SDK" | tar --zstd -x -C /tmp/sdk --wildcards '*/linux-mediatek_mt7622/linux-*/.config'
OFFICIAL=$(find /tmp/sdk -path '*linux-mediatek_mt7622/linux-*/.config' | head -1)
OURS=$(ls -d build_dir/target-aarch64_cortex-a53_musl/linux-mediatek_mt7622/linux-*/.config | head -1)
```

2. Compare them (symbols missing from a file count as `n`; the list of what may differ is in the script):

```bash
.github/scripts/check-config.py kernel "$OFFICIAL" "$OURS"
```

For 25.12.7 the result was 14 differences (18 on a host with Rust), all from the acceptable list in [2.7](#27-check-kernel-configuration-parity-with-the-official-build).

3. Optional: compare the `struct module` size of an official and of our module (it must be equal, 640 bytes on 25.12.6 and 25.12.7):

```bash
readelf -SW <module>.ko | grep gnu.linkonce.this_module
```

## Appendix C: On-Device Verification

```bash
# Version and kernel
grep DISTRIB_DESCRIPTION /etc/openwrt_release; cat /proc/version
ls /proc/kallsyms 2>/dev/null || echo "KALLSYMS disabled (expected)"
ls /etc/uci-defaults/          # must be empty: all first-boot scripts succeeded

# Official kmod load test
apk update
apk add kmod-dummy && modprobe dummy && ip link add test0 type dummy && ip link del test0 && echo "official kmod OK"
dmesg | grep -i "section size must match"   # must print nothing
rmmod dummy; apk del kmod-dummy

# Optimizations
cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor               # schedutil
cat /sys/devices/system/cpu/cpufreq/policy0/schedutil/rate_limit_us        # 10000
cat /sys/module/mt7915e/parameters/wed_enable                              # Y
nft list flowtables | grep "flags offload"                                 # hardware offload
cat /proc/sys/net/core/rps_sock_flow_entries                               # 1024
sysctl net.ipv4.tcp_congestion_control net.netfilter.nf_conntrack_max      # bbr, 32768
cat /proc/swaps; cat /sys/block/zram0/comp_algorithm                       # zram0, [lz4]
for i in $(grep ethernet /proc/interrupts | cut -d: -f1); do cat /proc/irq/$i/effective_affinity_list; done
for p in $(pgrep -f napi/); do echo "$(cat /proc/$p/comm) $(grep Cpus_allowed_list /proc/$p/status | cut -f2)"; done
logread | grep bootcount                                                   # "nvram verified"
tuning status | grep '"profile"'                                          # "balanced"
pidof bridger || echo "bridger off"                                         # bridger off (default)

# Services
nslookup openwrt.org 127.0.0.1                 # DNS through https-dns-proxy
uci get https-dns-proxy.config.force_dns       # 0
iwinfo | grep -E "ESSID|Channel|Encryption"
logread | grep -iE "error|fail" | tail -20
```

While traffic flows through the router, `grep -c BND /sys/kernel/debug/ppe0/bind` (PPE entries) and `[HW_OFFLOAD]` entries in `/proc/net/nf_conntrack` confirm that hardware flow offloading is active. While a wired PC sends to a 5 GHz client, `tc -s filter show dev eth0 ingress` lists its `bridger` rule with `in_hw` and a growing `Sent hardware` counter.
