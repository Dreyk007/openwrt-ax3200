# luci-app-fwupdate — firmware updates for an OpenWrt build

Checks the GitHub releases of a firmware build, shows a notice on the LuCI Overview page and
installs a new release from the update page (*Build updates*, in the build's own menu or under
*System*), with the settings kept and, if wanted, the user's packages installed again after the update. From R18 the page can also
roll back to an earlier release in the same way. The updater also updates
itself: a small core stays in the image, and the updater code comes as a signed package with
every release.

The package names no device of its own: an OpenWrt build that publishes its releases on
GitHub passes its values in and can switch *Keep my packages* and the self-update off.

## What a build provides

Eleven options, shown under this package in `menuconfig`:

| Option | Meaning | Example |
|---|---|---|
| `CONFIG_FWUPDATE_NAME` | how the build is called in the page title and the notice; empty: no name | `AX3200 / AX6S` |
| `CONFIG_FWUPDATE_MENU` | title of the build's own top-level LuCI menu that holds *Build updates* (`admin/<id>`); empty: no menu of its own, the page stays under *System* (`admin/system/fwupdate`) | `AX3200 / Redmi AX6S` |
| `CONFIG_FWUPDATE_ID` | the id in the release tag `vX.Y.Z-<id>-rN` and in the release file; letters, digits and `_` — **required** | `ax3200` |
| `CONFIG_FWUPDATE_PROTECTED` | space-separated packages of the build that *Keep my packages* never removes | `luci-app-tuning` |
| `CONFIG_FWUPDATE_PACKAGES` | *Keep my packages* (default on) | `y` |
| `CONFIG_FWUPDATE_SUPPORT_URL` | the project's support page, shown under the update page description with the yellow *Support the project* button until a `release.json` names another one; empty: no line | `https://dreyk007.github.io/support/` |
| `CONFIG_FWUPDATE_SELF_UPDATE` | the router takes the signed updater package of a new release (default on) | `y` |
| `CONFIG_FWUPDATE_CACHE` | the verified updater package is kept across reboots (default on, needs `SELF_UPDATE`) | `y` |
| `CONFIG_FWUPDATE_MEMCHECK` | memory test for routers with little RAM: `MemAvailable` for the image plus 6 MiB after dropping the clean page cache (waiting up to 60 s) instead of `df`; for updates and rollbacks. Off (default): `df` | `y` |
| `CONFIG_FWUPDATE_ROLLBACK_MIN` | the lowest release tag rollback offers when a `release.json` names no `rollback_min` (`vX.Y.Z-<id>-rN`); empty and no `rollback_min`: no rollback. The value also goes into the updater package, for images whose `build.json` predates the option | `v25.12.6-ax3200-r15` |
| `CONFIG_FWUPDATE_PUBKEYS` | at most two public keys that may sign an updater package, separated by spaces, each the base64 line of a `usign -G` `.pub` file; empty: no package is accepted | `RWQ9…` |

With `CONFIG_FWUPDATE_SELF_UPDATE` on the package depends on `usign`, the verifier of the
updater package.

The build stops with a message while `ID` is empty, when `SUPPORT_URL` is neither
empty nor an `https://` URL, and when `PUBKEYS` holds more than two lines or a line that is not a
valid usign public key. An empty `PUBKEYS` only prints a warning: the image accepts no updater
package and runs its built-in code. The package writes the values to
`/usr/share/fwupdate/build.json` at build time:

```json
{"name":"AX3200 / AX6S","id":"ax3200","protected":["luci-app-tuning"],"api":1,"features":{"packages":true,"self_update":true,"cache":true,"memcheck":false},"support":"https://dreyk007.github.io/support/","rollback_min":"v25.12.6-ax3200-r15"}
```

`api` is the interface level of the core (see *API level 1* below). The updater reads the values
only from `build.json`. From the id follow the release file `/etc/<id>_release` (written by the
build, see below) and the release tags `vX.Y.Z-<id>-rN`.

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
says so. `build.json` carries a `repo` only when the build's update script prepares an image
older than the modular updater, whose release file may name none.

With `CONFIG_FWUPDATE_SELF_UPDATE` off the image installs no `selfupdate.uc`, no keys and no
`loader.js`; the launchers run the built-in code only, the page and the Overview load the
built-in code directly, the `source` method answers `{"error":"disabled"}`, and the page offers no
rollback.

With `CONFIG_FWUPDATE_PACKAGES` off the package installs neither `fwupdate-packages` nor the
`packages.uc`/`cli_packages.uc` modules, the `cmd/fwupdate-packages.uc` entry, the `packages.js`
part, the preload class, the uci-defaults script and the keep.d entry; the packages parts of
`common.js`, `page.js` and `notice.js` are cut out at their `BEGIN PACKAGES`/`END PACKAGES`
markers (in the image and in the updater package), and the page and the notice show no dialog
about packages; the `packages*` methods answer `{"error":"disabled"}` and `upgrade` ignores
`packages: true`.

For every build the Makefile empties the whole-line `//` comments of the installed ucode (the
launchers, the daemon, the modules, the commands and the rpcd plugin) to save flash: the lines
stay empty, so the installed ucode has no comment lines left while its line numbers are those of
the source (and `#!` stays); the source tree and the updater package keep their comments.

## Core and updater code

The updater is split in two parts:

| | Core: only in the image | Updater code: built-in copy and package |
|---|---|---|
| ucode | the launchers `/usr/libexec/fwupdate` and `/usr/libexec/fwupdate-packages`; `fwupdate.onoff` (`onoff.uc`); `fwupdate.selfupdate` (`selfupdate.uc`, plain script) | `common`, `build`, `defaults`, `fetch`, `rollback`, `release`, `image`, `packages`, `cli_fwupdate`, `cli_packages` in `/usr/share/ucode/fwupdate/`; the command entries `/usr/share/fwupdate/cmd/fwupdate.uc` and `fwupdate-packages.uc` |
| LuCI | the rpcd plugin and its ACL, `menu.d`, the preload class `preload/fwupdate.js` (the warning while a restore waits, on every LuCI page); the loader view `view/system/fwupdate.js`, the loader include `view/status/include/05_fwupdate.js` and `fwupdate/loader.js` | `fwupdate/page.js`, `fwupdate/notice.js`, `fwupdate/common.js`, `fwupdate/packages.js` and the package's `i18n/<lang>.json` |
| other | init script, daemon, uci-defaults, keep.d, `/etc/config/fwupdate`, `build.json`, `/usr/share/fwupdate/keys/<fingerprint>` | — |

`onoff.uc` is self-contained: it imports only `fs` and `uci`, so the core works without the
updater modules. `selfupdate.uc` is a plain-script module (`require('fwupdate.selfupdate')`
returns its functions) and the launchers load it only when the file exists; it never comes from
a package. `defaults.uc` holds the lowest rollback target when neither `release.json` nor
`build.json` names one (`export const rollback_min = '';` in the source tree): the Makefile fills
it in for the built-in copy and `fwupdate-updater.py` for the updater package, from
`CONFIG_FWUPDATE_ROLLBACK_MIN`.

The package mirrors the built-in layout under four directories:

```
ucode/fwupdate/<module>.uc   cmd/fwupdate.uc, cmd/fwupdate-packages.uc
htdocs/fwupdate/<part>.js    i18n/<lang>.json
```

plus `manifest.json` and its signature `manifest.sig`. The ucode modules are searched with
`ucode -L <package>/ucode`; the command entries run with `ucode -L <package>/ucode
<package>/cmd/<name>.uc`. A package must not contain a core file: the verifier refuses a
package that names `ucode/fwupdate/onoff.uc`, `ucode/fwupdate/selfupdate.uc`,
`htdocs/fwupdate/loader.js`, `htdocs/view/system/fwupdate.js` or
`htdocs/view/status/include/05_fwupdate.js`.

### The launchers

`/usr/libexec/fwupdate` and `/usr/libexec/fwupdate-packages` are core launchers. Each call
runs these steps:

1. **The switch:** while `fwupdate.settings.disabled` is `'1'`, `check`, `download`,
   `selftest`, `rpc` and `updater boot` on `fwupdate`, and `restore`, `retry`, `save` and
   `request` on `fwupdate-packages` log `build updates are off` and exit 1, before anything
   else.
2. **The active package:** if a verified package is active (`/tmp/fwupdate/updater`) and its
   tag is not marked bad, its command entry runs with `ucode -L <package>/ucode` and the same
   arguments under the command's deadline. An exit code below 100 is passed on. An exit code of
   100 or more (an exception, a compile error, a crash or the deadline) logs one line
   `updater <tag> failed in <command>: exit <code>`, marks the package bad and deactivates it at
   once, then runs the built-in code in the same call.
3. **The built-in code** otherwise: `/usr/share/fwupdate/cmd/<name>.uc`, or the imported command
   module when that file does not exist (a launcher run from a temporary directory by
   an update script).
4. **After `fwupdate check`** ends with 0, built-in or package, the core runs its `selfupdate`
   step (see *Taking an updater package*); it never takes this step from the package.

Deadlines:

| Command | Deadline |
|---|---|
| `check` | 180 s |
| `selftest` | 30 s |
| `rpc` | 20 s |
| `download`, `fwupdate-packages restore` and the rest | none beyond their own limits |

A run that hits its deadline is killed with its children (`setsid` and a kill of the process
group; the image has no `timeout` command) and counts as a crash. `restore` installs packages,
so a deadline there would break a slow install.

`ucode` exits with 255 on a compile error, 254 on an uncaught exception, and otherwise with the
value passed to `exit()`; all of these are at least 100 and trigger the fallback.

### Commands

```
fwupdate check            # read release.json, write /tmp/fwupdate/status.json
fwupdate download         # read release.json again, download and verify the image
fwupdate selftest         # load every module of the updater code and read every state file
fwupdate rpc <method> <json>   # answer a method the rpcd plugin does not have
fwupdate rollback <tag>   # fetch, download and verify the image of an offered older release
fwupdate updater status   # state of the updater package (JSON, with source and time)
fwupdate updater boot     # verify the cached package and activate it (one-shot at boot)
fwupdate updater drop     # deactivate the package and delete the cache; bad marks stay
fwupdate-packages list    # packages added to or removed from the image (JSON)
fwupdate-packages save    # write that list to /etc/fwupdate/packages.json
fwupdate-packages request <tag>   # save the list, ask for it after the update to <tag>
fwupdate-packages forget          # drop such a request
fwupdate-packages boot    # first boot after a flash: a request for this release becomes pending
fwupdate-packages pending # exit 0 while a restore waits to run
fwupdate-packages restore # install the saved packages, retry without a connection
fwupdate-packages retry | cancel | dismiss | close | status
```

Exit codes: `0` done, `2` no connection (worth trying again soon), `1` any other error, `100`
and above a crash of the updater package (the launcher falls back to the built-in code).
`fwupdate-packages pending` exits `0`/`1`. `selftest` exits `0` or `100`; the built-in `rpc`
answers `{"error":"no_method"}`. A check never writes to the flash; everything else lives in
`/tmp/fwupdate`, `/etc/fwupdate`, `/usr/lib/fwupdate` (the cache and bad marks) or
`/usr/share/fwupdate/keys`.

## The updater package

One file per release: `fwupdate-<tag>.tar.gz`. It carries only the files of the features the
seed config enables (with `CONFIG_FWUPDATE_PACKAGES` off: no `packages.uc`, `cli_packages.uc`,
`cmd/fwupdate-packages.uc` or `packages.js`). `manifest.json`:

```json
{"schema":1,"tag":"v25.12.6-ax3200-r99","api":[1],"min_release":"","files":{"cmd/fwupdate.uc":"<sha256>", ...}}
```

- `schema` is 1; `api` lists the core interface levels the package works with; `min_release` is
  the oldest image tag it needs (`""` for none); `files` maps every package file to its SHA256.
- The same tree and tag give the same bytes: sorted entries, mtime 0, owner 0, mode 0644, gzip
  without a timestamp. The archive includes `rollback.uc`, which `cli_fwupdate.uc` imports.

The builder is `.github/scripts/fwupdate-updater.py`:

```
python3 .github/scripts/fwupdate-updater.py --src package/ax3200/luci-app-fwupdate \
    --config ax3200.config --tag v25.12.6-ax3200-r17 --out fwupdate-v25.12.6-ax3200-r17.tar.gz \
    --min-release "" --sign-key <secret key file> --verify-keys "<CONFIG_FWUPDATE_PUBKEYS>" \
    --usign staging_dir/host/bin/usign
```

- `--sign-key` signs `manifest.json` with `usign -S -m manifest.json -s <temp key> -x
  manifest.sig`; without it the script writes an unsigned archive (for a test), without
  `manifest.sig`.
- The script copies the secret key to a temporary file of mode 0600 and deletes it on every
  exit; it never prints the key.
- `--verify-keys` verifies its own signature against the given public keys and fails when none
  matches.
- It turns each `po/<lang>/fwupdate.po` into `i18n/<lang>.json`: entries keyed by the LuCI
  string hash (`sfh`) for `_()` and `N_()`, with message contexts and plural forms and the
  plural formula under `00000000`.

`release.json` gets the package with `--updater <file>`:

```json
"updater": {"tag": "<tag>", "url": "<repo-url>/releases/download/<tag>/fwupdate-<tag>.tar.gz", "size": <bytes>, "sha256": "<hex>"}
```

Without `--updater` the generator's output is unchanged, byte for byte.

### Signing and the keys

`usign` is used on both ends: the router runs `usign -V -m manifest.json -x manifest.sig -P
/usr/share/fwupdate/keys`; the workflows sign with the `usign` built from the commit
`package/system/usign/Makefile` pins (`staging_dir/host/bin/usign` after a build, or the quick
cmake build of that commit in `.github/scripts/fwupdate-package.sh`).

The owner makes a working and a spare key pair once, with the host `usign` of a built tree:

```
staging_dir/host/bin/usign -G -p fwupdate-working.pub -s fwupdate-working.sec -c "fwupdate working key"
staging_dir/host/bin/usign -G -p fwupdate-spare.pub   -s fwupdate-spare.sec   -c "fwupdate spare key"
```

Where each part goes:

- **Working secret** (`fwupdate-working.sec`, both lines of the file): into the GitHub Actions
  secret `FWUPDATE_SIGN_KEY`. The workflow writes it to a private temporary file and passes
  it to the builder; neither the secret nor any line of it is printed or stored in the
  repository.
- **Spare secret** (`fwupdate-spare.sec`): kept by the owner outside GitHub.
- **Public keys**: the base64 line of each `.pub` file (`tail -n 1 fwupdate-working.pub` and
  `tail -n 1 fwupdate-spare.pub`), separated by a space, into `CONFIG_FWUPDATE_PUBKEYS` in
  the build's seed config. The build installs each as `/usr/share/fwupdate/keys/<fingerprint>`
  (fingerprint of `usign -F -p`), the format `usign -V -P` expects.

Replacing a key:

- **Lost working secret:** put the spare secret into the GitHub secret
  `FWUPDATE_SIGN_KEY`; the next release is signed with the spare key and needs no reflash.
  Make a new working pair later, put its public line into `CONFIG_FWUPDATE_PUBKEYS` in the next
  firmware image and its secret into GitHub.
- **Leaked working secret:** the same, and the next image removes the leaked public key from
  `CONFIG_FWUPDATE_PUBKEYS`. Routers on older images trust the leaked key until they update.
- A package cannot add trust to itself: keys change only with a firmware image. The risk of
  keeping the secret in GitHub is accepted: whoever controls the GitHub account could publish
  code that runs as root on routers with build updates on; two-factor login and the off switch
  on the page are the protection.

## `release.json`

`release.json` comes from `.github/scripts/fwupdate-release-json.py`: it publishes, under the
GitHub release of a tag, the sysupgrade image with its size and SHA256, the list of releases
with their changes, per release how it may be installed (`auto`, `reset`, `manual`), the
optional `support` link and the optional `updater` package. With `--support-url` it writes
`"support": {"url": "<url>"}` (an empty URL hides the support line; without the option the
field is left out). With `--min-target <tag>` it writes `"rollback_min": "<tag>"` (the tag
must match the release tag pattern; without the option the field is left out and the output
stays byte-identical). The updater reads `release.json` of the latest release; the hidden uci
option `fwupdate.settings.url` points it at a test server instead.

## Downloads

`release.json` and the image are fetched with `curl` (`fetch.uc`): an https URL — every GitHub
URL — may only redirect to https, the connect timeout (30 s), the total deadline (60 s for the
check, 840 s for the image, 120 s for the updater package) and the speed limit (the image: less
than 1 KiB/s for 60 s is a stall) are curl's own limits, and its exit codes are mapped to the
errors the page and an update script know:

| curl exit | error |
|---|---|
| 0 | none |
| 22 | `http <code>`, or `http` without a code |
| 35, 58, 59, 60, 77, 83, 90, 91 | `tls` |
| 5, 6, 7, 16, 18, 52, 55, 56, 92 | `network` |
| 28 | `stalled` (the check reports it as `network`) |
| 23 | `space` (the check reports it as `response`) |
| anything else, e.g. 1, a refused redirect | `response` |

Before a download starts, the room for the image is checked: free space of `df` in `/tmp` for the
image plus 16 MiB (sysupgrade keeps the settings backup there too) — or, with
`CONFIG_FWUPDATE_MEMCHECK`, `MemAvailable` for the image plus 6 MiB (6144 KiB). `/tmp` is a tmpfs
on routers with little RAM, where `df` shows room when the memory is short: the clean page cache
is dropped first, the test waits up to 60 s for `MemAvailable` to recover and counts the time
against the download's 840 s deadline. `download.json` then carries `mem` (`needed`, `available`,
`before_drop`, `waited`, all KiB; only with the feature) and the error `space` is shown with the
megabytes available and needed. Updates and rollbacks use the same test.

Before a download starts, `download()` reads `release.json` again and writes `download.json` with
`checking: true` while it does. When the image of the same release was already downloaded and
verified (same tag and SHA256, same upgrade method, `firmware.bin` still there), it writes the old
`download.json` back as `ready` and returns without another download; otherwise it removes the old
image and downloads again, or stops with `changed` when another release is the latest now or the
upgrade method changed. While the image is written, `download.json` says `downloading` (`done` is
the size of `firmware.part`); once it is complete it stays `downloading` with `verifying: true`
and `done` at the full size while `validate_firmware_image` and `sysupgrade -T` check it, and then
says `ready`. The core therefore keeps the check busy (`download` and `discard` answer `busy`,
turning the module off answers `busy`); the page shows the verifying step at 100 % (the core's
`status()` reports `done` 0 for `downloading` once `firmware.part` is renamed, so the page reads
`verifying` and never shows less than before).

The page asks everything before the download: *Install the update…* opens the dialog with the size
of the image, what is kept and the backup of the settings, *Install* there downloads, verifies and
then installs without another question. Only an image that turns out to be unable to keep the
settings (`allow_backup` false) asks again. The install is started by the page: when it is closed
during the download, the image stays on the router and nothing is installed. The download runs
through two methods of the updater code (the core's `call`):

- `download_start` — refuses `off`, `no_release` and `manual`; `busy` (with `rollback`: whether it
  is one) while a download runs. Otherwise it writes `download.json` (`downloading`, `checking`;
  a verified image of the last download is marked `reuse`) and starts `fwupdate download` through
  the launcher in a session of its own, its pid in `/tmp/fwupdate/download.pid`.
- `download_cancel` — ends that session (the launcher first, so that it does not take the end of
  the package's command for a crash), or leaves the marker `/tmp/fwupdate/download.cancel` for a
  download without a pid; removes the part and the image and writes `error: cancelled`. A finished
  download stays for the next time.

## Rollback to an earlier release

The page's *Installed firmware* section shows *Roll back to an earlier version…* when
`status.json` carries a non-empty `rollback.releases` and the build has the self-update feature.
`check()` computes the list from the latest `release.json` and the installed release:
`rollback.releases` holds the entries of `release.json`'s `releases` that are older than the
installed release, at least the threshold and sorted newest first (`tag`, `date`, `url`,
`upgrade`). The threshold is `rollback_min` of the latest `release.json` (a full tag) when
present, else the build's `rollback_min` (`CONFIG_FWUPDATE_ROLLBACK_MIN`, in `build.json`), else
the value the updater code was built with (in the package's `fwupdate.defaults`, for an image
whose `build.json` predates the option); with none, or with an empty value, no release is
offered. A target is left out when any entry strictly between it and the installed release has
`upgrade` other than `auto` (an unknown method counts as `manual`). A failed check keeps the last list. The latest
`release.json` lists at most the last 20 releases, so older ones cannot be offered.

The updater code's rpc methods, reached through the core's `call {method, args}`:

- `rollback_start {tag}` — refuses `off` while the module is off, `not_allowed` for a tag not
  in the offered list, `busy` while a download runs or a restore is active. Otherwise it writes
  `download.json` with `rollback: true`, `tag`, `checking: true` and `started: time()` and
  starts `fwupdate rollback <tag>` detached (`setsid`, pidfile `/tmp/fwupdate/rollback.pid`,
  output discarded). The core's busy checks (`download`, `discard`, `onoff.turn_off`) treat
  `state: downloading` as a running download, so the rollback holds them alike.
- The `rollback` command checks a cancel marker, the switch, the tag and the offered list; the
  image base URL is the prefix through `/releases/download/` of the latest sysupgrade URL
  (`release.json` or `status.latest`), else the GitHub repository of the installed release. It
  fetches `<prefix>/<tag>/release.json` into `/tmp/fwupdate/rollback.release.json` and requires
  `tag` equal to the chosen tag, a `releases` array and a `sysupgrade` object with the URL
  under the prefix, a 64-hex SHA256 and a positive integer size. HTTP 404 answers
  `release_missing`, other fetch failures `network`, `tls`, `response`, `stalled` or `http`.
  After the free-space test it downloads the image to `firmware.part` with the same curl limits
  as an update (connect 30 s, speed limit, 840 s total), checks the size and SHA256, writes
  `downloading` with `verifying: true` and `done` at the full size, renames it to
  `firmware.bin`, runs `validate_firmware_image` and `sysupgrade -T`, and writes `ready` with
  `rollback: true`, `tag`, `valid`, `allow_backup` and `sha256` (or an `error` and no part or
  image: `space`, `size`, `checksum`, `invalid`, `cancelled`). The target release file is
  removed afterwards.
- `rollback_cancel` — waits up to 1 s for the pidfile (else writes the marker
  `/tmp/fwupdate/rollback.cancel`), kills the download's process group (`TERM`, then `KILL`),
  removes the part, image and target release file and writes
  `{state: 'error', error: 'cancelled', rollback: true, ...}`; answers `{"result":"ok"}`.
- `rollback_install {tag, packages}` — requires a ready `download.json` with `rollback: true`,
  the same `tag`, `valid: true`, `allow_backup` not `false` and the image present
  (`not_ready` otherwise), the target still offered (`changed` otherwise) and the image's
  SHA256 equal to `download.json`'s (`not_ready`). With `packages: true` and the feature it
  runs `fwupdate-packages request <tag>` (`packages` on failure), else with the feature
  `fwupdate-packages forget`. Then it starts `/sbin/sysupgrade <image>` after 1 s in the
  background: the settings are always kept. It answers `{"result":"ok","keep":true}`.

The target image's own `90-fwupdate-packages` turns the request into a pending restore and
restores the packages from the saved repositories; the saved `restore.json` and
`packages.json` formats are the ones of R11 and newer. A package built for another kernel
(for example a `kmod-*` built for the newer image's kernel) cannot be installed on the older
kernel: the target's restore leaves it in `result.failed` (`state: partial`) and installs the
rest. The page maps the errors `release_missing`, `cancelled` and `not_allowed`, disables the
button while a check runs, shows the list with tag, date and release link, a confirm dialog
(settings kept, the packages, the update that the older release offers again, a backup of the
settings, the unplug warning), then a progress modal with Cancel, and installs the image as soon
as it is ready. A page loaded again or reloaded while `download.json` has `rollback: true` was not
the one that asked: it reopens the progress modal while downloading and the confirm dialog when the
image is ready (an error stays as it is); the cancel in that dialog removes the verified image.

## Taking an updater package

After `fwupdate check` succeeds, `selfupdate.take()` runs in the core. It takes the package only
when all of these hold:

- the module is on and `build.json` has `features.self_update`;
- the installed release is not a local build;
- `release.json` (saved as `/tmp/fwupdate/release.json` by the check) has a valid `updater`:
  an https URL under the same prefix rule as `sysupgrade.url` (the bench's http test server
  passes, as it does for the image), `size` at most 512 KiB, a 64-hex `sha256` and a `tag`
  matching the tag pattern;
- the package's tag is not older than the image's release (equal is fine: an R17 router takes
  the R17 package) and newer than the active package's;
- the tag is not marked bad;
- `/usr/share/fwupdate/keys/` holds a key.

Otherwise it does nothing and keeps what is active.

`take`, `boot`, `drop` and `crash` are serialized by one lock, the directory
`/tmp/fwupdate/updater.lock/` with an `owner` file; a lock older than 300 s is removed as
stale. `take()` returns at once when another process holds the lock (the next check takes the
package); the others wait briefly. Activation has no gap: the old `updater/` is renamed to
`updater.old/`, the fresh directory is renamed to `updater/`, and only then is `updater.old/`
deleted. A launcher looks up the active package's command entry under the lock and, if it is
missing while a package is being replaced, re-checks for a short while before it counts. A
package that was replaced while its own command ran is not marked bad. `boot()` does nothing
when the cached tag is already the active one, so a settings reload that starts the one-shot
instance again leaves the active package untouched.

Each step that fails ends the take with one log line `updater <tag> refused: <code>`, leaves
nothing of the attempt in `/tmp/fwupdate` and keeps what was active:

| # | Step | Code |
|---|---|---|
| 1 | download with `fetch.uc` (connect 30 s, total 120 s) to `/tmp/fwupdate/` | the fetch error |
| 2 | size and SHA256 against `release.json` | `hash` |
| 3 | list the archive: only regular files and directories, no entry with a link target (` -> ` in the verbose listing), no absolute path, no `..`, nothing outside the four directories and the two manifest files; `manifest.json` and `manifest.sig` are files | `archive` |
| 4 | unpack only `manifest.json` and `manifest.sig` into a fresh directory | `archive` |
| 5 | `usign -V` of `manifest.json` against `/usr/share/fwupdate/keys` | `signature` |
| 6 | the listing is exactly the manifest's files, their directories and the two manifest files (same names and types); unpack the rest; then every file is a regular file with its SHA256 (`lstat`, no link followed) and no core file is named | `files` (`archive` when unpacking the rest fails) |
| 7 | the manifest's tag equals `updater.tag`; its `api` holds the core's level; `min_release` is not newer than the image | `tag`, `api`, `min_release` |
| 8 | `fwupdate selftest` of the package, under its 30 s deadline | `selftest` |
| 9 | activate under the lock without a gap (old `updater/` to `updater.old/`, stage to `updater/`, delete `updater.old/`); log `updater <tag> active` | — |

Signature first: only `manifest.json` and `manifest.sig` are unpacked before `usign -V`; the
rest of the archive is unpacked only after the signature verified and the listing matched the
signed manifest. Nothing of the package runs before step 8 (the selftest), and the archive is
never unpacked outside a fresh directory. A failed `selftest` also marks the tag bad; the other
codes do not: a later check may try the same tag again, but it downloads again only after the
next check.

### Bad packages

A bad mark is a tag, a code and a time, in `/usr/lib/fwupdate/bad.json` when the cache feature
is on, otherwise in `/tmp/fwupdate/bad.json`:

```json
{"v25.12.6-ax3200-r100": {"code": "selftest", "time": 1797386700}}
```

A marked tag is never taken again. A newer tag clears the marks older than it. A crash of the
active package marks it `crash` and deactivates it at once; the cache goes too.

### The cache (`CONFIG_FWUPDATE_CACHE`)

- **Where:** `/usr/lib/fwupdate/` in the overlay: `updater.tar.gz` (the verified archive),
  `updater.json` (`{"tag","sha256","size"}`) and `bad.json`. It is not in `/etc/fwupdate/` and
  in no keep list, so a flash removes it; `sysupgrade -l` does not list it. A reset removes it
  with the overlay.
- **What:** the verified archive, written once per tag after step 9; one archive at most.
- **At boot:** `/etc/init.d/fwupdate` starts `fwupdate updater boot` as a one-shot procd
  instance, so that it does not delay the boot. It runs steps 2–9 on the cached archive against
  the SHA256 and size recorded beside it, without a check or a connection. If the cached tag is
  already the active package, it does nothing (a settings reload starts the instance again and
  must leave the package alone). Any failure deletes the cache, logs one line (`updater <tag>
  cache refused: <code>`) and leaves the built-in code; a failed selftest also marks the tag
  bad.
- **Without the cache:** the package lives in `/tmp` only and a reboot returns to the built-in
  code until the next check.
- **The switch:** `turn_off()` deletes the cache and the active package, and keeps the bad
  marks.

### Updater state

`/tmp/fwupdate/updater.json`:

```json
{"active": "v25.12.6-ax3200-r99", "source": "download", "time": 1797386700, "error": null}
```

`source` is `download` or `cache`; `error` is the last refusal code. `fwupdate updater status`
prints `{"active","image","error","bad","source","time"}`: the same object as `status.updater`
plus where the active package came from and when. `fwupdate updater drop` deactivates the
package and deletes the cache; bad marks stay.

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
"☕ Enjoying this build?" followed by the button "Support the project" (in the language of
LuCI): the yellow of the README's support badge (`#ffdd00`, black bold capitals), drawn with CSS
only, no image and no web font. The line is drawn again when the link in the status changes, so
a link that a check finds replaces the old one without a reload. The *Operating mode* page of
`luci-app-tuning` reads `/tmp/fwupdate/status.json` and then `/usr/share/fwupdate/build.json`
itself (validating the value the same way) and shows the same line and button, with its own copy
of the style, without depending on this package.

## The off switch

`fwupdate.settings.disabled` turns the whole update module off: `'1'` is off, absent or any
other value is on. The page shows the switch in a section of its own above *Settings*, because it
acts at once and the settings wait for *Save & Apply*; the `module` ubus method changes it.

*Turning off* (`onoff.uc`, `turn_off()`): refused with `busy` while a check runs (the
`checking` marker is younger than 900 s), a download runs (`download.json` `downloading` and
younger than 900 s), or the restore of the packages is `running`. With *Keep my packages* and a
restore `pending` or `waiting`, it cancels the restore first. Then it sets `disabled '1'`,
`enabled '0'` and `notify '0'` in `/etc/config/fwupdate` (the last two for releases without the
switch, which then neither check by themselves nor show a notice until *Check now*), restarts
`/etc/init.d/fwupdate` (which starts no instance any more), removes `/tmp/fwupdate` with the
check's result, the download, the image and the active updater package, deletes the cached
archive and its metadata in `/usr/lib/fwupdate/` (the bad marks stay), and logs `build updates
turned off`.

*Turning on* (`turn_on()`): deletes `disabled`, sets `enabled '1'` and `notify '1'` (the
defaults; `interval` stays), restarts `/etc/init.d/fwupdate` and logs `build updates turned on`;
the plugin then starts a check at once (`max_age` 0).

While the module is off: the init script starts neither the daemon, the updater boot nor the
packages restore; `fwupdate check`, `download`, `selftest`, `rpc`, `updater boot` and
`fwupdate-packages restore`, `retry`, `save`, `request` log `build updates are off` and exit 1
(the other packages commands read or clean local files and work as before); every ubus method
but `status` and `module` answers `{"error":"off"}`; `status` answers only `off`, `installed`,
`build` and `support`; the Overview page shows no notice; the page shows the switch and how to
update by hand. A loader never runs package code while off: the loader is only called in the
on page, and the plugin answers `source` and `call` with `off`.

A return through an older release: a `requested` restore that becomes `pending` in
`fwupdate-packages boot` while the module is off calls `turn_on()` first and logs `build updates
turned on again: the update was installed with Keep my packages`; without *Keep my packages*
there is no `boot()` and the module stays off. The build's update script prints that build
updates are turned off and exits 2.

## Loaders and translations

With `CONFIG_FWUPDATE_MENU` set, the build's own top-level LuCI menu (its title, e.g. *AX3200 /
Redmi AX6S*) contains *Build updates* (`admin/<id>/fwupdate`); `admin/system/fwupdate` remains a
hidden alias, so old bookmarks and links of older code work. Without a menu title the page stays
under *System* (`admin/system/fwupdate`), as before. The `menu.d` file in the source tree is the
one for *System*; with a title the Makefile writes the installed one from `menu.json.in`, which
lies outside `root/` and is no `.json`, so that LuCI's `i18n-scan.pl` does not take its
placeholders for strings to translate. The Overview loads `view/status/include/05_fwupdate.js`;
both pages are loaders in the core. A loader asks the plugin's `source {path}` for the active
package's `htdocs/fwupdate/page.js` or `htdocs/fwupdate/notice.js`, compiles it the way
`luci.js` does — fetching its leading `require` lines first and evaluating the source as
`(function(window, document, L, <aliases>) { <source> })` — and runs the module on itself. A
`require fwupdate.<name>` resolves to the package's own `htdocs/fwupdate/<name>.js`; every
other `require` goes to `L.require()`.

A page that is open when a new updater package becomes active still runs its old code. So the page
compares `status.updater.active` with the tag of the package it came from on every poll and, when
they differ, opens itself again: once per package and browser tab (`fwupdate-page-reloaded` in
`sessionStorage`), since the built-in page also runs when the page of the package fails to load.
It waits while a dialog is open, while a check, a download or a restore of packages runs, and while
the user has changed something on the page and not saved it. The code of the open page decides, so a
change of these rules works from the release after the one that brings it.

While the restore of the packages waits for the internet, the update page, the Overview and
every other LuCI page show one yellow warning box with one text (that the router installs the
packages itself and restarts once, and LuCI is locked meanwhile), the attempts line and the *Try
again now* and *Install later* buttons; the Overview and the other pages put the heading *Your
packages* in the box (the update page has its section heading above it), and while an attempt
runs (`phase: connecting`) the box shows the spinning *Checking the connection to the
package repositories…* line. On the other pages the box comes from the LuCI preload class
`htdocs/luci-static/resources/preload/fwupdate.js` (installed with the image's package, not part
of the self-updated archive); it stays off the login page, reads the status at start and on
every page change, and polls `luci.fwupdate status` every 5 s only while the restore is
`pending`, `waiting` or `running` or the router is restarting (`rebootPending`), stopping
otherwise. As soon as the restore runs, the modal blocks every page: the update page and the
Overview drive it from their code, the preload class from `common.createRestoreModal(refresh)`;
at the restart it waits and opens the update page. The modal says that the user has nothing to do.
After a boot the router asks for the first repository every 3 s (a HEAD request, whether somebody
is logged in or not) and starts once it has got answers for 12 s without a break, because the DNS
services restart up to 15 s after the WAN has come up; otherwise it makes the first attempt at an
uptime of 90 s and then waits for the internet. Until then the modal counts down with a bar. Later
attempts follow after 1, 2, 5 and 10 minutes and then every 30; while there is no connection, the
router asks every 15 s and starts once it is back. A connection that breaks while apk downloads the
packages counts as missing internet as well: the attempt is undone and made again. The countdown
runs on the router's uptime (`packages.next_up` and `uptime` of the status), because the router's
clock is wrong after a boot until NTP has set it.

*Install later* (`packages_cancel`) sets the restore to `cancelled`: the router does not try again
by itself, the update page lists the packages with *Install now* and *Cancel the installation*, and
the other pages say so in a short notification. *Cancel the installation* asks and then gives the
restore up (`packages_dismiss`): in the state `cancelled` it also deletes `packages.json`, `keys/`
and `repos/`.

When the restore has ended without some of the packages (`failed` or `partial`), the update page
puts what is left for the user first, in a yellow box with *Try again* and *Hide*, and folds what
was installed and changed below it. The Overview shows a yellow notice that names the packages, at
most eight per line: those not installed, not removed again and to be installed by hand. A package
that the user has installed since then leaves both by itself (`status` takes it out of the result);
with nothing left the restore is `done` and the notice is gone. *Close* removes that notice for
good (`packages_close` sets `closed` in `restore.json`), while the update page shows the result
until *Hide*. Both yellow notices of the Overview stand alone; a notice about a new release follows
once they are closed.

The page and notice code are modules that do not render by themselves (`baseclass` classes).
The page module's `load()` and `render()` run with the loader view as `this`; the loader copies
its methods onto the view and gives it `this.fw_require(name)` for a further module of the same
package (`packages`). The notice module's `load()` and `render()` run on the loader include.
Before any package code runs, the loader merges the package's `i18n/<lang>.json` for LuCI's
language (`document.documentElement.lang`) into `window.TR`; it replaces the image's entries for
the same strings and adds new ones.

Fallback: no package (`source` answers `builtin`), a `source` error, a compile error, or an
exception or rejected promise up to the end of the first render makes the loader log the reason
to the browser console (`fwupdate: using the built-in page: …` / `… built-in Overview notice:
…`) and run the built-in code from the start. When the package code runs, the console notes
which code ran (`fwupdate: page from updater package <tag>`).

The update page shows no row about the updater code. `fwupdate updater status` prints which
package is active (tag, source and time); the plugin's `status` carries `updater: {active,
image, error, bad}`, and the log records each take, refusal and fallback (`updater <tag> active`,
`updater <tag> refused: <code>`, `updater <tag> failed in <command>: exit <code>`;
`logread -e fwupdate`).

## Files

Under `/tmp/fwupdate` (recreated per boot):

| File | Fields |
|---|---|
| `status.json` | `checked`, `success`, `error`, `installed` (release, repo, commit), `local`, `update`, `method` (`auto`/`reset`/`manual`), `latest` (tag, version, number, date, url, sysupgrade), `releases[]` (tag, date, url, upgrade, note, note_url, changes), `rollback` (`releases[]`: tag, date, url, upgrade of the offered older releases, newest first), `support` (the release's link when it names a valid one) |
| `release.json` | the validated `release.json` of the last successful check, including `updater` |
| `download.json` | `state` (`downloading`/`ready`/`error`), `checking` (while `release.json` is read again), `verifying` (while the image is validated; state stays `downloading`), `tag`, `size`, `done` (bytes; the full size from `verifying` on), `started`, `sha256`, `valid`, `allow_backup`, `error`, `detail`, `rollback` (`true` for a rollback image; `tag` then names its target), `mem` (`needed`, `available`, `before_drop`, `waited` in KiB; with `CONFIG_FWUPDATE_MEMCHECK`) |
| `firmware.bin`, `firmware.part` | the downloaded image and the download in progress |
| `download.pid`, `download.cancel` | pid of a download started by the page and the cancel marker of one without a pid; removed when the download ends |
| `rollback.pid`, `rollback.release.json`, `rollback.cancel` | pid of the running `fwupdate rollback` command, its fetched target `release.json` and the cancel marker before the pidfile exists; removed when the rollback ends |
| `updater/` | the active verified updater package: `manifest.json`, `manifest.sig`, `ucode/`, `cmd/`, `htdocs/`, `i18n/` |
| `updater.new/` | the fresh stage while a package is checked; removed on every exit |
| `updater.old/` | the previous active package during activation; removed right after |
| `updater.lock/` | the state lock: an `owner` file with time and pid; stale after 300 s |
| `updater.tar.gz` | the package download and cache copy; removed after activation |
| `updater.json` | `active`, `source` (`download`/`cache`), `time`, `error` (last refusal code) |
| `bad.json` | the bad marks when the cache feature is off |

`/etc/fwupdate` is kept by sysupgrade (`/lib/upgrade/keep.d/luci-app-fwupdate`) and in every
settings backup:

| File | Fields |
|---|---|
| `packages.json` | `added[]` (name, entry, conflict, tag, version, source), `removed[]`, `disabled[]`, `keys[]`, `repos[]`, `saved`, `release` |
| `restore.json` | `state` (`requested`/`pending`/`waiting`/`running`/`done`/`partial`/`failed`/`cancelled`), `target`, `attempts`, `tried`, `next`, `next_up` (`next` on the router's uptime), `error`, `result`, `finished`, `reboot`, `closed` (the Overview notice about the result was closed) |
| `keys/`, `repos/` | the apk keys and repository files of the saved packages (restored after the update) |
| `config-before/`, `world.before` | the settings files and the apk world before a running restore |

`/usr/lib/fwupdate` (overlay, not in any keep list): `updater.tar.gz`, `updater.json`, `bad.json`.
`/usr/share/fwupdate/keys/<fingerprint>`: the build's public keys.

## ubus methods (`luci.fwupdate`)

`status` — the settings, the installed release, the check's `status.json`, the
`download.json`, `uptime` (seconds), the restore state (with the feature and a `pending`,
`waiting` or `cancelled` restore, `packages.saved` lists the added names of
`/etc/fwupdate/packages.json`, `saved_hand` those of them not from a repository and
`saved_removed` the removed ones), `updater`
(`active`: tag or `null`, `image`: installed tag, `error`: last refusal code or `null`, `bad`:
marked tags; left out while the module is off and without the feature), and `build` (`name`,
`features`) from `build.json`; while the module is off only `off: true`, `installed`, `build`,
`support` (and no settings or state files).

`module {on}` — turn the module off (`turn_off()`, answers `{"result":"ok"}` or
`{"error":"busy"}`) or on (`turn_on()` and a check at once; on already answers `{"result":"ok"}`
and changes nothing); `check {max_age}` — start a check in the background; `download`;
`discard`; `upgrade {keep, packages}` — keep the settings (unless the release or the image
forbids it) and, with the feature, the packages, then flash; `skip {tag}`; `asu_off`;
`packages` (the list); `packages_save`, `packages_retry`, `packages_cancel`, `packages_dismiss`.

`source {path}` (ACL read) — for a path under `htdocs/` or `i18n/` that the active package's
manifest lists, answers `{"tag": <tag>, "source": <file content>}`; otherwise
`{"error":"builtin"}`. `call {method, args}` (ACL write) — runs `fwupdate rpc <method> <json>`
through the launcher under its 20 s deadline and answers the printed JSON, or
`{"error":"call"}`. The updater code of R18 answers `download_start`, `download_cancel`,
`rollback_start {tag}`, `rollback_cancel`, `rollback_install {tag, packages}` and `packages_close`
through `call` (see *Rollback to an earlier release* and the paragraphs before it); an image whose updater code predates them answers `{"error":"no_method"}`.

Without the *Keep my packages* feature the `packages*` methods answer `{"error":"disabled"}`
and `upgrade` ignores `packages: true`. While the module is off every method but `status` and
`module` answers `{"error":"off"}`. With `CONFIG_FWUPDATE_SELF_UPDATE` off `source` answers
`{"error":"disabled"}`.

## API level 1

The core in the image has interface level 1 (`api` in `build.json`). Level 1 consists of:

- the launchers' commands, arguments and exit codes, including the deadlines and the fallback
  on exit codes of 100 or more;
- the exports of `fwupdate.onoff` (`is_off`, `turn_off`, `turn_on`) and of
  `fwupdate.selfupdate` (`active_tag`, `active_dir`, `status`, `take`, `boot`, `drop`, `crash`);
- the plugin's methods and answers (`status` with `updater`, `source`, `call`, `off`,
  `disabled`, the packages methods); `call` runs the updater code's own methods
  (`download_start`, `download_cancel`, `rollback_start`, `rollback_cancel`, `rollback_install`,
  `packages_close` in R18);
- the files under `/tmp/fwupdate` and `/etc/fwupdate`;
- `build.json`;
- the uci options (`fwupdate.settings.*`);
- what the loaders pass to the page and notice code: the page module runs with the loader view
  as `this` and `this.fw_require(name)` to load a module of the same package; the notice module
  runs on the loader include; the package translations are merged into `window.TR` before the
  code runs; `require fwupdate.<name>` resolves to the package's own file.

A change to any of these raises the level. The updater code is written for the ucode and LuCI
of the oldest image with a core, R17. Check for a module or a command before using it rather
than comparing versions. State files gain fields; readers tolerate unknown fields, and existing
fields keep their meaning. `restore.json` keeps its format: the package of release rN writes it
and the built-in code of rN's image reads it after the flash. The support window is R16 and
newer: nothing this task adds lives in `/etc/fwupdate/`, so R16 sees no new file of it after a
return.

## Taking the package into another build

Copy `package/<name>/luci-app-fwupdate/` (the directory name is up to you, but the files under
`/usr/libexec/`, `/usr/share/fwupdate/cmd/` and the rpcd object are named) into another build's
`package/` tree, copy `.github/scripts/fwupdate-updater.py` and
`.github/scripts/fwupdate-package.sh` and the workflow steps, set the options, make the
two key pairs, and have the build write `/etc/<id>_release` (with `REPO`) and publish `release.json` with
`fwupdate-release-json.py --id <id>` (and `--updater`). With `CONFIG_FWUPDATE_PACKAGES` off the
package leaves out the packages files as described above; with `CONFIG_FWUPDATE_SELF_UPDATE`
off it leaves out `selfupdate.uc`, `loader.js` and the keys and the launchers, page and Overview
use the built-in code only.
