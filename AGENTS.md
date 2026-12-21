# AGENTS.md

Guidance for AI coding agents (and people) working on this repository.

**Documentation, read by topic:**
- `README.md`: what the build does, for users; `BUILDING.md`: building and releasing;
  `FORKING.md`: what a fork sets up and changes.
- `UPGRADING.md`: every file the fork adds or changes (1.2), what waits upstream and when to drop
  the fork's copy (1.3), moving to a new OpenWrt release (2, 3).
- `RESEARCH.md`: the measurements behind the defaults, a section per topic, each ending with its
  decision. Do not propose a rejected option again without new data.

OpenWrt's own `.github/llm-review-rules.md` applies to patches. This file only adds what those
documents do not cover.

## Rules

- **Measure before changing a default**, and record the setup, method, numbers and decision in
  `RESEARCH.md`.
- **Keep the documentation of the fork complete:** a new file or an edit of an upstream file goes
  into the table in `UPGRADING.md` section 1.2, a change sent upstream into section 1.3, a new
  assumption about upstream into the checklist in section 3.6, a new repository setting or a
  value tied to this repository into `FORKING.md`.
- **The owner's devices:** flashing, rebooting or changing the configuration of the owner's
  router needs the owner's explicit OK for each step. Say what the step does (reboot, minutes
  without network) before asking.

## Building and testing

- A single package: `make package/<name>/compile` after `make defconfig` with the package
  selected. LuCI apps build through `feeds/luci/luci.mk`, so the feeds must be installed. A full
  build takes long: run it in the background and check its log.
- Test a package on a router without reflashing: `apk add --allow-untrusted <file>.apk` (local
  builds are not signed with a key the image trusts). After replacing LuCI files, clear
  `/tmp/luci-indexcache*` and `/tmp/luci-modulecache`; browsers keep scripts by their `?v=`
  stamp, which follows the mtime of `/lib/apk/db/installed`. In an image that is the date of
  the last commit, or the build time when the tree had uncommitted changes (`build.sh`).
- ucode: a syntax check is `ucode <file>` on the router (a CLI prints its usage); an rpcd plugin
  loads with `ucode -e 'loadfile("<file>")()'`. There is no `fs.statvfs`; a failed
  `uclient-fetch -q` exits 8 on HTTP errors, 4 on connection errors and 7 on an invalid chunk
  length or a header line longer than its buffer (the uclient patches of this build). A status
  line it cannot parse ends the connection early, so that exits 4 too. The updater itself
  downloads with `curl` and maps its exit codes in `fetch.uc` (an https URL may only redirect to
  https, the deadline and the image's speed limit are curl's own options).
- Update check: the hidden option `fwupdate.settings.url` points a router at a test server that
  serves a fake `release.json` (written by `.github/scripts/fwupdate-release-json.py`) and an
  image. Remove it afterwards; sysupgrade keeps it.
- "Keep my packages" without reflashing: after `fwupdate-packages save`, put the router back to
  the packages of its image by writing `/rom/etc/apk/world` to `/etc/apk/world` and running
  `apk add`. A package that provides one of the image (`dnsmasq-full`) stays until a
  `!dnsmasq-full` line forces the swap. Then write `/etc/fwupdate/restore.json` with
  `"state": "pending"` and the release, and run `fwupdate-packages retry`.
- `pkill -f <pattern>` kills the shell that runs it when the pattern is part of its own command
  line (e.g. `ssh host 'pkill -f …'`); keep a PID file instead.
- If the agent reaches the router over Wi-Fi, start commands that restart Wi-Fi detached on the
  router, or the session dies with the link.

### QEMU first

- Build with `./build.sh --ccache --qemu` and run `tests/qemu/bench.sh` as root before a router
  test. On the router test only what QEMU cannot show: the MT7622/MT7915 radios and WED, the
  PPE, the MT7531 ports, NAND/UBI, the U-Boot environment, LEDs and buttons, and speed.
- The twin is `armsr/armv8` with the seed's packages and `-mcpu=cortex-a53+crypto+crc`; it drops
  `ALL_KMODS` and skips the vermagic sync, which serve only the router's official kmods. The two
  share no target tree, so one checkout builds both and the router's `.config`, manifest and
  `sha256sums` stay the same after a QEMU build.
- ARM `virt` numbers virtio-MMIO cards in reverse order of the QEMU command line: the bench adds
  the WAN card first, so `eth0` is LAN as `board.d/99-default_network` expects. `mac80211_hwsim`
  radios come up as 6 GHz radios: the bench sets the AX3200 bands, resets both networks to the
  untouched `wifi config` state (`OpenWrt`, `none`, empty key, disabled) and runs `77_wireless`
  again; the group also checks that kept user networks (open, OWE, WPA-Enterprise, a `wifinet`
  without `default_radio` on an off radio, and untouched networks while `/sysupgrade.tgz` exists)
  stay identical, and the update group compares `wireless` across its kept-settings flash; hwsim
  rejects the antenna and distance settings (`-95` in the log), not a fault of the image.
- Options: `tests/qemu/bench.sh --help`. What a group checks: the comment that opens its section
  in `bench.sh` and the comment of each check. Results and the serial console go to
  `tmp/qemu-bench/`. A full `--prev-image` run takes about 44 minutes with `--jobs 2`.
- The group `update` needs a twin built with a release tag
  (`AX3200_RELEASE=v25.12.7-ax3200-r99 ./build.sh --ccache --qemu`), else it skips. `--prev-image`
  takes the twin of the oldest supported release (`DG_TAG` in `bench.sh`); build it from its tag
  with the twin commit cherry-picked: `git checkout v25.12.6-ax3200-r16 && git cherry-pick
  7d94802a35 && AX3200_RELEASE=v25.12.6-ax3200-r16 ./build.sh --ccache --qemu`.
- The group `rollback` needs the twins `/work/r15`, `/work/r16`, `/work/r17` and the
  target-kernel `kmod-dummy` repositories `/work/kmods/r15-r16`, `/work/kmods/r17` with their
  signing key; without any of them it skips and names what is missing. Build them in a throwaway
  task (each build replaces `bin/`):
  - Twins: R15 and R16 from their tag with the twin commit, R17 from `188b903678`:
    `git checkout v25.12.6-ax3200-r15 && git cherry-pick 7d94802a35 && AX3200_RELEASE=v25.12.6-ax3200-r15 ./build.sh --ccache --qemu`
    (the same with `r16`); `git checkout 188b903678 && AX3200_RELEASE=v25.12.6-ax3200-r17 ./build.sh --ccache --qemu`.
    Copy `bin/targets/armsr/armv8/openwrt-armsr-armv8-generic-squashfs-combined-efi.img.gz` and
    `openwrt-armsr-armv8-generic.manifest` into `/work/r15`, `/work/r16`, `/work/r17`.
  - `kmod-dummy` repositories: build the R15 twin and the R17 tree with
    `CONFIG_PACKAGE_kmod-dummy=m` (R17's `build.sh` already selects it; add the same `echo` line
    to the R15 twin's QEMU `build.sh`). Selecting it changes the kernel config hash, so the
    package's `kernel=` dependency does not match the twin's kernel: extract
    `bin/targets/armsr/armv8/packages/kmod-dummy-6.12.112-r1.apk` into a directory tree owned by
    root, and repack it with
    `staging_dir/host/bin/apk mkpkg -F <root> -I name:kmod-dummy -I version:6.12.112-r1 -I 'description:The dummy network device' -I arch:aarch64_generic -I license:GPL-2.0-only -I origin:feeds/base/kernel/linux -I 'depends:kernel=<kernel version from the target manifest>' -I provides:kmod-dummy-any -s post-install:<scripts>/post-install -s pre-deinstall:<scripts>/pre-deinstall -s post-upgrade:<scripts>/post-upgrade -o <repo>/kmod-dummy-6.12.112-r1.apk`
    (scripts from the build's `build_dir/target-*/linux-armsr_armv8/packages/apk-aarch64_generic/kmod-dummy`;
    the R15/R16 repositories share the kernel, use the R15 twin's build, the R17 repository uses
    `188b903678`). Make a throwaway key with
    `openssl ecparam -name prime256v1 -genkey -noout -out /work/kmods/sign-key.pem && openssl ec -in /work/kmods/sign-key.pem -pubout -out /work/kmods/sign-pub.pem`,
    and in each repository run `staging_dir/host/bin/apk mkndx --allow-untrusted --sign-key
    /work/kmods/sign-key.pem --output packages.adb kmod-dummy-6.12.112-r1.apk`.
- The group `rollback` runs the error cases, the R17-with-R18-package round and the R15 target
  round trip by default (about 24 min; full bench about 44 min); `RB_TARGETS="r17 r16 r15"` runs
  all three target round trips (about 43 min for the group, a 63 min full bench).
- `--ui <minutes>` keeps the twin and its release server up and forwards its LuCI to TCP
  127.0.0.1:18080 of the bench's network namespace; `tmp/qemu-bench/ui.txt` lists the helpers
  (another release, the support link, updater test packages, offline, a waiting restore, stop).
- The ISP side of the bench runs in network namespaces of the host's kernel, so the bench needs
  root with `NET_ADMIN` and `SYS_ADMIN`, `/dev/net/tun`, `/dev/ppp` and the host modules
  `ppp_generic`, `pppoe`, `gre`, `l2tp_ppp`. In a plain Debian container:
  `docker run --rm -it --cap-add=NET_ADMIN --cap-add=SYS_ADMIN --security-opt seccomp=unconfined
  --device=/dev/net/tun --device=/dev/ppp -v "$PWD:/work/openwrt" -w /work/openwrt debian:stable-slim`,
  then `DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates bash coreutils findutils
  grep sed gawk util-linux iproute2 qemu-system-arm qemu-efi-aarch64 dnsmasq bind9-dnsutils udhcpc
  openssh-client curl gzip python3 python3-cryptography tcpdump nftables git iputils-ping iperf3
  pppoe kea-dhcp6-server xl2tpd`.

## LuCI and ucode

- Follow the layout of `luci-app-tuning`: a JS view, an rpcd ucode plugin in
  `root/usr/share/rpcd/ucode/<name>.uc` returning `{ 'luci.<name>': methods }`, `menu.d`,
  `acl.d`, `po/templates/*.pot` and `po/ru/*.po`.
- Every `_()` string needs a Russian translation. LuCI's tools keep the catalogues in sync:
  `feeds/luci/build/i18n-scan.pl package/ax3200/<app> > package/ax3200/<app>/po/templates/<name>.pot`,
  then `feeds/luci/build/i18n-update.pl package/ax3200/<app>/po` (needs gettext). The catalogues
  are kept sorted, without `#:` locations and without line wrapping, and these tools add both:
  bring each `.pot` and `.po` back with `msgcat --no-location --no-wrap -s -o <file> <file>` and
  delete the `.po~` backup that `msgmerge` leaves, so that the diff holds only the new strings.
  Then translate the new `msgstr`s; `msgfmt -c` checks the result.
- rpc calls time out: run anything that touches the network (checks, downloads) in the
  background (`(cmd) </dev/null >/dev/null 2>&1 &`) and let the page poll a status file. Do not
  use `start-stop-daemon -x /bin/sh`: it starts nothing while any shell runs.
- An rpcd plugin waits for the commands it runs, and rpcd answers nothing else meanwhile. Never run
  another package's init script there, not even `enabled`: banIP's asks rpcd over ubus for the
  package list while it loads, so rpcd hung until ubus gave up after 30 s and LuCI reported
  "XHR request timed out".
- `E('p', E('a', …))` renders an empty `<p>`: a single element as the second argument is taken
  for the attributes. Write `E('p', {}, E(…))` or pass an array. Nested arrays among children are
  not flattened (an `<a>` turns into its URL as text).
- Pages that poll must not rebuild buttons when nothing changed, or a click can land on a removed
  element.
- Test both themes. Bootstrap aligns `.cbi-page-actions` its own way (use an own flex row) and
  draws lists in sections without bullets. Footstrap draws every button inside a notification
  plain, and its client-side router sweeps notifications away on page changes; the Overview runs
  its includes before the page is shown, and `oneshot()` only once per session.
- LuCI caches the menu tree per session in the browser: a renamed menu entry shows after the next
  login.
- Dates in views: format with `document.documentElement.lang`, the LuCI language, not the
  browser's.

## Writing for users

- `README.md` and `README.ru.md` change together, as do `BUILDING*.md` and `FORKING*.md`.
- Plain language for users. Implementation details (patch numbers, file paths, how something was
  fixed, internal tooling) belong in `UPGRADING.md` and `RESEARCH.md`, not in the README.
- Release numbers have a capital R in all texts that people read, forum posts included (R17,
  R6–R14); tags, paths and commands stay as they are.
- UI texts: say what happens and what it costs, with measured numbers where there are some.
  Leave out the obvious (that a reboot interrupts the network, that one has to log in again) and
  do not say which languages a text comes in.
- Code comments are in English only.

## Commits

- Work on `xq-25.12`. Commit messages: `<area>: <what>` (`build:`, `docs:`, `luci-app-tuning:`,
  `mediatek: mtk_ppe:` …), a body that explains why, with measurements where they matter.
- Commits in this fork carry no AI attribution trailers (no `Co-Authored-By`). They are signed
  with the owner's key through the repository's git configuration; do not bypass it.
- Combine related commits before they are pushed. Push only when the owner asks; never rewrite
  pushed history without the owner's explicit OK.

## Upstream contributions

- Fixes that matter beyond this device go upstream: kernel and OpenWrt patches to
  openwrt/openwrt, bridger fixes to nbd168/bridger, LuCI fixes to openwrt/luci.
- Prepare them on separate branches from the upstream branch, authored under the owner's real
  name (OpenWrt does not accept pseudonyms), with `Assisted-by: LLM` and a sentence in the PR
  that discloses the AI assistance. The agent never adds `Signed-off-by` and never sends or opens
  anything: the owner reviews, signs off and submits.
- A patch file submitted to OpenWrt starts with a `From <sha> Mon Sep 17 00:00:00 2001` line, or
  its bot flags it. Check commits with OpenWrt's formality checker
  (`openwrt/actions-shared-workflows`, `check_formalities.sh`) before they are submitted. A
  stable-branch backport (`[25.12]`) follows the merge in main and carries
  `(cherry picked from commit …)`.
- To build OpenWrt main with a BPF package (bridger) using the host's clang, set
  `CONFIG_DEVEL=y` and `CONFIG_BPF_TOOLCHAIN_HOST=y`: without `CONFIG_DEVEL` the choice is hidden
  and main builds LLVM from source.

Changes waiting upstream, and when to drop the fork's copy: `UPGRADING.md` section 1.3. Update it
when a status changes. The README section *Sent Upstream* says only what was sent and where: no
review or waiting statuses, only a note once a change is merged.

## Working with the owner

- Plan larger features first and get the plan approved.
- Report what actually happened, including failed steps and results that contradict an earlier
  conclusion.
