# Research and Measurements

The measurements behind the decisions of this build. The router tests used a Redmi AX6S running OpenWrt 25.12.6 (`xq-25.12`) with a real home configuration, from October 2026; sections 17 and 18 also used OpenWrt VMs under QEMU on the build PC. Each section ends with the decision it led to.

**Contents:** [Test setup](#test-setup) · [1. irqbalance](#1-irqbalance-vs-packet-steering) · [2. Official kmods](#2-official-kmod-compatibility) · [3. Traffic accounting](#3-traffic-accounting-with-hardware-offloading) · [4. Interface counters](#4-interface-counters-with-hardware-offloading) · [5. CPU governor](#5-cpu-frequency-governor) · [6. Latency](#6-latency-and-jitter) · [7. Kernel hardening](#7-cost-of-kernel-hardening) · [8. Extreme build](#8-extreme-build-experiment-dropped) · [9. WAN bufferbloat](#9-wan-bufferbloat-and-the-need-for-sqm) · [10. mt76 fixes](#10-wi-fi-driver-fixes-from-mt76-master) · [11. Wi-Fi ↔ LAN and bridger](#11-wi-fi--lan-throughput-and-bridger) · [12. Several clients, latency, WED](#12-several-wi-fi-clients-latency-and-wed) · [13. Operating modes](#13-packet-steering-mode-2-and-the-operating-modes) · [14. zapret](#14-zapret-and-flow-offloading) · [15. PPPoE](#15-pppoe-through-the-router-lab) · [16. From the A5 v4 build](#16-automatic-channel-selection-on-demand-l2tp-and-update-check-limits-from-the-a5-v4-build) · [17. watchcat](#17-watchcat-restart-wan-instead-of-a-reboot) · [18. DoH backups](#18-doh-backups-unfiltered-quad9-and-adguard)

## Test setup

* **Router:** HFO + WED on, 5 GHz HE160 on channel 100, 2.4 GHz HT20, packet steering, LuCI, statistics, nlbwmon, DoH, UPnP, watchcat.
* **Wi-Fi client:** a laptop with Intel Wi-Fi 6 (2×2, HE160, −42 dBm), or a VM on it behind NAT. **Wired:** a PC on `lan1` (1 Gbit/s).
* **Tools:** `iperf3` (15 s per run), `irtt` (UDP probes every 10 ms for 25 s), router CPU from `/proc/stat` during each run (the share of both cores, so 100 % means both are busy), `nlbw -c csv` deltas for accounting.
* **Pitfalls of the method:**
  * The Wi-Fi link changes after every reconnect (e.g. HE-MCS 3 vs 9 after a router reflash), so firmwares or settings are compared only in interleaved runs on one connection.
  * The client's Wi-Fi power save adds latency spikes of tens of ms: switch it off for latency tests (`iw dev <wlan> set power_save off`).
  * nlbwmon zeroes the conntrack counters on every dump: measure accounting through `nlbw` deltas after more than 30 s (its refresh interval), never through `/proc/net/nf_conntrack`.
  * CPU per Gbit/s is only comparable at similar throughput: when Wi-Fi throughput drops, the CPU load stays about the same and the ratio inflates.
  * Some public test servers block a client after heavy use (proof.ovh.net did after ~12 GB). Spread the load.
  * Do not ping the ISP gateway at a high rate: it rate-limits ICMP (64 % loss at 50 pings/s) and then also holds back transit ICMP for ~0.9 s, which looks like a stall of the whole connection. Ping external hosts instead (1.1.1.1, 8.8.8.8: no stalls at 100 pings/s).

## 1. irqbalance vs packet steering

A/B with `irqbalance` and with packet steering only (both directions, 4 streams, 20 s):

| | with `irqbalance` | packet steering only |
|---|---|---|
| Wi-Fi throughput | 1301 / 902 Mbit/s | 1228 / 925 Mbit/s (Wi-Fi noise) |
| Wired throughput | ~933 Mbit/s | ~933 Mbit/s |
| CPU load | equal within 1.5 % | equal within 1.5 % |
| IPIs per GB | — | 33–39 % fewer |

`irqbalance` always moves the RX interrupt of `mtk_eth` to CPU1, while packet steering pins both `napi/mtk_eth-*` threads to CPU0, which causes cross-core wakeups and gains nothing. **Decision:** no `irqbalance`.

## 2. Official kmod compatibility

* With the official vermagic, official kmods installed but were rejected by the kernel: `struct module` was 704 bytes here and 640 in the official build, which disables `KALLSYMS`.
* Disabling `KALLSYMS` alone was not enough: the kernel configuration differed from the official SDK in 1333 symbols, many of them changing `net_device`, `struct net` or `sk_buff`, so modules would load and corrupt memory.
* With `CONFIG_ALL_KMODS=y` and `KALLSYMS` off, 14 differences remain, none affecting the ABI (GCC version strings, `schedutil`, zram backends). The kernel shrank by 259 KiB of flash and 764 KiB of RAM.
* Verified on the router: official `kmod-dummy` and `kmod-wireguard` load; a WireGuard tunnel carried 2.1 GiB at 528 / 602 Mbit/s without kernel errors.

**Decision:** keep `ALL_KMODS` and `KALLSYMS` off as long as the vermagic is the official one; re-check after every kernel update ([UPGRADING.md](UPGRADING.md#appendix-b-kernel-configuration-parity-check)).

## 3. Traffic accounting with hardware offloading

nlbwmon counts the conntrack counters, which for offloaded flows come from the PPE. Six bugs were found and fixed:

1. **Phantom jumps of ~4 GB (2³²):** the PPE flow counters went backwards on unbind/rebind, and `nf_ct_acct_add()` truncated the negative delta to 32 bits. About 10 jumps per hour before the fix; none in 43- and 62-minute load tests after it (patch `970`).
2. **Lost tail of every closed connection:** the flowtable polls the counters only every ~3 s and removed the hardware entry after a TCP FIN without a final poll (patch `971`).
3. **Lost tail even with a final poll:** the PPE unbinds an entry by itself after a TCP FIN, and the driver then folded only its software copy of the counters, not the hardware MIB counter (second part of patch `970`).
4. **A neighbour in the same PPE bucket stopped counting:** on the MT7622 a bucket of the PPE hash table has two slots. When a second flow bound to the other slot, the driver detached the first one, although it stayed bound in hardware: its counters stopped while it kept sending, and after the flowtable removed it, its PPE entry stayed bound and kept forwarding. Patch `970` now detaches only the entry naming the slot being bound, as proposed in [openwrt/openwrt#26107](https://github.com/openwrt/openwrt/pull/26107).
5. **A firewall reload dropped the offloaded flows:** fw4 replaces the flowtable on every reload, and its block callbacks were unbound before the flows were freed, so the driver never removed their PPE entries. The flows stopped counting, were never offloaded again (their driver entries blocked the new ones), and kept forwarding in hardware until they ended. Fixed by patches `972` and `973` from the SmartRG tree ([target-cascade](https://github.com/cmonroe/target-cascade)).
6. **Flows with one direction on the CPU were polled late:** the flowtable polls the hardware counters only when a tenth of the flow timeout has passed since the timeout was last refreshed, and every packet of the CPU direction refreshes it. On the MT7622 Wi-Fi → WAN always takes the CPU (no WED RX), so the counts of a Wi-Fi download reached conntrack only when it paused, and `nf_ct_acct_add()` truncated a poll of 4 GiB or more to 32 bits. Patches `975` and `974`, found in the code of 6.12.

| Test (nlbwmon count / payload) | before | patch `971` only | `970` + `971` |
|---|---|---|---|
| 300 MiB, connection closed at once | 69–84 % | 70–86 %; 50–59 % on another server | **105.0 %** (5 of 5) |
| 30 × 10 MiB, each on its own connection | — | **4.0 %** | **105.1 %** |
| 300 MiB, connection idle 10 s before closing | 105 % | 105 % | 105 % |
| iperf3 TCP upload / download, 10 s | — | 105 % / 108 % | 105 % / 108 % |
| HTTP/3 (QUIC, UDP) | — | 108 % | 108 % |
| 1-hour mixed load, share of the payload | 90.7 % | — | **105.0 %** |
| All clients vs the WAN port hardware counter | 86.9 % | — | **100.0 %** |

105 % is the payload plus TCP/IP headers.

**Bucket test (bug 4):** three 5 Mbit/s UDP flows from a PC to an iperf3 server, with source ports chosen with the driver's hash function (`mtk_ppe_hash_entry()`) so that flow B lands in the bucket of flow A (slots `0x2fce` and `0x2fcf` in `/sys/kernel/debug/ppe0/bind`) and flow C in another bucket. B starts 45 s after A. Conntrack bytes against what iperf3 sent:

| Flow | sent (with headers) | before | after |
|---|---|---|---|
| A, first in the bucket | 64.5 MB | **29.1 MB**, stopped when B bound; its PPE entry outlived the flow | 64.5 MB |
| B, its neighbour | 35.5 MB | 35.5 MB | 35.5 MB |
| C, another bucket | 48.4 MB | 48.4 MB | 48.4 MB |

After the fix all three are counted to within 600 bytes (the PPE counts the 18 bytes of L2 headers per packet too), no PPE entry outlives its flow, and a 145 MB download closed at once is still counted at 105.2 % (2 of 2).

**Firewall reload test (bug 5):** one 5 Mbit/s UDP flow, `/etc/init.d/firewall reload` after 30 s, conntrack bytes against what iperf3 sent (58.04 MB with headers): before, 18.6 MB, the flow was never offloaded again, and its PPE entry kept forwarding until the flow ended; after, 58.04 MB, the flow stayed offloaded and its PPE entry went away with it. The bucket test and the download test give the same results as above.

**Wi-Fi download (bug 6):** one HTTPS connection from a 5 GHz client for 90 s, conntrack sampled every 2 s. With `975` the download direction (WAN → Wi-Fi, PPE + WED) reached conntrack every 3–4 s during the transfer, and 5.18 GB of payload on that one connection were counted as 5.55 GB (107 %, as for Wi-Fi before), more than 4 GiB without loss. Without the patches the whole download would have come in one poll at the end, truncated to 32 bits (about 1.25 GB); the old firmware was not measured.

**openwrt/openwrt#26107 in place of our patch (2026-10-29).** `736-06` of [openwrt/openwrt#26107](https://github.com/openwrt/openwrt/pull/26107) (Alexander Goodkind) carries the counter saving of our `970` together with two changes from Chad Monroe's tree. First, it checks the whole bucket before it binds the matching flow. Our version bound it at once, and the bind resets the slot counters, so an entry naming the same slot further down the list lost its last counters. Second, it takes the stats snapshot under `ppe_lock`: a rebind on another CPU between the snapshot and the update could count the same traffic twice. Same tests, wired client (a PC):

| Test | our `970` (R92) | #26107 alone (`970`–`976` removed) | #26107 + `971`–`976` |
|---|---|---|---|
| 145.6 MB download closed at once, 5 runs | 105.4 % | 105.4 % | 105.4 % |
| 30 × 10 MiB, each on its own connection | 105.7 % | 105.8 % | 105.8 % |
| Bucket test, three UDP flows | all in full | all in full | all in full |
| Firewall reload during a UDP flow | in full (above) | 31.6 % | in full |
| One keep-alive HTTPS connection, ranged requests with 10–25 s pauses (the PPE ages the idle entry out after ~20 s, the next request binds it again) | — | 45 min, ~100 rebinds: 105.6 %, no jump | 20 min, 22 rebinds: 105.7 %, no jump |
| All hosts against the WAN port counters during that run | — | 99.6 % | 100.3 % |

"In full" means conntrack holds what iperf3 sent plus the 18 bytes of L2 header per packet that the PPE counts too (101.2 %). Without `972`/`973` a firewall reload still loses the flow, as before; Pablo Neira Ayuso's "netfilter: flowtable: perform unbind callback on hook release" (netfilter-devel, 2026-10-28) targets the same problem.

**Decision:** patches `970` (since 2026-10-29 `736-06` of openwrt/openwrt#26107, unchanged) and `971` (see [UPGRADING.md](UPGRADING.md), checklist items 11–12). Drop `970` once the release carries #26107.

### A client that changes the band during a download

On R18 a download stopped when its client went from 5 to 2.4 GHz: only 16.4 MB of a 1.5 MB/s limited download arrived in 85 s (three of three runs with hardware offloading; without offloading it went on by itself in about 19 s). A download that went the other way, from 2.4 to 5 GHz, got its first 1 MB/s data after 15 s and stopped again until 23 s. The samples of `/sys/kernel/debug/ppe0/bind` show why for the 5 to 2.4 direction: the PPE entry of the download stays bound to the 5 GHz radio (the same `ib2`), its packet counter stands still, and the server's retransmissions keep the flow from expiring.

OpenWrt main has two fixes, and a Wi-Fi client needs both:

* `991` (main's `279704475c`, `09fe0f8140`): once a second the flowtable compares the bridge port of a flow with the bridge's address table and takes the flow down when the client is behind another port.
* `992` with `package/kernel/mac80211/patches/subsys/007-…` (Linux `3ae37eafd366`, main's `d014acb494`): `991` knows the port only when the path of the flow ends at a network device. That is so for the 2.4 GHz radio. The 5 GHz radio (802.3 frame offload, WED) answers with `DEV_PATH_MTK_WDMA` instead, and 6.12 falls back to a flow through `br-lan` that has no port. Now its path ends at the radio's network device too. The PPE asks for the WED path of that device by itself, as before.

A side effect of `992`: an offloaded flow of a 5 GHz client no longer passes `br-lan`, like those of wired and 2.4 GHz clients, so its uploads take the software fast path too and `br-lan` does not count them.

Two things differ from main, so that kernel modules of the official 25.12 build still fit (section 2): `dev_fill_forward_path()` keeps its arguments and has a second form with a context, and the three new bits in `struct nf_flow_route` use free bits. The release number of the mac80211 package stays at 1 for the same reason: the official Wi-Fi drivers depend on it.

The `roam` group of `tests/qemu/bench.sh` runs one download while a station changes between two simulated access points in `br-lan`. Without `991` the download stops. The simulated radios are like the 2.4 GHz one, and PPE and WED cannot be simulated, so `992` can only be checked on the router.

On 2026-12-26 the same three pieces were on the router. In six 85 s downloads at 1.5 MB/s (three 5 -> 2.4 and three 2.4 -> 5), a laptop (Intel Wi-Fi 6; the 5 GHz signal was about -46 to -49 dBm) changed band once in each. All six continued: 130.6 to 132.1 MB arrived (R18, 5 to 2.4 GHz: 16.4 MB). In the 5 -> 2.4 direction, the old PPE entry of the download ended 3 to 9 s after the change and did not count on. Data at 1 MB/s or more was back 7 to 9 s after the start of the change in five cases and 15 s in one; the laptop itself needed 5 to 7 s to connect (9 s in that one), so the pause is the connection time plus 1 to 2 s, 6 s once. A 5 GHz upload no longer passed `br-lan`: 0 of 311 MB at 28 % CPU, against 291 of 302 MB at 34 % on R18. The `roam` group of the QEMU bench passed all nine checks. Method: `rx_bytes` of the laptop every 0.5 s, the PPE entry of the download port every 1 s, and the `rc=` lines of `nmcli` for the connection time.

## 4. Interface counters with hardware offloading

The software counters of the network interfaces never see offloaded traffic. During a 210 MB download the `wan` counter grew by 0.1 MB, the switch port's hardware counter by 220 MB. A collectd `ethstat` graph of the hardware counter was a first workaround.

The backport of the upstream `mt7530` `.get_stats64` series (Linux 6.16) and its fix (7.1) makes the hardware counters the statistics of `wan` and `lan1`–`lan3`: `wan` +220.9 MB and `lan1` +220.2 MB for the same download, the `wan` graph showed 36.3 MB/s over 30 s for a 1 GB download, and 200 consecutive reads of `/proc/net/dev` logged no kernel errors. `br-lan` and the Wi-Fi interfaces still count only CPU-handled traffic. **Decision:** keep the backport, drop `ethstat`.

## 5. CPU frequency governor

| | `schedutil` | `performance` |
|---|---|---|
| CPU per Gbit/s, Wi-Fi → LAN bridge | 89 % | 64.5 % |
| CPU per Gbit/s, LAN → Wi-Fi bridge | 65 %¹ | 55.7 % |
| CPU, LAN → WAN (offloaded) | ~6 % | ~1 % |
| Wi-Fi round-trip at idle (median) | 1.60 ms | 1.42 ms |
| Latency under load | same | same |
| Throughput | same (limited by Wi-Fi) | same |
| WAN up after power-on | 20.6–21.0 s | 20.7–21.0 s |
| Router temperature at idle | 57 °C | 59–59.5 °C |

¹ No run above 880 Mbit/s; average of all runs. The `performance` column: runs at ≥ 880 Mbit/s.

At a fixed 1.35 GHz the same work takes a smaller share of time than at the lower clocks `schedutil` picks. During a transfer the clock stays near 1.35 GHz anyway. Much of the extra busy time is the governor's own thread `sugov:0`. In the transfers of 2026-10-29 it took 7–15 % of a core, and ~22 % with bridger, where the load is lighter and more uneven. The clock changed 400–600 times per second (`stats/total_trans`): the MT7622 driver reports no transition latency, so `rate_limit_us` defaults to 1 ms; the CPU is not the bottleneck either way (50–60 % busy at ~900 Mbit/s over the bridge). Earlier, at idle: 3.8 % CPU with `schedutil` vs 6.0 % with `ondemand`.

**`rate_limit_us` of `schedutil` (2026-10-29).** It sets how often the governor may change the clock, up or down; the kernel's default here is 1 ms. Two interleaved rounds per value, *Balanced* mode, laptop on 5 GHz with Wi-Fi power save off, a PC wired:

| `rate_limit_us` | 1 ms | 4 ms | 10 ms | 20 ms |
|---|---|---|---|---|
| `sugov:0` during LAN ↔ Wi-Fi transfers, share of a core | 7–15 % | 2–5 % | 1.4–3.5 % | 0.6–1.9 % |
| clock changes per second during transfers | 418–625 | 76–216 | 51–89 | 31–49 |
| idle: `sugov:0` / CPU0 busy / mean clock | 3–4 % / 7–8 % / ~500 MHz | 2.5 % / 5–6 % / ~540 MHz | 2 % / 4 % / ~595 MHz | 1.5 % / 4 % / ~650 MHz |
| idle ping PC → laptop, median | 1.48–1.53 ms | 1.47–1.60 ms | 1.49–1.51 ms | 1.43–1.59 ms |

Throughput (812–932 Mbit/s) and the idle temperature (58–59 °C over the 60 s windows) did not depend on the value. A sudden 800 Mbit/s UDP burst from the PC to the laptop after idle (the clock sampled every 2 ms by a ucode loop on the router, which keeps the CPU idle unlike a shell loop): from 437.5 MHz the clock reached 1.35 GHz after ~15–18 ms at 1 ms, ~26 ms at 4 ms and ~58 ms at 20 ms (one clean run each; mostly background traffic had already raised the clock). The loss in the first 100 ms (0–14 %) did not follow the value: the worst runs had the clock at 1.35 GHz throughout, and the 20 ms run that ramped from 437.5 MHz lost nothing. The CPU uses the lowest and the highest of its seven steps most of the time (437.5 MHz at 1.00 V to 1.35 GHz at 1.31 V); the five between them took ~7 % of the time.

**Decision:** `schedutil` stays the default; the operating modes for throughput, low latency and SQM use `performance`, and it can also be set alone ([section 13](#13-packet-steering-mode-2-and-the-operating-modes)). `rate_limit_us` is 10 ms (`cpufreq.settings.rate_limit_us`, applied by `/etc/init.d/cpufreq`): most of the gain of 20 ms at a lower idle clock and a faster ramp.

## 6. Latency and jitter

`irtt` probes every 10 ms from the laptop on Wi-Fi to the wired PC (the path of a PC → VR headset stream), 4 interleaved rounds per setting on one connection. Round-trip median (p99):

| Scenario | `schedutil` | `performance` |
|---|---|---|
| Idle | 1.60 ms (3.0) | 1.42 ms (2.6) |
| UDP 200 Mbit/s towards the Wi-Fi client (VR-like stream) | 1.81 ms (8.5) | 1.83 ms (8.4) |
| TCP at full speed towards the Wi-Fi client | 22 ms (54) | 22 ms (42) |
| TCP at full speed from the Wi-Fi client | 5.3 ms (12.8) | 6.8 ms (12.5) |

Packet loss stayed at or below 0.32 %. The spikes under load come from the Wi-Fi queues (aggregation and airtime scheduling in mt76/mac80211), the same for every firmware and governor: a full-speed download to the same client raises the median to 12–22 ms and p99 to 40–100 ms, depending on the link rate. **Decision:** nothing to change in the firmware for this: for VR, avoid saturating the same Wi-Fi during streaming. The lower idle latency of `performance` went into the *Low latency* mode ([section 13](#13-packet-steering-mode-2-and-the-operating-modes)).

## 7. Cost of kernel hardening

A/B on the extreme build (below), 8 runs per direction: disabling `RODATA_FULL_DEFAULT_ENABLED`, `ARM64_SW_TTBR0_PAN` (the Cortex-A53 has no hardware PAN), `HARDENED_USERCOPY` and `SLAB_FREELIST_HARDENED/RANDOM`:

| CPU per Gbit/s | hardening on | hardening off |
|---|---|---|
| Wi-Fi → LAN bridge | 66.1 ± 2.8 % | 67.0 ± 2.8 % (no difference, t = −0.7) |
| LAN → Wi-Fi bridge | 54.5 ± 1.2 % | 51.7 ± 1.4 % (−5 %, t = 4.1; 1.3 points of CPU load) |

Same throughput. **Decision:** keep the hardening, which protects the kernel and the Wi-Fi drivers reachable over the air.

## 8. Extreme build experiment (dropped)

A separate branch tested a build without any compatibility concessions:
* no package manager;
* all in-tree drivers built into the kernel: 9 modules instead of 97, only the wireless stack (built outside the kernel tree) and `gpio-button-hotplug`;
* unused kernel exports dropped with `CONFIG_TRIM_UNUSED_KSYMS`: 395 instead of 13 901, plus a whitelist for the out-of-tree modules. OpenWrt's `CONFIG_STRIP_KERNEL_EXPORTS` is marked `BROKEN` since Linux 6.6;
* the `performance` governor;
* only LuCI, statistics, nlbwmon, DoH, UPnP and watchcat.

| | `xq-25.12` | `xq-25.12` + `performance` | extreme |
|---|---|---|---|
| WAN up after power-on | 20.6–21.0 s | 20.7–21.0 s | 17.5–17.9 s |
| `MemAvailable` 5 min after boot | 114 MB | 117 MB | 134 MB |
| Read-only rootfs / `sysupgrade` image | 11.5 / 17.8 MB | same | 6.0 / 11.5 MB |
| Full build from scratch (Ryzen 9 5900X) | 20 min | same | 14 min |
| CPU per Gbit/s, Wi-Fi → LAN bridge | 89 % | 64.5 % | 66.1 % |
| CPU per Gbit/s, LAN → Wi-Fi bridge (≥ 880 Mbit/s) | 65 %¹ | 55.7 % | 54.3 % |
| Latency, idle / VR-like stream (median) | 1.60 / 1.81 ms | 1.42 / 1.83 ms | 1.50 / 1.96 ms |

¹ Average of all runs, none above 880 Mbit/s.

The lower CPU load came from the governor alone; the main build with `performance` needs the same CPU. The latency did not improve either. The only gains of the leaner image itself were 3 s faster boot, 17 MB more free memory (of 242 MB, mostly unused anyway), a smaller image and a faster build. Its costs: no installable packages or official kmods, no PPPoE, SQM or diagnostic tools, and a second branch to maintain. **Decision:** dropped; the branch was deleted.

Findings worth keeping for future work:
* **OpenWrt `CONFIG_KERNEL_*` options win.** A kernel configuration fragment in `env/kernel-config` is merged last into the target configuration, but OpenWrt's `CONFIG_KERNEL_*` options (`DEBUG_FS`, `IO_URING`, the stack protector) are applied after it.
* **mac80211 debugfs selects `KERNEL_DEBUG_FS`.**
* **`wpad-basic-*` breaks the 5 GHz AP of this build:** it rejects the WNM sleep mode options that `77_wireless` sets. Check access points with `ubus list 'hostapd.*'`; `iwinfo` also lists an AP that failed to start.
* **`sysupgrade` keeps settings by the conffiles lists in `/lib/apk/packages`.** They must stay even without a package manager.
* **Built-in drivers can open new kconfig questions:** making `TCP_CONG_BBR` built in opens the `DEFAULT_BBR` choice and stops a non-interactive build. `make listnewconfig` finds such questions.
* **Stripped modules keep their export names only in `__ksymtab_strings`.**

## 9. WAN bufferbloat and the need for SQM

Pings every 20 ms to 1.1.1.1 and 8.8.8.8 from the wired PC, idle and with the ISP link (~550/550 Mbit/s) saturated by 4 parallel downloads or 4 iperf3 upload streams, hardware offloading on, 2 rounds. Round-trip to 1.1.1.1:

| | Throughput | Median (change) | p99 | Max |
|---|---|---|---|---|
| Idle | — | 8.9 ms | 12.9 ms | 19.0 ms |
| Download saturated | 540–556 Mbit/s | 8.9–9.0 ms (+0.1) | 13.2–13.3 ms | 17.1 ms |
| Upload saturated | 513–573 Mbit/s | 8.8–8.9 ms (0) | 15.5–18.1 ms | 21.3 ms |

8.8.8.8 behaves the same; packet loss stays at or below 0.1 %. The ISP link does not bloat under load, so SQM would cost the hardware offloading (and cap the throughput at what the CPU can shape) without improving the latency. **Decision:** keep hardware flow offloading; no SQM or QoS on this link. On a link that does bloat, follow [SQM or hardware offloading?](README.md#sqm-or-hardware-offloading).

**What SQM costs on this router** (2026-10-24; the ISP link now gives ~600/365 Mbit/s). The wired PC, or the laptop on 5 GHz, saturates the link with 4 parallel downloads (dl.google.com) or uploads (speed.cloudflare.com) for 20 s while pinging 1.1.1.1 at 20/s; CAKE (`piece_of_cake.qos`) on `wan`, bridger running, 2 rounds per configuration:
* Without SQM (hardware offloading): 595–608 / 357–371 Mbit/s at 4–6 % CPU, p99 13–14 ms downloading and 21–22 ms uploading (idle p99 13 ms).
* CAKE at 450/340 Mbit/s, more than the CPU can shape: 392–427 / 283–321 Mbit/s with one core at 96–98 % (packet steering mode 1). The latency is not better than without SQM: p99 13.6–21 ms downloading and 30–42 ms uploading with steering mode 1, 36–45 / 13–17 ms with mode 2.
* CAKE at 250/150 Mbit/s: every configuration reaches the set rates with p99 10–17 ms. Downloading takes 46–50 % CPU with steering mode 1 and 51–62 % with mode 2, so mode 1 needs less CPU for the same result. A 5 GHz client downloading at 232 Mbit/s: with mode 1 one core is at 96–98 % (without WED the CPU also sends to the radio), p99 19–25 ms; mode 2 spreads the load to 67–69 % but has a p99 of up to 42 ms.
* Software flow offloading works with SQM: the CAKE counters of `ifb4wan` and `wan` grow by ~200,000 packets per 10 s at 250 Mbit/s while no PPE entry is bound, with the same throughput and latency as without offloading.
* Packet steering mode 0 (no pinning, no RPS) at CAKE 250/150 Mbit/s, interleaved with mode 1 (the laptop now 4–5 m from the router): the same rates, but 10–13 points more CPU (wired downloading 52–55 % instead of 45 %, a 5 GHz client 68–69 % instead of 58 %) and a slightly higher download latency (p99 13.4–13.7 instead of 10.2–12.5 ms wired, 21.9–22.7 instead of 16.7–18.9 ms on Wi-Fi). Modes 0 and 2 both feed the single CAKE instance of each direction from two cores, which only adds lock contention: the shaper itself runs on one core at a time.

So SQM on this router shapes up to ~400 Mbit/s for wired clients and ~230–250 Mbit/s for Wi-Fi clients. bridger does not matter for it: it moves wired → Wi-Fi traffic inside the LAN, which SQM does not shape anyway. **Decision:** with SQM, software flow offloading and packet steering mode 1, the best of the three modes; this is the *SQM* operating mode of [section 13](#13-packet-steering-mode-2-and-the-operating-modes).

## 10. Wi-Fi driver fixes from mt76 master

OpenWrt 25.12 builds mt76 from Git HEAD 2026-03-19 plus the fixes that reached Linux 6.18.55; mac80211 comes from backports 6.18.55. OpenWrt main has mt76 2026-10-08 and mac80211 7.2. The firmware is the same in both (MT7915 20240429, MT7622 WMAC 20220630), so rate control and the RF side do not change.

Of the 387 mt76 commits since our version, 139 touch the code of this board's chips (MT7915E on 5 GHz, the MT7622 WMAC through `mt7615` on 2.4 GHz, the core and the `connac` library), and 41 of them are already in 25.12. Every remaining commit that changes a compiled file was checked against the functions our drivers call: most are for MT7925/7927/7928, MT7996, MLO, NAN, or the mt76 hardware scan and channel contexts, which neither driver uses (both use `mt76_sw_scan` and mac80211's chanctx emulation). The build takes 44 commits of `openwrt/mt76` master up to 2026-11-20 and two local patches (`package/kernel/mt76/patches/0300…0346`, listed in [UPGRADING.md](UPGRADING.md#12-this-builds-commits)):
* station add/removal races that corrupt memory, a NULL dereference in the 2.4 GHz driver, frames to disassociated stations stuck in the queues;
* firmware recovery (SER): RX hang detection, stuck TX queues, the PHY setup that a full restart skipped, an out-of-bounds write in the coredump (built in), and the full-reset and teardown fixes of 2026-11-19 (station poll and rate-control lists, TWT agreements, the global wcid, the `STA_REC_UPDATE` timeout);
* the TX/RX wcid lifecycle, A-MSDU handling, and the CCMP PN replay check of 802.3 frames (`3115dbc`, as `0346`);
* the per-station RSSI average: since "mt76: improve signal strength reporting" (February 2022) mt76 fed it zeros, so the adaptive sensitivity (SCS) of the MT7622 WMAC always fell back to its default (below);
* TX aggregation on the VO queue, HE DCM and VHT RX STBC peer capabilities, 4th-chain ACK RSSI, bounds checks and firmware reply validation;
* `0329` from the Archer A5 v4 build (a fair ACS survey, [section 16](#16-automatic-channel-selection-on-demand-l2tp-and-update-check-limits-from-the-a5-v4-build)) and our `0345` (below).

Two hostapd fixes from OpenWrt main come along: `5b24069798` (freed BSS entries in `set_bss_order()` crashed hostapd on a radio or TX-power reload) and `e8e130a85f` (`923`: a delayed TX status could remove a station that had associated again).

**WED v1 and RX reordering (`0345`, 2026-11-22).** With `3115dbc`, 5 GHz uploads fell from 813–840 to 378–593 Mbit/s, and the TCP retransmissions of a run rose from 583–822 to 5,031–7,630. Reloading `mt7915e` hid it: unloading the module detaches WED until a reboot. With WED active, mt76 skips its reordering of block-ack frames (`mt76_rx_poll_complete()`), which suits WED v2 and v3, whose hardware reorders RX. The MT7622's WED v1 offloads TX only (`mtk_wed_get_rx_capa()` is 0), so out-of-order frames reached the PN check unreordered and `3115dbc` dropped them as replays: a debug build counted 7,832 drops among 228,603 frames, and uploads fell to 109–123 Mbit/s. `0345` keeps the bypass only where WED reorders RX. With it, 15–16 frames in 757,567 were dropped (7–13 with WED detached), and:

| 5 GHz, laptop ↔ PC, 4 streams, 15 s | before `3115dbc` | `0345` + `0346` |
|---|---|---|
| Upload | 813–844 Mbit/s, 449–822 retransmissions | 826–859 Mbit/s, 66–157 retransmissions |
| Download | 830–862 Mbit/s | 828–860 Mbit/s |
| Router CPU during an upload | 58–64 % | 54–57 % |

On the final image, 10 forced reconnects of a 5 GHz client were all clean, and the boot log had no new warnings. **Firmware recovery of the MT7915:** a full recovery (`echo 7 > /sys/kernel/debug/ieee80211/wl1/mt76/sys_recovery`) failed on the old image and on a test image with the new patches (`mt7915_mac_restart()` times out, `wl1-ap0` stays down until a reboot); L1 recovery (`echo 1`) works without an outage: during a 5 MB/s download one 0.05 s ping was lost at the trigger (the next two replies took 69 and 18 ms), the transmit queue head fell from 1908 to 28 within 1 s, `SER_STATUS` went from `0xfc000000` to `0xc0000000` and back, and the 3 clients stayed associated.

**Above 1 Gbit/s, and the latency cost of `0345` (2026-11-22).** The checks above ran through one gigabit port (~940 Mbit/s at most), so a loss above it would not show. Three images were compared at one placement of the laptop, interleaved:
* **A** is `0300`–`0346`;
* **B** is `0300`–`0329`, before these fixes;
* **C** is `0300`–`0344` and the hostapd fixes, without `0345` and `3115dbc`.

The setup is that of [section 11](#11-wi-fi--lan-throughput-and-bridger): the laptop on HE160 channel 100, Wi-Fi power save off; two wired iperf3 servers at once (a PC on `lan1`, the mini-server on `lan2`), 4 streams each, 20 s after 2 s left out; *Balanced* mode; 100 pings/s from the laptop to the mini-server meanwhile. The laptop was ~1 m from the router but heard at −50 dBm (−45 dBm in section 11) and sent at HE-MCS 9 (MCS 11 in section 11).

| Order A → B → C → A | A (first / last) | B | C |
|---|---|---|---|
| Wi-Fi → LAN, mean of 3 | 1211 / 1234 Mbit/s | 1208 Mbit/s | 1202 Mbit/s |
| LAN → Wi-Fi, mean of 3 | 1119 / 1124 Mbit/s | 1077 Mbit/s | 1140 Mbit/s |
| TCP retransmissions of an upload | 0 | 300–450 | 320–780 |
| Router CPU | 62–70 % | 63–73 % | 62–72 % |

The images give the same throughput. It is lower than in section 11 because of the weaker link: the router CPU at ~65 % is not the limit, and `performance` gave the same numbers.

**Ping at a fixed load**, A against C (order A → C → A, 3 runs each, median of the ping):

| Load | A | C |
|---|---|---|
| idle | 1.3 ms | 1.3 ms |
| upload capped at 400 Mbit/s | 1.9 ms | 2.3 ms |
| upload capped at 800 Mbit/s | 5.1 ms | 4.5 ms |
| download capped at 800 Mbit/s | 5.7 ms | 5.8 ms |
| upload not capped (~1.2 Gbit/s) | 31 ms | 21 ms |

* **At full upload A is ~10 ms higher.** Without the false loss signals of unordered frames, the laptop's TCP window grows to ~2.5 MiB per stream instead of ~0.9 MiB and fills the queue of the laptop's own Wi-Fi card (its mac80211 queue stayed empty).
* **Stalls of ~100 ms.** During a capped upload, pings of the uploading laptop that share its TID 0 stall more often on A: at 800 Mbit/s 49 stalls of 80 ms or more in 112 s (one per ~2.3 s) against 5 in 56 s on C; at 400 Mbit/s 1 against 0. A ping marked VO (TID 7) had none on either image. TCP loses nothing in them: 12 of 14 runs on A had no retransmissions (C: 276–641 per run).
* **They form in the laptop, not in the router.** Every stall fell inside a background scan of the laptop: its `wpa_supplicant` scans all bands every ~15 s for 2.5–6 s and leaves the channel for ~50 ms at a time, while the ping waits behind the upload in the laptop's TID 0 queue. A debug build with counters in mt76's reorder code (44 runs at 800 Mbit/s) released no frame by timeout or window overflow; 151,514 holes closed within 20 ms, and the 756 frames that waited 20–60 ms almost all fell into scans. The stalls follow the laptop's TCP window, which grows when frames arrive in order:

  | Upload at 800 Mbit/s on A, 6 runs each | Window, 8 streams | Stalls of 80 ms or more | TCP retransmissions per run |
  |---|---|---|---|
  | TCP, default | 8.7–12.0 MiB | 35 | 0–1 |
  | TCP, `iperf3 -w 512K` | 6.0–6.1 MiB | 21 | 12–92 |
  | TCP, `iperf3 -w 256K` | 3.1–3.5 MiB | 1 | 252–467 |
  | UDP | — | 2 | (0.03 % lost) |

* **A common tail of 10–60 ms** is on every image and comes from the same scans: 9–18 % of the pings under a capped upload, an idle p99 of ~40 ms. Idle stalls of ~110 ms at the 15th second of each minute came from a desktop service querying Bluetooth, which shares the laptop's radio.
* **Without WED** (`wed_enable=N`, OpenWrt's default, the same reorder code) the stalls look the same. Their rate varied 3× between boots with WED on (26, 9 and 27 per minute in three series, 9 and 5 with WED off), and the high series were also those with the higher full-speed upload, so whether WED changes the rate is not decided.
* **Rare events:** freezes of 216–297 ms of a single TID while the other kept passing (8 in 24 runs, cause unknown); one stall of 1.36 s on A, whose run lost 5 pings and had 6,110 retransmissions; one of 301 ms on C, which has no reorder buffer on the router.

**Decision:** keep `0345`. With it the throughput is the same, uploads have no false retransmissions, and the replay check of `3115dbc` works: it needs frames in order. The cost: while a heavy uploader scans in the background, its own traffic stalls for ~100 ms more often, about every 2–3 s at 800 Mbit/s against every ~11 s on C, practically never at 400 Mbit/s. The router does not hold these frames. OpenWrt without WED behaves the same.

**SCS on the 2.4 GHz radio** (channel 1, 10 clients, weakest at −61 dBm), measured on the new firmware by switching `/sys/kernel/debug/ieee80211/wl0/mt76/scs` at runtime, 2 minutes each, interleaved:

| | SCS off (old behaviour) | SCS on |
|---|---|---|
| Packet detection threshold (OFDM / CCK) | −98 / −110 dBm, fixed | mostly −74 / −78 dBm, back to the default for a moment every ~30 s |
| False CCA (CCK, per interval) | 1000–1700 | 130–490 |
| Channel busy (survey) | 27.1 % / 34.8 % | 14.8 % / 14.5 % |
| Receive time | 44.4 % / 43.3 % | 19.0 % / 19.1 % |
| Transmit time | 2.5 % / 3.1 % | 2.6 % / 2.6 % |
| Ping loss, sum over the 10 clients | 6 % / 13 % | 3 % / 0 % |

The radio no longer counts the noise of the busy 2.4 GHz band as a busy channel, so it waits less before sending. The threshold never goes above the weakest connected client (and −72 dBm); a far device that is not connected yet is only heard while the threshold is back at its default. If such a device has trouble joining the 2.4 GHz network, `echo 0 > /sys/kernel/debug/ieee80211/wl0/mt76/scs` restores the old behaviour until the next reboot.

**Not taken:**
* The whole mt76 HEAD: it needs mac80211 7.2 APIs (`ieee80211_txq_aql_pending()`, link-ID template getters) that OpenWrt main only builds on kernel 6.18.
* From mt76 master up to `41d5d1dd` (2026-11-20): `7474835` (skip `MT_TXD5_TX_STATUS_HOST` for group frames) was reported for MT7663e and cannot be confirmed for the closed MT7622 firmware from the code; `3c17c4d` (RX PN of CCMP-256 and GCMP keys) needs the `sta_key_conf` rework `62694ed0b76f`; `0241c2bd` (remove a replayed station before the add) interacts with OpenWrt 25.12's `0067` wcid check and was deferred with other non-critical commits (`8db5c6ac`, `0b28b7ac`, `55a65064`, `786d7663`, `eab677ba`, `41d5d1dd`, `b1d591bb`, `b2f1c7af`).
* Power save: the MT7915 power-save buffering (`9a46d8d21d`, `9e613fb007`) would affect only host-path frames to dozing 5 GHz clients, as WAN traffic goes through WED past the driver. Fixes of mt76's host power-save handling (e.g. `cf8a369f`, `247c4d98`, `f8b59ca3`) change nothing here: mt76 sets `AP_LINK_PS`, and mt7915 and mt7615 leave client power save to the firmware and never set `MT_WCID_FLAG_CHECK_PS`, so that path never runs (checked 2026-11-15).
* mac80211 fixes from Linux 6.18.56–58 (e.g. extension frame validation, oversized fragments, PS teardown) arrive with the next mac80211 update of 25.12, which came every 2–3 months so far.

### More fixes on the same driver version (2026-12-25)

The driver stays at `39c960c3`: OpenWrt main's version expects a newer mac80211 and carries no patches of 25.12. 62 fixes that came later were taken instead (`0347`–`0421`), each with its author and subject; the ones that needed a change for `39c960c3` say so in brackets. What they cover:

* **A client that goes away while its counters are read** (`961baad476`), reads past the end of a buffer (`7311c39c7b`, `b53738b096`, `d37a2f86bd`), a TX-free event that ends early and would leave frames and queues behind (`0794d9b926`).
* **The start:** the first answer of the MT7622 firmware was lost (`1cc7a2b9ed`), the tables of the firmware files are checked (`b9fa007dd8`), a command that only reads is sent again when the firmware does not answer, one that writes is not. Neither radio may show `Message … timeout` or `Retry message` in `dmesg` after a start.
* **Channels and radar:** the radar detector works again after a scan on a radar channel (`250ccdafa7`; mt7915 scans in software, and `350-mac80211-allow-scanning-while-on-radar-channel.patch` allows that), the firmware learns a changed channel width (`82502ca396`; without it the downlink can stall after a move away from a radar), the clients' queues go on after a scan (`edd95e01df`). `mt7915_regd_notifier()` also switches the background chain off when a country has no radar rules, which includes every start.
* **Rates and power:** the power limits of VHT MCS 10 and 11 (`dd1c45da`), LDPC and beamforming fields, 64-bit frame counters, the signal of chains 3 and 4 at 160 MHz, which the chip does not measure (`1066c52deb`).

**Left out:** other chips (mt7921, mt7925, mt7996, mt76x02, USB, SDIO), Wi-Fi 7, off-channel and channel context paths that neither driver uses, runtime power management, and fixes whose helpers do not exist in `39c960c3`. Fixes for a sleeping client's frames in the host (`cad67c92c6`, `a74407a4f5`, `6d94608145`, `e15ccd3b65`, `7dd7277422`, `2638f1b988`) cannot run here, for the reason given above under *Power save*.

**On the router (2026-12-26), R18 against R19.** Same laptop (Intel Wi-Fi 6, 2×2, 160 MHz; the 5 GHz signal was about -46 to -49 dBm) and scripts: 5 GHz download 64.3 to 67.1 → 62.7 to 67.7 MB/s; on `ping-ams1.online.net:5201` 5 GHz upload 248 to 257 → 146 to 340 Mbit/s (median 256 → 266; eight R19 runs against three R18 runs) with retransmits median 1772 → 1504, and on `ping.online.net:5206` five R19 runs 141 to 248 Mbit/s (median 176) with retransmits median 1306, without an R18 value; 2.4 GHz download 7.0 to 10.3 → 6.7 to 11.2 MB/s and upload 13.1 to 43.4 → 47.3 to 50.2 Mbit/s; ping under load 3.8 to 3.9 → 3.8 to 4.4 ms (5 GHz) and 22.6 to 23.2 → 22.4 to 23.0 ms (2.4 GHz). The 2.4 GHz spreads are as large as the differences, so these runs do not show an improvement there. Group frames (2400 sent in 125 s): 2258 → 2045 in the first run, then 2157 to 2190 in three more; seconds without any 2 → 3 to 5. One upload run failed with "server busy" and was repeated. `MCU trouble` stayed 0 and no new kernel warning appeared (`dmesg` 384 lines before and after the L1 trigger). Method: the same speed, ping and upload scripts as R18; R18 measured 01:34 to 01:43 EET, R19 03:09 to 05:12 EET.

## 11. Wi-Fi ↔ LAN throughput and bridger

**Setup:** the laptop (Intel Wi-Fi 6, 2×2, HE160 on channel 100) about 1 m from the router at −45 dBm, link rate 1815–2268 Mbit/s to the laptop and 2402 Mbit/s from it. Two wired iperf3 servers, a PC on `lan1` and a mini-server on `lan2`, both at once with 4 streams each for 20 s (the first 2 s left out), so that no single gigabit port caps the sum; wired ↔ wired gives 931–941 Mbit/s. Router CPU per core from `/proc/stat`, the transmit/receive airtime of the station from `/sys/kernel/debug/ieee80211/wl1/netdev:wl1-ap0/stations/<mac>/airtime`. The `performance` governor was set for the comparisons, the configurations were switched at runtime and run interleaved.

**Before:** LAN → Wi-Fi reached ~1.2 Gbit/s with CPU1 at 94–99 % (~30 % softirq) and CPU0 at ~40 %. Packet steering pins the Ethernet NAPI threads to CPU0 and steers the `eth0` RPS to CPU1, where the bridge and the mac80211 transmit path run next to the `mt76-tx` worker and the TX completion NAPI of the 5 GHz radio, which are also pinned to CPU1. Wi-Fi → LAN reached 1.5–1.8 Gbit/s at ~80 % CPU, both cores loaded. One wired source alone gives at most ~940 Mbit/s, so earlier single-source tests could not show this limit.

**Packet steering modes**, without bridger (Mbit/s, two runs of 2 and 3 rounds):

| | mode 1 (default) | mode 2 (RPS to both CPUs) | mode 0 (no pinning, no RPS) |
|---|---|---|---|
| LAN → Wi-Fi | 1193–1298 | 1287–1335 | 1323–1337 |
| Wi-Fi → LAN | 1574–1804 | 1531–1774 | 1602–1754 |

Modes 2 and 0 give LAN → Wi-Fi 6–11 % more, Wi-Fi → LAN does not change. Mode 1 stayed at first, as bridger takes the LAN → Wi-Fi direction off the CPU entirely; after bridger went off by default and a check with several clients, mode 2 became the default ([section 13](#13-packet-steering-mode-2-and-the-operating-modes)).

**bridger** (OpenWrt's bridge accelerator by Felix Fietkau) attaches a BPF program to the bridge ports, learns which pairs of hosts exchange traffic and installs a `tc flower` rule per MAC pair that the `mtk_eth` driver turns into a PPE L2 flow; towards the MT7915E the PPE hands the packets to WED, past the CPU. The version in OpenWrt 25.12 (2025-10-23) offloaded nothing here:
* on a bridge without VLAN filtering the kernel still keeps the default VLAN 1 entry of every port, and the forwarding check looked up VLAN 0 in that table, so no flow was ever created (a temporary `echo 0 > /sys/class/net/br-lan/bridge/default_pvid` worked around it; fixed upstream in `de7e00a`, 2026-03);
* the switch port (`lan1`) refuses the `skip_sw` rule with `EOPNOTSUPP`, but the error callback returned `NL_SKIP` for errors without an extended ACK message, so the refusal looked like a success and the conduit `eth0`, where the PPE takes the very same rule, was never tried (fixed upstream in `7a0d64f` and `2a2d126`, 2026-09). A manual `tc filter add dev eth0 ingress … flower skip_sw indev lan1 … action mirred egress redirect dev wl1-ap0` was offloaded at once: 929 Mbit/s at 6 / 18 % CPU.

The build therefore updates bridger to Git HEAD 2026-09-17. Then a kernel bug showed up: OpenWrt's pending `736-03` clears the parent L2 flow in `mtk_flow_entry_update_l2()` when one of its subflows is no longer bound, instead of that subflow. Test: a long 50 Mbit/s TCP stream between the PC and the laptop, a full-speed transfer between the same hosts, then two more 20 s apart:

| | first transfer | second | third |
|---|---|---|---|
| without the fix | 5 / 17 % CPU, in the PPE | 25 / 69 %, on the CPU | 24 / 71 %, on the CPU |
| with `976` | 4 / 16 % | 6 / 17 % | 6 / 16 % |

Without the fix the hardware byte counter of the rule stopped as well: even the long stream had left the PPE.

**Result** on the test firmware (bridger 2026-09-17 + `976`), 3 interleaved rounds; the UDP row is one 500 Mbit/s stream from the PC to the laptop with 100 pings/s from the laptop to the mini-server meanwhile (Wi-Fi power save of the laptop on):

| | mode 1 | mode 2 | bridger + mode 1 | bridger + mode 2 |
|---|---|---|---|---|
| LAN → Wi-Fi TCP, Mbit/s | 1193–1298 | 1287–1331 | 1174–1323 | 1143–1344 |
| router CPU (both cores) | 67–76 % | 77–79 % | **8–9 %** | **7–8 %** |
| Wi-Fi → LAN TCP, Mbit/s | 1574–1804 | 1531–1709 | 1539–1760 | 1502–1782 |
| router CPU | 78–86 % | 80–83 % | 65–75 % | 68–72 % |
| UDP 500 Mbit/s LAN → Wi-Fi: CPU | 32–33 % | 33–38 % | **10–11 %** | 11–12 % |
| ping meanwhile, median / p99 | 3.3–3.5 / 17–26 ms | 3.1–3.2 / 16–28 ms | 3.5–3.7 / 18–21 ms | 3.7–3.9 / 23–52 ms |

With bridger the LAN → Wi-Fi throughput stays the same: the station's transmit airtime is ~85 %, so the radio link is the limit, not the CPU. Wi-Fi → LAN is unchanged, as expected without WED RX. Latency with a saturating download (one wired PC → laptop, 4 TCP streams, ~937 Mbit/s, 100 pings/s to the mini-server): median / p99 5.6–6.3 / 24–36 ms without bridger, 4.8–5.6 / 22–31 ms with it, so with one client the bypassed mac80211 queues cost nothing in this test. These single-client latency runs had the laptop's Wi-Fi power save on, which adds its own delay; with it off and with several clients the hardware path does cost latency and fairness, see [section 12](#12-several-wi-fi-clients-latency-and-wed). **Decision:** bridger is in the image but off by default.

**Functional checks with bridger** (a UDP stream from the PC to the laptop, the event in the middle):
* client reconnect (hostapd deauthenticates the laptop during a 20 Mbit/s stream): data flows again 1–2 s later, in a new hardware rule; 4 s without bridger. Disconnecting and reconnecting on the laptop (`nmcli device disconnect/connect`): back 5 s later;
* band change of the client (5 → 2.4 → 5 GHz): the rule goes away as the client leaves 5 GHz, the stream continues over the CPU on 2.4 GHz 5 s after the switch (the time to reassociate), and gets a new hardware rule 2 s after the return to 5 GHz;
* `wifi` restart during a transfer: back after ~15 s, again in hardware;
* `/etc/init.d/firewall reload` during a 200 Mbit/s stream: one second at 176 Mbit/s, 0.5 % loss; `/etc/init.d/network reload`: no effect;
* `kill -9` of bridger: procd restarts it after ~5 s, the stream keeps flowing. This showed a bridger bug: the rule of the killed instance stayed on `eth0`, and the new instance did not know it. When the client then moved to 2.4 GHz, the PPE kept sending its stream to `wl1-ap0`: 44 s without traffic until the client came back to 5 GHz. At startup bridger removes the rules an earlier instance left behind, but it attaches a bridge port before it looks up the port's offload device, so `eth0` was never cleaned. `package/network/services/bridger/patches/100-…` looks the offload device up first; with it the new instance replaces the rule within 2 s and the band change works;
* 128 parallel UDP streams from the PC to the laptop (the laptop's iperf3 3.16 crashed with more): ~900 Mbit/s, the port limit, 208 bound PPE entries, CPU 6 / 56 %, so part of the traffic stays on the CPU with that many flows; a WAN download to the laptop meanwhile was counted by nlbwmon at 105 % (headers), as without bridger;
* traffic from the router itself to the laptop (iperf3 server on the router): 855–880 Mbit/s with and without bridger;
* clients on 2.4 GHz (the MT7622 WMAC has no WED) get no hardware rule, their traffic stays on the CPU path; all 10 clients of the 2.4 GHz radio stayed connected and active;
* WAN downloads are not affected (~500 Mbit/s, the ISP limit, at 11 % CPU, PPE entries from the flowtable as before);
* 5 minutes of alternating full-speed LAN ↔ Wi-Fi transfers: no kernel warnings, bridger keeps running.

**bridger `4b63ed4` (2026-10-29).** Git HEAD 2026-10-27 adds `76dbaa8`: when a client's FDB entry goes away or moves to another port, bridger removes the client's BPF redirects and hardware rules at once. Before, they stayed in place until the entry's flows expired. The checks above, repeated with `4b63ed4` + `patches/100-…`:
* client reconnect (hostapd) during a 2-stream TCP transfer to the laptop: the transfer dips only while the client reassociates and continues in a new hardware rule;
* `wifi` restart: back after ~10 s, in hardware;
* `kill -9` of bridger during a 200 Mbit/s UDP stream: no loss beyond normal (0.08 %), the new instance replaces the rule.
* band change of the client (5 → 2.4 → 5 GHz) during a 30 Mbit/s UDP stream: the rule goes away as soon as the client leaves 5 GHz, and the return gets a new hardware rule in the second the client associates, against ~2 s with `2a2d126`. The stream stops only while the laptop is associated with neither radio (~10 s and ~5 s here).

Router CPU per core during a 2-stream TCP transfer from the PC to the laptop (~910–940 Mbit/s), with the governor of the *Maximum throughput* mode (`performance`), 3 interleaved rounds:

| | `4b63ed4` | `2a2d126` | no bridger |
|---|---|---|---|
| CPU0 / CPU1 | 2–3 % / 10–14 % | 3–4 % / 11–14 % | 32–52 % / 53–69 % |

With `schedutil` (the *Balanced* mode, which does not turn bridger on) one core was 44–53 % busy with either version. The network work itself was ~10 % (`napi/phy1`, `mt76-tx`). Most of the rest was the governor's own thread `sugov:0`, ~22 % of a core, see [section 5](#5-cpu-frequency-governor).

**Pitfalls:**
* `iw dev wl1-ap0 station del <mac>` removes the station behind hostapd's back: the client reassociates within 2 s but passes no traffic for about a minute, with or without bridger. Use `ubus call hostapd.wl1-ap0 del_client '{"addr":"<mac>","reason":3,"deauth":true,"ban_time":0}'`.
* sysupgrade keeps services that were disabled before the upgrade disabled (`/etc/uci-defaults/10_disable_services`), so a router that had `bridger` disabled during tests comes up without it: `/etc/init.d/bridger enable; /etc/init.d/bridger start`.
* The fixed-rate UDP test keeps the airtime at ~85 % even at 500 Mbit/s: paced packets leave in short A-MPDUs. Airtime is only a capacity measure when the link is saturated.

## 12. Several Wi-Fi clients, latency and WED

**Setup:** three 5 GHz clients: the laptop as a VR headset (2×2 HE160, ~1 m, Wi-Fi power save off), an Android TV box (Ugoos AM8, Android 14, 2×2 HE80, −48 dBm, link rate 865–907 Mbit/s) and a phone (2×2 HE160). Sources: the mini-server sends to the laptop, a PC to the TV box and the phone. "VR" is a 200 Mbit/s UDP stream to the laptop plus 100 pings/s from the laptop to the mini-server. 3 interleaved rounds per configuration, `schedutil` governor; airtime per station from mac80211's debugfs.

**Bulk TCP to several clients** (the phone's iperf3 app takes one stream, the others four):

| | bridger on | bridger off |
|---|---|---|
| laptop + TV box | 892–930 Mbit/s, CPU 23–25 % | 910–965 Mbit/s, CPU 55–59 % |
| laptop + TV box + phone | 580–630 Mbit/s; phone 61–129; laptop 36–48 % of the airtime | 790–810 Mbit/s; phone 228–270; 24–36 % of the airtime each |

Without bridger mac80211's airtime scheduler shares the air evenly and every client sends large aggregates. On the hardware path the laptop took up to half of the airtime for less throughput, and the single-stream phone was nearly starved.

**VR stream with background traffic** (loss / ping median / p99 / max):

| Background | bridger on | bridger off |
|---|---|---|
| none | 0.02–0.75 % / 3.0–3.7 / 18–33 / 40–74 ms | 0.06–0.15 % / 1.7 / 7–10 / 16–35 ms |
| TV box 40 Mbit/s from the LAN | 0.08–0.27 % / 3.0–3.4 / 25–47 / 69–112 ms | 0.01–0.49 % / 2.1–2.2 / 13–16 / 27–38 ms |
| TV box 48 Mbit/s from the internet (WED) | 0.16–0.35 % / 3.6–3.9 / 33–39 / 59–91 ms | 0.25–0.94 % / 2.0–2.2 / 20–68 / 39–140 ms |
| TV box 200 Mbit/s + phone 30 Mbit/s from the LAN | 0.9–3.8 % / 4.6–5.6 / 22–160 / 38–385 ms | 0.8–2.2 % / 3.5–3.8 / 16–19 / 28–31 ms |
| TV box at full speed from the internet (~300 Mbit/s) | 0.8–4.6 % / 5.5–6.4 / 62–75 / 129–170 ms | 0.8–1.6 % / 5.2–7.8 / 52–102 / 89–385 ms |
| TV box at full speed from the LAN (~600 Mbit/s) | 2.0–3.2 % / 9.0–10.6 / 61–114 / 125–205 ms | 2.2–15 % / 9.0–10.9 / 44–98 / 97–253 ms |

Even alone, the stream on the hardware path had twice the median latency and used 84–85 % of the airtime instead of 69–70 % for the same 200 Mbit/s: frames go to the firmware as they come instead of being aggregated in mac80211's queues. A client downloading at full speed next to the VR stream hurts in every configuration.

**DSCP EF** on the VR stream and the pings (WMM voice), the TV box at full speed from the LAN: the ping p99 fell to 11–16 ms in both modes. Only without bridger did the stream itself get priority: its share of the airtime rose from 17 % to 31–45 % and the TV box yielded. With bridger its share stayed at 20 %, so the hardware path ignores WMM priority, and only the pings, which stay on the CPU path, benefited.

**WED off** (`wed_enable=N`, bridger off), same tests:

| | WED on | WED off |
|---|---|---|
| WAN → laptop, 4 downloads | 571–583 Mbit/s, CPU 17 / 55 % | 578–602 Mbit/s, CPU 24–27 / 70 % |
| VR alone | 0.06–0.15 % / 1.7 / 7–10 / 16–35 ms | 0.01–0.04 % / 1.6–1.7 / 6–7 / 12–20 ms |
| VR + TV box 48 Mbit/s from the internet | 0.25–0.94 % / 2.0–2.2 / 20–68 / 39–140 ms | 0.02–0.13 % / 2.1–2.2 / 21–27 / 36–123 ms |
| VR + TV box at full speed from the internet | 0.8–1.6 % / 5.2–7.8 / 52–102 / 89–385 ms | 0.3–2.4 % / 4.2–4.5 / 32–44 / 55–84 ms |

This comparison was not equal: the WED-on runs were made ~3.5 h after a boot, the WED-off runs right after one. The household runs below alternate WED on → off → on with a reboot before each block, and they show a much smaller difference. The CPU handles the ISP's 600 Mbit/s without WED with headroom; on a gigabit plan it would likely limit the WAN → Wi-Fi speed.

**A household evening:** the laptop as a gamer on Wi-Fi pings 1.1.1.1 at 50/s for 60 s, and the wired PC pings it too. The TV box plays "4K" the way streaming apps do: 10 MB at full speed from the internet every 4 s, ~16 Mbit/s on average. The phone lies asleep. "VR" adds the 200 Mbit/s stream, with the laptop pinging the mini-server. Blocks WED on → off → on, 2 rounds each; gamer p99 / max:

| | WED on | WED off | WED on again |
|---|---|---|---|
| quiet | 12.4–13.4 / 15 ms | 11.4–13.0 / 15 ms | 11.2–12.7 / 15 ms |
| evening (TV box 4K) | 13.9–14.0 / 22–25 ms | 12.9–13.2 / 15–19 ms | 13.6–13.7 / 21 ms |
| TV box downloading at full speed from the internet | 30–42 / 62–88 ms | 26.5–26.9 / 45–46 ms | 30 / 58–59 ms |
| VR evening (headset ping, stream loss) | 7.8–10.6 / 18–42 ms, 0.04 % | 8.4–8.7 / 20–50 ms, 0.04–0.11 % | 6.2–6.9 / 24–26 ms, 0.01–0.11 % |
| CPU during the full-speed download | 31–32 % | 37–40 % | 30–33 % |

An ordinary evening leaves no trace with either setting. WED off only helps while another Wi-Fi client downloads at full speed, and only a little. The wired gamer was unaffected in all runs (p99 10–14 ms). An earlier series of the same test was spoiled by a real phone in use next to it: short videos loading in full-speed bursts raised the gamer's p99 to 45–121 ms in one block.

**Side findings:**
* With `schedutil`, the `sugov:0` thread (frequency changes) takes ~20 % of a core under a steady 200 Mbit/s stream, so light loads show more CPU than with `performance`. In §11, `performance` was set; in this section, `schedutil`.
* TCP to the TV box costs ~46 % of one core even when the data goes through the hardware path. The box's ACKs (Wi-Fi → LAN) take the CPU path, and it acknowledges more often than the Linux laptop.
* The TV box drops off the Wi-Fi for a second now and then by itself (also on the stock firmware); it did not happen during these runs.

**Decision:** bridger is installed but off by default (`99-custom-settings`, once per configuration). It pays off only for bulk transfers to a single busy client (e.g. from a NAS) and costs latency and fairness otherwise. WED stays on: in a household it makes no noticeable difference, and gigabit plans need it. WED off is for those who want the last few milliseconds next to big downloads. These choices became the operating modes of [section 13](#13-packet-steering-mode-2-and-the-operating-modes).

## 13. Packet steering mode 2 and the operating modes

**Setup:** mode 2 gave more LAN → Wi-Fi throughput in §11, but its latency had been measured with one client only and with the laptop's power save on. So it was checked again with the household tests of §12 and two busy clients: the laptop 4–5 m from the router (line of sight, −52 dBm, HE-MCS 10/11, power save off), the TV box, the phone off the Wi-Fi; bridger off, WED on, `schedutil`. The modes were switched at runtime, one round each.

| | mode 1 | mode 2 |
|---|---|---|
| quiet: Wi-Fi gamer p99 / max | 12.8 / 17 ms | 11.9 / 14 ms |
| evening (TV box 4K) | 13.7 / 21 ms | 13.6 / 22 ms |
| TV box downloading at full speed from the internet | 33 / 70 ms | 32 / 85 ms |
| VR evening: headset ping p99 / max, stream loss | 12.5 / 77 ms, 0.15 % | 9.7 / 34 ms, 0.03 % |
| VR alone: stream loss, ping median / p99 | 0.37 %, 1.5 / 6.8 ms | 0.07 %, 1.6 / 9.4 ms |
| bulk TCP to the laptop and the TV box, per-core CPU | 1013 Mbit/s, 36 / 85 % | 979 Mbit/s, 51 / 72 % |
| VR next to the TV box at full speed from the LAN: stream loss, ping p99 | 3.3 %, 156 ms | 4.9 %, 58 ms |

Mode 2 is no worse: the differences are within the spread of single runs, and the load is shared more evenly between the cores. With SQM mode 1 is the best of the three (§9).

**Decision:** packet steering mode 2 is the default except with SQM. The settings that depend on how the router is used are combined into operating modes: LuCI → *AX3200 / Redmi AX6S → Operating mode* (`luci-app-tuning`) or the `tuning` command.

| Mode | Flow offloading | WED | bridger | Packet steering | Governor | SQM | Based on |
|---|---|---|---|---|---|---|---|
| Balanced (default) | hardware | on | off | 2 | `schedutil` | off | §12: a household evening looks the same with every setting; §5: `schedutil` saves energy |
| Maximum throughput | hardware | on | on | 2 | `performance` | off | §11: wired → 5 GHz at ~8 % CPU instead of ~70 % |
| Low latency | hardware | off | off | 2 | `performance` | off | §12: lower p99 next to full-speed downloads; §5: lower idle latency |
| SQM | software | off | off | 1 | `performance` | on | §9: software offloading and mode 1 are the best SQM setup; WED is unused without hardware offloading, and bridger needs WED |

The page applies a mode with a reboot: WED is a module parameter anyway, and one rule is simpler than settings that apply at different times. The `tuning` command applies everything but WED at once and reports when a reboot is needed.

## 14. zapret and flow offloading

**Setup:** users of the build run [zapret](https://github.com/bol-van/zapret) to get around DPI blocking, mostly through Zapret Manager, which installs the packages of [remittor/zapret-openwrt](https://github.com/remittor/zapret-openwrt). Tested on R13 (25.12.6, Linux 6.12.112) with zapret v72.20260307 and its default settings: nftables, hostlist mode, `FLOWOFFLOAD=none`; the first 9 packets of each TCP connection to port 443 go to `nfqws` through a queue in the postrouting hook (`ct original packets 1-9`); for `discord.com` the strategy sends a fake ClientHello for `rzd.ru` (`hostfakesplit`) before the split real one.

**Method:** the provider of the test setup blocks nothing, so the question was whether `nfqws` gets to modify the ClientHello, not whether a site opens. One HTTPS request to `discord.com` (pinned to 162.159.137.232) per run; `tcpdump` on `wan`, filtered to that address, counts the fakes with `rzd.ru` (two per processed connection). Clients: the laptop on 5 GHz Wi-Fi and a PC on `lan1`. Three runs per cell; the firewall was reloaded after each change.

| Flow offloading | fw4 offload rule | Wi-Fi client | Wired client |
|---|---|---|---|
| hardware (*Balanced*, *Maximum throughput*, *Low latency*) | as shipped | 3/3 | **0/3** |
| software (*SQM*) | as shipped | **0/3** | — |
| none | — | 3/3 | 3/3 |
| software | `ct original packets ge 30 flow offload @ft` | 3/3 | 3/3 |
| hardware | `ct original packets ge 30 flow offload @ft` | 3/3 | 3/3 |

* With flow offloading, fw4 adds a connection to the flowtable once its handshake is done, and the packets of a connection in the flowtable no longer pass the postrouting hook where zapret queues them. The ClientHello of a Wi-Fi client still got through with hardware offloading (its fast path starts later; not investigated further), that of a wired client did not.
* With the rule changed to offload a connection only after its first 30 packets (the change Zapret Manager makes by itself), zapret processed every connection, and bulk traffic stayed in the hardware: a wired 1 GiB download ran at ~450 Mbit/s with the CPU 90 % idle and bound PPE entries.
* Switching the operating modes with `tuning set` (throughput, sqm, lowlatency, balanced) kept zapret running: its rules are in their own table `inet zapret`, which the firewall reload does not touch; only the software offloading of the *SQM* mode stopped the ClientHello from reaching `nfqws`.
* Zapret Manager 5.004 (installer `ZapretManager_LuCI.sh`, zapret installed with its panel action) installed `unzip` from the repository and zapret with its dependencies, and changed the fw4 rule to the 30-packet form by itself. With its strategy v7 (fakes carrying `stun.bin` for every HTTPS host not excluded) zapret processed the ClientHello for wired and Wi-Fi clients in all four modes, 2/2 each; only the first connection within a second of switching to *Maximum throughput* (bridger starting) went unprocessed, the following ones were processed.
* A real update with *Keep my packages* (`fwupdate-packages request` and `sysupgrade` of the R13 release, as the update button does) kept `/etc/config/zapret`, the zapret lists under `/opt/zapret`, the backups of Zapret Manager (its `/lib/upgrade/keep.d` entry) and its cron jobs, which then call a missing script until it is installed again. The restore installed `unzip` again and listed `zapret` and `luci-app-zapret` as packages to install by hand. Zapret Manager and zapret then installed again without problems, the fw4 rule was changed again, and zapret worked for both clients; Zapret Manager set its base strategy again.
* The kernel did not log the `pskb_expand_head()` warning of patch `978` during these tests.
* Steer of Zapret Manager (its own proxy engine) did not install: `steer-core` depends on `ip-full`, and the image had `ip-tiny` in its world (pulled in by `sqm-scripts` and `ddns-scripts`), so apk refused the swap. `apk add ip-full '!ip-tiny'` fixes it; with `ip-full` in the seed, `make defconfig` drops `ip-tiny` and keeps both dependants. The AmneziaWG module that Steer adds for WARP matches the kernel of the build (same `kernel=` dependency and vermagic).

**Decision:** hardware offloading stays the default. The README gets a section for zapret users with the 30-packet rule (Zapret Manager applies it itself), and the seed selects `ip-full` instead of `ip-tiny` (+77 KiB package). Changing the fw4 rule for everybody was not done: it would send the first 30 packets of every connection through the CPU on routers without zapret.

## 15. PPPoE through the router (lab)

**Setup:** the owner's WAN is DHCP, so PPPoE ran on a lab link: a PC as PPPoE server (rp-pppoe `pppoe-server -k`, Debian pppd 2.5.5) in a container whose only interface is a macvlan of its NIC, so the server address 10.99.0.1 exists only behind the session. On the router a temporary interface `ppptest` (proto pppoe on `br-lan`, its own masquerading zone, forwarding from `lan`); the PC's LAN side is the client, so every packet crosses the router's NAT and the PPPoE session. Image of 2026-11-21 (`pppoe/backports`: kernel `979`–`987`, ppp 2.5.5, `ppp6-up`, the netifd patches), *Balanced* mode, `schedutil`. The PPPoE frames go through the bridge to `lan1`, not through the `wan` port, so the PPE path is close to, not the same as, a PPPoE WAN.

**Results:**

| Test | Result |
|---|---|
| Login with PAP, CHAP, MS-CHAP, MS-CHAPv2 (pppd 2.5.5 on both sides) | all four up |
| iperf3 download / upload, hardware offloading | 891 / 929 Mbit/s, router CPU 5–10 %, the flow `[HW_OFFLOAD]` |
| iperf3 download / upload, software offloading | 880 / 752 Mbit/s, CPU about 50 % |
| iperf3 download / upload, no offloading | 767 / 883 Mbit/s, CPU 45–75 % |
| 8 parallel HTTP clients for 180 s (1 MiB per connection) with the server ending the session with PADT every 15 s | 15,859 connections (88/s, ~740 Mbit/s); the ~75 failures fell into the 10 reconnects; a ping from the router every second missed one second per reconnect and nothing else; no kernel message |
| Server link down for 12 s | "No response to 5 echo-requests" after 5 s (default keepalive `5 1`), new session as soon as the link was back |
| sysupgrade with the session up, R15's netifd | no Terminate-Request, no PADT: the router fell silent |
| sysupgrade with the session up, with the netifd patches | Terminate-Request 4 s after the start, Term-Ack, PADT |
| Path MTU and MSS through the session (`mtu_fix` on the zone) | 1492-byte packets with DF pass, 1493 get "Frag needed (mtu 1492)" from the router; the server sees MSS 1452 in both SYNs |
| `ipv6 auto`, then `ipv6 auto` plus an own dhcpv6 interface on `@ppptest` | `ppptest_6` added; with the own interface `ppp6-up` logs "not adding ppptest_6" and one odhcp6c runs on the link. While the `ppptest_6` of the first run was still up, adding the own interface looped ("ubus error: Invalid argument") for about a second, until the session reconnected |
| SQM (CAKE, 100/100 Mbit/s) on `pppoe-ppptest`, software and no offloading | both directions shaped to 96 Mbit/s in both modes, the download through `ifb4pppoe-ppptest`, although the connection was `[OFFLOAD]` |

The SQM result did not carry over to a PPPoE WAN: the flowtable has `br-lan` and `wan` as devices, and here the PPPoE frames arrive through the bridge, where the fast path did not take the download, while on a PPPoE WAN they arrive on `wan` itself (see the bench below).

On the same image with the owner's DHCP WAN and hardware offloading, nothing else changed against R15: an official kmod (`kmod-dummy`) loads, a 100 MiB download through the PPE counts 104.99 MiB in nlbwmon on both (headers included), and PPE entries go away as before. Closed connections now stay `[OFFLOAD]` in conntrack for about 30 s and then CLOSE (10 s), where R15 put them in TIME_WAIT (120 s) at once: that is the CLOSING state of `986`.

**PPPoE WAN on the `wan` port (bench):**
- **Setup.** A PC sits in line between the ONT and the router:
  - the ISP's DHCP on a USB 3.0 NIC (ASIX AX88179) that carries the router's WAN MAC, and NAT;
  - accel-ppp (git `7054287`) in a container on its onboard NIC, cabled to the router's `wan`, with CHAP, an IPv4 pool, and IPv6 prefixes delegated from a ULA /40.
- **The router.** `wan` is PPPoE with `ipv6 auto` and `wan6` as dhcpv6 on the device `wan`, the layout of the 4PDA report of 2026-11-20. It runs the same image.
- **Clients.** A laptop on 5 GHz, with an iperf3 and an HTTP server behind the session at 10.99.0.1. The home network's own traffic went through the bench too.

| Test | Result |
|---|---|
| Operating modes, iperf3 download / upload for 12 s | *Balanced* 711 / 633 Mbit/s, *Throughput* 760 / 741, *Low latency* 802 / 857. The flows are `[HW_OFFLOAD]` and bound in the PPE. CPU idle during the download: 90 / 85 / 50 %; during the upload 21–30 % (it comes in over Wi-Fi). After the reboot that *Low latency* needs for WED, the session came back by itself |
| nlbwmon accounting: a 1 GiB HTTPS download from the internet through the PPE | 1,141,925,753 bytes counted (106 % of the payload, headers included), one bound PPE entry, CPU 85 % idle |
| *SQM* mode, CAKE 200/100 Mbit/s, SQM on `pppoe-wan` (before the fix) | download 763 Mbit/s: `ifb4pppoe-wan` saw 27 packets, because the fast path took the offloaded download at the netfilter ingress of `wan`, before `pppoe-wan`. Upload 85.5 Mbit/s |
| The same with SQM on `wan` (`network.wan.device`) | download 170 Mbit/s, upload 91.3, connections still `[OFFLOAD]`: tc ingress of `wan` runs before the flowtable hook. `luci-app-tuning` now does this |
| Path MTU | 1492-byte packets with DF pass; 1493 get "Frag needed (mtu 1492)" from the router |
| 10 reconnects (server PADT every 15 s) under 8 parallel HTTP clients | about 78,000 connections, 80 failed (one per client and reconnect). A probe every second failed for about 3 s per reconnect. A new address each time |
| 5 more reconnects, PPE checked every second | the 6 entries of the old address were gone 1 s after the session dropped; none was left after the new session came up |
| IP traffic dropped by the server for 3 and for 7 minutes, LCP still answered | pppd and `wan` stayed up, as in the 4PDA report. Ping and DNS came back within 4 s of the traffic, without restarting `wan`. During the 7 minutes https-dns-proxy exited 50 times with the c-ares error `c-ares needed more IO event handler`, and procd restarted it each time (`retry 0`). A cached name resolved for the first 4 minutes |
| `ipv6 auto`, `wan6` on `wan` | `wan_6` up, /56 delegated, the LAN got a /60 from it, the laptop got addresses and the route by RA. A client's IPv6 traffic through the session was not tested: the lab prefixes are ULA, and odhcpd then announces no default route |
| `wan6` moved to `@wan` | `ppp6-up` logs "interface wan6 runs DHCPv6 on this link, not adding wan_6"; one odhcp6c runs on `pppoe-wan`; no new ubus errors in 10 s; a new /56 is delegated |
| The server's link drops the session frames from the router (PPPoE ethertype) for 15 s, three times | "No response to 5 echo-requests" after 11–13 s: with adaptive echo pppd waits while frames still arrive from the server. The new session came up 4–5 s after the link was back, 21–22 s without internet in all. No PPE entry of the old address was left, no kernel message |
| The same for 70 s | The server dropped the stale session itself after 30 s. The router had its new session 1 s after the link was back (72 s without internet) |
| sysupgrade, server with `single-session=deny` that drops a silent session after 30 s (LCP echo 10 s x 3) | With the netifd patches: Terminate-Request and PADT 3.6–4.2 s after the start, no rejected login after the boot, WAN up after 59–68 s. R15 sent nothing, but the server had dropped the session before the router's first PADI, so the 30 s server hides the difference |
| The same, server drops a silent session after 150 s (LCP echo 30 s x 5) | **R15 → R15:** 46 logins rejected ("second session denied") over 153 s, WAN up after 215 s. **R15 → test image** (R15's netifd runs the sysupgrade): 38 over 127 s, 191 s. **Test image → R15 or test image:** Terminate-Request and PADT after about 4 s, no rejection, 60–68 s. This is the "PPPoE authentication error after updating" of R10 |
| IPv6 of a client (the laptop routed to the server's ULA by hand) | 658 Mbit/s up, 600 down, `[HW_OFFLOAD]`, bound IPv6 PPE entries |
| Internet through the router, to a speedtest server about 10 ms away (`speedtest-go` 1.7.10, 12–16 connections) | download from the laptop 509–588 Mbit/s, from the PC directly 566–586, from the router itself 546–585 (36–83 % idle): the tariff of about 600 at two servers. The upload figures of `speedtest-go` contradicted each other and are left out |
| Internet to a CDN 10 ms away, 8 and 1 TCP streams, PPPoE and DHCP WAN in the same hour | laptop 395–464 Mbit/s (PPPoE) and 394–477 (DHCP) with 8 streams, 188–281 with one; the PC directly 590 and 518. The router 64–100 % idle with all flows in the PPE |
| Where the TCP streams lose: netem on the server, counters on every hop | 1 stream 651 → 257 → 125 Mbit/s at 0, 10 and 40 ms, 8 streams 710 → 410 → 265. No drop on the PC, on the router's `wan`, `eth0` (ethtool), `softnet_stat` or the Wi-Fi qdisc. 0.6–1 % of the packets got lost between the router's `wan` and the laptop's Wi-Fi (4,451–5,379 per 12 s, as many as the server retransmitted), along with 92–111k `tx failed` of the 5 GHz station |

**zapret2 over the PPPoE WAN.** Zapret Manager 5.089 with `zapret2` 1.0.7 and its defaults:
- **The 30-packet rule** of section 14 is applied by Zapret Manager itself.
- **The defaults** are `MODE_FILTER=none` and `POSTNAT=1`, and they queue TCP 80, 443, 853, 1024–65535 and UDP 53, 80, 88, 443, 1024–65535.
- **Strategies on by default.** `games_tcp` and `games_udp` are among them. `games_udp` sends 10 fake STUN packets for each of the first packets of every UDP flow to almost any port above 1024.
- **Targets.** The bench server got an address outside zapret's `nozapret` set (RFC 1918 and link-local) for these tests.

| Test | Without zapret2 | With zapret2 |
|---|---|---|
| 8 HTTP clients, 1 MiB per connection, 120 s | 76 connections/s, router 60–78 % idle | 70/s, 20–52 % idle, `nfqws2` 0–5 %, no queue drop |
| iperf3, 3 runs back to back | 580–715 / 329–798 Mbit/s | 549–678 / 363–772 Mbit/s, flows `[HW_OFFLOAD]` |
| New UDP flows, 3 packets each, 200/s | 593 packets/s on `wan`, ping max 26 ms | 6,484 packets/s (x10.9), ping max 103 ms |
| The same, 500/s | 1,472 packets/s, 65–69 % idle, ping max 28 ms | 16,107 packets/s, 13–60 % idle, `nfqws2` 20–35 %, ping max 113 ms |
| The same, 1,000/s | 2,942 packets/s, conntrack full (32,768) | 25,662 packets/s, `nfqws2` 43–48 % (one core) and 56 MB, 1,343 packets waiting in its queue, conntrack full |

Bulk traffic does not suffer. Many new UDP flows, as with torrents, multiply the packets on the WAN and add latency.

**Decision:** the PPPoE backports and the SQM fix go into the next release.
- The sysupgrade fix belongs in netifd, not in stage2: procd stops every service, netifd included, before stage2 runs.
- On this bench the router passes the tariff over PPPoE, the same as over DHCP. What limits single TCP streams over 10 ms and more is a loss of 0.6–1 % on the 5 GHz link.
- Still to test: a real ISP.

## 16. Automatic channel selection, on-demand L2TP, and update-check limits (from the A5 v4 build)

**Ported on 2026-11-22** from [openwrt-archer-a5v4-c50v4](https://github.com/Dreyk007/openwrt-archer-a5v4-c50v4/blob/a5v4-25.12/RESEARCH.md) (its sections 12, 17 and 19 hold the measurements on MT7628/MT7612E):
- **ACS:** mt76 `0329` (the survey of the operating channel restarts after a scan, so ACS compares all channels fairly), hostapd `471` (one log line per ACS run) and `472` (`acs_scan_duration`), the LuCI checkboxes of `0003`, the presets of `99-custom-settings` (`ax3200.defaults.acs`) and the 160 MHz rule of `hostapd.uc`.
- **On-demand L2TP:** `xl2tpd` does not start at boot (`0004`), and the `l2tp` modules load on demand.
- **Update check limits:** a wall-clock deadline for the download (840 s, before `fwupdate.uc` takes a download for stale at 900 s) and the failure message of `uclient-fetch` in the log.

**Checked on the router** (default country `PA`, fixed channels 1 `HT20` and 100 `HE160` before; an L2TP server and a test HTTP server on a PC):
- **Flash with kept settings:** the fixed channels stayed, the presets were added to both radios, `xl2tpd` did not run and no `l2tp` module was loaded.
- **ACS:**

  | Run | Chosen channel | Scan | AP down |
  |---|---|---|---|
  | 2.4 GHz `auto`, from channel 1, then again | 11, 11 | 2.7 s | 4.0 s, 3.6 s |
  | 5 GHz `auto` `HE80` (`PA`), from channel 100, then again | 52, 52 | 3.2 s | 4.8 s, 4.7 s |
  | 5 GHz `auto` `HE160` (`PA`), `acs_exclude_dfs` 1 or 0 | 100 | 3.2 s | 4.4 s |
  | 5 GHz `auto` `HE160`, `acs_exclude_dfs=1` (`DE`), or the old `wifi-scripts` (`US`) | none: `ACS: Failed to compute ideal channel` | — | — |
  | 5 GHz `auto` `HE160` (`US`), new `wifi-scripts` | 100, after a 63 s CAC | 3 s | 68 s |
  | 5 GHz `auto` `HE80` (`US`), new `wifi-scripts` | 149 (no DFS) | 2 s | 3 s |

  The log has one line per ACS run, e.g. `no noise floor in 25 of 25 surveys, assumed -95 dBm`, instead of a line per survey. The survey of the operating channel restarts after a scan (channel 1: 163 s active and 28 s busy before; channel 11: 1.9 s and 0.6 s after). The MT7915 reports no noise floor at all (`mt7915_phy_get_nf()` returns 0); the MT7622 WMAC reports it again 4 ms after a scan.
- **`min_tx_power=15`** removes only the 25 mW channels: under `PA` every 5 GHz channel allows 27 dBm; under `DE` 149–173 allow 13 dBm (SRD), the others 20–26 dBm.
- **160 MHz and DFS in `wireless-regdb` 2026.09.03:** counted for each of hostapd's three 160 MHz blocks (36–64, 100–128, 149–177) whether all eight channels are allowed at 160 MHz without NO-IR, and whether any needs DFS. Of 181 countries none has both a DFS-free and a DFS block; 4 have only DFS-free blocks (`GT`, `ID`, `PA`, `RU`), 164 only DFS blocks (`DE`, `US`, `UA`, `BY` and `KZ` among them), 13 none. Dropping `acs_exclude_dfs` at 160/320 MHz therefore loses no valid exclusion with `wireless-regdb`, and fixes `auto` + `HE160` in DFS countries (tested under `US`). Self-managed radios such as ath11k can have both kinds (US 149–177 is DFS-free at 160 MHz in the tested firmware), so the rule reads the radio's channel flags and mirrors hostapd's ACS instead of going by width alone. On 25.12 it needs `56d466a75d`, so that `setup_phy()` applies the configured country before the flags are read.
- **First boot:** `/etc/init.d/boot` runs `wifi config` before the Wi-Fi modules are loaded, so `/etc/config/wireless` is empty then. `77_wireless` creates the radios before `99-custom-settings` runs, and the presets are applied and marked only when a `wifi-device` exists.
- **On-demand L2TP:** `ifup` of an L2TP interface started `xl2tpd`, loaded `l2tp_core`, `l2tp_netlink` and `l2tp_ppp`, and the tunnel passed pings; `ifdown` ended it.
- **Update check:** a check and a 404 against the test server behaved as expected. Against a server that sent 64 bytes every 20 s, with the deadline lowered to 90 s, the download ended at 90 s with the error `stalled`, and a second `download` call returned `busy`. `uclient-fetch` exits 0 on `SIGTERM`, so `fwupdate` checks its own timeout marker before the exit code.

**Decision:** keep all three. Open in `uclient-fetch`: no option to refuse `https` → `http` redirects, and the exit code 0 on `SIGTERM` (worked around in `fwupdate`).

## 17. watchcat: restart `wan` instead of a reboot

**The package default** (watchcat 1-r25, `/rom/etc/config/watchcat`): `ping_reboot` with `pinghosts '8.8.8.8'` and `period '6h'`, so the router reboots after six hours without a reply from one host.

**Why change it:**
- In a report on R14 a PPPoE session stayed up without IP traffic for up to 56 minutes, until the user restarted `wan`. On the bench of [section 15](#15-pppoe-through-the-router-lab) the router recovered by itself once the traffic came back, but a real ISP may not resume it.
- One host is fragile. When an ISP or a route drops `8.8.8.8` for six hours, the router reboots although the internet works. `watchcat.sh` counts a check as passed when any of its hosts answers.
- A reboot does not end an outage at the ISP.

**Setup** (2026-11-27, the router on R16 with a DHCP WAN): the functions and the main loop of a copy of `/usr/bin/watchcat.sh` (1-r25), run from `/tmp` with real pings. `ifup`, `logger` and every other action of the copy were replaced by scripts that only print. For PPPoE the answers of netifd were replaced (`__NETWORK_CACHE`, `ubus`, `ifstatus`). The router's own watchcat and its configuration stayed as they were.

| Case | Result |
|---|---|
| DHCP WAN, `interface '@wan'` or `'wan'` | `ping -I wan`, `ifup wan` |
| PPPoE WAN with the session up, `'@wan'` | `ping -I pppoe-wan`, `ifup wan` |
| PPPoE WAN with the session up, `'wan'` | `ping -I wan`: the port under the session, which has no route, so every ping fails |
| PPPoE WAN with the session down, `'@wan'` | no `-I`: the pings go through the default route |
| `restart_iface`, `period 240`, `pingperiod 60`, three addresses that never answer (RFC 5737) | the first `ifup wan` 4 min 30 s after the start, then one every 4 min (3 in 12.5 min), no reboot |
| The same, one of the three answers (`1.1.1.1`) | no `ifup` in 9 min |
| The same, all three answer | nothing logged, no `ifup` in 9 min |

- A check with all three hosts silent takes 30 s: BusyBox `ping` waits 10 s per host.
- `reset_failure_timer` changes nothing measurable here. Its default 0 counts the next period from the start of the restart, `1` from its end, and `ifup` returns at once.
- `@wan` is resolved once, when watchcat starts. After switching the WAN between DHCP and PPPoE without a reboot, watchcat keeps pinging through the old device until it restarts.

**QEMU bench** (2026-11-29): OpenWrt 25.12.6 x86-64 under QEMU/KVM in a container on the build PC, with watchcat 1-r25 and `luci-app-watchcat` from the 25.12 feed. The watchcat block of `99-custom-settings` ran as in the image, against a copy of the package's config (a feed package has no `/rom`). The ISP was a container with DHCP (2-minute leases) or PPPoE (rp-pppoe with Debian's pppd; the VM's pppd is 2.5.2, the image has 2.5.5) and NAT, so `1.1.1.1`, `8.8.8.8` and `9.9.9.9` answered for real. A cut dropped the WAN's IP traffic in the ISP's `forward` chain, while DHCP, ARP, PPPoE discovery and LCP kept working.

| Bench test | Result |
|---|---|
| The defaults block on the package default; on a changed config; without `network.wan`; with an `l2tp` interface; once more | replaced by the `restart_iface` section, marker set; untouched, marker set; untouched, no marker; untouched, no marker; no change |
| DHCP or PPPoE, no cut, 10 min | no `ifup`, no watchcat line |
| DHCP, cut for 15 and for 60 min | the first `ifup wan` 3.5–4.5 min after the cut, then one every 240 s (3 and 14 in all), `wan` back in 3 s each time; DHCP renewals kept passing; no restart once the cut ended; no reboot, one watchcat process, free memory steady |
| PPPoE, cut for 15 and for 45 min | the same rhythm (3 and 10 restarts), pings with `-I pppoe-wan`; each restart made a new session, the traffic came back, and one `pppd` with no stale session was left; no reboot |
| R18's QEMU image (2026-12-24), no answer since the boot | the first `ifup wan` at an uptime of 480 s without a DHCP lease (the pings fail at once) and of 510 s with one (30 s of ping timeouts): `watchcat.sh` sleeps until the uptime reaches `period`, then counts `period` from there |
| The same image, a DHCP server that appears 150 s after the boot | `wan` up within 7 s, before watchcat's first check |
| DHCP → PPPoE without a reboot | watchcat kept pinging through `eth1` and restarted `wan` every 240 s although the session was up, until `/etc/init.d/watchcat restart` (the known limit above) |

**Decision:**
- `99-custom-settings` sets watchcat once per configuration (`ax3200.defaults.watchcat`), and only while `uci show watchcat` equals that of `/rom/etc/config/watchcat`.
- The new setting is one `restart_iface` section: `interface '@wan'`, `period '4m'`, `pingperiod '1m'`, and the hosts `1.1.1.1`, `8.8.8.8` and `9.9.9.9`. These are anycast resolvers of three operators, given by IP so that DNS does not matter. A regional resolver is left out: it is blocked in some places.
- The 6 h reboot is dropped.
- Configurations without `wan` (access points) and with an L2TP or PPTP interface keep the package default. Such a tunnel usually runs over a DHCP `wan` that does not reach the internet by itself, so pings through `wan` would fail and each restart would drop the tunnel.
- Still open:
  - a real ISP line: the owner's DHCP WAN and PPPoE;
  - LuCI's watchcat page in a browser.

## 18. DoH backups: unfiltered Quad9 and AdGuard

**Why:** the image asks only the DoH proxies (`noresolv`). Reports on 4PDA say Cloudflare and
Google become unreachable from time to time on some ISPs while the internet still works
(2026-11-21: `8.8.8.8` gave no reply for over three hours). With only the stock pair, such a cut
stops name resolution for as long as it lasts. Two more unfiltered providers keep names resolving
after a short failover delay. They must be unfiltered: dnsmasq does not always ask the same
server, so a filtering resolver would block a name only some of the time.

**Bench** (2026-11-29): official OpenWrt 25.12.6 x86-64 in an isolated QEMU/KVM VM on the build
PC, `https-dns-proxy` 2026.05.06-r1 and dnsmasq 2.93-r1 from the feed, with the fork's settings
(`force_dns '0'`, dnsmasq `noresolv '1'`). Cloudflare and Google listened on 5053/5054; unfiltered
Quad9 (`https://dns10.quad9.net/dns-query`) and AdGuard
(`https://unfiltered.adguard-dns.com/dns-query`), added without `listen_port`, got 5055/5056 from
the service. A cut dropped a provider's DoH and bootstrap addresses, IPv4 and IPv6, in the VM's
output chain; AdGuard was never cut. Each setup sent 200 queries for unique names, so the cache
could not answer: with `dig +time=10 +tries=1`, and for setups 2, 3, 6 and 7 also with
`+time=2 +tries=3`. dnsmasq got the exact server list and a restart before each setup.

| Setup | Proxies | Cut | Answered, `+tries=1` / `+tries=3` | Median / p90 of the answers |
|---|---|---|---|---|
| 1 | 2 stock | none | 200 / — | 10 / 20 ms |
| 2 | 2 stock | Google | 200 / 200 | 10 / 20 ms |
| 3 | 2 stock | Google + Cloudflare | 0 / 0 | — |
| 4 | 4 | none | 200 / — | 10 / 20 ms |
| 5 | 4 | Google | 200 / — | 10 / 20 ms |
| 6 | 4 | Google + Cloudflare | 198 / 196 | 10 / 20 ms |
| 7 | 4 | all but AdGuard | 197 / 196 | 20–30 / 30 ms |

The misses of setups 6 and 7 are the first queries after the cut: 2–3 queries of 10 s, or 4 of
6 s with retries, so a window of 20–30 s. From then on every query was answered on the first try.

**Why the window:** dnsmasq 2.93 (`src/config.h`, `src/forward.c`) sends a new query only to the
server that answered last, and to all servers only every 50 queries or after 20 s
(`FORWARD_TEST`, `FORWARD_TIME`). A cut DoH proxy does not answer at all (a REFUSED would clear
it), so dnsmasq stays on it until the next all-server test, where a backup answers. A repeat of
the same query from the same source address and port also makes dnsmasq ask all servers; `dig`
repeats from a new socket, glibc's resolver from the same one ([Faster failover](#faster-failover)).

**Recovery and memory:** after the cuts were lifted, the proxies answered again within 50–290 ms,
and dnsmasq used all four within ~2.5 s; 600 more queries were all answered (median 10 ms). A
proxy takes about 3.3 MB RSS, so the two backups add ~6.5 MB. The bench ran the feed's daemon
2026.05.06; the fork carries 2026.10.19 (`0003`), with the same init script options.

**Decision:** add unfiltered Quad9 and AdGuard as backups. A cut of Cloudflare and Google then
costs about 1 s for a client that repeats its query from the same socket (glibc) and 20–30 s for
one that does not (`dig`), instead of no names for as long as it lasts; normal operation is
unchanged (setups 1 and 4). The one-time migration changes only an untouched package default:
the current explicit ports 5053/5054 or the older format without them, also with the IPv4-only
bootstrap lists of the package before 2026.05.06-1 (OpenWrt 25.12 up to 25.12.5). Changed setups
are kept. Tested in the VM (fresh defaults become four instances, a second run changes nothing,
a changed instance is kept with the marker set, dnsmasq gets `127.0.0.1#5053` to `#5056`) and,
for the IPv4-only lists, on the router against copies of such configurations. Do not add the
ISP's DNS. The two backups get explicit ports 5055 and 5056: a port by position would move when an
instance before them is deleted, and the backup that got another instance's port would not start.

### A clock that is behind at boot

The router has no battery-backed clock (`/sys/class/rtc` is empty). `sysfixtime` boots it with the
date of the newest file in `/etc`: the last change of a setting, or the build of the image. The DoH
proxies check the certificates against that date (curl with mbedTLS, `MBEDTLS_HAVE_TIME_DATE`), and
the providers renew them often. On 2026-12-25 they were valid from:

| Cloudflare | Google | AdGuard | Quad9 |
|---|---|---|---|
| 2026-12-16 | 2026-11-30 | 2026-10-20 | 2026-07-17 |

A router whose settings nobody changed since before the oldest of these dates gets no name after a
reboot, and OpenWrt's time servers are names.

**Bench** (2026-12-25, QEMU twin, own DoH and NTP servers): the clock 120 days back, certificates of the
day before the test, both services restarted. Time until the clock was right; names answered within a
second of it:

| Time servers | Requests lost | Runs | Clock right after |
|---|---|---|---|
| OpenWrt's four names | none | 1 | not within 90 s |
| four names and two addresses (the image) | none | 20 | 41-42 s |
| two addresses only | none | 14 | 1-2 s |
| four names and two addresses | the first 60 s | 4 | 77-78 s |
| two addresses only | the first 60 s | 4 | 137 s |

The 42 s are busybox ntpd's: it looks up the four names one after another, 5 s each, once before its
first request and once more before the second.

**Decision:** two time servers by address after OpenWrt's four, `162.159.200.1` (Cloudflare) and
`216.239.35.0` (Google), once per configuration and only on an untouched list. No plain DNS for the
names of the time servers: it would go around DoH at every boot.

### Faster failover

Can dnsmasq's `--fast-dns-retry` shorten the window? Three clients sent 60 uncached queries per
cut, after the cut server had been made the one dnsmasq favours: K1 `dig +time=10 +tries=1`, K2
`dig +time=2 +tries=3`, K3 a stub that repeats the same packet from the same socket after 1 and
2 s, as glibc's resolver does within one call. Time to the first answer after the cut, and the
queries lost:

| dnsmasq | Setup | K1 | K2 | K3 |
|---|---|---|---|---|
| default | 6 | 30.1 s, 3 | 24.1 s, 4 | 1.0 s, 0 |
| default | 7 | 30.1 s, 3 | 24.2 s, 4 | 1.0 s, 0 |
| `fast-dns-retry=1000,10000` | 6 | 30.1 s, 3 | 24.1 s, 4 | 1.0 s, 0 |
| `fast-dns-retry=1000,10000` | 7 | 20.1 s, 2 | 24.1 s, 4 | 1.0 s, 0 |
| `fast-dns-retry=500,5000` | 6 | 20.1 s, 2 | 24.1 s, 4 | 1.0 s, 0 |
| `fast-dns-retry=500,5000` | 7 | 30.1 s, 3 | 24.1 s, 4 | 1.0 s, 0 |

K1's 20–30 s depends on the phase of dnsmasq's 20 s test, not on the option. dnsmasq's own fast
retries go to the server the query was sent to (`fast_retry()` skips the all-server branch), so
they add queries to the dead server without moving dnsmasq off it: against setup 6, K1 sent 5
queries to the dead port without the option and 10–14 with it. With healthy upstreams the option
changed nothing (1.045 upstream queries per client query, from the periodic test); with 1.2 s of
added delay it doubled the upstream queries (2.33 instead of 1.17) without a faster answer.
dnsmasq's memory stayed at ~1.2 MB throughout.

**Decision:** do not enable `--fast-dns-retry`. A shorter window for clients like `dig` would
need another mechanism.

### After the upstream returns

**Router test** (2026-11-29, the build's `https-dns-proxy` 2026.10.19): four cycles of 2 minutes
with the router's own traffic to Cloudflare's DoH and bootstrap addresses dropped and 1 minute
without, then 5 minutes of observation, each probe straight to 5053 or 5054 with a fresh name.
During the cuts all 16 probes to 5053 went unanswered and all 16 to 5054 were answered. After
every lift the first query to 5053 was answered in 100–110 ms. Neither proxy was restarted (same
PIDs, steady memory and file descriptors), and the configuration was unchanged afterwards.

On the QEMU bench the feed's 2026.05.06 instead stopped answering after several cuts until it was
restarted. The daemon update (`0003`) is the likely reason, but the bench did not run 2026.10.19
itself.

**Decision:** no watchdog or restart is needed: a proxy whose upstream returns rejoins at once,
and the backups cover the outage.

### After a reboot

**Router test** (2026-12-07, Redmi AX6S on the R17 candidate, `https-dns-proxy`
2026.10.19-r1 with `0002`/`0003`): two reboots, the boot log of dnsmasq and the service read
afterwards.
- **As shipped:** on a reboot the service ran its usual stop, which restored and committed the
  dnsmasq backup (`noresolv` 0, no servers). After the boot dnsmasq read the resolv file as soon as
  the WAN came up and used only the ISP's two servers until the proxies started, about 9 s
  (the log jumps by the NTP step in between; the order of the lines and the uptime give the
  length). Every query in that window went to the ISP.
- **With `shutdown()` that leaves the settings alone while the service is enabled** (the fixed init
  script bind-mounted over the original for the reboot only): dnsmasq used only
  `127.0.0.1#5053`–`5056` from its first start, never read the resolv file, and the proxies
  answered 8 s after the WAN came up. The service found its backup in place, so neither dnsmasq
  nor the firewall had to restart once more.
- A power cut or a sysupgrade already kept the DoH settings, and the proxies started from them as
  usual; the change makes a reboot behave the same.

**Decision:** `feeds-patches/packages/0005`. A query in the first seconds after a reboot now fails
until the proxies run instead of going to the ISP, the same as after a power cut. A disabled
service is still stopped and restored, so a reboot never leaves dnsmasq pointing at proxies that do
not run.

## 19. Channel and width fallback when the country forbids the setting

**Symptom.** hostapd does not start a radio on a fixed channel or width that the country
forbids; LuCI can save a new country with a channel from the old list.

**The code.** `channel_fallback()` in `hostapd.uc` checks the channel and width against the
radio's channel list (`freq_ranges` for a multi-radio wiphy) before the configuration is
generated. A forbidden channel starts at `auto`; a forbidden width narrows to the next allowed
width, or `auto` at that width. UCI is not written; one log line gives the country and the old
and new setting; 6/60 GHz and `acs_exclude_dfs` are untouched; radios that follow a station or
mesh are skipped (`data.channel_follow` on main, `data.ap_start_disabled` on 25.12).
Automatic selection keeps to the `channels` list: when the country allows a listed channel only at
a narrower width, the width gives way, not the list. A list without any allowed channel is left out
after a fallback from a fixed channel, and an `auto` setting with such a list stays as it is.
Channels 184 to 196 are at 4.9 GHz and have blocks of their own: an allowed one is not touched.

**The country comes late.** `iw reg set` only queues the request, and a kernel worker applies it. The
flags can then still be those of the old country: an allowed channel would be replaced, a forbidden
one kept. In the VM (two CPUs) that never happened on an idle system, but in 41 of 80 changes with 4 or
16 busy loops when the flags were read right away, up to 54 ms late, and in 1 of 80 after the
commands `setup_phy()` runs in between. `NL80211_CMD_GET_REG` gave the old country in exactly those cases, so
`wait_country()` in `mac80211.sh` asks for it every 10 ms, for about a second at most. A self-managed phy
(ath11k, ath12k) reports a country of its own after its firmware has answered, and that one counts: with a
test module that answers 1.5 s late, waiting for the global country alone gave the old flags.
ath9k and ath10k report the country of the EEPROM as their own, which never changes; only `iw reg get` tells the
two apart. Without a country change the wait takes under 1 ms on the router.
The bench applies every country 0.8 s late in its fallback check, which fails without the wait.

**Country data.** wireless-regdb 2026.09.03, 181 countries: 36 at 80 MHz forbidden in 12
(BD BO BZ CF CU GU KP NG PK SV WS YE), 36 at 20 MHz in 7 (BD BO BZ CU NG PK YE), 100 at
80 MHz in 29, 149 at 80 MHz in 49, channel 13 in 15 (US among them).

**Tests with `mac80211_hwsim`** (main x86-64 snapshot r39734, kernel 6.18.68). 37 settings, each
started with the stock and the new file: 10 give identical configurations, all those where stock
starts on the configured channel at the configured width. 4 start at 20 MHz with both files (GU, KP
and SV without `noscan`, where hostapd narrows the channel itself). 21 start only with the new file.
2 start with neither: YE, which allows no 5 GHz channel, and an AP next to a station. The choice was
also compared with `db.txt` for 181 countries, 45,612 settings: 1,131 differ, all because hwsim has no
channel 144, `regulatory.db` leaves out the NO-INDOOR rules, or channel 14 is no 20 MHz step from
channels 10 to 12.

The rules for the list and for 4.9 GHz came later, from the review of openwrt/openwrt#27935. They were
compared with a model of what hostapd starts (`hw_features.c`, `acs.c`). The countries of `db.txt` give
42 different sets of channel flags; with 1,815 settings each at 5 GHz and 630 at 2.4 GHz that is
70,305. None that starts as configured is changed, every changed one starts, and none leaves its list
while a listed channel is allowed. On 2.4 GHz at 40 MHz hostapd also takes a channel whose upper neighbour is listed.

**Tests on the router** (MT7622 at 2.4 GHz, MT7915 at 5 GHz with `noscan 1`; this build without and
with the change):

| Country | Setting | Without | With |
|---|---|---|---|
| BO | 36 `HE80` | down | 149, 80 MHz (five starts, three of them boots) |
| US | 13 `HT20` | down | 6, 20 MHz |
| SV | 36 `HE80` | not run | 36, 20 MHz |
| SV | 100 `HE160` | not run | 40, 20 MHz |
| JP | 149 `HE80` | not run | 36, 80 MHz |
| UA | 36 `HE80` | not run | 36, 80 MHz |
| PA | 100 `HE160`, 1 `HT20` | as configured | as configured, identical configurations |

With BO saved, the 5 GHz AP was up about 19 s after the start of the kernel, and the first attempt
already used the channel flags of the country. WED, the PPE and the clients worked as before.

**Decision:** always on, without an option. It acts only where the radio would stay down or where
hostapd would narrow the channel to 20 MHz by itself.
