# AGENTS.md

Guidance for AI coding agents (and people) working on this repository.

**Documentation, read by topic:**
- `README.md`: what the build does, for users; `BUILDING.md`: building and releasing.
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
  assumption about upstream into the checklist in section 3.6.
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

- Build with `./build.sh --ccache --qemu` and run `tests/qemu/bench.sh` before a router test;
  test on the router only what QEMU cannot show (the last item). The twin is `armsr/armv8` with
  the seed's packages and `-mcpu=cortex-a53+crypto+crc`; it drops `ALL_KMODS` and skips the
  vermagic sync, which both serve only the router's official kmods.
- The router and the twin share no target tree (`target-aarch64_cortex-a53_musl` versus
  `target-aarch64_generic_musl`, each with its own kernel headers). One checkout builds both;
  the router's `.config`, manifest and `sha256sums` stay the same after a QEMU build.
- ARM `virt` numbers virtio-MMIO cards in reverse order of the QEMU command line, so the bench
  adds the WAN card first and the guest's `eth0` is LAN. armsr has no network layout of its own:
  `board.d/99-default_network` makes `eth0` the LAN and `eth1` the WAN at first boot, so the
  defaults that need `wan` run as on the router.
- `mac80211_hwsim` radios come up as 6 GHz radios, which `77_wireless` does not configure for
  the AX3200. The bench sets the AX3200 bands in the guest and runs `77_wireless` again. hwsim
  rejects the antenna and distance settings (`-95` in the log); that is not a fault of the image.
- QEMU cannot show the MT7622/MT7915 radios and WED, the PPE, the MT7531 ports, NAND/UBI, the
  U-Boot environment, LEDs and buttons, or speed. Test those on the router.
- `tests/qemu/bench.sh` runs the base checks and the groups `pppoe`, `wifi`, `l2tp`, `doh`, `update`
  and `downgrade`; `--only pppoe,l2tp` runs some groups (a list naming `update` or `downgrade` also
  runs `doh`, whose servers their reboot waits need), `--official` boots the official armsr image
  after its `sha256sums`, `--shell` opens a shell in the LAN namespace afterwards, `--hook <file>`
  sources a Bash file after boot instead of the checks. Results and the serial console go to
  `tmp/qemu-bench/`. A full run takes about 12 minutes, about 20 with `--prev-image`: the `doh`
  group reboots the guest twice (the reboot leak of feed patch `0005` and its control) and `update`
  flashes the image with the settings kept and boots it twice more; `downgrade` flashes its own
  image and boots the guest twice more. `update` needs a twin built with a release tag
  (`AX3200_RELEASE=v25.12.6-ax3200-r99 ./build.sh --ccache --qemu`) and runs after `doh`; a twin
  without the tag skips it. In the `doh` group's `0005` capture and in the `update` group's flash
  capture no DNS lookup of the router may reach the ISP, neither a LAN query nor the router's own
  lookups; a deterministic `doh` check stops dnsmasq, restarts the NTP client in that window (a
  procd jail binds the resolver file when it starts, so the client keeps it for its whole life) and
  requires every jailed process to see only the local resolver. The control reboot reports its own
  lookups without failing.
- `--prev-image <file>` serves the twin image of an earlier release at `$FWU_URL/prev/<file>` and,
  after `update`, runs the group `downgrade` (the group needs the `doh` group's servers for its
  reboot captures too): the guest downloads the image and flashes it with plain `sysupgrade`, the
  settings kept, as LuCI's *Flash new firmware image* page does; the earlier release's first boot
  must run its defaults, log no fwupdate/uci/rpcd error and keep the settings that `update`
  compared; its `fwupdate-packages` and `luci.fwupdate` must answer on the kept files of the later
  release without starting a restore; `apk` must install `tree` from the served repositories (the
  shared build key) and remove `luci-app-wol`; its own `fwupdate check` must offer this twin with
  method `auto`, and `ubus call luci.fwupdate upgrade` with *Keep my packages* must return to it,
  the settings intact and the restore ending `done`. Without `--prev-image`, or when `update` did
  not end on this twin with the packages restored, the group skips with the reason. The image must
  be the twin of `v25.12.6-ax3200-r16` — the group's `DG_TAG`, which changes when the oldest
  supported release does. Build the twin of an earlier release from its tag with the `build: add
  armsr QEMU twin` commit (`7d94802a35`) cherry-picked and its own `AX3200_RELEASE`, e.g. for r16:
  `git checkout v25.12.6-ax3200-r16 && git cherry-pick 7d94802a35 && AX3200_RELEASE=v25.12.6-ax3200-r16 ./build.sh --ccache --qemu`.
- `--ui <minutes>` keeps the twin up with the release server and its r98 state instead of the
  checks, and forwards the guest's LuCI to TCP 127.0.0.1:18080 of the bench's own (the
  container's) network namespace, so that the update page opens in a browser through a tunnel
  to that port. `tmp/qemu-bench/ui.txt` says how to run a command in the guest
  (`tmp/qemu-bench/ui-guest.sh`), write a `release.json` for another tag with the bench's own
  `fwu_release` (ask for it with `tmp/qemu-bench/ui-release.sh <tag>`) and stop the session
  (`tmp/qemu-bench/ui.stop`); minutes are 1–240 and the option cannot be combined with
  `--hook`, `--shell` or `--only`.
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

- `README.md` and `README.ru.md` change together, as do `BUILDING.md` and `BUILDING.ru.md`.
- Plain language for users. Implementation details (patch numbers, file paths, how something was
  fixed, internal tooling) belong in `UPGRADING.md` and `RESEARCH.md`, not in the README.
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
