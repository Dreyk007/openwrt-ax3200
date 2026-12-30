![OpenWrt logo](include/logo.png)

### English · [Русский](README.ru.md)

# OpenWrt 25.12.7 — Optimized Custom Build for Xiaomi AX3200 / Redmi AX6S

[![Download the latest release](https://img.shields.io/github/v/release/Dreyk007/openwrt-ax3200?style=for-the-badge&label=Download&color=2ea44f)](https://github.com/Dreyk007/openwrt-ax3200/releases/latest) [![Installation](https://img.shields.io/badge/Installation-0969da?style=for-the-badge)](#installation) [![Support](https://img.shields.io/badge/Support-ffdd00?style=for-the-badge&logo=buymeacoffee&logoColor=black)](https://dreyk007.github.io/support/)

**Which file to download:**
* **first installation** from the stock firmware: the file ending in `factory.bin`;
* **upgrade** from OpenWrt 24.10 / 25.12: the file ending in `squashfs-sysupgrade.itb`.

Other cases (OpenWrt 23.05 or older, back to the stock firmware) are described in [Installation](#installation).

This repository (branch **`xq-25.12`**) is a fork of the stable **OpenWrt 25.12.7** release (`Linux 6.12.122`) tailored for the **Xiaomi Router AX3200 (RB01) / Redmi Router AX6S (RB03)** built on the **MediaTek MT7622B + MT7531BE + MT7915E** platform (it also carries the MediaTek changes from the `remittor` tree).

The goal of the build is **line-rate 1 Gbps wired and Wi-Fi 6 throughput, low latency, U-Boot NVRAM anti-brick protection and a complete out-of-the-box home router feature set**, while staying compatible with the official OpenWrt package repository.

**Discussion and user reports:** [4PDA](https://4pda.to/forum/index.php?showtopic=1033757&view=findpost&p=145624215) (in Russian) · [OpenWrt Forum](https://forum.openwrt.org/t/openwrt-25-12-6-for-xiaomi-ax3200-redmi-ax6s-hardware-offload-fixes-operating-modes-updates-from-luci-and-more/255203) · [Reddit r/openwrt](https://www.reddit.com/r/openwrt/comments/1xp2896/i_made_an_openwrt_2512_build_for_the_xiaomi/)

> [!WARNING]
> After a new installation Wi-Fi is **enabled with the public default password `12345678`** and the web interface has **no root password**. Set both right after flashing (LuCI → *System → Administration* and *Network → Wireless*).

**Contents:** [Highlights](#highlights) · [Installation](#installation) · [Key changes](#key-changes) · [Operating modes](#operating-modes) · [Firmware updates](#firmware-updates) · [SQM or hardware offloading?](#sqm-or-hardware-offloading) · [Wi-Fi 160 MHz and VR](#wi-fi-at-160-mhz-he160-and-vr-streaming) · [Pre-installed packages](#pre-installed-packages) · [Sent upstream](#sent-upstream) · [Building](BUILDING.md) · [Updating to a new release](UPGRADING.md) · [Research and measurements](RESEARCH.md) · [Support the Project](#support-the-project)

---

## Highlights
* **Line-rate routing with almost no CPU load:** hardware NAT (PPE) and Wi-Fi offloading (WED) are enabled by default, and kernel fixes keep the per-client traffic statistics and the interface graphs correct with them ([section 2](#2-hardware-nat-and-wi-fi-6-acceleration-hfo--wed)). SQM (CAKE) is pre-installed for slower links with bufferbloat ([SQM or hardware offloading?](#sqm-or-hardware-offloading)).
* **Measured for PC VR streaming:** a 200 Mbit/s VR-like stream from a wired PC to a 2×2 HE160 client gets a 1.7 ms median ping, and two wired devices together reach that client at 1.25–1.35 Gbit/s ([Wi-Fi 160 MHz and VR](#wi-fi-at-160-mhz-he160-and-vr-streaming)).
* **Operating modes in LuCI:** one page, *AX3200 / Redmi AX6S → Operating mode*, switches between setups measured on this router: balanced (default), maximum wired → Wi-Fi throughput with `bridger`, low latency for VR and gaming over Wi-Fi, and SQM for slow links ([Operating modes](#operating-modes)).
* **More stable Wi-Fi:** 108 Wi-Fi driver fixes and 3 hostapd fixes improve stability, security, performance and signal reception. Both radios have defaults tuned for this router, and 160 MHz on 5 GHz is optional ([section 4](#4-wi-fi-defaults-77_wireless), [HE160](#wi-fi-at-160-mhz-he160-and-vr-streaming)).
* **No "6 reboots → orange LED" soft-brick:** the U-Boot boot flags are checked on every boot ([section 3](#3-nvram-anti-brick-protection-6-reboots--orange-led-fix)).
* **Official packages work:** the kernel is built like the official one, so `kmod-*` packages from the official repository install and load ([section 7](#7-official-package-repository-compatibility-vermagic--apk)).
* **Tuned for the Cortex-A53:** GCC 15, `-O2` with the ARMv8 Crypto and CRC32 instructions, LTO, the `schedutil` frequency governor ([section 1](#1-compiler-and-cpu-arm-cortex-a53)).
* **Updates from the web interface:** the router looks for new releases of this build by itself, shows a notice on the Overview page and installs an update with one button ([Firmware updates](#firmware-updates)).
* **Ready to use:** LuCI in English and Russian with the Footstrap theme, encrypted DNS (DoH), SQM, UPnP, DDNS, Wake-on-LAN, per-client traffic accounting, statistics graphs and a web terminal ([Pre-installed packages](#pre-installed-packages)).
* **Your settings survive upgrades:** the build's defaults are applied once per configuration, not on every flash ([section 6](#6-how-the-defaults-are-applied-99-custom-settings)).
* **Verifiable releases:** built by GitHub Actions from this repository, with a signed build provenance for every file ([Build and release with GitHub Actions](BUILDING.md#build-and-release-with-github-actions)).

---

## Installation

> [!IMPORTANT]
> Read the [OpenWrt wiki page for the Xiaomi AX3200 / Redmi AX6S](https://openwrt.org/toh/xiaomi/ax3200) first. It covers **backing up the flash partitions**, **TFTP and UART recovery** and hardware-revision specific issues that are not repeated here. Flashing third-party firmware is at your own risk.

**Known risks (from the wiki):**
* Some newer units have MTD partitions shifted by `-0x20000` and can brick on sysupgrade; on others even the factory image may fail. AX3200 units produced **after 12/2023** with telnet disabled are reported to be affected. Before the first sysupgrade of a unit installed from `factory.bin`, run the checks from the wiki ("Known Issue #1"): `hexdump /dev/mtd8 | head` must start with `0000000 0dd0 edfe`, and `fw_printenv | grep -e ^flag_try -e ^boot_fw` must show `boot_fw1=run boot_rd_img;bootm`.
* The "6 reboots → orange LED" soft-brick is prevented by this build's `bootcount` once OpenWrt has booted (see [section 3](#3-nvram-anti-brick-protection-6-reboots--orange-led-fix)).

**Fallback:** going back to the stock firmware and installing this build from there works from almost any state, even when OpenWrt no longer boots; see [section F](#f-back-to-the-stock-firmware-then-xmir-patcher-fallback).

### Firmware Images
Download the images from the [latest release](https://github.com/Dreyk007/openwrt-ax3200/releases/latest) (a local build puts them into `bin/targets/mediatek/mt7622/`):
| File | Purpose |
|---|---|
| `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-factory.bin` | First installation from the stock firmware (or from OpenWrt ≤ 23.05). Contains `ubi-loader` padded to 512 KiB followed by the UBI image. |
| `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb` | Regular upgrade from OpenWrt 24.10 / 25.12 (UBI layout). |
| `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-ubi-loader.itb` | Second-stage U-Boot (`ubi-loader`) alone. |
| `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-initramfs-recovery.itb` | Initramfs recovery image (TFTP). |

**Getting an image onto the router.** Sections B–E put an image into `/tmp` on the router in one of two ways:
* **Download it on the router**, if the router has internet access: the links `https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/<file>` always point to the latest release, and `sha256sums` from the same place checks the download. The commands are in each section. They use `curl`: the `wget` of official OpenWrt before 25.12.7 cannot download from GitHub. This build has `curl`; on official OpenWrt it has to be installed.
* **Copy it from your computer:** download the file from the [latest release](https://github.com/Dreyk007/openwrt-ax3200/releases/latest) and copy it with `scp`, which is built into Linux, macOS and Windows 10/11 (on Windows you can also use WinSCP with the SCP protocol). The `-O` option is needed because OpenWrt has no SFTP server.

Commands on the router are run over SSH: `ssh root@192.168.1.1` (built into Linux, macOS and Windows 10/11), or [PuTTY](https://www.chiark.greenend.org.uk/~sgtatham/putty/) on Windows with host `192.168.1.1` and user `root`. The password is the root password set in LuCI; right after flashing there is none. If your router is not at `192.168.1.1`, use its address instead. Paste one block of commands at a time: if the last line stays at the prompt after pasting, press Enter.

### A. From the Stock Firmware with XMiR-Patcher (recommended)
[XMiR-Patcher](https://github.com/openwrt-xiaomi/xmir-patcher) uses a vulnerability in the stock web interface to get SSH access and flashes the firmware for you. It works on Windows, Linux and macOS.

1. Finish the initial setup of the stock firmware (the web interface password is required) and connect your PC to a **LAN** port of the router. The stock firmware is at `192.168.31.1`.
2. Download XMiR-Patcher (*Code → Download ZIP*) and unpack it.
3. Start it: **Windows** — `run.bat`; **Linux/macOS** — install Python 3.8+ and `openssl`, then `./run.sh`.
4. If the router is not at `192.168.31.1`, choose `1 - Set IP-address`.
5. Choose **`2 - Connect to device (install exploit)`** and enter the web interface password when asked.
6. Choose **`4 - Create full backup`**. The dumps of all flash partitions are saved to the `backups/` folder of XMiR-Patcher — **keep them safe**: they contain the factory calibration data unique to your unit and are needed to return to stock or recover from a brick.
7. Download `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-factory.bin` from the [latest release](https://github.com/Dreyk007/openwrt-ax3200/releases/latest) and copy **only** this file into the `firmware/` folder of XMiR-Patcher (no other images in that folder).
8. Choose **`7 - Install firmware (from directory "firmware")`** and wait until the router reboots.
9. Open `http://192.168.1.1` (user `root`, no password), set a root password and change the Wi-Fi password.

If the exploit does not work with your stock firmware version, see the wiki for the alternatives (stock firmware with telnet, `netmode 4` methods, UART).

<p align="center">❤️ Installed and everything works?</p>
<p align="center"><a href="https://dreyk007.github.io/support/"><img src="https://img.shields.io/badge/Support_the_project-ffdd00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Support the project"></a></p>

### B. Upgrade from OpenWrt 24.10 / 25.12
The settings are kept. From R15 on the router can do this by itself: *AX3200 / Redmi AX6S → Build updates* (before R18 the page is *System → Build updates*); for earlier releases of this build (R6–R14), use the update command in [Firmware updates](#firmware-updates).

1. Download `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb` from the [latest release](https://github.com/Dreyk007/openwrt-ax3200/releases/latest).
2. In LuCI open *System → Backup / Flash Firmware*, click *Flash image...* under *Flash new firmware image*, choose the file and click *Upload*.
3. Leave *Keep settings and retain the current configuration* checked and click *Continue*. The router writes the image and reboots, which takes a few minutes; do not power it off meanwhile.

Over SSH instead: log in with `ssh root@192.168.1.1`, download the image on the router and check it (the last command must print `OK`), then flash it. If the router has no `curl`, install it first: `apk update && apk add curl` on OpenWrt 25.12, `opkg update && opkg install curl` on 24.10.
```sh
cd /tmp
F=openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb
curl -fLo $F https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/$F
curl -fsSL https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/sha256sums | grep -- $F | sha256sum -c -
```
```sh
sysupgrade /tmp/openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb
```

### C. Upgrade from OpenWrt 23.05 or Older (old flash layout)
Since 24.10 this router has a different flash layout: a second-stage bootloader (`ubi-loader`) followed by one UBI partition with the system. `sysupgrade` of OpenWrt 23.05 and older cannot switch to it, so the image is written once by hand with `mtd`. **All settings are reset.** These are the steps of method 1 from the [OpenWrt wiki](https://openwrt.org/toh/xiaomi/ax3200#upgrading_from_2305_and_earlier_to_upcoming_2410_or_snapshot) (section *Upgrading from 23.05 and earlier to upcoming 24.10 or snapshot*), which also describes a method over TFTP. Another way: back to stock, then XMiR-Patcher ([section F](#f-back-to-the-stock-firmware-then-xmir-patcher-fallback)).

1. Back up your settings: LuCI → *System → Backup / Flash Firmware* → *Generate archive*.
2. Put the image into `/tmp` on the router. If the router has internet access, log in with `ssh root@192.168.1.1` and download it there (the last command must print `OK`; if there is no `curl`, run `opkg update && opkg install curl` first):
   ```sh
   cd /tmp
   F=openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-factory.bin
   curl -fLo $F https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/$F
   curl -fsSL https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/sha256sums | grep -- $F | sha256sum -c -
   ```
   Otherwise download the file from the [latest release](https://github.com/Dreyk007/openwrt-ax3200/releases/latest), connect your computer to a LAN port with a cable and copy the file:
   ```sh
   scp -O openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-factory.bin root@192.168.1.1:/tmp/
   ```
3. Connect your computer to a LAN port with a cable (not over Wi-Fi), log in with `ssh root@192.168.1.1` (unless you are logged in already) and run:
   ```sh
   mount -o remount,ro /
   mount -o remount,ro /overlay
   cd /tmp
   F=openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-factory.bin
   dd if=$F bs=1M count=4 | mtd write - kernel
   dd if=$F bs=1M skip=4 | mtd -r write - ubi
   ```
   If the first command reports `Resource busy`, ignore it. The router reboots after the last command.
4. Open `http://192.168.1.1` (user `root`, no password). Set a root password and the Wi-Fi password, or restore the archive from step 1: *System → Backup / Flash Firmware* → *Upload archive...*.
5. If you restored the archive, run this over SSH, otherwise the next upgrades (section B) are refused:
   ```sh
   uci set system.@system[0].compat_version="2.0"
   uci commit system
   ```
   The restored settings replace the defaults of this build (HFO, packet steering and others); to apply them on top, see [section 6](#6-how-the-defaults-are-applied-99-custom-settings).

### D. Older Builds That Reject the `.itb` Image
<details>
<summary>Only if a third-party 24.10 build refuses the image with <code>Cannot find ubinized rootfs in the factory FIT-image</code></summary>

Some third-party 24.10 builds (already with the new flash layout, such as the builds by acdev) refuse `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb` with `Cannot find ubinized rootfs in the factory FIT-image`. These builds add this check themselves; OpenWrt does not have it. **Do not flash the image past this error** (neither *Continue* in LuCI nor `sysupgrade -F`).

1. Back up your settings: LuCI → *System → Backup / Flash Firmware* → *Generate archive*.
2. On the acdev builds, according to a report on 4PDA, the upgrade goes through after their `faceinstal` service is stopped. Log in with `ssh root@192.168.1.1` and run:
   ```sh
   /etc/init.d/faceinstal stop
   ```
   Then flash `openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-squashfs-sysupgrade.itb` as in [section B](#b-upgrade-from-openwrt-2410--2512), but **without keeping the settings** (uncheck *Keep settings*, or use `sysupgrade -n`): the settings of another build do not fit this one.
3. If the image is still refused, go back to stock and install the build from there ([section F](#f-back-to-the-stock-firmware-then-xmir-patcher-fallback)).

</details>

### E. Updating `ubi-loader` (optional)
`sysupgrade` does not touch the `ubi-loader` partition: the router keeps the version that came with `factory.bin`. To update it to the version from this build:

1. Put the image into `/tmp` on the router. If the router has internet access, log in with `ssh root@192.168.1.1` and download it there (the last command must print `OK`):
   ```sh
   cd /tmp
   F=openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-ubi-loader.itb
   curl -fLo $F https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/$F
   curl -fsSL https://github.com/Dreyk007/openwrt-ax3200/releases/latest/download/sha256sums | grep -- $F | sha256sum -c -
   ```
   Otherwise download the file from the [latest release](https://github.com/Dreyk007/openwrt-ax3200/releases/latest) and copy it:
   ```sh
   scp -O openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-ubi-loader.itb root@192.168.1.1:/tmp/
   ```
2. Log in with `ssh root@192.168.1.1` (unless you are logged in already) and run (do not power the router off while it writes):
   ```sh
   mtd write /tmp/openwrt-mediatek-mt7622-xiaomi_redmi-router-ax6s-ubi-loader.itb ubi-loader
   reboot
   ```

### F. Back to the Stock Firmware, Then XMiR-Patcher (fallback)
The stock bootloader has a recovery mode that installs the stock firmware from a computer over the network (TFTP). It usually works even when OpenWrt no longer boots. It is also often the simplest way from an old or a third-party build to this one: back to stock, then [section A](#a-from-the-stock-firmware-with-xmir-patcher-recommended). **All settings are reset**; if the router still works, back them up first (LuCI → *System → Backup / Flash Firmware* → *Generate archive*).

1. Download the stock firmware of your model (the router rejects the firmware of the other one):
   * **Xiaomi AX3200 (RB01):** [`miwifi_rb01_firmware_bbc77_1.0.71_INT.bin`](http://cdn.awsde0-fusion.fds.api.mi-img.com/xiaoqiang/rom/rb01/miwifi_rb01_firmware_bbc77_1.0.71_INT.bin) from Xiaomi's server, MD5 `271f2faa9ae6123c99ab3493fa3bbc77`;
   * **Redmi AX6S (RB03):** from [Xiaomi's download page](http://www1.miwifi.com/miwifi_download.html), or version 1.2.7, which the OpenWrt wiki recommends ([mirror](https://github.com/AoThen/AX6S-unlock/raw/master/miwifi_rb03_firmware_stable_1.2.7.bin), MD5 `5eedf1632ac97bb5a6bb072c08603ed7`).

   Check the downloaded file: `md5sum <file>` on Linux, `md5 <file>` on macOS, `certutil -hashfile <file> MD5` on Windows.
2. Connect your computer to a LAN port of the router with a cable and start a DHCP and TFTP server on it:
   * **Windows:** Xiaomi's official [MiWiFi Repair Tool](http://bigota.miwifi.com/xiaoqiang/tools/MIWIFIRepairTool.x86.zip) (its interface is in Chinese) does this for you: choose the firmware file and the network adapter connected to the router. If the tool does not find the router, give that adapter the address `192.168.31.100` with the netmask `255.255.255.0` by hand.
   * **Manually** (on Windows if the Xiaomi tool is unavailable or does not start): give the network adapter connected to the router the static address `192.168.31.100` with the netmask `255.255.255.0` and rename the firmware to `C0A81F02.img`. The router gets the address `192.168.31.2` over DHCP and asks for a file named after that address in hex. Then start the server:
     * **Windows:** [Tftpd64](https://pjo2.github.io/tftpd64/). In the main window choose the folder with the file as *Current Directory* and the address `192.168.31.100` in *Server interfaces*. In *Settings*, enable *TFTP Server* and *DHCP Server* on the *GLOBAL* tab, set *IP pool start address* `192.168.31.2`, *Size of pool* `1` and *Mask* `255.255.255.0` on the *DHCP* tab, click *OK* and restart Tftpd64. If Windows Firewall asks, allow Tftpd64 network access.
     * **Linux:** dnsmasq serves the folder with the file:
       ```sh
       sudo dnsmasq -i <interface> -p 0 -d -z --enable-tftp --tftp-root <folder> --tftp-no-fail --dhcp-range 192.168.31.2,192.168.31.2,255.255.255.0,12h
       ```
3. Unplug the router's power, hold the reset button (in the hole on the back) and plug the power back in. When the orange LED blinks quickly (after about 10 seconds), release the button: the router downloads the firmware and installs it.
4. When the LED blinks blue quickly, the stock firmware is installed: unplug the power and plug it back in. A purple blink means that the firmware was rejected (a wrong file or the other model's firmware); start again from step 3.
5. Install this build as described in [section A](#a-from-the-stock-firmware-with-xmir-patcher-recommended), starting with the initial setup of the stock firmware.

### Backup and Recovery
Backing up the flash partitions, TFTP recovery and UART access are described on the [OpenWrt wiki page](https://openwrt.org/toh/xiaomi/ax3200).

---

## Key Changes

The files of every change are listed in [UPGRADING.md](UPGRADING.md#12-this-builds-commits).

### 1. Compiler and CPU (`ARM Cortex-A53`)
* **OpenWrt GCC 15.3.0 toolchain** (`CONFIG_GCC_USE_VERSION_15=y`) instead of the default GCC 14.3, with better instruction scheduling for the in-order Cortex-A53 pipeline (~241 KB smaller compressed SquashFS).
* **Compiler flags `-O2 -pipe -mcpu=cortex-a53+crypto+crc`:** upstream builds use `-Os`, which disables function/loop/jump alignment. The AX3200 has 128 MB of NAND, so this build trades size for speed with `-O2` and enables the ARMv8 **Crypto Extensions (AES, SHA1/SHA2, GHASH)** and **CRC32** instructions.
* **Link-Time Optimization** (`CONFIG_USE_LTO=y`) and **dead code/data elimination** (`CONFIG_USE_GC_SECTIONS=y`) for userland packages.
* **`FORTIFY_SOURCE=2`** (`CONFIG_PKG_FORTIFY_SOURCE_2=y`) instead of the default level 1. The other hardening options (stack protector for userland and kernel, full RELRO, PIE) and `sstrip -z` binary stripping are OpenWrt defaults and are kept as is.
* **`schedutil` CPU frequency governor** by default (`target/linux/mediatek/mt7622/config-6.12`) instead of `ondemand`. `ondemand` samples the load periodically and ramps up the clock (437.5 MHz → 1.35 GHz) with a delay on traffic bursts; `schedutil` scales the frequency directly from the scheduler. Measured on the device at idle: 3.8 % CPU load with `schedutil` vs 6.0 % with `ondemand`.
* **`performance` governor (optional)** keeps the CPU at 1.35 GHz all the time: it needs 28 % less CPU per Gbit/s for Wi-Fi → LAN bridging and lowers the idle Wi-Fi round-trip time by about 0.2 ms, but the throughput (limited by Wi-Fi) and the latency under load stay the same, and the router runs about 2 °C warmer. `schedutil` therefore stays the default. The *Maximum throughput*, *Low latency* and *SQM* operating modes use `performance`, and it can be set alone under *Advanced* on the same page ([Operating modes](#operating-modes)); the choice is kept across upgrades. Details: [RESEARCH.md](RESEARCH.md#5-cpu-frequency-governor).

### 2. Hardware NAT and Wi-Fi 6 Acceleration (HFO + WED)
* **Hardware Flow Offloading (PPE):** the MediaTek **Packet Processing Engine** (`kmod-nft-offload`, `flow_offloading='1'`, `flow_offloading_hw='1'`) handles routing and NAT of established flows in hardware at line rate with almost no CPU load.
* **Wireless Ethernet Dispatch** (`files/etc/modules.conf`: `options mt7915e wed_enable=Y`): offloaded WAN traffic is forwarded by the PPE directly into the DMA rings of the **MT7915E (5 GHz Wi-Fi 6)** radio, bypassing the CPU. The MT7622 has no WED RX, so only WAN → Wi-Fi traffic bypasses the CPU this way; Wi-Fi → WAN traffic is forwarded by the CPU through the software flow offload path.
* **Wired → Wi-Fi in hardware (`bridger`, off by default):** traffic between the LAN ports and Wi-Fi clients is bridged, not routed, so HFO does not cover it and the CPU forwards it: up to ~1.2–1.3 Gbit/s to a 5 GHz client, with one core at its limit. `bridger` can install a hardware rule for each pair of hosts that exchange traffic, so that the PPE and WED forward wired → 5 GHz traffic past the CPU: the same ~1.3 Gbit/s (the radio link is the limit) at ~8 % CPU instead of ~70 %. It is off by default: like WED for WAN traffic, the hardware path bypasses the airtime scheduling and the queues of mac80211, so the latency is higher (a 200 Mbit/s stream: median ping 3.0–3.7 ms instead of 1.7 ms) and several busy clients share the air less fairly (three clients: 580–630 Mbit/s in total instead of 790–810, one of them nearly starved). The *Maximum throughput* operating mode enables it, for bulk transfers to a single busy client ([Operating modes](#operating-modes)). Details: [RESEARCH.md](RESEARCH.md#11-wi-fi--lan-throughput-and-bridger).
* **Without WED (optional):** with WED off, all traffic to Wi-Fi clients goes through the airtime scheduling of mac80211. In household tests (a TV streaming 4K, a gamer on Wi-Fi pinging at 50/s, a VR-like stream) it made no difference; only while another Wi-Fi client downloaded at full speed was the gamer's p99 ping lower: ~27 ms instead of ~30 ms, at 6–9 points more CPU. On a gigabit plan the CPU may then limit the Wi-Fi speed. WED is off in the *Low latency* operating mode ([Operating modes](#operating-modes)). Details: [RESEARCH.md](RESEARCH.md#12-several-wi-fi-clients-latency-and-wed).
* **Correct traffic statistics with offloading:** offloaded traffic bypasses the CPU, and the per-client statistics (`nlbwmon`) used to miss part of it or jump by ~4 GB, e.g. for connections that close right after a transfer, after a firewall reload or for Wi-Fi downloads. Kernel fixes make them match the real traffic. Details and measurements: [RESEARCH.md](RESEARCH.md#3-traffic-accounting-with-hardware-offloading).
* **Interface graphs with offloading:** the statistics of `wan` and `lan1`–`lan3` (graphs in *Statistics*, LuCI realtime graphs, `ip -s link`) come from the switch port counters (a backport from Linux 6.16), so they show the real traffic. `br-lan` and the Wi-Fi interfaces still show only the traffic handled by the CPU.
* **Changing between 5 and 2.4 GHz:** a download goes on when a client moves to the other band, after a pause of some seconds, nearly all of it the time the device needs to connect. Before, the hardware kept sending the download to the band the device had left, and the download stood still until the device came back.
* **After a Wi-Fi restart:** after `wifi down`/`up` (e.g. on a schedule) the access point interfaces return to the flowtable automatically, so uploads from wireless clients keep the fast path.
* HFO bypasses the Linux queueing layer, so it cannot be combined with SQM — see [SQM or hardware offloading?](#sqm-or-hardware-offloading).

### 3. NVRAM Anti-Brick Protection ("6 reboots → orange LED" fix)
* **Problem:** newer stock U-Boot versions increment `flag_try_sys1_failed` in `u-boot-env` (`/dev/mtd3`) on every boot. After 6 reboots U-Boot fails over to the secondary firmware slot (`system 1`), which OpenWrt has overwritten with its unified UBI partition — the router soft-bricks with a solid orange LED.
* **Solution** (`target/linux/mediatek/mt7622/base-files/etc/init.d/bootcount`): on every boot the values below are checked, `fw_setenv` is called only for values that differ (no needless NAND writes), and a damaged or unreadable environment is left alone, with an error in the log:
  * `flag_try_sys1_failed=0`, `flag_try_sys2_failed=0`, `flag_boot_rootfs=0`, `flag_boot_success=1`, `flag_last_success=1`, `boot_fw1="run boot_rd_img;bootm"` — the anti-brick part;
  * `boot_wait=on` and `uart_en=1` — keep TFTP recovery and the U-Boot serial console usable. Both require physical access to the router.
  * `ssh_en` (only used by the stock firmware) is not touched.

### 4. Wi-Fi Defaults (`77_wireless`)
* **Reliable 5 GHz detection on first boot:** `77_wireless` runs `/sbin/wifi config` before configuring the radios, so the `mt7915e` PCIe radio is present in `/etc/config/wireless` even if it finished probing late.
* `radio0` is the SoC-integrated **2.4 GHz (802.11n)** radio, `radio1` is the PCIe **5 GHz MT7915E (802.11ax)** radio. Each radio is configured by its `band`:
  * **Regulatory domain:** country `PA` for both radios (`CONFIG_PACKAGE_MAC80211_COUNTRY="PA"`). It allows more channels and higher transmit power than many other domains; set your own country in LuCI if local regulations require it. If your country forbids the configured channel or width, the radio starts on an allowed channel or with a narrower width. The log says so, and your settings stay as they are.
  * **2.4 GHz:** `HT20`, channel `1`, WPA2 (`psk2+ccmp`) for the best IoT compatibility.
  * **5 GHz:** `HE80` on the non-DFS channel `36` (no 1–10 minute DFS/CAC radar drop-outs), `noscan='1'` (keeps the configured channel and width, whatever neighbouring networks or clients report), WPA2/WPA3 mixed mode (`sae-mixed`) with `ocv='0'` (SAE client compatibility), WNM-Sleep Mode (`wnm_sleep_mode='1'`, `wnm_sleep_mode_no_keys='1'`) and `dtim_period='3'`, which let phones sleep longer and save battery.
  * **SSIDs:** `<board>-<band>-<radio><last 4 hex digits of the MAC>`, e.g. `redmi-router-ax6s-2g-0a1b2` and `redmi-router-ax6s-5g-1a1b2`; password **`12345678`**.
* These defaults are for a new installation. If the settings were kept, Wi-Fi stays as it was after an update or an upgrade from OpenWrt, including an open network and a radio that is off.
* **Channel `auto`:** automatic channel selection is tuned for this router: on 2.4 GHz it prefers the non-overlapping channels 1, 6 and 11, and on 5 GHz it avoids the channels with a radar check (DFS), where the network can drop for 1–10 minutes. Channels 12–13 and the DFS channels are enabled with checkboxes in *Network → Wireless → Edit*. If every 5 GHz channel in your country needs a radar check, tick the DFS box; at 160 MHz the DFS channels are used without it when your country has no 160 MHz block outside DFS.
* **Full `wpad-mbedtls`** instead of `wpad-basic-mbedtls`, OpenWrt's default for this router. The basic variant already supports WPA3 (SAE), 802.11r and 802.11k; the full one adds 802.11v (WNM), which the WNM-Sleep Mode of the 5 GHz defaults above needs, as well as WPS, WPA2/WPA3-Enterprise (802.1X, built-in RADIUS server), 802.11s mesh and Wi-Fi Easy Connect (DPP). Fast roaming (802.11k/v/r) stays off, as in stock OpenWrt: it only matters when several access points share one SSID. For such a network enable it in the wireless settings and install `usteer` (`apk add usteer luci-app-usteer`).
* **Wi-Fi driver fixes from mt76 master** (106 fixes on top of the mt76 of OpenWrt 25.12, plus 2 local mt76 fixes, and 3 hostapd fixes: one from OpenWrt main and 2 local fixes of automatic channel selection): recovery after a radio firmware crash, kernel and hostapd crashes when clients connect or disconnect or when Wi-Fi settings are reloaded, TX aggregation for voice-priority traffic on 5 GHz, correct HE DCM / VHT STBC client capabilities; frames from 5 GHz clients are put back in order again, and repeated (replayed) frames are dropped. The radar detector stays on after a scan for networks on a radar channel, and the clients' traffic goes on right after such a scan. On 2.4 GHz the adaptive sensitivity (SCS) of the MT7622 works again (a driver bug had kept it at its default since 2022): on the busy 2.4 GHz channel of the test setup it halved the time the radio considered the channel busy (31 → 15 %) and reduced ping loss to the clients. The threshold never goes above the signal of the weakest connected client. Details: [RESEARCH.md](RESEARCH.md#10-wi-fi-driver-fixes-from-mt76-master).

### 5. Network Stack and Memory (256 MB RAM)
* **Packet steering, mode 2** (`packet_steering='2'`, *Enabled (all CPUs)*, `steering_flows='128'`): pins the threaded NAPI workers of the Ethernet (`mtk_eth`) and Wi-Fi (`mt76`) drivers to different CPU cores, spreads RPS over both cores and enables RFS with 128 flows. Compared to mode 1 it gives 6–11 % more wired → Wi-Fi throughput to a client receiving more than ~1.2 Gbit/s and shares the load between the cores more evenly, with the same latency in the household tests ([RESEARCH.md](RESEARCH.md#13-packet-steering-mode-2-and-the-operating-modes)). The *SQM* operating mode uses mode 1, which needs less CPU with CAKE ([RESEARCH.md](RESEARCH.md#9-wan-bufferbloat-and-the-need-for-sqm)). `irqbalance` is not installed: it moves only the IRQs, not the NAPI threads that do the packet processing, so it can split the Ethernet IRQs away from their NAPI CPU, and on the device it brought no gain ([RESEARCH.md](RESEARCH.md#1-irqbalance-vs-packet-steering)). It can still be added with `apk add irqbalance`.
* **Sysctl tuning** (`files/etc/sysctl.d/99-bbr.conf`):
  * **TCP BBR**, `fq_codel` and TCP Fast Open (`tcp_fastopen=3`). They apply to TCP connections terminated on the router itself (LuCI, DoH proxy, `iperf3` server, package downloads), not to traffic forwarded for LAN clients. `fq_codel` is the OpenWrt default qdisc anyway.
  * Larger conntrack table (`nf_conntrack_max=32768`) and adjusted TCP/UDP timeouts for P2P and gaming.
  * Global RFS socket flow table (`net.core.rps_sock_flow_entries=1024`). OpenWrt's packet steering only sets the per-queue flow count (`steering_flows`); without this table RFS stays inactive. It affects only traffic terminated on the router itself.
* **Stealth firewall:** `input`/`forward` policies of the defaults and the `wan` zone are `DROP` instead of `REJECT`, plus `drop_invalid='1'`. SSH (`dropbear`) listens only on the LAN interface (`Interface='lan'`).
* **LAN NTP server** (`system.ntp.enable_server='1'`): devices at home can take the time from the router. The router announces it over DHCP to the devices that ask for a time server.
* **The router's own clock:** besides OpenWrt's four time servers, which are set by name, the router also asks two by IP address (Cloudflare and Google). It has no battery-backed clock, so after a reboot its time can be months behind. Encrypted DNS does not work then, and no server can be found by name. A server with an IP address answers without DNS: the router corrects its clock, and DNS works again.
* **`zram-swap` 120 MB with `lz4`** (`CONFIG_KERNEL_ZRAM_DEF_COMP_LZ4=y`) and `vm.swappiness=100`, `vm.page-cluster=0`, `vm.vfs_cache_pressure=50`.
* **Services are restarted indefinitely** after crashes (procd `respawn_retry='0'`); `https-dns-proxy` tolerates WAN reconnects (`conn_loss_time='30'`).
* **Fixes not in OpenWrt 25.12.7:**
  * Linux kernel: no kernel panic when a program that handles traffic through NFQUEUE, such as `nfqws` of zapret, re-injects a packet the kernel does not expect: the packet is dropped and the kernel log shows a warning once (the random reboots of [openwrt/openwrt#26151](https://github.com/openwrt/openwrt/issues/26151)); the hardware offloading fixes of [section 2](#2-hardware-nat-and-wi-fi-6-acceleration-hfo--wed): correct per-client traffic statistics and fixes of offloaded connections from newer kernels (closing TCP connections, VLAN and PPPoE headers); the remaining PPPoE fixes from newer kernels; two switch fixes from OpenWrt main: a short packet that could not be padded to the minimum length is no longer sent from freed memory, and a failed read of a switch register no longer counts as a success;
  * hostapd: a delayed Deauthentication or Disassociation transmit status no longer removes a station that has associated again (OpenWrt main), and the ACS survey fixes of this build ([section 4](#4-wi-fi-defaults-77_wireless));
  * ppp: update to 2.5.5 from OpenWrt main: out-of-bounds writes and reads in packet handling fixed, stricter permissions of scripts and secrets files; no second IPv6 client next to a DHCPv6 interface you set up yourself;
  * dnsmasq: with `noresolv` (the DoH setup), stopping dnsmasq keeps the router's own DNS lookups on the local resolver instead of sending them to the provider's servers;
  * uclient: a download whose response has an invalid chunk length or a header line longer than the buffer fails at once instead of hanging;
  * mt76: the Wi-Fi driver fixes of [section 4](#4-wi-fi-defaults-77_wireless) (the 25.12.7 driver does not have them).

### 6. How the Defaults Are Applied (`99-custom-settings`)
`uci-defaults` scripts run on the first boot after **every** flash, including a sysupgrade that keeps settings. `files/etc/uci-defaults/99-custom-settings` applies the settings from sections 2 and 5 and the DoH, statistics, DDNS autostart and LuCI theme defaults (see [Pre-installed packages](#pre-installed-packages)) **only once per configuration** and stores a marker in `/etc/config/ax3200`. Your own changes (for example HFO disabled in favour of SQM) are therefore preserved across upgrades. Only removing the collectd include of older builds runs on every flash. Five later changes are also applied once to configurations upgraded from earlier builds: `bridger` off, packet steering mode 2 instead of mode 1 (unless SQM is on), the dnsmasq server list cleared of the entries `https-dns-proxy` left there, unfiltered Quad9 and AdGuard DoH backups added only to an untouched package setup, and the watchcat check that reconnects to the internet instead of rebooting, if watchcat still has its original settings (see [Pre-installed packages](#pre-installed-packages)). The list of LuCI themes is brought in line with the installed themes on every boot (`files/etc/init.d/luci-themes`), so this also works after restoring a settings backup made on another firmware. To re-apply the build defaults:
```sh
uci -q delete ax3200.defaults && uci commit ax3200
sh /rom/etc/uci-defaults/99-custom-settings
reboot
```

### 7. Official Package Repository Compatibility (`vermagic` + `apk`)
* `vermagic_update.sh` downloads the kernel `vermagic` of the official OpenWrt 25.12.7 release (`30e4de7b4a725a404b096d4b90611e62`) and `scripts/getvermagic.sh` builds the kernel with it, so `kmod-*` packages from the official repository install without `vermagic` mismatch errors.
* **The kernel configuration matches the official one.** A matching `vermagic` is not enough on its own: an official module only works if every kernel structure it uses has the same layout. The official buildbot builds with `CONFIG_ALL_KMODS=y` and without `KALLSYMS`, which changes `struct module`, `net_device`, `struct net` and `sk_buff`. This build does the same (`CONFIG_ALL_KMODS=y`, `# CONFIG_KERNEL_KALLSYMS is not set`), so its kernel `.config` differs from the one in the official SDK only in the GCC version, the `schedutil` default governor and the zram compression backends — none of them affects the module ABI.
* **Verified on the device:** the official `kmod-dummy` and `kmod-wireguard` (with the NEON-accelerated ChaCha20/Poly1305 modules) load and work; a WireGuard tunnel carried ~2 GiB at 530–600 Mbit/s without kernel errors.
* `ALL_KMODS` only builds all kernel modules into `bin/`; the firmware contains just the selected ones. Without `KALLSYMS` the kernel is ~260 KiB smaller in flash and ~0.7 MiB smaller in RAM, and kernel oops traces show addresses instead of function names (as in official images).
* Packages are managed with OpenWrt 25.12's native **`apk`** (`apk-mbedtls`) and `luci-app-package-manager`.
* **PPTP is not supported:** the protocol is outdated and insecure, and the PPTP package from the official repository does not work with this build. PPPoE and L2TP are built in.

---

## Operating Modes

The best acceleration settings depend on how the router is used. LuCI → *AX3200 / Redmi AX6S → Operating mode* (`luci-app-tuning`, a package of this build) sets them together, as modes measured on this router ([RESEARCH.md](RESEARCH.md#13-packet-steering-mode-2-and-the-operating-modes)): the flow offloading type, WED, `bridger`, packet steering, the CPU frequency governor and SQM. Each mode lists whom it suits, its pros and cons with the measured numbers, and its warnings.

| Mode | For | Settings |
|---|---|---|
| **Balanced** (default) | A typical home: phones, a TV, laptops, gaming, a plan up to 1 Gbit/s. | hardware NAT and WED, `bridger` off, packet steering 2, `schedutil` |
| **Maximum throughput** | Large copies from wired devices (NAS, PC) to one Wi-Fi device: two of them together reach ~1.3 Gbit/s at ~8 % CPU instead of ~70 %, a single one is limited by its gigabit port. Not for VR or gaming: higher latency and less fair sharing of the air. | as Balanced, plus `bridger` and `performance` |
| **Low latency** | VR streaming from a wired PC, gaming over Wi-Fi: slightly lower latency peaks while another device downloads (p99 ~27 instead of ~30 ms). Internet downloads to Wi-Fi need more CPU. | as Balanced, but WED off and `performance` |
| **SQM (slow link)** | Links slower than ~300 Mbit/s whose latency grows a lot under load ([SQM or hardware offloading?](#sqm-or-hardware-offloading)). | software flow offloading, CAKE on the WAN, WED off, packet steering 1, `performance` |
| **Custom** | Any combination of the settings under *Advanced*. | |

* Applying a mode reboots the router: WED can only change at boot.
* The page shows the mode that matches the current settings; after changes on other pages it shows *Custom*.
* The mode is kept across firmware upgrades.

---

## Firmware Updates

From R10 on, the router looks for new releases of this build on GitHub. When a release is out, the Overview page shows a notice. LuCI → *AX3200 / Redmi AX6S → Build updates* (before R18: *System → Build updates*) lists what changed and installs the update with one button, with or without keeping the settings; before installing, the router checks that the file is complete and fits this router. Some releases cannot be installed this way, for example when the flash layout changes: the page then says why and links to the instructions. The interval can be changed on the same page, and build updates can be turned off completely there: the router then asks GitHub for nothing, and the firmware is updated by hand. The updater also updates itself from new releases: the updater package is signed and checked first, and the router falls back to its built-in copy if the check fails or the package fails while it runs. Turning build updates off on the page stops this too.

This is standard OpenWrt behaviour: an update removes the packages you installed yourself. With **Keep my packages** next to the update button (on by default), the router installs them again once it is online after the update, and repeats replacements of image packages, such as `dnsmasq-full` instead of `dnsmasq`; services you had turned off stay off. Packages installed not from a repository (from a file or by an install script) have to be installed again by hand: the page lists them. After installing them, the router restarts once, so that they start as after a normal boot. An update made another way (*Backup / Flash Firmware*, `sysupgrade`) does not restore packages.

From R18 the page can also roll back to an earlier release: in *Installed firmware* click **Roll back to an earlier version…**, pick the release and confirm. The settings are kept, your packages are installed again once the older release is online, and that release offers the update again (you can skip it). You can go back as far as R15.

**Updating earlier releases (R6–R14) with one command.** On R10–R14 the update page fails with "no connection to GitHub", and R6–R9 have no update page. To update any earlier release of this build to the latest one with the settings and packages kept, run this over SSH or in LuCI's web terminal (*Services → Terminal*):
```sh
curl -fsSL https://raw.githubusercontent.com/Dreyk007/openwrt-ax3200/HEAD/ax3200-update.sh | sh
```
For Russian output, use `sh -s -- --lang=ru` instead of `sh`. If the update cannot keep settings, the command shows why and stops without changing anything.

Attended Sysupgrade, OpenWrt's own update tool, is not part of this build. It can be installed separately, and an update through it works, but the router then moves to plain OpenWrt without the advantages of this build.

**Packages are updated with the firmware.** `apk upgrade` (or *Upgrade…* in *System → Software*) is not the `apt upgrade` of desktop Linux: OpenWrt itself [advises against upgrading packages](https://openwrt.org/meta/infobox/upgrade_packages_warning), and on this build it also does harm. The versions in the OpenWrt repository are stock builds, without the fixes and compiler optimisations of this build ([section 1](#1-compiler-and-cpu-arm-cortex-a53)), and every upgraded package takes flash space a second time, because the original stays in the firmware image. The next release of this build updates the image's packages, and **Keep my packages** installs current versions of yours.

---

## SQM or Hardware Offloading?

**SQM** (`luci-app-sqm`, CAKE) fights **bufferbloat** — latency spikes when the link is saturated (calls, games and browsing lag while something downloads or uploads). It needs to see every packet. **Hardware flow offloading (HFO)** moves established flows into the PPE, past the Linux queueing layer, so **SQM does nothing while HFO is enabled**. Without HFO, WED does not work either, and all routed and Wi-Fi traffic is handled by the CPU.

| | HFO + WED (default) | SQM (CAKE) |
|---|---|---|
| Max routed throughput | ~1 Gbps, almost no CPU load | CPU-bound: measured ~400 Mbit/s for wired clients and ~230–250 Mbit/s for 5 GHz clients, with one core at its limit ([RESEARCH.md](RESEARCH.md#9-wan-bufferbloat-and-the-need-for-sqm)) |
| Latency under load | depends on the ISP / modem buffers | low and stable |
| Best for | fast links (≳ 500 Mbps), links without bufferbloat | slower or asymmetric links: DSL, LTE/5G, cable, PPPoE below ~300–500 Mbps |

**How to choose:** run a bufferbloat test (e.g. Waveform "Bufferbloat Test") over a wired connection with the default settings. If latency under load stays low (grade A/B), keep HFO. If it grows by tens or hundreds of milliseconds and your plan is below ~300 Mbit/s, switch to SQM.

**Switch to SQM:** LuCI → *AX3200 / Redmi AX6S → Operating mode* → **SQM (slow link)**, enter the download and upload rates (~85–95 % of the speeds measured without SQM) and click *Apply*; the router reboots. Then repeat the test. The mode switches hardware offloading to software offloading, which works with SQM on this router at the same speed and latency, and turns on CAKE on the WAN at the entered rates. Further SQM options, such as the link layer overhead of DSL, stay in LuCI → *Network → SQM QoS*.

**Back to HFO:** choose *Balanced*.

The choice is kept across sysupgrades (see [section 6](#6-how-the-defaults-are-applied-99-custom-settings)).

---

## zapret (only if you use it)

This section is only for those who run zapret on the router to get around DPI blocking. Everyone else can skip it. Tested on this router with Zapret Manager 5.004 (the panel for LuCI) and the zapret it installs.

* **Install zapret with Zapret Manager.** It sets the firewall up for this build by itself: with hardware offloading on, a connection goes to the hardware only after its first 30 packets. zapret then sees the start of every connection and works in all operating modes, while downloads still go through the hardware. Without this change zapret missed the connections of wired clients and, in the *SQM* mode, of all clients. Details: [RESEARCH.md](RESEARCH.md#14-zapret-and-flow-offloading).
* **Operating modes** can be switched while zapret runs: it keeps working.
* **Random reboots with zapret** are fixed in this build (R13): the official 25.12 kernel crashes on some packets that zapret hands back ([openwrt/openwrt#26151](https://github.com/openwrt/openwrt/issues/26151)); here only such a packet is dropped.
* **Steer** of Zapret Manager needs the full `ip` command, which this build includes since R14. On R13 run `apk update && apk add ip-full '!ip-tiny'` before installing anything with Zapret Manager, or Steer will not install.
* **IPv6:** zapret handles only IPv4 by default. If your provider gives you IPv6, devices may reach a site over IPv6 past zapret: enable IPv6 in Zapret Manager.
* **After a firmware update** zapret is not installed again by itself, because it is installed from a file: the update page lists it among the packages to install by hand. Wait until that page shows the packages restored (the router restarts once more after installing them), then install Zapret Manager and zapret with it; the firewall is set up again as well. If the update kept the settings, the zapret settings are kept too, but Zapret Manager sets its own main strategy when it installs zapret: if you had chosen another one, choose it again.

## Wi-Fi at 160 MHz (HE160) and VR Streaming

The 5 GHz radio defaults to **HE80 on channel 36** for the widest client compatibility. The MT7915E also supports **160 MHz (HE160)**, which doubles the link rate of the usual 2×2 clients (phones, laptops, VR headsets): up to 2402 Mbit/s instead of 1201 Mbit/s. At 160 MHz the radio uses 2 spatial streams instead of 4, so 3×3/4×4 clients gain less.

With the `PA` regulatory domain the 5470–5725 MHz band (channels 100–128) allows 160 MHz **without DFS**: no 1-minute channel availability check after boot and no channel switches on radar detection.

Trade-offs:
* clients that do not support channels 100–144 will not see the 5 GHz network;
* slightly shorter range at the edge of coverage (the same power is spread over twice the bandwidth);
* outside Panama these channels are usually subject to DFS rules — check your local regulations.

Enable it in LuCI → *Network → Wireless* → 5 GHz radio → *Edit* → *Operating frequency*: mode **AX**, channel **100**, width **160 MHz** → *Save & Apply*, or over SSH:
```sh
uci set wireless.radio1.channel='100'
uci set wireless.radio1.htmode='HE160'
uci commit wireless
wifi reload
```
`iwinfo wl1-ap0 info` then shows `HT Mode: HE160`. To go back to the default, set channel `36` and `HE80`.

**PC VR streaming** (Virtual Desktop, Steam Link, Air Link) benefits most from HE160 — provided the headset supports 160 MHz on 5 GHz (check its specifications; support depends on the model and its firmware):
* connect the PC to a LAN port with a cable, so that there is only one wireless hop;
* keep the headset in the same room as the router, ideally with line of sight;
* connect the headset to the 5 GHz network only;
* use the *Balanced* or the *Low latency* operating mode, not *Maximum throughput*: it raises the latency of the stream ([Operating modes](#operating-modes));
* avoid large downloads to other 5 GHz devices while playing: an ordinary evening (a TV streaming 4K, phones) did not affect the stream, but a full-speed download to another client raised its p99 latency from 6–11 ms to 50–100 ms in every configuration.

Measured with a 2×2 HE160 laptop as the headset about 1 m from the router (link rate 1815–2402 Mbit/s) and a wired PC as the source: a 200 Mbit/s VR-like UDP stream lost 0.01–0.15 % of its packets, ping 1.6–1.8 ms median and 6–11 ms p99, also next to a TV streaming 4K from the internet. With two wired devices at once the laptop receives 1.25–1.35 Gbit/s and sends 1.5–1.8 Gbit/s; a single one is limited by its gigabit port, ~940 Mbit/s ([RESEARCH.md](RESEARCH.md#12-several-wi-fi-clients-latency-and-wed)).

---

## Pre-installed Packages
* **Web UI:** `luci`, `luci-ssl`, full Russian and English localization (`CONFIG_LUCI_LANG_ru=y`; the language follows the browser). Themes: **Footstrap** (default) — the new LuCI theme with a collapsible sidebar or top bar, light/dark modes, a menu search and an *Appearance* page for colours, density, layout and wallpaper — and the stock **Bootstrap**. After an upgrade from an older build or after restoring a settings backup made on another firmware, Footstrap is listed again and a removed theme (OpenWrt-2020, Material) is replaced with Footstrap automatically.
* **Encrypted DNS (DoH, HTTP/2 & HTTP/3):** `https-dns-proxy` + `luci-app-https-dns-proxy` (Cloudflare and Google, plus unfiltered Quad9 and AdGuard as backups). The backups keep names resolving after a short pause when Cloudflare and Google are both unreachable; a DoH setup you changed yourself is preserved. Clients are not forced to use the router's DNS (`force_dns='0'`), so client-side encrypted DNS such as Android Private DNS (DoT) keeps working. Fixed in this build: `https-dns-proxy` could leave its own entries in the server list of dnsmasq, so that the router kept blocking iCloud Private Relay and the automatic DoH of Firefox, and after DoH was turned off kept sending queries to the stopped proxies. After a reboot the router no longer sends DNS queries to the provider's servers for the few seconds until the proxies start. With DoH on, the router's own services, such as the time sync, no longer use the provider's DNS servers when they start while dnsmasq restarts.
* **SQM / CAKE QoS:** `luci-app-sqm` (`sqm-scripts`, `kmod-sched-cake`) — installed but **disabled** by default; the *SQM* operating mode sets it up.
* **Home network services:**
  * `luci-app-upnp` (`miniupnpd-nftables`), `luci-app-wol` (`etherwake`), `luci-app-wifischedule`, `luci-app-uhttpd`;
  * `luci-app-watchcat` (*Services → Watchcat*): when none of `1.1.1.1`, `8.8.8.8` and `9.9.9.9` has answered for 4 minutes, the router reconnects to the internet, and again every 4–5 minutes until they answer. After a power-on or reboot, the first reconnect comes after 8 minutes at the earliest. This brings back, for example, a PPPoE connection that stays up but passes no traffic. The package default instead rebooted the router after 6 hours without a reply from `8.8.8.8` alone. Watchcat settings you changed yourself are kept, and with an L2TP or PPTP connection the package default stays;
  * `luci-app-ddns`: its autostart is off while no DDNS service is enabled (set up a service, then *Services → Dynamic DNS → Start DDNS*). With a LuCI fix ([openwrt/luci#9154](https://github.com/openwrt/luci/pull/9154)): without internet the DDNS status no longer leaves LuCI's Overview empty for 10 s per service;
  * `luci-app-tuning`: operating modes (*AX3200 / Redmi AX6S → Operating mode*), a package of this build in `package/ax3200/`. It replaces `luci-app-cpufreq` of earlier builds: the CPU frequency governor is set on the same page;
  * `luci-app-fwupdate`: firmware updates (*AX3200 / Redmi AX6S → Build updates*), a package of this build in `package/ax3200/`;
  * `bridger`: wired → Wi-Fi traffic in hardware, off by default, enabled by the *Maximum throughput* mode ([section 2](#2-hardware-nat-and-wi-fi-6-acceleration-hfo--wed)).
* **Monitoring and diagnostics:** `luci-app-nlbwmon` (per-client traffic accounting), `luci-app-statistics` (`collectd` graphs of CPU load and frequency, RAM, `br-lan`/`wan`, Wi-Fi, conntrack, hardware sensors and the MT7915E temperature; the `wan` graph includes offloaded traffic, see [Interface graphs with offloading](#2-hardware-nat-and-wi-fi-6-acceleration-hfo--wed)), `luci-app-ttyd` (web terminal), CLI tools `htop`, `nano`, `curl`, `iperf3`, `ethtool`, `tcpdump-mini`, `bind-dig`, `mtr-nojson` and the full `ip` command (`ip-full`, which packages such as Steer of Zapret Manager need).

---

## Sent Upstream

Fixes that matter beyond this build go to the OpenWrt developers. Once one is in OpenWrt, the build switches to the upstream version.

* **Traffic accounting with hardware offloading.** Kernel: the netfilter maintainer Pablo Neira Ayuso reworked our patch into [his own](https://lore.kernel.org/netfilter-devel/20261029122749.196486-1-pablo@netfilter.org/), merged into net-next. OpenWrt: our fix is part of [openwrt/openwrt#26107](https://github.com/openwrt/openwrt/pull/26107) by Alexander Goodkind, tested on this router.
* **Wired → Wi-Fi traffic in hardware (bridger).** The kernel fix is in OpenWrt main and in the 25.12 branch (the same fix by Shi Jiayang). The bridger update for 25.12: [openwrt/openwrt#26484](https://github.com/openwrt/openwrt/pull/26484). A fix in bridger itself: [nbd168/bridger#17](https://github.com/nbd168/bridger/pull/17).
* **The Overview hanging without internet because of DDNS:** [merged into LuCI](https://github.com/openwrt/luci/pull/9154).
* **Downloads from GitHub with `uclient-fetch`:** our openwrt/uclient#22 and a similar request by another author, [openwrt/uclient#20](https://github.com/openwrt/uclient/pull/20), were closed because OpenWrt fixed this itself: 25.12.7 has a larger read buffer. A download stopped by a signal, for example on a timeout, no longer looks complete: [openwrt/uclient#23](https://github.com/openwrt/uclient/pull/23).
* **PPPoE.** A kernel fix for the PPPoE session lookup is in OpenWrt 25.12 ([openwrt/openwrt#26994](https://github.com/openwrt/openwrt/pull/26994)). On a firmware update the router ends its PPPoE session properly, so a provider that allows one session does not reject the new login: the netifd fixes of OpenWrt main are proposed for 25.12 in [openwrt/netifd#116](https://github.com/openwrt/netifd/pull/116). No second IPv6 client next to a DHCPv6 interface you set up yourself, which restarted several times a second: [openwrt/openwrt#26998](https://github.com/openwrt/openwrt/pull/26998).
* **Wi-Fi that does not start because of the country's rules:** a radio starts on an allowed channel or with a narrower width when the country forbids the configured one: [openwrt/openwrt#27935](https://github.com/openwrt/openwrt/pull/27935). With automatic channel selection and *Exclude DFS channels*, 5 GHz also starts where 160 MHz needs DFS channels: [openwrt/openwrt#26996](https://github.com/openwrt/openwrt/pull/26996).
* **Wi-Fi offloading (WED):** the driver puts received 5 GHz packets back in order when WED does not handle receiving, as on this router. Merged into the mt76 driver ([e65c6a4e5b1e](https://github.com/nbd168/wireless/commit/e65c6a4e5b1e)).
* **Encrypted DNS (`https-dns-proxy`):** a reload no longer leaves the addresses of removed proxies in the DNS server list: [mossdef-org/https-dns-proxy#14](https://github.com/mossdef-org/https-dns-proxy/pull/14). After a reboot no queries go to the provider's DNS until the proxies start: merged in [mossdef-org/https-dns-proxy#16](https://github.com/mossdef-org/https-dns-proxy/pull/16).

---

## Building

[BUILDING.md](BUILDING.md): `build.sh`, GitHub Actions, a manual build and changing the configuration.

---

## <a id="support-the-project"></a>❤️ Support the Project

<div align="center"><table><tr><td align="center">
<p align="center">If this build is useful to you, you can support its development. Thank you!</p>
<p align="center"><a href="https://dreyk007.github.io/support/"><img src="https://img.shields.io/badge/Support_the_project-ffdd00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Support the project" width="248"></a></p>
</td></tr></table></div>

## About OpenWrt Project

OpenWrt Project is a Linux operating system targeting embedded devices. Instead
of trying to create a single, static firmware, OpenWrt provides a fully
writable filesystem with package management. This frees you from the
application selection and configuration provided by the vendor and allows you
to customize the device through the use of packages to suit any application.
For developers, OpenWrt is the framework to build an application without having
to build a complete firmware around it; for users this means the ability for
full customization, to use the device in ways never envisioned.

### Support & Documentation

* [Xiaomi AX3200 / Redmi AX6S OpenWrt Wiki](https://openwrt.org/toh/xiaomi/ax3200)
* [XMiR-Patcher](https://github.com/openwrt-xiaomi/xmir-patcher)
* [OpenWrt Firmware Selector](https://firmware-selector.openwrt.org/)
* [Developer Documentation](https://openwrt.org/docs/guide-developer/start)

## License

OpenWrt is licensed under GPL-2.0
