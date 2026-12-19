# luci-app-fwupdate — firmware updates for an OpenWrt build

Checks the GitHub releases of a firmware build, shows a notice on the LuCI Overview page and
installs a new release from the update page (*System → Build updates*), with the settings kept
and, if wanted, the user's packages installed again after the update.

The package names no device of its own: an OpenWrt build that publishes its releases on
GitHub passes its values in and can switch *Keep my packages* off.

## What a build provides

Five options, shown under this package in `menuconfig`:

| Option | Meaning | Example |
|---|---|---|
| `CONFIG_FWUPDATE_NAME` | how the build is called in the page title and the notice; empty: no name | `AX3200 / AX6S` |
| `CONFIG_FWUPDATE_ID` | the id in the release tag `vX.Y.Z-<id>-rN` and in the release file; letters, digits and `_` — **required** | `ax3200` |
| `CONFIG_FWUPDATE_PROTECTED` | space-separated packages of the build that *Keep my packages* never removes | `luci-app-tuning` |
| `CONFIG_FWUPDATE_PACKAGES` | *Keep my packages* (default on) | `y` |
| `CONFIG_FWUPDATE_SUPPORT_URL` | the project's support page, shown as one line on the update page until a `release.json` names another one; empty: no line | `https://dreyk007.github.io/support/` |

The build stops with a message while `ID` is empty, and when `SUPPORT_URL` is neither
empty nor an `https://` URL. The package writes the values to `/usr/share/fwupdate/build.json` at
build time:

```json
{"name":"AX3200 / AX6S","id":"ax3200","protected":["luci-app-tuning"],"features":{"packages":true},"support":"https://dreyk007.github.io/support/"}
```

The updater reads them only from there. From the id follow the release file `/etc/<id>_release`
(written by the build, see below) and the release tags `vX.Y.Z-<id>-rN`.

The build also writes `/etc/<id>_release`, three shell assignments:

```
RELEASE='v25.12.6-ax3200-r99'
REPO='Dreyk007/openwrt-ax3200'
COMMIT='153520f894…'
```

`RELEASE` names the installed release (`''` for a local build: the router then reports "local
build" and does not install anything by itself), `REPO` is the GitHub repository whose releases
the router checks, `COMMIT` is shown to nobody but recorded in the check. The repository comes
only from here, so a fork's images follow the fork; the build takes it from its CI (the
workflow's repository) or from a GitHub `origin` remote. An image whose `REPO` is empty (a local
build from a tree without one) has nothing to check: the check fails with `norepo` and the page
says so. `build.json` carries a `repo` only when `ax3200-update.sh` prepares an image older than
the modular updater, whose release file may name none.

`release.json` comes from `.github/scripts/fwupdate-release-json.py` (carried in this repository; another build can copy it): it
publishes, under the GitHub release of a tag, the sysupgrade image with its size and SHA256,
the list of releases with their changes, and per release how it may be installed (`auto`,
`reset`, `manual`). With `--support-url` it also writes `"support": {"url": "<url>"}` (an empty
URL hides the support line; without the option the field is left out). The updater reads
`release.json` of the latest release; the hidden uci option `fwupdate.settings.url` points it at
a test server instead.

## Commands

```
fwupdate check            # read release.json, write /tmp/fwupdate/status.json
fwupdate download         # read release.json again, download and verify the image
fwupdate-packages list    # packages added to or removed from the image (JSON)
fwupdate-packages save    # write that list to /etc/fwupdate/packages.json
fwupdate-packages request <tag>   # save the list, ask for it after the update to <tag>
fwupdate-packages forget          # drop such a request
fwupdate-packages boot    # first boot after a flash: a request for this release becomes pending
fwupdate-packages pending # exit 0 while a restore waits to run
fwupdate-packages restore # install the saved packages, retry without a connection
fwupdate-packages retry | cancel | dismiss | status
```

Exit codes: `0` done, `2` no connection (worth trying again soon), `1` any other error.
`fwupdate-packages pending` exits `0`/`1`. A check never writes to the flash; everything else
lives in `/tmp` or `/etc/fwupdate`.

## Downloads

`release.json` and the image are fetched with `curl` (`fetch.uc`): an https URL — every GitHub
URL — may only redirect to https, the connect timeout (30 s), the total deadline (60 s for the
check, 840 s for the image) and the speed limit (the image: less than 1 KiB/s for 60 s is a
stall) are curl's own limits, and its exit codes are mapped to the errors the page and
`ax3200-update.sh` know:

| curl exit | error |
|---|---|
| 0 | none |
| 22 | `http <code>`, or `http` without a code |
| 35, 58, 59, 60, 77, 83, 90, 91 | `tls` |
| 5, 6, 7, 16, 18, 52, 55, 56, 92 | `network` |
| 28 | `stalled` (the check reports it as `network`) |
| 23 | `space` (the check reports it as `response`) |
| anything else, e.g. 1, a refused redirect | `response` |

Before a download starts, `download()` reads `release.json` again and writes `download.json` with
`checking: true` while it does. When the image of the same release was already downloaded and
verified (same tag and SHA256, same upgrade method, `firmware.bin` still there), it writes the old
`download.json` back as `ready` and returns without another download; otherwise it removes the old
image and downloads again, or stops with `changed` when another release is the latest now or the
upgrade method changed.

## The support link

`CONFIG_FWUPDATE_SUPPORT_URL` is the build's default support link; empty means no line. A release
can name another one or hide the line without new firmware through `release.json`:

```json
"support": { "url": "https://example.org/support/" }
```

`fwupdate-release-json.py --support-url <url>` writes the field (empty to hide the line; without
the option the field is left out). `check()` stores a valid link in `status.json` as `support`:

| `release.json` | `status.json` |
|---|---|
| `support.url` a string, `https://`, at most 200 characters, no whitespace, `"`, `'`, `<` or `>` | `support: <url>` |
| `support.url` exactly `""` | `support: ""` (no line) |
| no `support`, or any other value (http, `javascript:`, too long, not a string) | no `support` key (the default) |

A failed check keeps the old `support`, like the other kept keys. The plugin's `status` answers
with `status.json`'s `support` when the key is there, the empty string included; otherwise
`build.json`'s `support`; otherwise `""`. While the module is off there is no `status.json`, so it
is the build's value. The update page shows the line under its description when it is not empty:
"☕ Enjoying this build? Support the project" (in the language of LuCI). The *Operating mode*
page of `luci-app-tuning` reads `/tmp/fwupdate/status.json` and then
`/usr/share/fwupdate/build.json` itself (validating the value the same way) and shows the same
line without depending on this package.

## The off switch

`fwupdate.settings.disabled` turns the whole update module off: `'1'` is off, absent or any
other value is on. The page shows the switch as the first row of *Settings*; the `module` ubus
method changes it.

*Turning off* (`onoff.uc`, `turn_off()`): refused with `busy` while a check runs (the
`checking` marker is younger than 900 s), a download runs (`download.json` `downloading` and
younger than 900 s), or the restore of the packages is `running`. With *Keep my packages* and a
restore `pending` or `waiting`, it cancels the restore first. Then it sets `disabled '1'`,
`enabled '0'` and `notify '0'` in `/etc/config/fwupdate` (the last two for releases without the
switch, which then neither check by themselves nor show a notice until *Check now*), restarts
`/etc/init.d/fwupdate` (which starts no instance any more), removes `/tmp/fwupdate` with the
check's result, the download and the image, and logs `build updates turned off`.

*Turning on* (`turn_on()`): deletes `disabled`, sets `enabled '1'` and `notify '1'` (the
defaults; `interval` stays), restarts `/etc/init.d/fwupdate` and logs `build updates turned on`;
the plugin then starts a check at once (`max_age` 0).

While the module is off: the init script starts neither the daemon nor the packages restore;
`/usr/libexec/fwupdate` (`check`, `download`) and `/usr/libexec/fwupdate-packages` (`restore`,
`retry`, `save`, `request`) log `build updates are off` and exit 1 (the other packages commands
read or clean local files and work as before); every ubus method but `status` and `module`
answers `{"error":"off"}`; `status` answers only `off`, `installed`, `build` and `support`; the Overview
page shows no notice; the page shows the switch and how to update by hand.

A return through an older release: a `requested` restore that becomes `pending` in
`fwupdate-packages boot` while the module is off calls `turn_on()` first and logs `build updates
turned on again: the update was installed with Keep my packages`; without *Keep my packages*
there is no `boot()` and the module stays off. `ax3200-update.sh` prints that build updates are
turned off and exits 2.

## Files

Under `/tmp/fwupdate` (recreated per boot):

| File | Fields |
|---|---|
| `status.json` | `checked`, `success`, `error`, `installed` (release, repo, commit), `local`, `update`, `method` (`auto`/`reset`/`manual`), `latest` (tag, version, number, date, url, sysupgrade), `releases[]` (tag, date, url, upgrade, note, note_url, changes), `support` (the release's link when it names a valid one) |
| `download.json` | `state` (`downloading`/`ready`/`error`), `checking` (while `release.json` is read again), `tag`, `size`, `done`, `started`, `sha256`, `valid`, `allow_backup`, `error`, `detail` |
| `firmware.bin`, `firmware.part` | the downloaded image and the download in progress |

`/etc/fwupdate` is kept by sysupgrade (`/lib/upgrade/keep.d/luci-app-fwupdate`) and in every
settings backup:

| File | Fields |
|---|---|
| `packages.json` | `added[]` (name, entry, conflict, tag, version, source), `removed[]`, `disabled[]`, `keys[]`, `repos[]`, `saved`, `release` |
| `restore.json` | `state` (`requested`/`pending`/`waiting`/`running`/`done`/`partial`/`failed`/`cancelled`), `target`, `attempts`, `tried`, `next`, `error`, `result`, `finished`, `reboot` |
| `keys/`, `repos/` | the apk keys and repository files of the saved packages (restored after the update) |
| `config-before/`, `world.before` | the settings files and the apk world before a running restore |

## ubus methods (`luci.fwupdate`)

`status` — the settings, the installed release, the check's `status.json`, the
`download.json`, the restore state (with the feature and a `pending` or `waiting` restore,
`packages.saved` lists the added names of `/etc/fwupdate/packages.json`), and `build` (`name`,
`features`) from `build.json`; while
the module is off only `off: true`, `installed`, `build`, `support` (and no settings or state files);
`module {on}` — turn the module off (`turn_off()`, answers `{"result":"ok"}` or
`{"error":"busy"}`) or on (`turn_on()` and a check at once); `check {max_age}` — start a check
in the background; `download`; `discard`; `upgrade {keep, packages}` — keep the settings
(unless the release or the image forbids it) and, with the feature, the packages, then flash;
`skip {tag}`; `asu_off`; `packages` (the list); `packages_save`, `packages_retry`,
`packages_cancel`, `packages_dismiss`. Without the *Keep my packages* feature the `packages*`
methods answer `{"error":"disabled"}` and `upgrade` ignores `packages: true`. While the module
is off every method but `status` and `module` answers `{"error":"off"}`.

## Taking the package into another build

Copy `package/ax3200/luci-app-fwupdate/` (the directory name is up to you, but the files under
`/usr/libexec/` and the rpcd object are named) into another build's `package/` tree, set the
five options, and have the build write `/etc/<id>_release` (with `REPO`) and publish `release.json` with
`fwupdate-release-json.py --id <id>`. With `CONFIG_FWUPDATE_PACKAGES` off the package leaves
out `fwupdate-packages`, the `packages.uc` and `packages_api.uc` modules, the `packages.js` page
part, the uci-defaults script and the keep.d entry, and everything else works without them.

The ucode modules live in `/usr/share/ucode/fwupdate/` (`common`, `build`, `fetch`, `release`,
`image`, `packages`, `onoff`, and the plain-script `packages_api` that `onoff` requires only when
the feature is on); `fwupdate`, `fwupdate-packages` and the rpcd plugin are short entry points
over them. `ucode -L <directory>` searches another directory
for the modules first (the update script of a build uses this to run the modules of a new
release on an older image).
