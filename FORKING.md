### English · [Русский](FORKING.ru.md)

# Forking the Build

[← README](README.md) · [Building](BUILDING.md)

A fork builds and publishes its own releases with the same workflow ([BUILDING.md](BUILDING.md#build-and-release-with-github-actions)). Its routers update from the fork's own releases. This page lists what follows the fork by itself, what the fork sets in its repository settings and what it changes by hand.

## 1. Set up GitHub Actions

* Enable Actions in the fork. The repository also carries OpenWrt's own CI workflows (`kernel.yml`, `packages.yml`, `toolchain.yml`, `github-release.yml`, …), meant for openwrt/openwrt: disable them (*Actions → workflow → ⋯ → Disable workflow*, or `gh workflow disable <file>`), otherwise pushes and `v*` tags trigger them.
* Enable immutable releases: *Settings → General → Releases → Enable release immutability*. The release notes say the release is immutable, and the workflow warns when it is not.

## 2. What follows the fork by itself

* **Update check:** the image records the repository it was built from (the workflow's repository, or the `origin` remote of a local build) in `/etc/ax3200_release`, and the routers check that repository's releases; nothing in `ax3200.config` names a repository. A local build from a tree without a GitHub `origin` records none, and its routers have nothing to check: pass `AX3200_REPO=<owner>/<repo>` to `build.sh`.
* **`release.json`, the image links and the attestation commands** of a release name the fork's repository.
* **`rollback_min` in `release.json`:** the workflow input of that name (`--min-target`) is a full tag; the default `v25.12.6-ax3200-r15` names this project's tag, so a fork with its own tags sets the input, and `CONFIG_FWUPDATE_ROLLBACK_MIN` in `ax3200.config`, to its own oldest tag it supports (with the input cleared the updater uses the option; with both empty it offers no rollback). Release entries in `release.json` list only the fork's releases; rollback offers the older ones among them.
* **`ax3200-update.sh`** on a router built by the fork fetches the fork's releases and scripts. It names this project only for its releases before R10, which record no repository.

## 3. Repository settings

*Settings → Secrets and variables → Actions*. A fork does not inherit them from this project.

* **Secret `FWUPDATE_SIGN_KEY`** and **your own keys** for the self-update of the updater: make a usign key pair ([`luci-app-fwupdate/README.md`](package/ax3200/luci-app-fwupdate/README.md#signing-and-the-keys)), put the two public lines into `CONFIG_FWUPDATE_PUBKEYS` in `ax3200.config` in place of this project's keys, and the working secret key into `FWUPDATE_SIGN_KEY`. Check them with *Actions → Test signing the updater package*. Until then the releases go out without the updater package (the workflow says why) and the routers run the updater of their image; the update check and the update itself work as before. With this project's keys left in `ax3200.config`, the fork's routers would still take an updater package only from the fork's own releases.

## 4. What to change by hand

* `README.md` and `README.ru.md`: the download links and badges, the update script command (`raw.githubusercontent.com/<owner>/<repo>/…/ax3200-update.sh`), and the discussion links.
* `BUILDING.md` and `BUILDING.ru.md`: the repository in the `gh attestation verify` and `gh release verify-asset` examples.

## 5. Release tags

The tags keep the format `vX.Y.Z-ax3200-rN`, which the routers' update check expects. The workflow numbers a release after the newest such tag in the fork, so a fork that has this project's tags continues their numbering. A tag of this project and the same tag of a fork are different images, and a router that has one of them is not offered the other as an update.
