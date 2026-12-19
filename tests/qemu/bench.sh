#!/usr/bin/env bash
#
# QEMU bench of the Xiaomi AX3200 / Redmi AX6S build. It boots armsr/armv8 with the
# router's programs and package selection, virtio network cards, and an isolated LAN client
# and ISP. The generic EFI image is used so the same command works for our build and --official.
#
#   tests/qemu/bench.sh                 # local --qemu build
#   tests/qemu/bench.sh --official      # official armsr/armv8 image for this OpenWrt release
#   tests/qemu/bench.sh --shell          # open a LAN namespace shell after the checks
#   tests/qemu/bench.sh --hook FILE     # source a bash hook after boot and WAN setup
#   tests/qemu/bench.sh --ui MINUTES    # instead of the checks: keep the twin up with the release
#                                       # server; its LuCI is forwarded to 127.0.0.1:18080
#   tests/qemu/bench.sh --prev-image FILE  # serve an earlier release's twin; group downgrade
#
# QEMU cannot show the AX3200 radios/WED, PPE, MT7531 ports, NAND/UBI, U-Boot environment,
# LEDs/buttons or hardware speed. Those are reported as skipped; no operation is run against
# those devices here. Results and the serial console are saved below tmp/qemu-bench/.
# shellcheck disable=SC2016,SC2329
# SC2016: single-quoted commands passed to SSH expand on the guest; SC2329: checks are called by name.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO"
W="$REPO/tmp/qemu-bench"
VERSION="$(sed -n 's/^VERSION_NUMBER:=.*,[[:space:]]*\([0-9][0-9.]*\))$/\1/p' include/version.mk)"
VERSION="${VERSION:-25.12.6}"
OFFICIAL_URL="https://downloads.openwrt.org/releases/$VERSION/targets/armsr/armv8"
IMAGE_NAME="openwrt-$VERSION-armsr-armv8-generic-squashfs-combined-efi.img.gz"
SOURCE=local
SHELL_AFTER=0
HOOK=""
ONLY=""
UI_MINUTES=""
PREV_IMAGE=""
RUN_START="$(date +%s)"
NS_PIDS=()

usage() {
    cat <<EOF
Usage: $0 [--official] [--shell] [--hook <file>] [--only <pppoe,wifi,l2tp,doh,update,downgrade>]
          [--ui <minutes>] [--prev-image <file>]
  --official   boot the official OpenWrt $VERSION armsr/armv8 image (sha256sums checked)
  --shell      open a shell in the LAN namespace after the tests; the router stays up
  --hook FILE  source a bash snippet after boot and WAN setup instead of running the checks
  --only GROUPS run the common boot checks and these function groups only (comma-separated;
               update and downgrade also run doh, whose servers their reboot waits need)
  --ui MINUTES instead of the checks: keep the twin and its release server up, with the twin's
               LuCI on TCP 127.0.0.1:18080 of the bench's network namespace; the minutes end
               it, or the ui.txt file says how to stop it
  --prev-image FILE  serve the twin image of v25.12.6-ax3200-r16 and run the group downgrade:
               flash it with kept settings, its own updater returns to this twin
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --official) SOURCE=official ;;
        --shell) SHELL_AFTER=1 ;;
        --hook) HOOK="$(realpath "${2:?--hook needs a file}")"; shift ;;
        --only) ONLY="${2:?--only needs a group}"; shift ;;
        --ui) UI_MINUTES="${2:?--ui needs minutes}"; shift ;;
        --prev-image) PREV_IMAGE="$(realpath "${2:?--prev-image needs a file}")"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
done

for group in ${ONLY//,/ }; do
    case "$group" in
        pppoe|wifi|l2tp|doh|update|downgrade) ;;
        *) echo "Unknown group for --only: $group"; usage; exit 1 ;;
    esac
done
[ -z "$ONLY" ] || [ "$SOURCE" = local ] || {
    echo "--only function groups require the local AX3200 image."; exit 1;
}
group_selected() { [ -z "$ONLY" ] || [[ ",$ONLY," == *",$1,"* ]]; }

# The update and downgrade groups wait for their reboots through a probe answered over DoH, and
# only the doh group starts those servers: an --only list naming them runs doh too.
if [ -n "$ONLY" ] && { [[ ",$ONLY," == *",update,"* ]] || [[ ",$ONLY," == *",downgrade,"* ]]; }; then
    [[ ",$ONLY," == *",doh,"* ]] || ONLY="doh,$ONLY"
fi

if [ -n "$UI_MINUTES" ]; then
    case "$UI_MINUTES" in
        *[!0-9]*|'') echo "--ui takes the number of minutes, 1 to 240."; usage; exit 1 ;;
    esac
    [ "$UI_MINUTES" -ge 1 ] && [ "$UI_MINUTES" -le 240 ] ||
        { echo "--ui takes the number of minutes, 1 to 240."; usage; exit 1; }
    [ -z "$HOOK" ] && [ "$SHELL_AFTER" = 0 ] && [ -z "$ONLY" ] ||
        { echo "--ui cannot be combined with --hook, --shell or --only."; exit 1; }
    [ "$SOURCE" = local ] || { echo "--ui requires the local AX3200 image."; exit 1; }
fi
if [ -n "$PREV_IMAGE" ]; then
    { [ -f "$PREV_IMAGE" ] && [ -s "$PREV_IMAGE" ]; } ||
        { echo "--prev-image: no image file at $PREV_IMAGE"; exit 1; }
fi

[ "$(id -u)" = 0 ] || { echo "Run as root with NET_ADMIN and SYS_ADMIN, /dev/net/tun and /dev/ppp."; exit 1; }
for path in /dev/net/tun /dev/ppp; do
    [ -c "$path" ] || { echo "Missing $path; use a container with the QEMU bench devices."; exit 1; }
done
for tool in bash dirname id stat mkdir chown rm cat cp mv kill date sleep realpath find sed grep \
    head tail tr tee awk sort uniq wc cmp ip unshare nsenter qemu-system-aarch64 ssh curl gzip \
    sha256sum dnsmasq dig udhcpc python3 ping; do
    command -v "$tool" >/dev/null || { echo "Missing required tool: $tool"; exit 1; }
done
if [ "$SOURCE" = local ] && group_selected pppoe; then
    for tool in pppoe-server kea-dhcp6 iperf3; do
        command -v "$tool" >/dev/null || { echo "Missing PPPoE test tool: $tool"; exit 1; }
    done
fi
if [ "$SOURCE" = local ] && group_selected l2tp; then
    command -v xl2tpd >/dev/null || { echo "Missing L2TP test tool: xl2tpd"; exit 1; }
fi
if [ "$SOURCE" = local ] && group_selected doh; then
    for tool in tcpdump nft; do
        command -v "$tool" >/dev/null || { echo "Missing DoH test tool: $tool"; exit 1; }
    done
fi
if [ "$SOURCE" = local ] && group_selected update; then
    command -v git >/dev/null || { echo "Missing update test tool: git"; exit 1; }
fi
if [ -n "$UI_MINUTES" ]; then
    command -v socat >/dev/null || { echo "--ui needs socat in the bench container"; exit 1; }
fi

# The bench runs as root, while the build owns tmp/ in a normal checkout.
OWNER="${HOST_UID:-$(stat -c %u "$REPO")}:${HOST_GID:-$(stat -c %g "$REPO")}"
mkdir -p "$REPO/tmp"
chown "$OWNER" "$REPO/tmp"
rm -rf "$W"
mkdir -p "$W"
RESULTS="$W/results.txt"
: > "$RESULTS"

log() { echo "[bench] $*"; }
result() { echo "$*" | tee -a "$RESULTS"; }

# QEMU and all namespace processes are tracked by PID files. Cleanup is safe to repeat and runs
# on ordinary exit, test failure, and Ctrl-C/TERM.
cleanup() {
    set +e
    for pidfile in "$W"/*.pid; do
        [ -f "$pidfile" ] && kill "$(cat "$pidfile" 2>/dev/null)" 2>/dev/null
    done
    for pid in "${NS_PIDS[@]}"; do kill "$pid" 2>/dev/null; done
    for link in tap-lan tap-wan v-lan v-wan br-lan0 br-wan0; do ip link del "$link" 2>/dev/null; done
    rm -f "$W"/official/*.part
    chown -R "$OWNER" "$W" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------------------------
# Image. Use the combined EFI disk image and a fresh UEFI variable store for every run.
download_official_file() {
    local name="$1" part="$IMG_DIR/$1.part"
    rm -f "$part"
    if ! curl --http1.1 -fLsS --connect-timeout 10 --max-time 300 \
        --retry 4 --retry-all-errors --retry-delay 2 --retry-max-time 600 \
        -o "$part" "$OFFICIAL_URL/$name"; then
        rm -f "$part"
        return 1
    fi
    mv "$part" "$IMG_DIR/$name"
}

if [ "$SOURCE" = official ]; then
    IMG_DIR="$W/official"
    mkdir -p "$IMG_DIR"
    download_official_file sha256sums
    download_official_file "$IMAGE_NAME"
    (cd "$IMG_DIR" && grep -F "$IMAGE_NAME" sha256sums | sha256sum -c --status)
    IMAGE_GZ="$IMG_DIR/$IMAGE_NAME"
else
    IMAGE_GZ="$(find bin/targets/armsr/armv8 -maxdepth 1 -type f \
        -name 'openwrt-armsr-armv8-generic-squashfs-combined-efi.img.gz' -print -quit 2>/dev/null || true)"
    [ -n "$IMAGE_GZ" ] || {
        echo "No armsr/armv8 QEMU image; run ./build.sh --qemu or use --official."
        exit 1
    }
fi
gzip -dc "$IMAGE_GZ" > "$W/disk.img"
CODE="${AAVMF_CODE:-/usr/share/AAVMF/AAVMF_CODE.fd}"
VARS="${AAVMF_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}"
[ -s "$CODE" ] || { echo "Missing AAVMF code firmware: $CODE"; exit 1; }
[ -s "$VARS" ] || { echo "Missing AAVMF variable template: $VARS"; exit 1; }
cp "$VARS" "$W/AAVMF_VARS.fd"
result "INFO  image: $SOURCE ($IMAGE_GZ)"

# ---------------------------------------------------------------------------------------------
# Isolated topology: router LAN eth0 -> LAN client, WAN eth1 -> ISP/DNS and the test host.
nsx() {
    local ns="$1"
    shift
    nsenter --net="/proc/$(cat "$W/ns-$ns.pid")/ns/net" -- "$@"
}
ns_create() {
    local ns="$1"
    unshare --net -- sleep infinity &
    local pid=$!
    echo "$pid" > "$W/ns-$ns.pid"
    NS_PIDS+=("$pid")
    sleep 0.2
    nsx "$ns" ip link set lo up
}

for side in lan wan; do
    ns_create "$side"
    ip link add "br-${side}0" type bridge
    ip tuntap add dev "tap-$side" mode tap
    ip link add "v-$side" type veth peer name eth0 netns "$(cat "$W/ns-$side.pid")"
    ip link set "tap-$side" master "br-${side}0"
    ip link set "v-$side" master "br-${side}0"
    for link in "br-${side}0" "tap-$side" "v-$side"; do ip link set "$link" up; done
    nsx "$side" ip link set eth0 up
done

LAN_IP=192.168.1.1
nsx lan ip addr add 192.168.1.10/24 dev eth0
nsx lan ip route add default via "$LAN_IP"

# TEST-NET-1 is the simulated ISP and RFC 2544's benchmarking range is the internet-side host.
nsx wan ip addr add 192.0.2.1/24 dev eth0
nsx wan ip addr add 198.18.0.1/32 dev lo
# The ISP answers every name below probe.bench.example with the internet-side host: the DNS
# probes of the DoH group and the leak captures use it, so a resolved name can be told from a
# failure.
nsx wan dnsmasq --no-resolv --no-hosts --interface=eth0 --bind-interfaces --listen-address=192.0.2.1 \
    --dhcp-range=192.0.2.100,192.0.2.150,255.255.255.0,1h \
    --dhcp-option=option:router,192.0.2.1 --dhcp-option=option:dns-server,192.0.2.1 \
    --address=/probe.bench.example/198.18.0.1 \
    --local=/#/ \
    --dhcp-leasefile="$W/wan.leases" --pid-file="$W/dnsmasq-wan.pid"

# ---------------------------------------------------------------------------------------------
# Boot the armsr EFI disk. ARM virtio-MMIO enumerates these devices in reverse QEMU order, so WAN
# is added first and LAN second to keep guest eth0 on LAN and eth1 on WAN. No hardware MAC address
# is embedded in the repository or the image.
log "Booting armsr/armv8 (cortex-a53, 2 CPUs, 256 MiB)..."
qemu-system-aarch64 -machine virt -cpu cortex-a53 -smp 2 -m 256 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$CODE" \
    -drive if=pflash,format=raw,unit=1,file="$W/AAVMF_VARS.fd" \
    -drive if=none,file="$W/disk.img",format=raw,id=rootdisk \
    -device virtio-blk-device,drive=rootdisk \
    -netdev tap,id=wan,ifname=tap-wan,script=no,downscript=no \
    -device virtio-net-device,netdev=wan \
    -netdev tap,id=lan,ifname=tap-lan,script=no,downscript=no \
    -device virtio-net-device,netdev=lan \
    -display none -monitor none -serial "file:$W/console.log" \
    -daemonize -pidfile "$W/qemu.pid"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
          -o BatchMode=yes -o ConnectTimeout=5)
r() { nsx lan ssh "${SSH_OPTS[@]}" "root@$LAN_IP" "$@"; }

wait_ssh() {
    local start now
    start="$(date +%s)"
    until r true 2>/dev/null; do
        now="$(date +%s)"
        if [ "$((now - start))" -ge 180 ]; then
            echo "Router SSH did not answer within 180 s; last console lines:" >&2
            tail -n 40 "$W/console.log" >&2
            return 1
        fi
        sleep 5
    done
    BOOT_SECS="$(( $(date +%s) - start ))"
}

wait_for() {
    local limit="$1" start
    shift
    start="$(date +%s)"
    until (set +o pipefail; "$@") >/dev/null 2>&1; do
        [ "$(( $(date +%s) - start ))" -lt "$limit" ] || return 1
        sleep 3
    done
}

BOOT_SECS=0
wait_ssh
log "SSH up after $BOOT_SECS s"
result "INFO  boot to SSH: $BOOT_SECS s (TCG emulation, not a speed measurement)"

# armsr generic has no network layout of its own, so board.d/99-default_network makes eth0 the
# LAN and, when a second card exists at first boot, eth1 the WAN (DHCP). The bench only reasserts
# that WAN, so a run also works after a hook or --shell session changed it.
LANDEV="eth0"
WANDEV="eth1"
if ! r "ip link show '$LANDEV' >/dev/null && ip link show '$WANDEV' >/dev/null"; then
    echo "Expected virtio NICs eth0 (LAN) and eth1 (WAN) are missing."
    r 'ip -br link' || true
    exit 1
fi
r "uci -q get network.wan >/dev/null || uci set network.wan=interface
   uci set network.wan.device='$WANDEV'; uci set network.wan.proto=dhcp
   uci -q delete network.wan.username; uci -q delete network.wan.password
   uci commit network; /etc/init.d/network reload" >/dev/null
wan_up() { r 'ubus call network.interface.wan status' | grep -q '"up": true'; }
wait_for 60 wan_up || true

FAILS=0
SKIPS=0
check() {
    local name="$1" out
    shift
    if out="$(set +o pipefail; "$@" 2>&1)"; then
        result "PASS  $name"
    else
        result "FAIL  $name"
        [ -n "$out" ] && printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
    fi
}
skip() { result "SKIP  $1: $2"; SKIPS=$((SKIPS + 1)); }
info() { result "INFO  $*"; }
section() { result "----  $*"; }
has() { r "command -v '$1'" >/dev/null 2>&1; }
wan_addr() { r 'ubus call network.interface.wan status' | sed -n 's/.*"address": "\([0-9.]*\)".*/\1/p' | head -n 1; }

# --- Boot and build defaults
t_kernel_clean() { ! r dmesg | grep -E -i 'Oops|BUG:|Kernel panic|segfault'; }
t_no_unknown_symbols() { ! r dmesg | grep -i 'Unknown symbol'; }
t_uci_defaults_done() { [ -z "$(r 'find /etc/uci-defaults -maxdepth 1 -type f -print')" ]; }
t_lan_is_eth0() { r 'ip link show eth0 >/dev/null && readlink -f /sys/class/net/eth0/device/driver | grep -q virtio_net'; }

# One-shot init scripts have no long-running process: boot/done/sysfixtime run boot setup;
# system/sysctl/sysfsutils apply settings; luci-themes updates theme links; cpufreq/zram/firewall/
# packet_steering/lm-sensors apply kernel or device state; etherwake/gpio_switch/led update
# hardware state; luci_statistics/ucitrack register triggers; urandom_seed reads/saves the seed.
# xl2tpd deliberately does nothing at boot; the L2TP group checks its on-demand start.
# Conditional daemons below are idle only when their own configuration disables them, has no job,
# or this isolated ISP cannot provide the external endpoint that the service probes.
t_enabled_services() {
    r 'failed=0
       attempt=0
       while [ "$attempt" -le 15 ]; do
           failed=0; missing=
           service_list=$(ubus call service list)
           for f in /etc/rc.d/S*; do
               [ -L "$f" ] || continue
               name=${f##*/}; name=${name#S??}
               case "$name" in
                   boot|done|sysfixtime|system|luci-themes|sysctl|sysfsutils|cpufreq|zram|firewall|packet_steering|lm-sensors|etherwake|luci_statistics|ucitrack|gpio_switch|led|urandom_seed|xl2tpd)
                       continue ;;
                   cron)
                       # cron creates no daemon until a crontab job exists.
                       [ -n "$(find /etc/crontabs -type f -print -quit 2>/dev/null)" ] || continue ;;
                   sqm)
                       # SQM is installed but its AX3200 default queue is disabled.
                       sqm_enabled=0
                       for section in $(uci -q show sqm | sed -n "s/^sqm\\.\\([^.=]*\\)=queue$/\\1/p"); do
                           [ "$(uci -q get "sqm.$section.enabled")" = 1 ] && sqm_enabled=1
                       done
                       [ "$sqm_enabled" = 1 ] || continue ;;
                   miniupnpd)
                       # miniupnpd starts only when /etc/config/upnpd has a config section.
                       [ -f /etc/config/upnpd ] && uci -q show upnpd | grep -q "^upnpd\\.config=" || continue
                       [ "$(uci -q get upnpd.config.enabled)" != 0 ] || continue ;;
                   radius)
                       # The default RADIUS section is disabled.
                       [ "$(uci -q get radius.@radius[0].disabled)" = 0 ] || continue ;;
                   wifi_schedule)
                       # The package default and its schedule entries are disabled.
                       [ "$(uci -q get wifi_schedule.@global[0].enabled)" = 1 ] || continue ;;
               esac
               # The bracket form: a dotted path cannot name a service whose name has
               # hyphens (https-dns-proxy), jsonfilter rejects it as a bad escape.
               pids=$(printf "%s" "$service_list" | jsonfilter -e "@[\"$name\"].instances[*].pid" 2>/dev/null)
               running=$(printf "%s" "$service_list" | jsonfilter -e "@[\"$name\"].instances[*].running" 2>/dev/null)
               if [ -z "$pids" ] || ! printf "%s\n" "$running" | grep -q "^true$"; then
                   missing="$missing $name"
                   failed=1
                   continue
               fi
               for pid in $pids; do
                   if ! kill -0 "$pid" 2>/dev/null; then
                       missing="$missing $name(pid=$pid)"
                       failed=1
                   fi
               done
           done
           [ "$failed" = 0 ] && return 0
           [ "$attempt" -ge 15 ] && break
           attempt=$((attempt + 1))
           sleep 2
       done
       echo "enabled services without a live procd instance: ${missing# }"
       return 1'
}
t_wifi_modules() {
    r 'set -e
       modprobe mt7615e
       modprobe mt7915e
       lsmod | grep -q "^mt7615e "
       lsmod | grep -q "^mt7915e "'
}
t_custom_settings() {
    r 'test "$(sysctl -n net.ipv4.tcp_congestion_control)" = bbr
       test "$(sysctl -n net.netfilter.nf_conntrack_max)" = 32768
       test "$(uci -q get system.@system[0].zram_size_mb)" = 120
       test "$(uci -q get system.@system[0].zram_comp_algo)" = lz4
       test "$(uci -q get network.globals.packet_steering)" = 2
       test "$(uci -q get https-dns-proxy.config.dnsmasq_config_update)" = "*"
       test "$(uci -q get https-dns-proxy.config.force_dns)" = 0'
}
report_armsr_defaults() {
    result "INFO  armsr firstboot-default snapshot (guest is still on its generic DHCP WAN):"
    while IFS= read -r line; do [ -n "$line" ] && result "INFO  defaults: $line"; done < <(r 'echo "markers:"; uci -q show ax3200.defaults
       echo "wireless:"; uci -q show wireless | grep -E "radio[01]\\.(band|channel|htmode|country)|default_radio[01]\\.(ssid|encryption|disabled)"
       echo "network.wan:"; uci -q show network.wan || true
       echo "watchcat:"; uci -q show watchcat || true
       echo "luci-statistics:"; uci -q get luci_statistics.collectd_interface.Interfaces || true
       echo "firewall defaults:"; uci -q show firewall.@defaults[0]
       z=0; while [ "$z" -lt 8 ]; do
           [ "$(uci -q get firewall.@zone[$z].name)" = wan ] && uci -q show firewall.@zone[$z]
           z=$((z + 1))
       done
       echo "dropbear-interface:"; uci -q get dropbear.@dropbear[0].Interface || true
       echo "theme:"; uci -q get luci.main.mediaurlbase || true
       echo "ddns config:"; uci -q show ddns | grep "\\.enabled=" || true')
}
t_zram_active() { r 'grep -q "^/dev/zram" /proc/swaps'; }
doh_forwarding_generated() {
    r 'grep -Fq "server=127.0.0.1#5053" /var/etc/dnsmasq.conf.* &&
       grep -Fq "server=127.0.0.1#5054" /var/etc/dnsmasq.conf.* &&
       grep -Fq "server=127.0.0.1#5055" /var/etc/dnsmasq.conf.* &&
       grep -Fq "server=127.0.0.1#5056" /var/etc/dnsmasq.conf.*'
}
t_doh_forwarding() { wait_for 60 doh_forwarding_generated; }
t_ntp_setting() { r 'test "$(uci -q get system.ntp.enable_server)" = 1 && uci -q get system.ntp.server | grep -q openwrt.pool.ntp.org'; }
t_ntp_response() {
    # One lost UDP packet should not fail the run: up to three tries of the 5 s timeout.
    local try out
    for try in 1 2 3; do
        if out="$(nsx lan python3 -I -c '
import socket, struct, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(5)
s.sendto(b"\x23" + 47 * b"\0", ("192.168.1.1", 123))
data = s.recv(512)
mode, seconds = data[0] & 7, struct.unpack("!I", data[40:44])[0]
print("mode", mode, "transmit", seconds)
sys.exit(0 if mode == 4 and seconds else 1)' 2>&1)"; then
            [ "$try" -eq 1 ] || info "NTP server answered on try $try of 3"
            return 0
        fi
    done
    printf '%s\n' "$out"
    return 1
}
t_packet_steering_devices() { r 'test -d /sys/class/net/eth0/queues/rx-0 && test -d /sys/class/net/eth1/queues/rx-0'; }
t_packet_steering_default() { r 'test "$(uci -q get network.globals.packet_steering)" = 2'; }

# --- LAN services
t_lan_dhcp() {
    # The namespace uses a static address for the other checks; remove it while acting as a DHCP
    # client, then restore it even when the lease request fails.
    nsx lan ip addr del 192.168.1.10/24 dev eth0 || return
    local rc=0
    nsx lan udhcpc -i eth0 -n -q -f -t 5 -x hostname:benchclient -s /bin/true || rc=$?
    nsx lan ip addr add 192.168.1.10/24 dev eth0 || return
    nsx lan ip route replace default via "$LAN_IP" dev eth0 || return
    return "$rc"
}
t_dns_router_name() {
    local name
    name="$(r 'uci -q get system.@system[0].hostname')"
    [ "$(nsx lan dig +short +time=3 +tries=2 "$name.lan" @"$LAN_IP")" = "$LAN_IP" ]
}
t_dns_dhcp_client() { nsx lan dig +short +time=3 +tries=2 benchclient.lan @"$LAN_IP" | grep -q '^192\.168\.1\.'; }
t_luci_page() { nsx lan curl -s --max-time 60 "http://$LAN_IP/cgi-bin/luci/" | grep -q 'luci_password'; }
luci_session() {
    nsx lan curl -fsS --max-time 60 "http://$LAN_IP/ubus" -d \
        '{"jsonrpc":"2.0","id":1,"method":"call","params":["00000000000000000000000000000000","session","login",{"username":"root","password":""}]}' \
        | sed -n 's/.*"ubus_rpc_session":[[:space:]]*"\([0-9a-f]*\)".*/\1/p'
}
t_luci_login() { [ -n "$(luci_session)" ]; }
t_luci_ru() {
    local page
    page="$(nsx lan curl -sS --max-time 60 -H 'Accept-Language: ru' "http://$LAN_IP/cgi-bin/luci/")"
    [[ "$page" == *'lang="ru"'* && "$page" == *'Пароль'* ]]
}
t_lan_ssh() { r true; }

# --- WAN and firewall
t_wan_dhcp() { [[ "$(wan_addr)" =~ ^192\.0\.2\.(10[0-9]|1[1-4][0-9]|150)$ ]]; }
t_fw4() { r 'nft list tables' | grep -q 'table inet fw4'; }
t_nat() { nsx lan ping -c 3 -W 2 198.18.0.1; }
t_wan_stealth() {
    local address
    address="$(wan_addr)"
    [ -n "$address" ] || return 1
    nsx wan ping -c 2 -W 2 "$address" >/dev/null || { echo "WAN address $address did not answer ping"; return 1; }
    nsx wan python3 - "$address" <<'PY'
import socket, sys
address = sys.argv[1]
for port in (22, 80):
    sock = socket.socket()
    sock.settimeout(3)
    try:
        sock.connect((address, port))
    except TimeoutError:
        pass
    except ConnectionRefusedError:
        print(f"TCP/{port} was rejected instead of silently dropped")
        sys.exit(1)
    except OSError as exc:
        print(f"TCP/{port} answered with {exc}")
        sys.exit(1)
    else:
        print(f"TCP/{port} is open")
        sys.exit(1)
    finally:
        sock.close()
print("TCP/22 and TCP/80 timed out; ping answered")
PY
}

# --- Function groups. The protocols run in the task's isolated WAN namespace and return the
# guest to DHCP between groups. Each group reports wall time separately from the whole boot.
group_start() { GROUP_START="$(date +%s)"; }
group_done() { info "$1 group duration: $(( $(date +%s) - GROUP_START )) s"; }

wan_dhcp_restore() {
    r "uci set network.wan.proto=dhcp; uci set network.wan.device='$WANDEV'
       uci -q delete network.wan.username; uci -q delete network.wan.password; uci -q delete network.wan.ipv6
       if uci -q get network.wan6 >/dev/null; then
           uci set network.wan6.device='$WANDEV'; uci set network.wan6.proto=dhcpv6
           uci -q delete network.wan6.reqprefix; uci -q delete network.wan6.reqaddress
       fi
       uci commit network; /etc/init.d/network reload; ifup wan" >/dev/null
    wait_for 60 t_wan_dhcp || true
}

wan_l2tp_configure() {
    r "uci set network.underlay=interface; uci set network.underlay.proto=dhcp
       uci set network.underlay.device='$WANDEV'; uci set network.underlay.defaultroute=0
       uci set network.wan.proto=l2tp; uci -q delete network.wan.device
       uci -q delete network.wan.ipv6; uci set network.wan.server=192.0.2.1
       uci set network.wan.username=bench; uci set network.wan.password=bench
       if uci -q get network.wan6 >/dev/null; then
           uci set network.wan6.device=@underlay; uci set network.wan6.disabled=1
       fi
       uci commit network; /etc/init.d/network reload; ifup wan" >/dev/null
    firewall_add_underlay
}

wan_dhcp_restore_tunnel() {
    r "uci -q delete network.underlay
       uci set network.wan.proto=dhcp; uci set network.wan.device='$WANDEV'
       uci -q delete network.wan.server; uci -q delete network.wan.username; uci -q delete network.wan.password
       uci -q delete network.wan.pppd_options; uci -q delete network.wan.defaultroute
       if uci -q get network.wan6 >/dev/null; then
           uci set network.wan6.device='$WANDEV'; uci set network.wan6.proto=dhcpv6; uci -q delete network.wan6.disabled
       fi
       uci commit network; /etc/init.d/network reload; ifup wan" >/dev/null
    firewall_remove_underlay
    wait_for 60 t_wan_dhcp || true
}

firewall_add_underlay() {
    r 'z=0
       while [ "$z" -lt 8 ]; do
           if [ "$(uci -q get firewall.@zone[$z].name)" = wan ]; then
               uci -q del_list firewall.@zone[$z].network=underlay >/dev/null 2>&1 || true
               uci add_list firewall.@zone[$z].network=underlay
           fi
           z=$((z + 1))
       done
       uci commit firewall; fw4 -q reload' >/dev/null
}
firewall_remove_underlay() {
    r 'z=0
       while [ "$z" -lt 8 ]; do
           if [ "$(uci -q get firewall.@zone[$z].name)" = wan ]; then
               uci -q del_list firewall.@zone[$z].network=underlay >/dev/null 2>&1 || true
           fi
           z=$((z + 1))
       done
       uci commit firewall; fw4 -q reload' >/dev/null
}

pppoe_wan_up() {
    r 'ubus call network.interface.wan status' | grep -q '"address": "10\.64\.0\.'
}
pppoe_ipv6_pd() {
    r 'ubus call network.interface.wan6 status' | grep -q '"mask": 60' &&
        r 'ip -6 addr show dev br-lan' | grep -q '2001:db8:100:'
}
lan_has_pd_address() {
    nsx lan ip -6 addr show dev eth0 | grep -q '2001:db8:100:' &&
        nsx lan ip -6 route show default dev eth0 | grep -q .
}
wan_ppp_device() {
    r 'ubus call network.interface.wan status | jsonfilter -e "@.l3_device"' | head -n 1
}

# The ISP side of IPv6 on the PPP link: kea delegates /60s from 2001:db8:100::/48, and a bare RA
# (M and O set, no prefix) every 5 s gives the router its default route, as an ISP's BRAS would;
# kea sends no RA. A new PPP session gets a new ppp device, so both are restarted for it.
isp_ppp_link() { nsx wan ip -o link | awk -F': ' '$2 ~ /^ppp/ {print $1 ":" $2}' | tail -n 1; }
isp_ppp_ll() { nsx wan ip -6 -o addr show dev "$1" | grep -q ' peer '; }
isp_link_changed() { local now; now="$(isp_ppp_link)"; [ -n "$now" ] && [ "$now" != "$1" ]; }
isp_ipv6_start() {
    local dev="$1" name
    for name in kea6 ra; do
        [ -f "$W/$name.pid" ] && kill "$(cat "$W/$name.pid")" 2>/dev/null || true
        rm -f "$W/$name.pid"
    done
    sleep 1
    # pppd gives the link a link-local address of the form "local peer remote". Kea takes the
    # remote one for the interface's own (netlink's IFA_ADDRESS of a point-to-point link) and
    # cannot bind to it; the same local address without the peer works.
    wait_for 20 isp_ppp_ll "$dev" || true
    local line ll peer
    line="$(nsx wan ip -6 -o addr show dev "$dev" | grep ' peer ' | head -n 1)"
    if [ -n "$line" ]; then
        ll="$(sed -n 's/.* inet6 \([^ ]*\) peer \([^ ]*\) .*/\1/p' <<< "$line")"
        peer="$(sed -n 's/.* inet6 \([^ ]*\) peer \([^ ]*\) .*/\2/p' <<< "$line")"
        nsx wan ip -6 addr del "$ll" peer "$peer" dev "$dev"
        nsx wan ip -6 addr add "$ll/64" dev "$dev" nodad
    fi
    nsx wan ip -6 route replace 2001:db8:100::/48 dev "$dev"
    cat > "$W/kea6.json" <<KEA
{
  "Dhcp6": {
    "interfaces-config": { "interfaces": [ "$dev" ] },
    "valid-lifetime": 600,
    "preferred-lifetime": 300,
    "renew-timer": 150,
    "rebind-timer": 300,
    "lease-database": { "type": "memfile", "persist": false },
    "server-id": { "type": "EN", "enterprise-id": 2495, "identifier": "0102", "persist": false },
    "subnet6": [
      {
        "id": 1,
        "subnet": "2001:db8:0:1::/64",
        "interface": "$dev",
        "pd-pools": [
          { "prefix": "2001:db8:100::", "prefix-len": 48, "delegated-len": 60 }
        ]
      }
    ]
  }
}
KEA
    # Kea keeps its PID and logger lock files in /run/kea, which only its packaged service
    # creates; a container has none. Its DUID is set above, so it needs no file in /var/lib/kea.
    mkdir -p /run/kea
    nsx wan kea-dhcp6 -d -c "$W/kea6.json" >> "$W/kea6.log" 2>&1 &
    echo "$!" > "$W/kea6.pid"
    nsx wan python3 -I -c '
import socket, struct, sys, time
idx = socket.if_nametoindex(sys.argv[1])
s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, idx)
ra = struct.pack("!BBHBBHII", 134, 0, 0, 64, 0xC0, 1800, 0, 0)
while True:
    s.sendto(ra, ("ff02::1", 0, 0, idx))
    time.sleep(5)' "$dev" >> "$W/ra.log" 2>&1 &
    echo "$!" > "$W/ra.pid"
}

test_pppoe_group() {
    group_start
    section "PPPoE and IPv6-PD"
    nsx wan ip -6 addr add 2001:db8:200::1/128 dev lo 2>/dev/null || true
    nsx wan iperf3 -s -D -B 198.18.0.1 --pidfile "$W/iperf3.pid"
    cat > "$W/pppoe-server-options" <<OPTIONS
noauth
+ipv6
noipdefault
nodefaultroute
lcp-echo-interval 5
lcp-echo-failure 3
ms-dns 192.0.2.1
mtu 1492
mru 1492
OPTIONS
    nsx wan pppoe-server -I eth0 -L 10.64.0.1 -R 10.64.0.10 -N 1 \
        -S ax3200-qemu-bench -O "$W/pppoe-server-options" -X "$W/pppoe-server.pid" \
        > "$W/pppoe-server.log" 2>&1 || true
    # The router's default PPPoE setup: ipv6 1 on wan, and wan6 as the DHCPv6 client on @wan.
    r "uci set network.wan.proto=pppoe; uci set network.wan.device='$WANDEV'
       uci set network.wan.username=bench; uci set network.wan.password=bench; uci set network.wan.ipv6=1
       uci set network.wan6=interface; uci set network.wan6.device=@wan; uci set network.wan6.proto=dhcpv6
       uci set network.wan6.reqprefix=60; uci set network.wan6.reqaddress=none
       uci commit network; /etc/init.d/network reload" >/dev/null
    if ! wait_for 90 pppoe_wan_up; then
        check "PPPoE WAN is up with the server IPv4 lease" pppoe_wan_up
        info "PPPoE server log: $(tail -n 8 "$W/pppoe-server.log" 2>/dev/null | tr '\n' ' ')"
        wan_dhcp_restore
        group_done PPPoE
        return
    fi
    check "PPPoE WAN is up with the server IPv4 lease" pppoe_wan_up
    local link
    wait_for 20 isp_link_changed "" || true
    link="$(isp_ppp_link)"
    if [ -z "$link" ]; then
        check "PPPoE server created a PPP link for DHCPv6-PD" false
    else
        isp_ipv6_start "${link#*:}"
        wait_for 90 pppoe_ipv6_pd || true
        check "PPPoE WAN receives a delegated /60 and assigns its prefix to br-lan" pppoe_ipv6_pd
        nsx lan sysctl -w net.ipv6.conf.eth0.accept_ra=2 >/dev/null 2>&1 || true
        wait_for 45 lan_has_pd_address || true
        check "LAN client learns a delegated IPv6 address and default route from RA" lan_has_pd_address
        wait_for 30 nsx lan ping -6 -c 1 -W 2 2001:db8:200::1 || true
        check "LAN client reaches the IPv6 internet-side host through PPPoE" \
            nsx lan ping -6 -c 3 -W 2 2001:db8:200::1
    fi
    check "NAT over PPPoE" t_nat
    check "SSH TCP/22 and TCP/80 silent on PPPoE WAN (SSH answers on LAN only)" t_wan_stealth
    check "1492 MTU, fw4 MSS clamp, and short TCP iperf3 transfer over PPPoE" pppoe_mss_iperf
    if [ -n "$link" ]; then
        # ipv6 auto next to wan6 on @wan: ppp6-up must not add wan_6, or two odhcp6c fight over
        # one ubus name and netifd restarts the loser several times a second.
        r "uci set network.wan.ipv6=auto; uci commit network; logger -t qemu-bench ipv6-auto; ifup wan" >/dev/null
        if wait_for 90 isp_link_changed "$link"; then
            link="$(isp_ppp_link)"
            isp_ipv6_start "${link#*:}"
        fi
        wait_for 90 pppoe_wan_up || true
        wait_for 90 pppoe_ipv6_pd || true
        check "ipv6 auto with wan6 on @wan: ppp6-up skips wan_6 and logs why" pppoe_auto_no_wan_6
        check "ipv6 auto with wan6 on @wan: one stable odhcp6c on the PPP device" pppoe_one_odhcp6c
        check "ipv6 auto with wan6 on @wan: the /60 still reaches br-lan" pppoe_ipv6_pd
    fi
    wan_dhcp_restore
    group_done PPPoE
}

pppoe_auto_no_wan_6() {
    r 'logread | sed -n "/qemu-bench: ipv6-auto/,\$p"' | grep -q 'ppp6-up.*not adding wan_6' || {
        echo "no ppp6-up skip message after switching to ipv6 auto"; return 1;
    }
    ! r 'ubus list network.interface.wan_6' >/dev/null 2>&1 || { echo "wan_6 exists"; return 1; }
}
# odhcp6c forks to run its state script (on every RA too), and the child briefly has the same
# command line: count only the processes whose parent is not an odhcp6c.
odhcp6c_pids() {
    r "for p in \$(pgrep -f 'odhcp6c .*$1\$'); do
           pp=\$(sed -n 's/^PPid:[[:space:]]*//p' /proc/\$p/status 2>/dev/null)
           [ \"\$(cat /proc/\$pp/comm 2>/dev/null)\" = odhcp6c ] || echo \$p
       done" | tr '\n' ' '
}
pppoe_one_odhcp6c() {
    local dev pids seen="" _
    dev="$(wan_ppp_device)"
    # Watch for 30 s: two clients, or ubus errors, are the fault that ppp6-up avoids.
    for _ in 1 2 3 4 5 6 7; do
        pids="$(odhcp6c_pids "$dev")"
        seen="$seen [$pids]"
        sleep 5
    done
    # One client, the same one all the time.
    if [ "$(echo "$seen" | tr -d '[]' | tr ' ' '\n' | grep . | sort -u | wc -l)" != 1 ] ||
        r 'logread | sed -n "/qemu-bench: ipv6-auto/,\$p"' | grep -q 'ubus error'; then
        r 'ps w | grep "[o]dhcp6c"; ubus call network.interface dump
           logread | sed -n "/qemu-bench: ipv6-auto/,\$p"' > "$W/odhcp6c-diag.txt" 2>&1
        echo "odhcp6c on $dev every 5 s:$seen (details: odhcp6c-diag.txt)"
        return 1
    fi
}
pppoe_mss_iperf() {
    local dev
    dev="$(wan_ppp_device)"
    [ -n "$dev" ] && [ "$(r "cat /sys/class/net/$dev/mtu")" = 1492 ] || {
        echo "PPP device $dev does not have MTU 1492"; return 1;
    }
    [ "$(r 'uci -q get firewall.@zone[1].mtu_fix')" = 1 ] || {
        echo "WAN firewall zone does not enable mtu_fix"; return 1;
    }
    r 'nft list table inet fw4 | grep -Fq "tcp option maxseg size set rt mtu"' || {
        echo "fw4 MSS clamp rule is missing"; return 1;
    }
    nsx lan iperf3 --connect-timeout 3000 -c 198.18.0.1 -t 3
}

wifi_aps_ready() {
    r 'iw dev | sed -n "/Interface phy0-ap0/,/multicast TXQ/p" | grep -q "type AP"' &&
        r 'iw dev | sed -n "/Interface phy1-ap0/,/multicast TXQ/p" | grep -q "type AP"' &&
        r 'iw dev' | grep -q 'channel 1 (2412 MHz)' &&
        r 'iw dev' | grep -q 'channel 36 (5180 MHz)'
}
wifi_config_valid() {
    r 'set -e
       test "$(uci -q get wireless.radio0.band)" = 2g
       test "$(uci -q get wireless.radio0.channel)" = 1
       test "$(uci -q get wireless.radio0.htmode)" = HT20
       test "$(uci -q get wireless.radio1.band)" = 5g
       test "$(uci -q get wireless.radio1.channel)" = 36
       test "$(uci -q get wireless.radio1.htmode)" = HE80
       test "$(uci -q get wireless.radio0.country)" = PA
       test "$(uci -q get wireless.radio1.country)" = PA
       test "$(uci -q get wireless.default_radio0.disabled)" = 0
       test "$(uci -q get wireless.default_radio1.disabled)" = 0
       test "$(uci -q get wireless.default_radio0.encryption)" = psk2+ccmp
       test "$(uci -q get wireless.default_radio1.encryption)" = sae-mixed
       uci -q get wireless.default_radio0.ssid | grep -q -- -2g-0
       uci -q get wireless.default_radio1.ssid | grep -q -- -5g-1'
}
wifi_acs_presets() {
    r 'set -e
       test "$(uci -q get wireless.radio0.channels)" = 1-11
       test "$(uci -q get wireless.radio0.acs_chan_bias)" = "1:0.6 6:0.6 11:0.6"
       uci -q get wireless.radio0.hostapd_options | grep -q acs_num_scans=2
       test "$(uci -q get wireless.radio1.acs_exclude_dfs)" = 1
       uci -q get wireless.radio1.hostapd_options | grep -q acs_num_scans=1
       uci -q get wireless.radio1.hostapd_options | grep -q min_tx_power=15
       test "$(uci -q get ax3200.defaults.acs)" = 1'
}
test_wifi_group() {
    group_start
    section "Wi-Fi defaults with mac80211_hwsim"
    r 'uci set wireless.radio0.log_level=0; uci set wireless.radio1.log_level=0
       uci set wireless.radio0.band=2g; uci set wireless.radio0.channel=1; uci set wireless.radio0.htmode=HT20
       uci set wireless.radio1.band=5g; uci set wireless.radio1.channel=36; uci set wireless.radio1.htmode=HE80
       uci -q delete wireless.default_radio0.key; uci -q delete wireless.default_radio1.key
       uci commit wireless; sh /rom/etc/uci-defaults/77_wireless' >/dev/null
    check "77_wireless supplies the AX3200 2.4/5 GHz bands, channel, mode, country, SSID and encryption" wifi_config_valid
    # The first boot saw 6 GHz radios, so the ACS presets of 99-custom-settings matched no band
    # and only set their marker. Clear the marker and run the script again with the AX3200 bands;
    # its other once-per-configuration blocks keep their own markers and stay as they are.
    r 'uci -q delete ax3200.defaults.acs; uci commit ax3200; sh /rom/etc/uci-defaults/99-custom-settings' >/dev/null
    check "99-custom-settings ACS presets for the 2.4 and 5 GHz radios" wifi_acs_presets
    r 'wifi reload >/tmp/qemu-bench-wifi-reload.log 2>&1 &' >/dev/null
    wait_for 90 wifi_aps_ready || true
    check "hostapd starts APs on both hwsim radios (2.4 GHz WPA2, 5 GHz SAE-mixed)" wifi_aps_ready
    r 'logread | grep -E "hostapd|netifd: radio[01]" | tail -n 80' | while IFS= read -r line; do
        result "INFO  hostapd: $line"
    done
    group_done Wi-Fi
}

ppp_log() { r 'logread | grep -E "pppd|l2tp|xl2tpd|netifd: (wan|Interface .wan)" | tail -n 25'; }

l2tp_wan_up() { r 'ubus call network.interface.wan status' | grep -q '"address": "10\.65\.0\.'; }
l2tp_modules_loaded() { r 'grep -q "^l2tp_core " /proc/modules && grep -q "^l2tp_ppp " /proc/modules'; }
start_l2tp_server() {
    cat > "$W/xl2tpd-options" <<EOF
require-pap
refuse-chap
refuse-mschap
refuse-mschap-v2
refuse-eap
ms-dns 192.0.2.1
mtu 1400
mru 1400
lcp-echo-interval 5
lcp-echo-failure 3
debug
logfile $W/xl2tpd-pppd.log
EOF
    cat > "$W/xl2tpd.conf" <<EOF
[global]
listen-addr = 192.0.2.1
[lns default]
ip range = 10.65.0.10-10.65.0.10
local ip = 10.65.0.1
require pap = yes
refuse chap = yes
require authentication = yes
pppoptfile = $W/xl2tpd-options
EOF
    : > "$W/xl2tpd-secrets"
    printf 'bench * bench *\n' > /etc/ppp/pap-secrets
    nsx wan xl2tpd -D -c "$W/xl2tpd.conf" -s "$W/xl2tpd-secrets" \
        -p "$W/xl2tpd.pid" -C "$W/xl2tpd.ctl" > "$W/xl2tpd.log" 2>&1 &
    echo "$!" > "$W/xl2tpd-launch.pid"
}
t_l2tp_idle() {
    ! r 'pidof xl2tpd' >/dev/null 2>&1 || { echo "xl2tpd runs at DHCP idle"; return 1; }
    ! r 'grep -qE "^l2tp_(core|ppp) " /proc/modules' || { echo "L2TP module loaded at DHCP idle"; return 1; }
}
t_l2tp_up() {
    wait_for 90 l2tp_wan_up || { ppp_log; return 1; }
    r 'pidof xl2tpd' >/dev/null || { echo "on-demand xl2tpd did not start"; return 1; }
    l2tp_modules_loaded || { echo "L2TP modules did not load on demand"; r 'lsmod'; return 1; }
    r 'logread' | grep -q 'Using l2tp kernel support' || { echo "xl2tpd did not use kernel L2TP support"; return 1; }
}
test_l2tp_group() {
    group_start
    section "L2TP on demand"
    check "DHCP idle: xl2tpd is stopped and L2TP modules are absent" t_l2tp_idle
    start_l2tp_server
    wan_l2tp_configure
    check "L2TP tunnel starts xl2tpd and loads modules on demand" t_l2tp_up
    if l2tp_wan_up; then
        check "NAT over L2TP" t_nat
        check "SSH TCP/22 and TCP/80 silent on L2TP WAN (SSH answers on LAN only)" t_wan_stealth
    fi
    wan_dhcp_restore_tunnel
    info "router xl2tpd after switching WAN back to DHCP: $(r 'pidof xl2tpd || echo stopped'); commit 5fe42f254c changes boot() to idle and starts on demand, but adds no shutdown-on-DHCP behavior"
    group_done L2TP
}

# --- DoH. The image's four https-dns-proxy instances are tested with the image's configuration
# unchanged; the WAN side impersonates the four services. Their eight bootstrap addresses answer
# on lo, a second dnsmasq resolves the four resolver host names, and one RFC 8484 server
# terminates TLS with a bench CA and forwards every query to the ISP's dnsmasq. Two reboot runs
# check feed patch 0005: with it no LAN query goes to the ISP while the router reboots; the
# control removes the patch's shutdown() from the overlay copy of the init script and must show
# the leak, or the check proves nothing.
DOH_BOOTSTRAP="1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 94.140.14.140 94.140.14.141"
DOH_HOSTS="cloudflare-dns.com dns.google dns10.quad9.net unfiltered.adguard-dns.com"
DOH_HOSTPAT="cloudflare-dns\.com|dns\.google|dns10\.quad9\.net|unfiltered\.adguard-dns\.com"

doh_write_certs() {
    cat > "$W/doh-certs.py" <<'PY'
import datetime, sys
from cryptography import x509
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa

W, hosts = sys.argv[1], sys.argv[2:]
now = datetime.datetime.now(datetime.timezone.utc)

def new_key():
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)

def write(path, data):
    with open(path, "wb") as f:
        f.write(data)

ca_key = new_key()
ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "QEMU bench DoH CA")])
ca = (x509.CertificateBuilder()
      .subject_name(ca_name).issuer_name(ca_name).public_key(ca_key.public_key())
      .serial_number(x509.random_serial_number())
      .not_valid_before(now - datetime.timedelta(days=1))
      .not_valid_after(now + datetime.timedelta(days=30))
      .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
      .sign(ca_key, hashes.SHA256()))
srv_key = new_key()
srv = (x509.CertificateBuilder()
       .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, hosts[0])]))
       .issuer_name(ca_name).public_key(srv_key.public_key())
       .serial_number(x509.random_serial_number())
       .not_valid_before(now - datetime.timedelta(days=1))
       .not_valid_after(now + datetime.timedelta(days=30))
       .add_extension(x509.SubjectAlternativeName([x509.DNSName(h) for h in hosts]), critical=False)
       .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
       .sign(ca_key, hashes.SHA256()))
write(W + "/doh-ca.pem", ca.public_bytes(serialization.Encoding.PEM))
write(W + "/doh-server.pem", srv.public_bytes(serialization.Encoding.PEM))
write(W + "/doh-server.key", srv_key.private_bytes(
    serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL,
    serialization.NoEncryption()))
PY
    python3 -I "$W/doh-certs.py" "$W" $DOH_HOSTS
}

doh_write_server() {
    cat > "$W/doh-server.py" <<'PY'
import base64, socket, ssl, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

W = sys.argv[1]
ISP = ("192.0.2.1", 53)
log_lock = threading.Lock()

def qname(msg):
    i, labels = 12, []
    while i < len(msg) and msg[i]:
        labels.append(msg[i + 1:i + 1 + msg[i]].decode("ascii", "replace"))
        i += 1 + msg[i]
    return ".".join(labels)

def forward(msg):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    try:
        s.sendto(msg, ISP)
        return s.recv(65535)
    finally:
        s.close()

class Handler(BaseHTTPRequestHandler):
    # HTTP/1.1 with a Content-Length on every answer; the proxy keeps connections open.
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def answer(self, msg):
        with log_lock:
            with open(W + "/doh.log", "a") as f:
                f.write("%.3f %s %s %s %s\n" % (time.time(), self.client_address[0],
                        self.headers.get("Host", "-"), self.request_version, qname(msg)))
        try:
            reply = forward(msg)
        except OSError:
            self.send_error(504)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/dns-message")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def do_POST(self):
        if urllib.parse.urlparse(self.path).path != "/dns-query":
            self.send_error(404)
            return
        self.answer(self.rfile.read(int(self.headers.get("Content-Length", "0"))))

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        raw = urllib.parse.parse_qs(url.query).get("dns", [""])[0]
        if url.path != "/dns-query" or not raw:
            self.send_error(404)
            return
        try:
            msg = base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4))
        except ValueError:
            self.send_error(400)
            return
        self.answer(msg)

srv = ThreadingHTTPServer(("0.0.0.0", 443), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(W + "/doh-server.pem", W + "/doh-server.key")
ctx.set_alpn_protocols(["http/1.1"])
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PY
}

doh_start_wan() {
    local ip
    for ip in $DOH_BOOTSTRAP; do
        nsx wan ip addr add "$ip/32" dev lo 2>/dev/null || true
    done
    nsx wan dnsmasq --no-resolv --no-hosts --bind-interfaces \
        --listen-address=1.1.1.1 --listen-address=1.0.0.1 \
        --listen-address=8.8.8.8 --listen-address=8.8.4.4 \
        --listen-address=9.9.9.9 --listen-address=149.112.112.112 \
        --listen-address=94.140.14.140 --listen-address=94.140.14.141 \
        --address=/cloudflare-dns.com/1.1.1.1 \
        --address=/dns.google/8.8.8.8 \
        --address=/dns10.quad9.net/9.9.9.9 \
        --address=/unfiltered.adguard-dns.com/94.140.14.140 \
        --local=/#/ --log-queries --log-facility="$W/bootstrap-dns.log" \
        --pid-file="$W/bootstrap-dns.pid"
    nsx wan python3 -I "$W/doh-server.py" "$W" > "$W/doh-server.log" 2>&1 &
    echo "$!" > "$W/doh-server.pid"
}

# the Hosts that answered <name>, as doh.log recorded them
doh_name_hosts() {
    awk -v name="$1" '$5 == name { printf "%s ", $3 }' "$W/doh.log" 2>/dev/null | sed 's/ $//'
}

doh_name_at() { # <name> <host or ERE>: the log has <name> answered with this Host
    grep -qE " ($2) HTTP/[0-9.]+ $1\$" "$W/doh.log" 2>/dev/null
}

# Each instance answers through its own DoH host: the port-to-host mapping of the image's
# configuration is asserted, not just that every port and every host name appeared.
doh_ports_answer() {
    local port expect host
    for port in 5053 5054 5055 5056; do
        case "$port" in
            5053) expect=cloudflare-dns.com ;;
            5054) expect=dns.google ;;
            5055) expect=dns10.quad9.net ;;
            5056) expect=unfiltered.adguard-dns.com ;;
        esac
        [ "$(r "dig +short +time=2 +tries=1 @127.0.0.1 -p $port i$port.probe.bench.example" 2>/dev/null)" = "198.18.0.1" ] ||
            { echo "127.0.0.1#$port did not answer 198.18.0.1"; return 1; }
        host="$(doh_name_hosts "i$port.probe.bench.example" | tr ' ' '\n' | sort -u | tr '\n' ' ' | sed 's/ $//')"
        [ "$host" = "$expect" ] ||
            { echo "port $port (i$port.probe.bench.example) was answered through '$host', expected $expect"; return 1; }
    done
}

doh_hosts_seen() {
    local host
    for host in $DOH_HOSTS; do
        grep -q " $host HTTP/" "$W/doh.log" 2>/dev/null || { echo "no request with Host $host in doh.log"; return 1; }
    done
}

t_doh_lan_query() {
    local name="$1" ip leaked
    nsx wan tcpdump -n -i eth0 -w "$W/doh-lan.pcap" port 53 2>/dev/null &
    echo "$!" > "$W/tcpdump-doh-lan.pid"
    sleep 1
    if ! kill -0 "$(cat "$W/tcpdump-doh-lan.pid")" 2>/dev/null; then
        echo "the capture on the WAN side did not start"
        return 1
    fi
    if [ "$(nsx lan dig +short +time=3 +tries=2 "$name" @192.168.1.1)" != "198.18.0.1" ]; then
        kill "$(cat "$W/tcpdump-doh-lan.pid")" 2>/dev/null
        echo "the LAN client did not get 198.18.0.1 for $name"
        return 1
    fi
    wait_for 30 grep -qF " $name" "$W/doh.log" || true
    if ! grep -qF " $name" "$W/doh.log"; then
        kill "$(cat "$W/tcpdump-doh-lan.pid")" 2>/dev/null
        echo "$name is not in doh.log"
        return 1
    fi
    sleep 1
    kill "$(cat "$W/tcpdump-doh-lan.pid")" 2>/dev/null
    wait "$(cat "$W/tcpdump-doh-lan.pid")" 2>/dev/null || true
    ip="$(wan_addr)"
    leaked="$(tcpdump -r "$W/doh-lan.pcap" -n "src host $ip and dst host 192.0.2.1 and port 53" 2>/dev/null | wc -l)"
    [ "$leaked" -eq 0 ] || { echo "$leaked DNS packets from the router to 192.0.2.1"; return 1; }
}

# A procd jail with its own mount namespace and the host's network binds /etc/resolv.conf when
# it starts, so a service (re)started while dnsmasq is stopped keeps the ISP's resolver file for
# its whole life - the NTP client does, and it retries while its servers do not resolve (the
# bench's ISP answers NXDOMAIN). This stops dnsmasq, restarts the NTP client in that window and
# starts dnsmasq again; right after that no jailed process may see anything but the local
# resolver, and the NTP client is restarted once more with dnsmasq up, so that no instance bound
# to the ISP's file is left for the later captures.
t_doh_jailed_resolver() {
    local line ns
    r '[ "$(uci -q get dhcp.@dnsmasq[0].noresolv)" = 1 ] || { echo "not the noresolv setup"; exit 1; }
       service dnsmasq stop
       sleep 1
       /etc/init.d/sysntpd restart >/dev/null 2>&1
       sleep 2
       service dnsmasq start
       echo "router $(tr "\n" ";" < /tmp/resolv.conf)"
       for u in $(pgrep -f "^/sbin/ujail"); do
           for p in $(grep -l "^PPid:[[:space:]]*$u$" /proc/[0-9]*/status 2>/dev/null | cut -d/ -f3); do
               echo "jail $p $(tr "\n" ";" < /proc/$p/root/etc/resolv.conf 2>/dev/null)"
           done
       done
       /etc/init.d/sysntpd restart >/dev/null 2>&1
       ifup wan' > "$W/doh-jailed.txt" 2>&1 || { cat "$W/doh-jailed.txt"; return 1; }
    wait_for 60 t_wan_dhcp || true
    if ! grep -q '^jail ' "$W/doh-jailed.txt"; then
        echo "no jailed process found"
        return 1
    fi
    while IFS= read -r line; do
        case "$line" in
            "router "*|"jail "*) ;;
            *) continue ;;
        esac
        if ! printf '%s\n' "$line" | grep -q 'nameserver '; then
            echo "no nameserver in: $line"
            return 1
        fi
        for ns in $(printf '%s\n' "$line" | grep -o 'nameserver [^;]*' | awk '{print $2}'); do
            case "$ns" in
                127.0.0.1|::1) ;;
                *) echo "not the local resolver in: $line"; return 1 ;;
            esac
        done
    done < "$W/doh-jailed.txt"
}

doh_reboot_stop() {
    local prefix="$1"
    [ -f "$W/probe-loop-$prefix.pid" ] && kill "$(cat "$W/probe-loop-$prefix.pid")" 2>/dev/null
    [ -f "$W/tcpdump-$prefix.pid" ] && kill "$(cat "$W/tcpdump-$prefix.pid")" 2>/dev/null
    sleep 1
}

doh_reboot_run() { # <prefix> <pcap> <limit-s> <tail-s> <action...>: capture and LAN probe loop
    # across a boot of the router; runs <action> (r reboot, or the updater's ubus call), waits at
    # most <limit-s> for a new boot id, and both stop once a probe of this prefix was answered
    # through DoH after it, plus <tail-s>. The new boot is proven by the kernel boot id, not by
    # SSH answering: sshd stays up for a moment after a reboot command and would report the
    # old boot as the new one. The capture and the loop are started with nsenter directly, so
    # that the pid written to their pid files is the process itself and doh_reboot_stop ends it.
    # Sets DOH_REBOOT_T, DOH_SSH_T, DOH_PROBE_T (epoch seconds).
    local prefix="$1" pcap="$2" limit="$3" tail="$4"
    shift 4
    local old_id new_id t deadline
    nsenter --net="/proc/$(cat "$W/ns-wan.pid")/ns/net" -- \
        tcpdump -n -i eth0 -w "$pcap" port 53 2>/dev/null &
    echo "$!" > "$W/tcpdump-$prefix.pid"
    cat > "$W/probe-loop-$prefix.sh" <<'EOS'
W="$1"; P="$2"; i=0
while :; do
    i=$((i + 1))
    printf '%s %s %s\n' "$(date +%s)" "$i" "$(dig +time=1 +tries=1 +short "$P$i.probe.bench.example" @192.168.1.1 | tr '\n' ' ')" >> "$W/probe-loop-$P.log"
    sleep 1
done
EOS
    nsenter --net="/proc/$(cat "$W/ns-lan.pid")/ns/net" -- \
        sh "$W/probe-loop-$prefix.sh" "$W" "$prefix" &
    echo "$!" > "$W/probe-loop-$prefix.pid"
    sleep 1
    if ! kill -0 "$(cat "$W/tcpdump-$prefix.pid")" 2>/dev/null; then
        echo "the capture on the WAN side did not start"
        doh_reboot_stop "$prefix"
        return 1
    fi
    old_id="$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
    if [ -z "$old_id" ]; then
        echo "could not read the boot id before the reboot"
        doh_reboot_stop "$prefix"
        return 1
    fi
    DOH_REBOOT_T="$(date +%s)"
    "$@" >/dev/null 2>&1 || true
    new_id=""
    deadline=$(( $(date +%s) + limit ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        new_id="$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
        [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] && break
        sleep 3
    done
    if [ -z "$new_id" ] || [ "$new_id" = "$old_id" ]; then
        echo "the router did not come back with a new boot id within $limit s"
        doh_reboot_stop "$prefix"
        return 1
    fi
    DOH_SSH_T="$(date +%s)"
    # A probe answered after the new boot's SSH answer, not just after the reboot command:
    # between the command and the shutdown the old boot still answers (and can still answer
    # a probe through DoH).
    t="" i=0
    while [ "$i" -lt 30 ]; do
        i=$((i + 1))
        t="$(awk -v t0="$DOH_SSH_T" -v re="^${prefix}[0-9]+\\.probe\\.bench\\.example\$" \
            '($1 + 0) > (t0 + 0) && $5 ~ re { print $1; exit }' "$W/doh.log" 2>/dev/null)"
        [ -n "$t" ] && break
        sleep 2
    done
    sleep "$tail"
    doh_reboot_stop "$prefix"
    [ -n "$t" ] || { echo "no $prefix probe was answered through DoH after the reboot"; return 1; }
    DOH_PROBE_T="$t"
}

doh_leak_analysis() { # <pcap> <router-ip> <lan-probe-prefix> <report file>: the DNS packets from
    # the router to the ISP, told apart by their query name. A query for a LAN probe of the run
    # (<prefix>N.probe.bench.example) is dnsmasq forwarding a LAN query to the ISP: the leak that
    # feed patch 0005 prevents, a failure. Any other name is the router's own lookup, which goes
    # to the ISP while dnsmasq is stopped (its init script links /tmp/resolv.conf to
    # resolv.conf.auto then, noresolv included); it is reported, not failed. Writes the own
    # lookups and the LAN probe queries (count, window, names) to the report file. Also requires
    # every bootstrap query to ask for one of the four resolver host names; sets DOH_BOOTSTRAP_N.
    local pcap="$1" ip="$2" prefix="$3" report="$4"
    local leaked line name boot bad=0 first="" last=""
    local -a lan=() own=()
    [ -s "$pcap" ] || { echo "no capture at $pcap"; return 1; }
    leaked="$(tcpdump -r "$pcap" -n -tt "src host $ip and dst host 192.0.2.1 and port 53" 2>/dev/null)"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        name="$(printf '%s\n' "$line" | awk '{ for (i = 1; i < NF; i++) if ($i ~ /^[A-Za-z0-9]+\?$/) { n = $(i + 1); sub(/\.$/, "", n); print n; exit } }')"
        [ -n "$name" ] || continue
        case "$name" in
            ${prefix}[0-9]*.probe.bench.example)
                lan+=("$name")
                [ -n "$first" ] || first="$(printf '%s\n' "$line" | awk '{print $1}')"
                last="$(printf '%s\n' "$line" | awk '{print $1}')" ;;
            *) own+=("$name") ;;
        esac
    done <<< "$leaked"
    {
        if [ "${#own[@]}" -gt 0 ]; then
            printf 'own lookups of the router: %s (%s)\n' "${#own[@]}" \
                "$(printf '%s\n' "${own[@]}" | sort -u | tr '\n' ' ' | sed 's/ $//')"
        else
            printf 'own lookups of the router: none\n'
        fi
        if [ "${#lan[@]}" -gt 0 ]; then
            printf 'LAN probe queries at the ISP: %s over %.0f s (%s)\n' "${#lan[@]}" \
                "$(awk -v a="$first" -v b="$last" 'BEGIN{print b - a}')" \
                "$(printf '%s\n' "${lan[@]}" | sort -u | tr '\n' ' ' | sed 's/ $//')"
        else
            printf 'LAN probe queries at the ISP: 0\n'
        fi
    } >> "$report"
    boot="$(tcpdump -r "$pcap" -n udp 2>/dev/null | grep -E " > (1\.1\.1\.1|1\.0\.0\.1|8\.8\.8\.8|8\.8\.4\.4|9\.9\.9\.9|149\.112\.112\.112|94\.140\.14\.140|94\.140\.14\.141)\.53:")"
    [ -n "$boot" ] || { echo "no bootstrap DNS query in the capture"; return 1; }
    DOH_BOOTSTRAP_N="$(printf '%s\n' "$boot" | wc -l)"
    while IFS= read -r line; do
        printf '%s\n' "$line" | grep -qE " (A|AAAA|HTTPS)\? (${DOH_HOSTPAT})\." ||
            { bad=$((bad + 1)); echo "unexpected bootstrap query: $line"; }
    done <<< "$boot"
    [ "$bad" -eq 0 ] || return 1
    [ "${#lan[@]}" -eq 0 ] || { echo "LAN probe queries reached the ISP: ${lan[*]}"; return 1; }
}

t_doh_leak_0005() {
    local own
    doh_reboot_run leak "$W/leak-0005.pcap" 300 20 r reboot || return 1
    doh_leak_analysis "$W/leak-0005.pcap" "$(wan_addr)" leak "$W/doh-leak-own.txt" || return 1
    own="$(sed -n 's/^own lookups of the router: \([0-9][0-9]*\).*/\1/p' "$W/doh-leak-own.txt")"
    [ "${own:-0}" -eq 0 ] ||
        { echo "the router's own lookups reached the ISP: $(grep '^own lookups' "$W/doh-leak-own.txt")"; return 1; }
    {
        printf '0005: no LAN query and no own lookup at the ISP across the reboot\n'
        printf '0005: %s bootstrap DNS queries, all for the four resolver host names\n' "$DOH_BOOTSTRAP_N"
        printf '0005: first SSH answer %s s after the reboot; first probe answered through DoH %s s later\n' \
            "$((DOH_SSH_T - DOH_REBOOT_T))" "$(( ${DOH_PROBE_T%.*} - DOH_SSH_T ))"
    } > "$W/doh-leak.txt"
}

t_doh_control() {
    local rc=0 ip lan
    r 'sed -i "/^shutdown() {/,/^}/d" /etc/init.d/https-dns-proxy
       ! grep -q "^shutdown()" /etc/init.d/https-dns-proxy' ||
        { echo "could not remove shutdown() from the overlay copy of the init script"; return 1; }
    if doh_reboot_run control "$W/leak-control.pcap" 300 20 r reboot; then
        ip="$(wan_addr)"
        doh_leak_analysis "$W/leak-control.pcap" "$ip" control "$W/doh-control-own.txt" || true
        lan="$(sed -n 's/^LAN probe queries at the ISP: \([0-9][0-9]*\).*/\1/p' "$W/doh-control-own.txt")"
        if [ "${lan:-0}" -gt 0 ]; then
            printf 'control: %s LAN probe queries reached the ISP: the leak that 0005 prevents is shown\n' \
                "$lan" > "$W/doh-control.txt"
        else
            echo "the control without 0005 shows no LAN query at the ISP: the leak check proves nothing"
            rc=1
        fi
    else
        rc=1
    fi
    r 'cp /rom/etc/init.d/https-dns-proxy /etc/init.d/https-dns-proxy
       cmp /rom/etc/init.d/https-dns-proxy /etc/init.d/https-dns-proxy' ||
        { echo "the init script was not restored to the /rom version"; rc=1; }
    return "$rc"
}

# The failover check cuts the Cloudflare and Google services off for open connections too: their
# addresses leave lo, and an nft rule on the WAN namespace's input hook drops every packet of the
# proxies' open TLS connections to them. A probe must first have been answered through one of the
# two (the upstream dnsmasq used then); after the cut no request may carry their Host, and a
# probe must be answered through Quad9 or AdGuard within 60 s. The rule is removed on every path
# and its absence is checked; then a probe must be answered again.
doh_cut_addrs="1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4"

doh_cut_on() {
    local ip
    for ip in $doh_cut_addrs; do
        nsx wan ip addr del "$ip/32" dev lo 2>/dev/null || true
    done
    nsx wan nft add table ip benchcut || return 1
    nsx wan nft add chain ip benchcut input '{ type filter hook input priority 0 ; }' || return 1
    for ip in $doh_cut_addrs; do
        nsx wan nft add rule ip benchcut input ip daddr "$ip" drop || return 1
    done
}

doh_cut_off() {
    local ip
    nsx wan nft delete table ip benchcut 2>/dev/null || true
    for ip in $doh_cut_addrs; do
        nsx wan ip addr add "$ip/32" dev lo 2>/dev/null || true
    done
}

doh_cut_gone() {
    ! nsx wan nft list tables 2>/dev/null | grep -qx 'table ip benchcut'
}

t_doh_failover() {
    local i=0 name hosts start cut_ts elapsed failed=0 answer=""
    start="$(date +%s)"
    while [ "$(( $(date +%s) - start ))" -lt 60 ]; do
        i=$((i + 1))
        name="prefail$i.probe.bench.example"
        if [ "$(nsx lan dig +short +time=1 +tries=1 "$name" @192.168.1.1)" = "198.18.0.1" ] &&
            doh_name_at "$name" 'cloudflare-dns\.com|dns\.google'; then
            hosts="$(doh_name_hosts "$name")"
            break
        fi
        sleep 2
    done
    if [ -z "$hosts" ]; then
        echo "no probe was answered through cloudflare-dns.com or dns.google before the cut, so there is no failover to test"
        return 1
    fi
    printf 'precondition: %s was answered through %s\n' "$name" "$hosts" > "$W/doh-failover.txt"
    if ! doh_cut_on; then
        echo "could not cut the four addresses off"
        doh_cut_off
        return 1
    fi
    sleep 3
    cut_ts="$(date +%s)"
    while [ "$(( $(date +%s) - cut_ts ))" -lt 60 ]; do
        i=$((i + 1))
        name="failover$i.probe.bench.example"
        if [ "$(nsx lan dig +short +time=1 +tries=1 "$name" @192.168.1.1)" = "198.18.0.1" ] &&
            doh_name_at "$name" 'dns10\.quad9\.net|unfiltered\.adguard-dns\.com'; then
            answer="$name"
            break
        fi
        failed=$((failed + 1))
        sleep 2
    done
    elapsed="$(( $(date +%s) - cut_ts ))"
    if awk -v t0="$cut_ts" '($1 + 0) > t0 && ($3 == "cloudflare-dns.com" || $3 == "dns.google") { found = 1 } END { exit !found }' "$W/doh.log"; then
        echo "a request reached cloudflare-dns.com or dns.google during the cut:"
        awk -v t0="$cut_ts" '($1 + 0) > t0 && ($3 == "cloudflare-dns.com" || $3 == "dns.google")' "$W/doh.log" | head -n 3
        doh_cut_off
        return 1
    fi
    doh_cut_off
    doh_cut_gone || { echo "the cut rules did not go away"; return 1; }
    if [ -z "$answer" ]; then
        echo "no probe resolved through the remaining DoH hosts within 60 s after the cut"
        return 1
    fi
    printf 'after the cut: %s was answered through %s %s s after it; %s probes unanswered in between\n' \
        "$answer" "$(doh_name_hosts "$answer")" "$elapsed" "$failed" >> "$W/doh-failover.txt"
    # all four services answer again, so the next group starts with them
    i=0
    while [ "$i" -lt 15 ]; do
        i=$((i + 1))
        name="postcut$i.probe.bench.example"
        if [ "$(nsx lan dig +short +time=1 +tries=1 "$name" @192.168.1.1)" = "198.18.0.1" ]; then
            printf 'after the cut was removed: %s was answered again\n' "$name" >> "$W/doh-failover.txt"
            return 0
        fi
        sleep 2
    done
    echo "no probe was answered after the cut was removed"
    return 1
}

test_doh_group() {
    local line
    group_start
    section "DoH and the reboot leak"
    doh_write_certs
    doh_write_server
    doh_start_wan
    r 'cat > /etc/bench-ca.pem' < "$W/doh-ca.pem"
    r 'uci set https-dns-proxy.config.ca_certs_file=/etc/bench-ca.pem
       uci commit https-dns-proxy
       grep -qxF /etc/bench-ca.pem /etc/sysupgrade.conf 2>/dev/null || echo /etc/bench-ca.pem >> /etc/sysupgrade.conf
       /etc/init.d/https-dns-proxy restart' >/dev/null
    wait_for 120 doh_ports_answer || true
    check "all four https-dns-proxy instances answer through their own DoH host" doh_ports_answer
    check "doh.log shows the four resolver host names" doh_hosts_seen
    info "DoH requests by host and HTTP version: $(awk '{print $3, $4}' "$W/doh.log" | sort | uniq -c | awk '{$1=$1; print}' | tr '\n' ';')"
    DOH_LAN_NAME="lan$(date +%s).probe.bench.example"
    check "a LAN client resolves through DoH and no plain DNS packet leaves for the ISP" \
        t_doh_lan_query "$DOH_LAN_NAME"
    check "a service restarted while dnsmasq is stopped sees only the local resolver" t_doh_jailed_resolver
    if [ -f "$W/doh-jailed.txt" ]; then while IFS= read -r line; do info "jailed resolver: $line"; done < "$W/doh-jailed.txt"; fi
    check "reboot with 0005: no LAN query and no own lookup at the ISP, bootstrap queries only for the four hosts, DoH answers again" \
        t_doh_leak_0005
    if [ -f "$W/doh-leak.txt" ]; then while IFS= read -r line; do info "$line"; done < "$W/doh-leak.txt"; fi
    if [ -f "$W/doh-leak-own.txt" ]; then while IFS= read -r line; do info "0005 capture: $line"; done < "$W/doh-leak-own.txt"; fi
    check "control without 0005: the reboot leaks LAN queries to the ISP" t_doh_control
    if [ -f "$W/doh-control.txt" ]; then while IFS= read -r line; do info "$line"; done < "$W/doh-control.txt"; fi
    if [ -f "$W/doh-control-own.txt" ]; then while IFS= read -r line; do info "control capture: $line"; done < "$W/doh-control-own.txt"; fi
    check "with Cloudflare and Google cut off, no request reaches them and a probe resolves through Quad9 or AdGuard within 60 s" \
        t_doh_failover
    if [ -f "$W/doh-failover.txt" ]; then while IFS= read -r line; do info "$line"; done < "$W/doh-failover.txt"; fi
    group_done DoH
}

# --- The updater (luci-app-fwupdate) with Keep my packages, and sysupgrade with kept settings on
# the UEFI image. The twin must carry a release tag (AX3200_RELEASE on the build); with an empty
# RELEASE in /etc/ax3200_release the group skips. The release server and the build's package
# repositories run on the internet host of the WAN namespace: the router plays the previous
# release r98, the server offers this image as r99. The flash keeps the settings; after it the
# router installs the user's packages again from the served repository and restarts once more.
# The group needs the doh group's CA and servers for the leak capture of the flash: run it after.
FWU_TAG="v25.12.6-ax3200-r99"
FWU_PREV="v25.12.6-ax3200-r98"
# the release of the twin that --prev-image brings, and the one the group downgrade returns to
DG_TAG="v25.12.6-ax3200-r16"
# set by the update group when it ends with the router on FWU_TAG and the packages restored:
# only then does the group downgrade make sense
FWU_UPDATE_DONE=0
FWU_IMG="bin/targets/armsr/armv8/openwrt-armsr-armv8-generic-squashfs-combined-efi.img.gz"
FWU_SRV="$W/fwu-srv"
FWU_URL="http://198.18.0.1:8080"
FWU_REPO_URLS=""

# The bench runs as root; git refuses a tree of another owner without this
bench_git() { GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*' "$@"; }

fwu_json() { # <file on the router> <python expression of s>
    r "cat $1" | python3 -c 'import json, sys
try:
    s = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not eval("(" + sys.argv[1] + ")"):
    print(json.dumps(s)[:600])
    sys.exit(1)' "$2"
}

fwu_release() { # <tag> <out>: the release.json that the workflow script would publish for <tag>
    local img
    img="$FWU_SRV/releases/download/$1/$(basename "$FWU_IMG")"
    mkdir -p "$(dirname "$img")"
    ln -sfn "$PWD/$FWU_IMG" "$img"
    bench_git python3 .github/scripts/fwupdate-release-json.py --id ax3200 --tag "$1" \
        --commit "$(bench_git git rev-parse HEAD)" --repo-url "$FWU_URL" --image "$img" > "$2"
}

fwu_repos() { # serve every packages.adb of this build under $FWU_URL/repo/repo<N>/
    mkdir -p "$FWU_SRV/repo"
    local i=0 d
    for d in bin/targets/armsr/armv8/packages bin/packages/aarch64_generic/*/; do
        [ -f "$d/packages.adb" ] || continue
        ln -sfn "$PWD/${d%/}" "$FWU_SRV/repo/repo$i"
        FWU_REPO_URLS="$FWU_REPO_URLS $FWU_URL/repo/repo$i/packages.adb"
        i=$((i + 1))
    done
    [ "$i" -gt 0 ]
}

fwu_prev_serve() { # --prev-image: serve the earlier release's twin next to release.json
    [ -n "$PREV_IMAGE" ] || return 0
    mkdir -p "$FWU_SRV/prev"
    ln -sfn "$PREV_IMAGE" "$FWU_SRV/prev/$(basename "$PREV_IMAGE")"
}

fwu_serve() {
    nsx wan python3 -m http.server 8080 --bind 198.18.0.1 --directory "$FWU_SRV" \
        >> "$W/fwu-srv.log" 2>&1 &
    echo "$!" > "$W/fwu-srv.pid"
    fwu_up() { r "curl -fsS -o /dev/null $FWU_URL/release.json"; }
    wait_for 20 fwu_up
}

fwu_stop() {
    [ -f "$W/fwu-srv.pid" ] && kill "$(cat "$W/fwu-srv.pid")" 2>/dev/null
    rm -f "$W/fwu-srv.pid"
}

t_fwu_setup() { # the router plays r98 and reads the served package repositories
    r 'sh -s' <<EOS || return 1
grep -E "^(REPO|COMMIT)=" /etc/ax3200_release > /tmp/fwu-release.new
{ echo "RELEASE='$FWU_PREV'"; cat /tmp/fwu-release.new; } > /etc/ax3200_release
rm -f /tmp/fwu-release.new
EOS
    r "uci set fwupdate.settings.url='$FWU_URL/release.json'; uci commit fwupdate" || return 1
    r 'cat > /etc/apk/repositories.d/customfeeds.list' < <(printf '%s\n' $FWU_REPO_URLS) || return 1
    r ': > /etc/apk/repositories.d/distfeeds.list
       apk update' | grep -q 'OK: [1-9][0-9]* distinct packages available'
}

t_fwu_user_changes() {
    # luci-app-wol with its Russian translation: apk del of the app alone leaves the
    # translation (which depends on it) in the world, and the restore could not remove the app
    # while a kept package requires it
    r 'apk add kmod-dummy tree && apk del luci-app-wol luci-i18n-wol-ru' || return 1
    r '/usr/libexec/fwupdate-packages list' > "$W/fwu-list.json" || return 1
    python3 - "$W/fwu-list.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
added = {a["name"] for a in d["added"]}
removed = set(d["removed"])
if not ({"kmod-dummy", "tree"} <= added and {"luci-app-wol", "luci-i18n-wol-ru"} <= removed):
    print(json.dumps(d)[:600])
    sys.exit(1)
PY
}

fwu_user_settings() { # the user's settings of step 5, and the snapshot to compare against
    r 'uci set network.globals.packet_steering=0
       uci set watchcat.@watchcat[0].period=5m
       uci set system.@system[0].hostname=qemu-bench-update
       for s in $(uci show https-dns-proxy | sed -n "s/^https-dns-proxy\.\([^.=]*\)\.resolver_url=.*adguard-dns.*/\1/p"); do
           uci delete "https-dns-proxy.$s"
       done
       for c in network system watchcat https-dns-proxy; do uci commit "$c"; done
       /etc/init.d/https-dns-proxy restart' >/dev/null || return 1
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done' > "$W/fwu-uci-before.txt"
}

t_fwu_check() {
    r '/usr/libexec/fwupdate check' || return 1
    fwu_json /tmp/fwupdate/status.json \
        "s['update'] is True and s['latest']['tag'] == '$FWU_TAG' and s['method'] == 'auto' and s['error'] is None"
}

t_fwu_download() {
    local sum expect
    r '/usr/libexec/fwupdate download' || return 1
    fwu_json /tmp/fwupdate/download.json \
        "s['state'] == 'ready' and s['valid'] is True and s['tag'] == '$FWU_TAG'" || return 1
    sum="$(r 'sha256sum /tmp/fwupdate/firmware.bin' | cut -d' ' -f1)"
    expect="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["sysupgrade"]["sha256"])' "$FWU_SRV/release.json")"
    [ "$sum" = "$expect" ] || { echo "firmware.bin has sha256 $sum, release.json says $expect"; return 1; }
}

t_fwu_checksum() {
    local rc=0
    python3 - "$FWU_SRV/release.json" <<'PY' || return 1
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["sysupgrade"]["sha256"] = "0" * 64
with open(p, "w") as f:
    json.dump(d, f, indent=1)
PY
    r '/usr/libexec/fwupdate download' || rc=$?
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || return 1
    [ "$rc" = 1 ] || { echo "download exited $rc, expected 1"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['error'] == 'checksum'" || return 1
    ! r 'test -e /tmp/fwupdate/firmware.bin' >/dev/null 2>&1 ||
        { echo "firmware.bin stayed after the checksum error"; return 1; }
}

t_fwu_changed() {
    local rc=0
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || return 1
    r '/usr/libexec/fwupdate check' || return 1
    fwu_release "v25.12.6-ax3200-r100" "$FWU_SRV/release-r100.json" || return 1
    cp "$FWU_SRV/release-r100.json" "$FWU_SRV/release.json" || return 1
    r '/usr/libexec/fwupdate download' || rc=$?
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || return 1
    [ "$rc" = 1 ] || { echo "download exited $rc, expected 1"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['error'] == 'changed'" || return 1
}

t_fwu_download_again() {
    r '/usr/libexec/fwupdate check' || return 1
    t_fwu_download
}

t_fwu_flash() {
    fwu_json /tmp/fwupdate/status.json "s['latest']['tag'] == '$FWU_TAG'" || { echo "the status does not offer $FWU_TAG"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready'" || { echo "no ready download"; return 1; }
    doh_reboot_run flash "$W/leak-sysupgrade.pcap" 600 2 \
        r 'ubus call luci.fwupdate upgrade "{\"keep\":true,\"packages\":true}"' || return 1
    printf 'flash: the guest wrote the image and answered SSH again %s s after the upgrade call; first probe through DoH %s s later\n' \
        "$((DOH_SSH_T - DOH_REBOOT_T))" "$(( ${DOH_PROBE_T%.*} - DOH_SSH_T ))" > "$W/fwu-flash.txt"
}

t_fwu_after() {
    r 'grep -q "^RELEASE=.v25.12.6-ax3200-r99.$" /etc/ax3200_release' ||
        { echo "/etc/ax3200_release does not say $FWU_TAG: $(r cat /etc/ax3200_release)"; return 1; }
    [ -z "$(r 'find /etc/uci-defaults -maxdepth 1 -type f -print')" ] ||
        { echo "the first-boot scripts did not finish: $(r 'ls /etc/uci-defaults')"; return 1; }
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done' > "$W/fwu-uci-after.txt" || return 1
    cmp -s "$W/fwu-uci-before.txt" "$W/fwu-uci-after.txt" ||
        { echo "the settings changed across the flash:"; diff -u "$W/fwu-uci-before.txt" "$W/fwu-uci-after.txt" | head -n 20; return 1; }
    fwu_json /etc/fwupdate/restore.json "(s['state'] in ('pending', 'waiting')) and s['target'] == '$FWU_TAG'" ||
        { echo "restore.json: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"; return 1; }
}

t_fwu_restore() { # the image's distfeeds cannot answer here: empty them, retry, wait for the end
    local old_id new_id st deadline
    old_id="$(r 'cat /proc/sys/kernel/random/boot_id')"
    r ': > /etc/apk/repositories.d/distfeeds.list
       /usr/libexec/fwupdate-packages retry' || return 1
    st=""
    deadline=$(( $(date +%s) + 300 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        st="$(r '/usr/libexec/fwupdate-packages status' 2>/dev/null)"
        if printf '%s' "$st" | grep -q '"state": *"failed"'; then
            echo "the restore failed: $st"
            return 1
        fi
        printf '%s' "$st" | grep -q '"state": *"done"' && break
        sleep 5
    done
    printf '%s' "$st" | grep -q '"state": *"done"' ||
        { echo "the restore did not finish within 300 s: $st"; return 1; }
    new_id=""
    deadline=$(( $(date +%s) + 300 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        new_id="$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
        [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] && break
        sleep 3
    done
    [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] ||
        { echo "the router did not restart after the restore"; return 1; }
}

t_fwu_restored() {
    r 'apk info -e kmod-dummy >/dev/null && apk info -e tree >/dev/null' ||
        { echo "kmod-dummy or tree is not installed: $(r 'apk info -e kmod-dummy tree' 2>&1)"; return 1; }
    r 'modprobe dummy && grep -q "^dummy " /proc/modules' ||
        { echo "modprobe dummy failed: $(r 'modprobe dummy' 2>&1)"; return 1; }
    if r 'apk info -e luci-app-wol >/dev/null || apk info -e luci-i18n-wol-ru >/dev/null' >/dev/null 2>&1; then
        echo "luci-app-wol or its translation is installed again; restore.json: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"
        return 1
    fi
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" ||
        { echo "restore.json: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"; return 1; }
}

t_fwu_no_leak() {
    local own
    [ -s "$W/leak-sysupgrade.pcap" ] || { echo "no capture at $W/leak-sysupgrade.pcap"; return 1; }
    doh_leak_analysis "$W/leak-sysupgrade.pcap" "$(wan_addr)" flash "$W/doh-flash-own.txt" || return 1
    own="$(sed -n 's/^own lookups of the router: \([0-9][0-9]*\).*/\1/p' "$W/doh-flash-own.txt")"
    [ "${own:-0}" -eq 0 ] ||
        { echo "the router's own lookups reached the ISP: $(grep '^own lookups' "$W/doh-flash-own.txt")"; return 1; }
}

test_update_group() {
    local rel line out f0
    group_start
    f0="$FAILS"
    section "The updater, Keep my packages, sysupgrade"
    rel="$(r 'sed -n "s/^RELEASE=.//p" /etc/ax3200_release' 2>/dev/null | tr -d "'")"
    if [ -z "$rel" ]; then
        skip "the updater, Keep my packages and sysupgrade" "this twin has no release tag; build it with AX3200_RELEASE=$FWU_TAG"
        group_done Update
        return
    fi
    if [ "$rel" != "$FWU_TAG" ]; then
        skip "the updater, Keep my packages and sysupgrade" "the twin is release '$rel'; the group plays $FWU_PREV and needs the twin built as $FWU_TAG"
        group_done Update
        return
    fi
    if ! fwu_repos || ! fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || ! fwu_prev_serve || ! fwu_serve; then
        result "FAIL  the release server with release.json and the package repositories starts"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Update
        return
    fi
    result "PASS  the release server with release.json and the package repositories starts"
    if out="$(t_fwu_setup 2>&1)"; then
        result "PASS  the router plays $FWU_PREV and apk reads the served repositories"
    else
        result "FAIL  the router plays $FWU_PREV and apk reads the served repositories"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Update
        return
    fi
    check "fwupdate-packages list: kmod-dummy and tree added, luci-app-wol and its ru translation removed" t_fwu_user_changes
    if out="$(fwu_user_settings 2>&1)"; then
        :
    else
        result "FAIL  the user's settings are written"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Update
        return
    fi
    check "fwupdate check: $FWU_TAG is offered with method auto" t_fwu_check
    check "fwupdate download: the image is ready and its SHA256 matches release.json" t_fwu_download
    check "a wrong SHA256 in release.json fails with checksum and leaves no image" t_fwu_checksum
    check "a release.json that changes between check and download fails with changed" t_fwu_changed
    check "check and download again after the error cases" t_fwu_download_again
    if t_fwu_flash; then
        result "PASS  sysupgrade with kept settings: the guest writes the image and boots the new release"
    else
        result "FAIL  sysupgrade with kept settings: the guest writes the image and boots the new release"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Update
        return
    fi
    if [ -f "$W/fwu-flash.txt" ]; then while IFS= read -r line; do info "$line"; done < "$W/fwu-flash.txt"; fi
    check "after the flash: $FWU_TAG from /rom, the defaults ran, the settings survived, a restore waits" t_fwu_after
    r 'sh -s' <<'EOS' > "$W/fwu-before-restore.txt" 2>&1
echo "world luci-app-wol lines: $(grep -c '^luci-app-wol$' /etc/apk/world)"
echo "installed: $(apk info -e luci-app-wol >/dev/null 2>&1 && echo yes || echo no)"
echo "packages.json: $(head -c 400 /etc/fwupdate/packages.json)"
EOS
    if [ -s "$W/fwu-before-restore.txt" ]; then
        while IFS= read -r line; do info "before the restore: $line"; done < "$W/fwu-before-restore.txt"
    fi
    check "the packages are restored from the served repository and the router restarts" t_fwu_restore
    check "kmod-dummy, tree and the finished restore; luci-app-wol stays removed" t_fwu_restored
    check "no DNS lookup of the router reaches the ISP across the flash" t_fwu_no_leak
    if [ -f "$W/doh-flash-own.txt" ]; then while IFS= read -r line; do info "flash capture: $line"; done < "$W/doh-flash-own.txt"; fi
    [ "$FAILS" -eq "$f0" ] && FWU_UPDATE_DONE=1
    fwu_stop
    group_done Update
}

# --- UI mode (--ui): instead of the checks, keep the twin up with the release server, as the
# update group leaves it, and forward the guest's LuCI to TCP 127.0.0.1:18080 of the bench's own
# (the container's) network namespace, so the page opens in a browser through a tunnel. $W/ui.txt
# says how to run a guest command, serve release.json for another tag and stop the session.
ui_guest_helper() {
    cat > "$W/ui-guest.sh" <<EOF
#!/bin/sh
# Run a command in the QEMU guest as root, from the bench's container and checkout root:
#   sh tmp/qemu-bench/ui-guest.sh '<guest command>'
exec nsenter --net="/proc/\$(cat "$W/ns-lan.pid")/ns/net" -- \\
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \\
        -o BatchMode=yes -o ConnectTimeout=5 root@192.168.1.1 "\$@"
EOF
    chmod 755 "$W/ui-guest.sh"
    cat > "$W/ui-release.sh" <<EOF
#!/bin/sh
# Write a release tag for the update page; the bench writes release.json for it with its own
# fwu_release. In the bench's container, from the checkout root:
#   sh tmp/qemu-bench/ui-release.sh <tag>
[ -n "\$1" ] || { echo "usage: ui-release.sh <release tag>" >&2; exit 1; }
printf '%s\n' "\$1" > "$W/ui-tag"
EOF
    chmod 755 "$W/ui-release.sh"
}

ui_forward() {
    # The listener is in the bench's namespace; each connection enters the LAN namespace and
    # connects to the guest's LuCI. The single quotes around the command survive into socat's
    # address parser, which splits its parameters at unquoted spaces.
    socat TCP-LISTEN:18080,bind=127.0.0.1,reuseaddr,fork \
        "EXEC:'nsenter --net=/proc/$(cat "$W/ns-lan.pid")/ns/net -- socat STDIO TCP:192.168.1.1:80'" \
        >> "$W/ui-socat.log" 2>&1 &
    echo "$!" > "$W/ui-socat.pid"
    sleep 1
    kill -0 "$(cat "$W/ui-socat.pid")" 2>/dev/null
}

ui_run() {
    local deadline now tag out
    section "UI mode"
    if ! fwu_repos || ! fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || ! fwu_serve; then
        result "FAIL  the release server with release.json and the package repositories starts"
        FAILS=$((FAILS + 1))
        fwu_stop
        return 1
    fi
    result "PASS  the release server with release.json and the package repositories starts"
    if out="$(t_fwu_setup 2>&1)"; then
        result "PASS  the router plays $FWU_PREV and apk reads the served repositories"
    else
        result "FAIL  the router plays $FWU_PREV and apk reads the served repositories"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        return 1
    fi
    if out="$(r '/usr/libexec/fwupdate check' 2>&1)"; then
        result "PASS  fwupdate check in the guest; the update page offers $FWU_TAG"
    else
        result "FAIL  fwupdate check in the guest"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        return 1
    fi
    ui_guest_helper
    if ! ui_forward; then
        result "FAIL  the LuCI forwarder on 127.0.0.1:18080 starts"
        FAILS=$((FAILS + 1))
        fwu_stop
        return 1
    fi
    result "PASS  the LuCI forwarder listens on TCP 127.0.0.1:18080 of the bench's network namespace"
    deadline=$(( $(date +%s) + UI_MINUTES * 60 ))
    cat > "$W/ui.txt" <<EOF
QEMU bench UI mode: the twin is up with its release server; its LuCI is forwarded.

  LuCI:  http://127.0.0.1:18080/cgi-bin/luci — login root with an empty password.
         That is TCP 127.0.0.1:18080 of the bench's own (the container's) network namespace;
         from another machine reach it through a tunnel to this port.

  Until: ${UI_MINUTES} minutes ($(date -u -d "@$deadline" '+%F %T') UTC), or until ui.stop appears.

  Commands in the bench's container, from the checkout root:
      sh tmp/qemu-bench/ui-guest.sh '<guest command>'   # run <command> in the guest as root
      sh tmp/qemu-bench/ui-release.sh <tag>             # write release.json for another tag
      touch tmp/qemu-bench/ui.stop                      # end the session

  Release server: ${FWU_URL} serves tmp/qemu-bench/fwu-srv; the released file is
      tmp/qemu-bench/fwu-srv/release.json   (now $FWU_TAG; the router plays $FWU_PREV)
EOF
    while :; do
        [ -e "$W/ui.stop" ] && break
        now="$(date +%s)"
        [ "$now" -ge "$deadline" ] && break
        if [ -s "$W/ui-tag" ]; then
            tag="$(tr -d ' \t\r\n' < "$W/ui-tag")"
            rm -f "$W/ui-tag"
            case "$tag" in
                ''|*[!A-Za-z0-9._-]*)
                    result "INFO  ui: ignored the release request '$tag'" ;;
                *)
                    if fwu_release "$tag" "$FWU_SRV/release.json"; then
                        result "INFO  ui: release.json now offers $tag"
                    else
                        result "INFO  ui: writing release.json for '$tag' failed"
                    fi ;;
            esac
        fi
        sleep 5
    done
    if [ -e "$W/ui.stop" ]; then
        result "INFO  ui: stopped with ui.stop"
    else
        result "INFO  ui: the ${UI_MINUTES} minutes are over"
    fi
    kill "$(cat "$W/ui-socat.pid")" 2>/dev/null || true
    fwu_stop
    return 0
}

# --- Downgrade through the updater's predecessor. --prev-image is the twin of the earlier
# release: it is served next to release.json and flashed over the router the update group left
# on this twin, with plain sysupgrade and the settings kept, as the Flash new firmware image page
# does. The earlier release must then run on the kept settings, and its own updater must offer
# this twin and return to it with Keep my packages.
dg_release() { r 'sed -n "s/^RELEASE=.//p" /etc/ax3200_release' 2>/dev/null | tr -d "'"; }

t_dg_flash() {
    local got want
    r "curl -fsS -o /tmp/fwupdate-prev.img.gz '$FWU_URL/prev/$(basename "$PREV_IMAGE")'" || return 1
    got="$(r 'sha256sum /tmp/fwupdate-prev.img.gz' | cut -d' ' -f1)"
    want="$(sha256sum "$PREV_IMAGE" | cut -d' ' -f1)"
    [ "$got" = "$want" ] || { echo "the download has sha256 $got, the served image $want"; return 1; }
    doh_reboot_run dgflash "$W/leak-downgrade.pcap" 600 2 r 'sysupgrade /tmp/fwupdate-prev.img.gz' || return 1
    [ "$(dg_release)" = "$DG_TAG" ] || { echo "the release after the flash is '$(dg_release)', not $DG_TAG"; return 1; }
}

t_dg_first_boot() {
    [ -z "$(r 'find /etc/uci-defaults -maxdepth 1 -type f -print')" ] ||
        { echo "the first-boot scripts did not finish: $(r 'ls /etc/uci-defaults')"; return 1; }
    r 'logread' > "$W/dg-logread.txt" 2>/dev/null || true
    grep -Ei 'fwupdate-packages|luci\.fwupdate|\bfwupdate\b|\buci\b|\brpcd\b' "$W/dg-logread.txt" |
        grep -iE 'error|fail' > "$W/dg-logerrors.txt" || true
    if [ -s "$W/dg-logerrors.txt" ]; then
        echo "logread errors of fwupdate, uci or rpcd on the $DG_TAG boot:"
        cat "$W/dg-logerrors.txt"
        return 1
    fi
    grep -Ei 'fwupdate-packages|luci\.fwupdate|\bfwupdate\b|\buci\b|\brpcd\b' "$W/dg-logread.txt" |
        head -n 40 > "$W/dg-loglines.txt" || true
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done' > "$W/dg-uci-after.txt" 2>/dev/null ||
        { echo "the uci export failed"; return 1; }
    cmp -s "$W/fwu-uci-before.txt" "$W/dg-uci-after.txt" ||
        { echo "the settings changed across the downgrade:"; diff -u "$W/fwu-uci-before.txt" "$W/dg-uci-after.txt" | head -n 20; return 1; }
}

t_dg_updater() {
    local before after
    before="$(cat "$W/dg-restore-at-boot.json" 2>/dev/null || true)"
    r '/usr/libexec/fwupdate-packages status' > "$W/dg-pkgstatus.json" 2>&1 ||
        { echo "fwupdate-packages status failed: $(cat "$W/dg-pkgstatus.json")"; return 1; }
    python3 - "$W/dg-pkgstatus.json" <<'PY' || return 1
import json, sys
with open(sys.argv[1]) as f:
    json.load(f)
PY
    ! r '/usr/libexec/fwupdate-packages pending' >/dev/null 2>&1 ||
        { echo "a restore waits on $DG_TAG (fwupdate-packages pending exits 0)"; return 1; }
    if r 'test -s /etc/fwupdate/restore.json'; then
        fwu_json /etc/fwupdate/restore.json "s['state'] not in ('pending', 'waiting', 'running')" ||
            { echo "restore.json is active on $DG_TAG"; return 1; }
    fi
    r 'ubus call luci.fwupdate status' > "$W/dg-ubus.json" 2>&1 ||
        { echo "ubus call luci.fwupdate status failed: $(cat "$W/dg-ubus.json")"; return 1; }
    python3 - "$W/dg-ubus.json" <<'PY' || return 1
import json, sys
with open(sys.argv[1]) as f:
    s = json.load(f)
assert 'installed' in s, s
PY
    after="$(r 'cat /etc/fwupdate/restore.json 2>/dev/null' || true)"
    [ "$before" = "$after" ] || { echo "restore.json changed: '$before' -> '$after'"; return 1; }
}

t_dg_user_changes() {
    # the r16 image's own distfeeds point at downloads.openwrt.org, which the bench cannot
    # reach; the served repositories are what this group checks
    r ': > /etc/apk/repositories.d/distfeeds.list' || return 1
    r 'apk add tree' || return 1
    r 'apk del luci-app-wol luci-i18n-wol-ru' || return 1
}

dg_kmod_try() {
    local out line
    if out="$(r 'apk add kmod-dummy' 2>&1)"; then
        if out="$(r 'modprobe dummy' 2>&1)"; then
            info "kmod-dummy on $DG_TAG: installed and the module loads (the $DG_TAG kernel accepted HEAD's build)"
        else
            info "kmod-dummy on $DG_TAG: installed, but the module does not load: $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ')"
        fi
    else
        printf '%s\n' "$out" > "$W/dg-kmod.txt"
        line="$(printf '%s\n' "$out" | grep -m1 'kernel=' || true)"
        [ -n "$line" ] || line="$(printf '%s\n' "$out" | grep -m1 'ERROR' || true)"
        [ -n "$line" ] || line="$(printf '%s\n' "$out" | tail -n 1)"
        info "kmod-dummy on $DG_TAG: refused at install: $line"
    fi
}

t_dg_upgrade() {
    t_fwu_download || return 1
    doh_reboot_run dgup "$W/leak-dgup.pcap" 600 2 \
        r 'ubus call luci.fwupdate upgrade "{\"keep\":true,\"packages\":true}"' || return 1
    [ "$(dg_release)" = "$FWU_TAG" ] || { echo "the release after the upgrade is '$(dg_release)', not $FWU_TAG"; return 1; }
}

t_dg_restored() {
    r 'apk info -e tree >/dev/null' ||
        { echo "tree is not installed: $(r 'apk info -e tree' 2>&1)"; return 1; }
    if r 'apk info -e luci-app-wol >/dev/null || apk info -e luci-i18n-wol-ru >/dev/null'; then
        echo "luci-app-wol or its translation is installed again"
        return 1
    fi
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" ||
        { echo "restore.json: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"; return 1; }
}

test_downgrade_group() {
    local line out
    group_start
    section "Downgrade to $DG_TAG and back"
    if [ -z "$PREV_IMAGE" ]; then
        skip "the downgrade to $DG_TAG and the return" "--prev-image is not given: the bench needs the $DG_TAG twin image"
        group_done Downgrade
        return
    fi
    if [ "$FWU_UPDATE_DONE" != 1 ]; then
        skip "the downgrade to $DG_TAG and the return" "the update group did not end with the router on $FWU_TAG and the packages restored"
        group_done Downgrade
        return
    fi
    # the update group stopped the release server; start it again for the download and the checks
    if fwu_serve; then
        result "PASS  the release server starts again for the downgrade"
    else
        result "FAIL  the release server starts again for the downgrade"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Downgrade
        return
    fi
    if out="$(t_dg_flash 2>&1)"; then
        result "PASS  the guest downloads the $DG_TAG image and flashes it with plain sysupgrade (settings kept); it boots $DG_TAG"
    else
        result "FAIL  the guest downloads the $DG_TAG image and flashes it with plain sysupgrade (settings kept); it boots $DG_TAG"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        group_done Downgrade
        return
    fi
    r 'cat /etc/fwupdate/restore.json 2>/dev/null' > "$W/dg-restore-at-boot.json" || true
    if [ -s "$W/dg-restore-at-boot.json" ]; then
        info "restore.json as left by the $DG_TAG boot: $(cat "$W/dg-restore-at-boot.json")"
    else
        info "restore.json as left by the $DG_TAG boot: (absent)"
    fi
    check "$DG_TAG's first boot on the kept settings: the defaults ran, no fwupdate/uci/rpcd errors, the same settings" t_dg_first_boot
    if [ -f "$W/dg-loglines.txt" ]; then while IFS= read -r line; do info "$DG_TAG logread: $line"; done < "$W/dg-loglines.txt"; fi
    check "$DG_TAG's fwupdate-packages and luci.fwupdate answer on $FWU_TAG's files, no restore starts" t_dg_updater
    check "$DG_TAG installs tree from the served repository and removes luci-app-wol with apk" t_dg_user_changes
    dg_kmod_try
    check "$DG_TAG's fwupdate check offers $FWU_TAG with method auto" t_fwu_check
    if out="$(t_dg_upgrade 2>&1)"; then
        result "PASS  $DG_TAG's own updater downloads $FWU_TAG and flashes it with Keep my packages; the guest boots $FWU_TAG"
    else
        result "FAIL  $DG_TAG's own updater downloads $FWU_TAG and flashes it with Keep my packages; the guest boots $FWU_TAG"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Downgrade
        return
    fi
    check "after the return: $FWU_TAG, the settings the same, the defaults ran, a restore waits" t_fwu_after
    check "the packages are restored from the served repository and the router restarts" t_fwu_restore
    check "tree is installed again and luci-app-wol stays removed" t_dg_restored
    fwu_stop
    group_done Downgrade
}

# Capture the startup errors from logread in results.txt so failed init scripts are named.
report_startup_errors() {
    local output
    output="$(r 'logread' | grep -iE 'failed|error|cannot|unknown symbol' || true)"
    if [ -z "$output" ]; then
        info "logread startup errors: none"
    else
        result "INFO  logread startup errors (review each named init/service):"
        while IFS= read -r line; do [ -n "$line" ] && result "INFO  logread: $line"; done <<< "$output"
    fi
}

if [ -n "$UI_MINUTES" ]; then
    ui_run || true
    exit "$FAILS"
fi

if [ -n "$HOOK" ]; then
    log "Sourcing hook $HOOK"
    # shellcheck source=/dev/null
    . "$HOOK"
    result "INFO  hook complete; failed checks: $FAILS, skipped: $SKIPS"
    exit "$FAILS"
fi

info "image: $(r 'sed -n "s/^DISTRIB_DESCRIPTION=.\(.*\)/\1/p" /etc/openwrt_release'), kernel $(r uname -r)"
info "board: $(r 'ubus call system board | jsonfilter -e "@.board_name" -e "@.model" | tr "\n" " "')"
info "CPU flags: $(r "sed -n 's/^Features[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo | head -n 1")"
info "memory: $(r "grep -E 'MemTotal|MemAvailable' /proc/meminfo" | tr -s ' ' | tr '\n' ' ')"

section "Boot"
check "LAN virtio card is eth0" t_lan_is_eth0
check "kernel log has no Oops, BUG, panic or segfault" t_kernel_clean
check "no Unknown symbol in kernel log" t_no_unknown_symbols
check "first-boot scripts completed (/etc/uci-defaults is empty)" t_uci_defaults_done
check "enabled services have live procd instances or documented idle/one-shot behavior" t_enabled_services
report_startup_errors
if r '[ -f /rom/etc/uci-defaults/99-custom-settings ]'; then
    check "router Wi-Fi modules load without physical radios" t_wifi_modules
    check "AX3200 default settings that apply on armsr" t_custom_settings
    report_armsr_defaults
    check "zram swap is active" t_zram_active
    check "dnsmasq forwards to https-dns-proxy" t_doh_forwarding
    check "OpenWrt NTP server setting" t_ntp_setting
    if t_packet_steering_devices; then
        check "packet steering has virtio RX queues" t_packet_steering_devices
        check "packet steering default is mode 2" t_packet_steering_default
    else
        skip "packet steering devices" "armsr exposes no eth0/eth1 RX queue to configure"
    fi
else
    skip "AX3200 defaults" "--official image has no AX3200 defaults"
    skip "router Wi-Fi modules" "--official image has no AX3200 radio packages"
fi

if [ -z "$ONLY" ]; then
section "LAN services"
check "DHCP lease for a named LAN client" t_lan_dhcp
check "DNS for the router name" t_dns_router_name
check "DNS for a DHCP client's name" t_dns_dhcp_client
if r '[ -x /www/cgi-bin/luci ] || [ -x /usr/libexec/rpcd/luci ] || [ -d /www/luci-static ]'; then
    check "LuCI login page" t_luci_page
    check "LuCI accepts a login over ubus" t_luci_login
    if r 'test -e /usr/lib/lua/luci/i18n/base.ru.lmo || find /usr/share -path "*/luci/i18n/base.ru.json" -print | grep -q .'; then
        check "LuCI Russian translation" t_luci_ru
    else
        skip "LuCI Russian translation" "Russian LuCI catalogue is not installed"
    fi
else
    skip "LuCI" "the image has no LuCI"
fi
check "SSH answers on LAN" t_lan_ssh
if r 'test "$(uci -q get system.ntp.enable_server)" = 1'; then
    check "NTP server answers on LAN" t_ntp_response
else
    skip "NTP server answers" "system.ntp.enable_server is disabled"
fi

section "WAN and firewall"
check "WAN receives a DHCP address" t_wan_dhcp
check "fw4 inet table is loaded" t_fw4
check "LAN client reaches the internet-side host through NAT" t_nat
if [ "$SOURCE" = local ]; then
    check "SSH TCP/22 and TCP/80 silent on WAN (SSH answers on LAN only)" t_wan_stealth
else
    skip "AX3200 WAN stealth policy" "the official generic image rejects WAN probes; the silent-drop policy is a fork default"
fi

section "Unavailable hardware"
skip "MT7622/MT7915 radios and WED" "QEMU has virtio NICs and no AX3200 radio devices; physical radio behavior is not exercised"
skip "PPE hardware offload" "QEMU has no MediaTek PPE; the software firewall/NAT checks above remain active"
skip "MT7531 switch ports" "QEMU exposes eth0/eth1 only; lan1-lan3 and switch-port behavior are not exercised"
skip "NAND and UBI" "the armsr image boots from a combined EFI disk; NAND/UBI is not present"
skip "U-Boot environment / anti-brick check" "the armsr image uses UEFI/GRUB, not the router bootloader"
skip "LEDs and buttons" "the QEMU virt board exposes no AX3200 LEDs or buttons"
info "physical hardware checks were not run; a clean boot and the independent LAN/WAN checks show that their absence does not prevent the tested services"
fi

if [ "$SOURCE" = local ]; then
    if group_selected pppoe; then test_pppoe_group; fi
    if group_selected wifi; then test_wifi_group; fi
    if group_selected l2tp; then test_l2tp_group; fi
    if group_selected doh; then test_doh_group; fi
    if group_selected update; then test_update_group; fi
    if group_selected downgrade; then test_downgrade_group; fi
else
    skip "function groups" "they test the fork's packages and defaults, which the official image lacks"
fi

section "Boot log summary"
check "no kernel Oops, BUG, panic or segfault after the network checks" t_kernel_clean
check "no Unknown symbol after Wi-Fi module load" t_no_unknown_symbols
info "whole-run duration: $(( ($(date +%s) - RUN_START) / 60 )) min"
result "INFO  failed: $FAILS; skipped: $SKIPS"

if [ "$SHELL_AFTER" = 1 ]; then
    log "Opening the LAN namespace shell; exit it to clean up the bench."
    nsenter --net="/proc/$(cat "$W/ns-lan.pid")/ns/net" -- bash -il
fi

exit "$FAILS"
