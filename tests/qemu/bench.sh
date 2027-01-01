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
#   tests/qemu/bench.sh --only onoff      # the off switch checks of the updater
#   tests/qemu/bench.sh --only self       # the updater's self-update checks
#
# QEMU cannot show the AX3200 radios/WED, PPE, MT7531 ports, NAND/UBI, U-Boot environment,
# LEDs/buttons or hardware speed. Those are reported as skipped; no operation is run against
# those devices here. Results and the serial console are saved below tmp/qemu-bench/.
# shellcheck disable=SC2016,SC2329
# SC2016: single-quoted commands passed to SSH expand on the guest; SC2329: checks are called by name.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO"
W_ROOT="$REPO/tmp/qemu-bench"
W="${BENCH_WORKDIR:-$W_ROOT}"
VERSION="$(sed -n 's/^VERSION_NUMBER:=.*,[[:space:]]*\([0-9][0-9.]*\))$/\1/p' include/version.mk)"
VERSION="${VERSION:-25.12.7}"
OFFICIAL_URL="https://downloads.openwrt.org/releases/$VERSION/targets/armsr/armv8"
IMAGE_NAME="openwrt-$VERSION-armsr-armv8-generic-squashfs-combined-efi.img.gz"
SOURCE=local
SHELL_AFTER=0
HOOK=""
ONLY=""
UI_MINUTES=""
PREV_IMAGE=""
JOBS=1
RUN_START="$(date +%s)"
NS_PIDS=()
GROUP_ROLE=0

usage() {
    cat <<EOF
Usage: $0 [--official] [--shell] [--hook <file>] [--only <pppoe,wifi,roam,l2tp,doh,update,self,onoff,rollback,downgrade>]
          [--ui <minutes>] [--prev-image <file>] [--jobs <n>]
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
  --jobs N     run the function groups in N guests at once (default 1; not with --official,
               --hook, --shell or --ui)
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
        --jobs) JOBS="${2:?--jobs needs a number}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
done

for group in ${ONLY//,/ }; do
    case "$group" in
        pppoe|wifi|roam|l2tp|doh|update|self|onoff|rollback|downgrade) ;;
        *) echo "Unknown group for --only: $group"; usage; exit 1 ;;
    esac
done
[ -z "$ONLY" ] || [ "$SOURCE" = local ] || {
    echo "--only function groups require the local AX3200 image."; exit 1;
}
group_selected() { [ -z "$ONLY" ] || [[ ",$ONLY," == *",$1,"* ]]; }

# The update and downgrade groups wait for their reboots through a probe answered over DoH, and
# only the doh group starts those servers: an --only list naming them runs doh too.
if [ -n "$ONLY" ] && { [[ ",$ONLY," == *",update,"* ]] || [[ ",$ONLY," == *",downgrade,"* ]] || [[ ",$ONLY," == *",rollback,"* ]]; }; then
    [[ ",$ONLY," == *",doh,"* ]] || ONLY="doh,$ONLY"
fi
USER_ONLY="$ONLY"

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
case "$JOBS" in *[!0-9]*|'') echo "--jobs takes a positive number."; usage; exit 1 ;; esac
[ "$JOBS" -ge 1 ] || { echo "--jobs takes a positive number."; usage; exit 1; }
if [ "$JOBS" -gt 1 ] && { [ "$SOURCE" = official ] || [ -n "$UI_MINUTES" ] || [ -n "$HOOK" ] || [ "$SHELL_AFTER" = 1 ]; }; then
    echo "--jobs above 1 cannot be combined with --official, --ui, --hook or --shell."; exit 1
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
if [ "$SOURCE" = local ] && { group_selected update || group_selected self; }; then
    command -v git >/dev/null || { echo "Missing update test tool: git"; exit 1; }
fi
if [ -n "$UI_MINUTES" ]; then
    command -v socat >/dev/null || { echo "--ui needs socat in the bench container"; exit 1; }
fi

# Workers of --jobs get their own role and group list through the environment.
if [ -n "${BENCH_WORKER:-}" ]; then
    case "${BENCH_ROLE:-base}" in
        base)
            if [ -n "${BENCH_GROUPS:-}" ]; then ONLY="$BENCH_GROUPS"; else ONLY="__base_only__"; fi ;;
        groups)
            GROUP_ROLE=1; ONLY="${BENCH_GROUPS:?group guest without groups}" ;;
        *) echo "unknown bench worker role: ${BENCH_ROLE:-}" >&2; exit 1 ;;
    esac
elif [ "$JOBS" -gt 1 ]; then
    GROUP_ROLE=0
fi
GUEST_ID="${BENCH_GUEST:-0}"

# --- Parallel guests. Each guest is this script in its own outer network namespace and work
# directory; guest 0 runs the boot and base checks, the others run only their groups. The
# results are merged below in serial order.
group_weight() {
    case "$1" in
        pppoe) echo 100 ;; wifi) echo 30 ;; roam) echo 90 ;; l2tp) echo 35 ;;
        self) echo 540 ;; onoff) echo 320 ;; rollback) echo 600 ;; *) echo 100 ;;
    esac
}

parallel_plan() {
    local -a all=(pppoe wifi roam l2tp doh update self onoff rollback downgrade)
    local -a chain=() rest=() elig=() loads=()
    local g i n="$JOBS" best bestload
    PP_ROLE=()
    PP_ASSIGN=()
    for ((i = 0; i < n; i++)); do
        PP_ROLE[$i]=groups
        PP_ASSIGN[$i]=""
        loads[$i]=0
    done
    PP_ROLE[0]=base
    loads[0]=60
    for g in "${all[@]}"; do
        group_selected "$g" || continue
        case "$g" in
            doh|update|rollback|downgrade) chain+=("$g") ;;
            *) rest+=("$g") ;;
        esac
    done
    if [ "${#chain[@]}" -gt 0 ] && [ "$n" -ge 2 ]; then
        PP_ASSIGN[1]="$(IFS=,; echo "${chain[*]}")"
        elig=(0)
        for ((i = 2; i < n; i++)); do elig+=("$i"); done
    else
        for ((i = 0; i < n; i++)); do elig+=("$i"); done
    fi
    for g in self onoff pppoe l2tp wifi; do
        case " ${rest[*]:-} " in *" $g "*) ;; *) continue ;; esac
        best="${elig[0]}"
        bestload="${loads[$best]}"
        for i in "${elig[@]}"; do
            if [ "${loads[$i]}" -lt "$bestload" ]; then
                best="$i"
                bestload="${loads[$i]}"
            fi
        done
        if [ -n "${PP_ASSIGN[$best]}" ]; then
            PP_ASSIGN[$best]="${PP_ASSIGN[$best]},$g"
        else
            PP_ASSIGN[$best]="$g"
        fi
        loads[$best]=$(( loads[$best] + $(group_weight "$g") ))
    done
    for g in "${rest[@]}"; do
        if [[ " self onoff pppoe l2tp wifi " == *" $g "* ]]; then continue; fi
        best="${elig[0]}"
        bestload="${loads[$best]}"
        for i in "${elig[@]}"; do
            if [ "${loads[$i]}" -lt "$bestload" ]; then
                best="$i"
                bestload="${loads[$i]}"
            fi
        done
        if [ -n "${PP_ASSIGN[$best]}" ]; then
            PP_ASSIGN[$best]="${PP_ASSIGN[$best]},$g"
        else
            PP_ASSIGN[$best]="$g"
        fi
        loads[$best]=$(( loads[$best] + 100 ))
    done
}

run_parallel_parent() {
    local n="$JOBS" i role groups gdir pid idx rc fails
    local -a guests=() wargs=()
    PARENT_PIDS=()
    local -a PP_ROLE=() PP_ASSIGN=()
    parallel_plan
    rm -rf "$W_ROOT"
    mkdir -p "$W_ROOT"
    : > "$W_ROOT/guest-plan.txt"
    for ((i = 0; i < n; i++)); do
        printf '%s %s %s\n' "$i" "${PP_ROLE[$i]}" "${PP_ASSIGN[$i]:-}" >> "$W_ROOT/guest-plan.txt"
    done
    [ -n "$PREV_IMAGE" ] && wargs+=(--prev-image "$PREV_IMAGE")
    [ -n "$USER_ONLY" ] && wargs+=(--only "$USER_ONLY")
    parent_cleanup() {
        set +e
        for pid in "${PARENT_PIDS[@]}"; do kill "$pid" 2>/dev/null; done
        for pid in "${PARENT_PIDS[@]}"; do wait "$pid" 2>/dev/null; done
        chown -R "$OWNER" "$W_ROOT" 2>/dev/null
    }
    trap parent_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for ((i = 0; i < n; i++)); do
        role="${PP_ROLE[$i]}"
        groups="${PP_ASSIGN[$i]:-}"
        if [ "$role" = groups ] && [ -z "$groups" ]; then continue; fi
        gdir="$W_ROOT/guest-$i"
        echo "[bench] parallel guest $i: role=$role groups=${groups:-base checks}"
        ( unshare --net -- env BENCH_WORKER=1 BENCH_ROLE="$role" BENCH_WORKDIR="$gdir" \
            BENCH_GROUPS="$groups" BENCH_GUEST="$i" bash "$0" "${wargs[@]}" ) > "$W_ROOT/guest-$i.log" 2>&1 &
        PARENT_PIDS+=("$!")
        guests+=("$i")
    done
    : > "$W_ROOT/guest-status.txt"
    for idx in "${!PARENT_PIDS[@]}"; do
        pid="${PARENT_PIDS[$idx]}"
        rc=0
        wait "$pid" || rc=$?
        echo "${guests[$idx]} $rc" >> "$W_ROOT/guest-status.txt"
    done
    PARENT_PIDS=()
    fails="$(python3 - "$W_ROOT" "$n" "$USER_ONLY" "$RUN_START" <<'PY'
import os, re, sys, time
root, n, user_only, run_start = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
all_groups = ['pppoe', 'wifi', 'roam', 'l2tp', 'doh', 'update', 'self', 'onoff', 'rollback', 'downgrade']
selected = [g for g in all_groups if not user_only or g in user_only.split(',')]
plan = {}
for line in open(os.path.join(root, 'guest-plan.txt')):
    i, role, groups = line.rstrip('\n').split(' ', 2)
    plan[int(i)] = {'role': role, 'groups': [x for x in groups.split(',') if x]}
status = {}
sp = os.path.join(root, 'guest-status.txt')
if os.path.exists(sp):
    for line in open(sp):
        p = line.split()
        if len(p) == 2:
            status[int(p[0])] = int(p[1])
section_group = {
    'PPPoE and IPv6-PD': 'pppoe',
    'Wi-Fi defaults with mac80211_hwsim': 'wifi',
    'L2TP on demand': 'l2tp',
    'DoH and the reboot leak': 'doh',
    'The updater, Keep my packages, sysupgrade': 'update',
    'The updater updates itself': 'self',
    'The off switch of build updates': 'onoff',
    'Rollback to earlier releases': 'rollback',
    'Offloaded download of a client that changes the access point': 'roam',
}
def group_of(header):
    if header in section_group:
        return section_group[header]
    if header.startswith('Downgrade to '):
        return 'downgrade'
    if header.startswith('Rollback to '):
        return 'rollback'
    return None
base_names = ['Boot', 'LAN services', 'WAN and firewall', 'Unavailable hardware']
base_blocks = {}
summary = None
guest_summaries = {}
preamble = []
group_blocks = {}
for idx in sorted(plan):
    path = os.path.join(root, 'guest-%d' % idx, 'results.txt')
    if not os.path.exists(path):
        continue
    pre = []
    blocks = []
    cur = None
    for line in open(path, errors='replace').read().splitlines():
        if line.startswith('----  '):
            if cur is not None:
                blocks.append(cur)
            cur = {'header': line[len('----  '):].strip(), 'lines': [line]}
        elif cur is None:
            pre.append(line)
        else:
            cur['lines'].append(line)
    if cur is not None:
        blocks.append(cur)
    if idx == 0:
        preamble = pre
        for b in blocks:
            if b['header'] in base_names and b['header'] not in base_blocks:
                base_blocks[b['header']] = b['lines']
            elif b['header'] == 'Boot log summary':
                summary = b['lines']
            else:
                g = group_of(b['header'])
                if g and g not in group_blocks:
                    group_blocks[g] = b['lines']
    else:
        for b in blocks:
            if b['header'] == 'Boot log summary':
                guest_summaries[idx] = b['lines']
                continue
            g = group_of(b['header'])
            if g and g not in group_blocks:
                group_blocks[g] = b['lines']
def complete(lines):
    return any(re.match(r'^INFO  .* group duration: [0-9]+ s$', l) for l in lines)
out = []
out.extend(preamble)
if 'Boot' not in base_blocks:
    out.append('FAIL  boot and base checks (guest 0): the guest exited %s without base results'
               % status.get(0, 'unknown'))
for h in base_names:
    if h in base_blocks:
        out.extend(base_blocks[h])
labels = {'pppoe': 'PPPoE', 'wifi': 'Wi-Fi', 'roam': 'Roam', 'l2tp': 'L2TP', 'doh': 'DoH',
          'update': 'Update', 'self': 'Self', 'onoff': 'Onoff', 'downgrade': 'Downgrade'}
assigned = {}
for idx, p in plan.items():
    for g in p['groups']:
        assigned[g] = idx
for g in selected:
    blk = group_blocks.get(g)
    if blk and complete(blk):
        out.extend(blk)
    else:
        idx = assigned.get(g, '?')
        rc = status.get(idx, 'did not report')
        why = 'no complete group result' if idx in status else 'guest did not finish'
        out.append('FAIL  %s group (guest %s): the guest did not finish the group (exit %s, %s)'
                   % (labels.get(g, g), idx, rc, why))
if summary:
    out.extend(summary)
else:
    out.append('FAIL  boot log summary (guest 0): the guest did not produce the summary')
for idx in sorted(i for i, p in plan.items() if i != 0 and p['groups']):
    lines = guest_summaries.get(idx)
    checks = [l for l in (lines or []) if l.startswith(('PASS  ', 'FAIL  '))]
    if lines and len(checks) >= 2:
        out.extend(l for l in lines if not l.startswith('----  '))
    else:
        gs = [g for g in all_groups if g in plan[idx]['groups']]
        last = gs[-1] if gs else '?'
        out.append('FAIL  guest %s kernel log checks after %s: the guest ended without its dmesg checks (exit %s)'
                   % (idx, last, status.get(idx, 'did not report')))
fails = sum(1 for l in out if l.startswith('FAIL  '))
skips = sum(1 for l in out if l.startswith('SKIP  '))
out.append('INFO  whole-run duration: %d min' % int((time.time() - run_start) // 60))
out.append('INFO  failed: %d; skipped: %d' % (fails, skips))
open(os.path.join(root, 'results.txt'), 'w').write('\n'.join(out) + '\n')
print(fails)
PY
)"
    echo "[bench] parallel results in $W_ROOT/results.txt: $fails failed"
    return "$fails"
}

# The bench runs as root, while the build owns tmp/ in a normal checkout.
OWNER="${HOST_UID:-$(stat -c %u "$REPO")}:${HOST_GID:-$(stat -c %g "$REPO")}"
mkdir -p "$REPO/tmp"
chown "$OWNER" "$REPO/tmp"
if [ -z "${BENCH_WORKER:-}" ] && [ "$JOBS" -gt 1 ]; then
    run_parallel_parent
    exit $?
fi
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
if [ "$GROUP_ROLE" != 1 ]; then result "INFO  image: $SOURCE ($IMAGE_GZ)"; fi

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
        sleep 1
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
if [ "$GROUP_ROLE" != 1 ]; then result "INFO  boot to SSH: $BOOT_SECS s (TCG emulation, not a speed measurement)"; fi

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
# The AX6S boot flags: the file is target specific, so the bench copies it from the source tree and
# runs it with mock environment tools on a file. A read of the whole environment must succeed
# before any write: on a bad CRC the router's fw_setenv would save its built-in default over the
# vendor environment. A failed write or a value that does not read back is not "verified", and a
# read of a single key that fails is no reason to write.
t_bootcount_flags() {
    r 'mkdir -p /tmp/bc /tmp/bcbin /tmp/bcenv; cat > /tmp/bc/bootcount; chmod +x /tmp/bc/bootcount' \
        < "$REPO/target/linux/mediatek/mt7622/base-files/etc/init.d/bootcount" || return 1
    r 'sh -s' <<'EOF'
rc=0
[ -f /etc/fw_env.config ] || { echo x > /etc/fw_env.config; C1=1; }
[ -f /etc/fw_sys.config ] || { echo x > /etc/fw_sys.config; C2=1; }
B=$(cat /tmp/sysinfo/board_name); echo xiaomi,redmi-router-ax6s > /tmp/sysinfo/board_name
cat > /tmp/bcbin/fw_printenv <<'X'
#!/bin/sh
mode=$ENVMODE
[ -f "$MODEFILE" ] && mode=ok
case "$mode" in
    unreadable) echo 'Error: environment not initialized' >&2; exit 1 ;;
    warn) echo 'Warning: something harmless' >&2 ;;
esac
if [ "$1" = -n ]; then
    [ "$mode" = keyread ] && { echo "Read error on env: I/O error" >&2; exit 1; }
    [ "$mode" = badcrc ] && { echo "## Error: "$2" not defined" >&2; exit 1; }
    [ -f "$ENVFILE" ] || exit 1
    grep -q "^$2=" "$ENVFILE" || { echo "## Error: "$2" not defined" >&2; exit 1; }
    sed -n "s/^$2=//p" "$ENVFILE" | head -n 1
    exit 0
fi
[ "$mode" = latecrc ] && [ -f "$WRITELOG" ] && mode=badcrc
if [ "$mode" = badcrc ]; then echo 'Warning: Bad CRC, using default environment' >&2; echo bootcmd=default; exit 0; fi
[ -f "$ENVFILE" ] || exit 1
cat "$ENVFILE"
X
cat > /tmp/bcbin/fw_setenv <<'X'
#!/bin/sh
echo "$*" >> "$WRITELOG"
mode=$ENVMODE
[ -f "$MODEFILE" ] && mode=ok
set_key() {
    case "$mode" in badcrc) { echo bootcmd=default; echo "$1=$2"; } > "$ENVFILE"; echo ok > "$MODEFILE"; return;; esac
    if grep -q "^$1=" "$ENVFILE"; then
        sed "s|^$1=.*|$1=$2|" "$ENVFILE" > "$ENVFILE.tmp" && mv "$ENVFILE.tmp" "$ENVFILE"
    else
        echo "$1=$2" >> "$ENVFILE"
    fi
}
case "$mode" in unreadable|fail) exit 1;; silent) exit 0;; esac
if [ "$1" = -s ]; then
    while read -r key value; do set_key "$key" "$value"; done
else
    set_key "$1" "$2"
fi
X
chmod +x /tmp/bcbin/fw_printenv /tmp/bcbin/fw_setenv
export ENVFILE=/tmp/bcenv/env WRITELOG=/tmp/bcenv/writes MODEFILE=/tmp/bcenv/fixed PATH=/tmp/bcbin:$PATH
good() { # <flag_boot_success> [omit key]
    rm -f /tmp/bcenv/writes /tmp/bcenv/fixed
    printf '%s\n' boot_wait=on uart_en=1 'boot_fw1=run boot_rd_img;bootm' flag_boot_rootfs=0 \
        "flag_boot_success=$1" flag_last_success=1 flag_try_sys1_failed=0 flag_try_sys2_failed=0 SN=keep-me > "$ENVFILE"
    [ -n "${2:-}" ] && sed -i "/^$2=/d" "$ENVFILE"
}
writes() { [ -f "$WRITELOG" ] && wc -l < "$WRITELOG" || echo 0; }
run() { # <id> <mode>
    export ENVMODE="$2"
    logger -t bcm "M-$1"
    /tmp/bc/bootcount boot; local r=$?
    local log="$(logread | sed -n "/M-$1/,\$p" | grep bootcount | sed 's/.*bootcount: //')"
    echo "$r|$(writes)|$log"
}
got() { # <id> <mode> <expected rc> <expected writes> <verified yes|no> <key in the log> [reason in the log]
    local out r w log
    out="$(run "$1" "$2")"; r=${out%%|*}; out=${out#*|}; w=${out%%|*}; log=${out#*|}
    [ "$r" = "$3" ] || { echo "$1: rc $r, expected $3 ($log)"; rc=1; }
    [ "$w" = "$4" ] || { echo "$1: $w writes, expected $4 ($log)"; rc=1; }
    case "$5" in
        yes) case "$log" in *"nvram verified"*) ;; *) echo "$1: no verified line ($log)"; rc=1 ;; esac ;;
        no)  case "$log" in *"nvram verified"*) echo "$1: a verified line ($log)"; rc=1 ;; esac ;;
    esac
    case "$log" in *"$6"*) ;; *) echo "$1: the log does not name $6 ($log)"; rc=1 ;; esac
    if [ -n "${7:-}" ]; then
        case "$log" in *"$7"*) ;; *) echo "$1: the log does not carry '$7' ($log)"; rc=1 ;; esac
    fi
}
good 1;      got all-correct ok 0 0 yes ""
good 0;      got one-corrected ok 0 1 yes ""
good 1 uart_en; got missing-key ok 0 1 yes ""
good 0;      got write-fails fail 1 1 no flag_boot_success ""
good 0;      got write-silent silent 1 1 no flag_boot_success ""
good 1;      got unreadable unreadable 1 0 no flag_boot_success "Error: environment not initialized"
good 0;      got harmless-warning warn 0 1 yes "" ""
good 1;      got bad-crc badcrc 1 0 no flag_boot_success "Warning: Bad CRC, using default environment"
good 1;      got good-again ok 0 0 yes ""
good 1;      got key-read-fails keyread 0 0 yes ""
good 0 uart_en; got two-in-one-write ok 0 1 yes ""
good 0;      got crc-after-write latecrc 1 1 no flag_boot_success "Warning: Bad CRC, using default environment"
grep -q "^SN=keep-me$" "$ENVFILE" || { echo "a correction lost another key"; rc=1; }
[ -n "$C1" ] && rm -f /etc/fw_env.config
[ -n "$C2" ] && rm -f /etc/fw_sys.config
echo "$B" > /tmp/sysinfo/board_name
exit "$rc"
EOF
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
# The cleanup of the https-dns-proxy backup touches only the dnsmasq instances the proxy manages
# (dnsmasq_config_update, a name or an index) or that have doh_* options of their own; with the
# marker only one whose own backup holds a proxy address. The service and the files are restored.
t_doh_backup_cleanup() {
    r 'sh -s' <<'EOF'
rc=0
/etc/init.d/https-dns-proxy stop >/dev/null 2>&1
sleep 1
cp /etc/config/dhcp /tmp/doh-dhcp.bak
cp /etc/config/https-dns-proxy /tmp/doh-hdp.bak
cp /etc/config/ax3200 /tmp/doh-ax.bak
fixture() { # <main backup polluted|clean> <guest server> <scope> <marker 1|-> <guest section name|anon>
    cp /tmp/doh-dhcp.bak /etc/config/dhcp
    cp /tmp/doh-hdp.bak /etc/config/https-dns-proxy
    cp /tmp/doh-ax.bak /etc/config/ax3200
    cat > /etc/config/https-dns-proxy <<E
config main 'config'
	option dnsmasq_config_update '$3'
	option force_dns '0'
config https-dns-proxy
	option listen_port '5053'
	option resolver_url 'https://cloudflare-dns.com/dns-query'
E
    if [ "$4" = 1 ]; then uci -q set ax3200.defaults.doh_backup=1; else uci -q delete ax3200.defaults.doh_backup; fi
    uci commit ax3200
    {
        echo "config dnsmasq 'main'"
        echo "	option noresolv '1'"
        echo "	list server '127.0.0.1#5053'"
        echo "	list doh_server '127.0.0.1#5053'"
        echo "	option doh_backup_noresolv '-1'"
        if [ "$1" = polluted ]; then echo "	list doh_backup_server '127.0.0.1#5053'"; else echo "	list doh_backup_server ''"; fi
        if [ "$5" = anon ]; then
            echo "config dnsmasq"
        else
            echo "config dnsmasq 'guest'"
        fi
        echo "	option noresolv '1'"
        echo "	list server '$2'"
    } > /etc/config/dhcp
    sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
}
guest_servers() { # the server list of the guest, named or anonymous (@dnsmasq[1])
    if [ "$1" = anon ]; then uci -q get dhcp.@dnsmasq[1].server; else uci -q get dhcp.guest.server; fi
}
# a polluted backup of main: the guest outside the proxy's scope and without doh_* options keeps
# its manual server
fixture polluted 127.0.0.1#5053 main 1 guest
[ "$(guest_servers guest)" = 127.0.0.1#5053 ] || { echo "the guest lost its server: '$(guest_servers guest)'"; rc=1; }
[ -z "$(uci -q get dhcp.main.doh_backup_server)" ] || { echo "the polluted main backup was not cleaned"; rc=1; }
# no marker (the first update from R15), nothing polluted: the guest outside the scope stays
fixture clean 127.0.0.1#5053 main - guest
[ "$(guest_servers guest)" = 127.0.0.1#5053 ] || { echo "no marker: the guest lost its server: '$(guest_servers guest)'"; rc=1; }
# the scope by index: 0 is the named main section; the guest stays
fixture polluted 127.0.0.1#5053 0 - guest
[ "$(guest_servers guest)" = 127.0.0.1#5053 ] || { echo "scope index 0: the guest lost its server: '$(guest_servers guest)'"; rc=1; }
# an anonymous guest section (the second dnsmasq section) stays too
fixture polluted 127.0.0.1#5053 main 1 anon
[ "$(guest_servers anon)" = 127.0.0.1#5053 ] || { echo "anonymous guest: it lost its server: '$(guest_servers anon)'"; rc=1; }
# with the marker and a clean backup nothing changes
fixture clean 127.0.0.1#5053 main 1 guest
before=$(uci show dhcp)
sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
[ "$(uci show dhcp)" = "$before" ] || { echo "a clean backup with the marker changed dnsmasq"; rc=1; }
# a guest in the proxy's scope is cleaned as before, even without doh_* options of its own
fixture clean 127.0.0.1#5053 guest - guest
[ -z "$(guest_servers guest)" ] || { echo "scope guest: the stale server stayed: '$(guest_servers guest)'"; rc=1; }
# a guest outside the scope with doh_* options of its own (left behind by the old service) is cleaned
cp /tmp/doh-dhcp.bak /etc/config/dhcp; cp /tmp/doh-hdp.bak /etc/config/https-dns-proxy; cp /tmp/doh-ax.bak /etc/config/ax3200
cat > /etc/config/https-dns-proxy <<E
config main 'config'
	option dnsmasq_config_update 'main'
	option force_dns '0'
config https-dns-proxy
	option listen_port '5053'
	option resolver_url 'https://cloudflare-dns.com/dns-query'
E
uci -q delete ax3200.defaults.doh_backup; uci commit ax3200
cat > /etc/config/dhcp <<E
config dnsmasq 'main'
	option noresolv '1'
	option port '5454'
config dnsmasq 'guest'
	option noresolv '1'
	list server '9.9.9.9'
	list doh_server '127.0.0.1#5053'
	option doh_backup_noresolv '-1'
E
sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
[ "$(uci -q get dhcp.guest.server)" = 9.9.9.9 ] || { echo "a doh_* guest lost its manual server: '$(uci -q get dhcp.guest.server)'"; rc=1; }
[ -z "$(uci -q get dhcp.guest.doh_server)" ] || { echo "the doh_server of the guest stayed"; rc=1; }
cp /tmp/doh-dhcp.bak /etc/config/dhcp
cp /tmp/doh-hdp.bak /etc/config/https-dns-proxy
cp /tmp/doh-ax.bak /etc/config/ax3200
/etc/init.d/https-dns-proxy start >/dev/null 2>&1
/etc/init.d/dnsmasq restart >/dev/null 2>&1
sleep 4
exit "$rc"
EOF
}
t_ntp_setting() { r 'test "$(uci -q get system.ntp.enable_server)" = 1 && uci -q get system.ntp.server | grep -q openwrt.pool.ntp.org'; }
# The time server announced over DHCP (option 42): once on a new configuration, and on a kept one only
# without an option 42 of the user's own and while the service would serve the LAN: enabled (default
# on, every UCI boolean spelling), sysntpd enabled in /etc/rc.d, and interface empty, lan or the
# device of lan. The configuration is put back.
t_ntp_dhcp_setting() {
    r 'sh -s' <<'EOF'
rc=0
[ "$(uci -q get dhcp.lan.dhcp_option)" = 42,0.0.0.0 ] && [ "$(uci -q get ax3200.defaults.ntp_dhcp)" = 1 ] ||
    { echo "first boot: option '$(uci -q get dhcp.lan.dhcp_option)', marker '$(uci -q get ax3200.defaults.ntp_dhcp)'"; rc=1; }
cp /etc/config/dhcp /tmp/ntp-dhcp.bak
cp /etc/config/system /tmp/ntp-system.bak
# <case> <option before, - for none> <uci option> <NTP server on> <expected dhcp_option>
kept() {
    uci -q delete ax3200.defaults.ntp_dhcp; uci commit ax3200
    uci -q delete dhcp.lan.dhcp_option; uci -q delete dhcp.lan.dhcp_option_force
    [ "$2" = - ] || uci add_list "dhcp.lan.$3=$2"
    uci commit dhcp
    uci -q delete system.ntp.enabled; uci -q delete system.ntp.interface
    uci set system.ntp.enable_server="$4"; uci commit system
    sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
    got="$(uci -q get dhcp.lan.dhcp_option)"
    [ "$got" = "$5" ] || { echo "$1: dhcp_option is '$got', expected '$5'"; rc=1; }
    [ "$(uci -q get ax3200.defaults.ntp_dhcp)" = 1 ] || { echo "$1: no marker"; rc=1; }
    [ -z "$(uci changes)" ] || { echo "$1: uci changes left: $(uci changes)"; rc=1; }
}
kept "kept configuration" - dhcp_option 1 42,0.0.0.0
kept "server off" - dhcp_option 0 ''
kept "own address" 42,192.168.1.5 dhcp_option 1 42,192.168.1.5
kept "own address by name" option:ntp-server,192.168.1.5 dhcp_option 1 option:ntp-server,192.168.1.5
kept "own address with tags" tag:a,tag:b,42,192.168.1.5 dhcp_option 1 tag:a,tag:b,42,192.168.1.5
kept "own forced address" 42,192.168.1.5 dhcp_option_force 1 ''
kept "another option" 142,1.2.3.4 dhcp_option 1 '142,1.2.3.4 42,0.0.0.0'
# <case> <enabled, - for unset> <enable_server> <interface, - for unset> <expected dhcp_option>
ntp_service() {
    uci -q delete ax3200.defaults.ntp_dhcp; uci commit ax3200
    uci -q delete dhcp.lan.dhcp_option; uci -q delete dhcp.lan.dhcp_option_force; uci commit dhcp
    if [ "$2" = - ]; then uci -q delete system.ntp.enabled; else uci set system.ntp.enabled="$2"; fi
    if [ "$3" = - ]; then uci -q delete system.ntp.enable_server; else uci set system.ntp.enable_server="$3"; fi
    if [ "$4" = - ]; then uci -q delete system.ntp.interface; else uci set system.ntp.interface="$4"; fi
    uci commit system
    sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
    got="$(uci -q get dhcp.lan.dhcp_option)"
    [ "$got" = "$5" ] || { echo "$1: dhcp_option is '$got', expected '$5'"; rc=1; }
    [ "$(uci -q get ax3200.defaults.ntp_dhcp)" = 1 ] || { echo "$1: no marker"; rc=1; }
    [ -z "$(uci changes)" ] || { echo "$1: uci changes left: $(uci changes)"; rc=1; }
}
ntp_service "enabled unset" - 1 - 42,0.0.0.0
ntp_service "enabled 1" 1 1 - 42,0.0.0.0
ntp_service "enabled on" on 1 - 42,0.0.0.0
ntp_service "enabled true" true 1 - 42,0.0.0.0
ntp_service "enabled yes" yes 1 - 42,0.0.0.0
ntp_service "enabled enabled" enabled 1 - 42,0.0.0.0
ntp_service "enabled 0" 0 1 - ''
ntp_service "enabled off" off 1 - ''
ntp_service "enabled false" false 1 - ''
ntp_service "enabled no" no 1 - ''
ntp_service "enabled disabled" disabled 1 - ''
ntp_service "enable_server on" 1 on - 42,0.0.0.0
ntp_service "interface guest" 1 1 guest ''
ntp_service "interface lan" 1 1 lan 42,0.0.0.0
lan_dev="$(uci -q get network.lan.device)"
[ -n "$lan_dev" ] && ntp_service "interface $lan_dev (the device of lan)" 1 1 "$lan_dev" 42,0.0.0.0
[ "$lan_dev" != br-lan ] && ntp_service "interface br-lan" 1 1 br-lan ''
rcfile="$(ls /etc/rc.d/S??sysntpd 2>/dev/null | head -n 1)"
if [ -n "$rcfile" ]; then
    mv "$rcfile" /tmp/ntp-S98sysntpd
    ntp_service "sysntpd disabled in rc.d" 1 1 - ''
    mv /tmp/ntp-S98sysntpd "$rcfile"
fi
# with its marker the script leaves a deleted option deleted
uci -q delete ax3200.defaults.ntp_dhcp; uci commit ax3200
uci -q delete dhcp.lan.dhcp_option; uci commit dhcp
sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
[ -n "$(uci -q get ax3200.defaults.ntp_dhcp)" ] || { echo "no marker after the run"; rc=1; }
uci -q delete dhcp.lan.dhcp_option; uci -q delete dhcp.lan.dhcp_option_force; uci commit dhcp
sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
[ -z "$(uci -q get dhcp.lan.dhcp_option)" ] || { echo "the option came back after the user deleted it"; rc=1; }
mv /tmp/ntp-dhcp.bak /etc/config/dhcp
mv /tmp/ntp-system.bak /etc/config/system
exit "$rc"
EOF
}
t_ntp_response() {
    # Without the internet ntpd answers nobody for about 20 s at a time while it looks up its
    # servers: up to eight tries of the 5 s timeout.
    local try out
    for try in 1 2 3 4 5 6 7 8; do
        if out="$(nsx lan python3 -I -c '
import socket, struct, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(5)
s.sendto(b"\x23" + 47 * b"\0", ("192.168.1.1", 123))
data = s.recv(512)
mode, seconds = data[0] & 7, struct.unpack("!I", data[40:44])[0]
print("mode", mode, "transmit", seconds)
sys.exit(0 if mode == 4 and seconds else 1)' 2>&1)"; then
            [ "$try" -eq 1 ] || info "NTP server answered on try $try of 8"
            return 0
        fi
    done
    printf '%s\n' "$out"
    return 1
}
t_tuning_custom() { # armsr has no frequency scaling: the governors of the modes must do
    local custom='{"offload":"software","wed":true,"bridger":false,"steering":"2","governor":"schedutil","sqm":false}'
    r "ubus call luci.tuning apply '{\"profile\":\"custom\",\"settings\":$custom,\"sqm_download\":0,\"sqm_upload\":0}'" |
        grep -q '"result": "ok"' || return 1
    r 'ubus call luci.tuning status' | python3 -c 'import json, sys
s = json.load(sys.stdin)
assert s["profile"] == "custom" and s["settings"]["offload"] == "software", json.dumps(s)[:500]' || return 1
    r "ubus call luci.tuning apply '{\"profile\":\"balanced\",\"settings\":{},\"sqm_download\":0,\"sqm_upload\":0}'" >/dev/null || return 1
    r 'ubus call luci.tuning status' | grep -q '"profile": "balanced"'
}
t_tuning_sqm_kept() { # SQM that stays on keeps the rates and the script of the SQM QoS page
    r 'sh -s' <<'EOF'
q='sqm.@queue[0]'
apply() { # governor, download and upload in kbit/s
    ubus call luci.tuning apply "{\"profile\":\"custom\",\"settings\":{\"offload\":\"software\",\"wed\":true,\"bridger\":false,\"steering\":\"2\",\"governor\":\"$1\",\"sqm\":true},\"sqm_download\":$2,\"sqm_upload\":$3}" |
        grep -q '"result": "ok"'
}
queue() { echo "$(uci -q get "$q.enabled") $(uci -q get "$q.download") $(uci -q get "$q.upload") $(uci -q get "$q.script")"; }
expect() { [ "$(queue)" = "$1" ] && return; echo "SQM queue: $(queue), expected: $1"; rc=1; }
rc=0
cp /etc/config/sqm /etc/config/tuning /tmp/
apply schedutil 90000 15000 || rc=1
expect '1 90000 15000 piece_of_cake.qos'
uci -q batch <<EOC
set $q.download=12500
set $q.upload=384
set $q.script=layer_cake.qos
commit sqm
EOC
apply performance 12500 384 || rc=1
expect '1 12500 384 layer_cake.qos'
# 0: sqm-scripts does not shape that direction
uci set "$q.upload=0"
uci commit sqm
apply schedutil 12500 0 || rc=1
expect '1 12500 0 layer_cake.qos'
apply schedutil 0 0 || rc=1
expect '1 12500 0 layer_cake.qos'
mv /tmp/sqm /tmp/tuning /etc/config/
ubus call luci.tuning apply '{"profile":"balanced","settings":{},"sqm_download":0,"sqm_upload":0}' | grep -q '"result": "ok"' || rc=1
exit "$rc"
EOF
}

t_tuning_sqm_queue() { # the mode finds the queue of the WAN among several, wherever it stands
    r 'sh -s' <<'EOF'
wan=$(uci get network.wan.device)
apply() { # mode, download and upload in kbit/s
    ubus call luci.tuning apply "{\"profile\":\"$1\",\"settings\":{},\"sqm_download\":${2:-0},\"sqm_upload\":${3:-0}}" |
        grep -q '"result": "ok"' || rc=1
}
queues() { # one per argument: interface enabled download upload
    local q
    for q in "$@"; do
        printf "config queue\n\toption interface '%s'\n\toption enabled '%s'\n\toption download '%s'\n\toption upload '%s'\n" $q
        printf "\toption qdisc 'cake'\n\toption script 'piece_of_cake.qos'\n"
    done > /etc/config/sqm
}
expect() { # is SQM on for the page, then the queues
    local i=0 o got
    got="$(ubus call luci.tuning status | grep -o '"sqm": [tf][a-z]*' | cut -d' ' -f2)"
    while uci -q get "sqm.@queue[$i]" >/dev/null; do
        got="$got;"
        for o in interface enabled download upload; do got="$got $(uci -q get "sqm.@queue[$i].$o")"; done
        i=$((i + 1))
    done
    [ "$got" = "$1" ] && return
    echo "SQM: $got, expected: $1"
    rc=1
}
rc=0
cp /etc/config/sqm /etc/config/tuning /tmp/
# the queue in use is the second one, behind one of the LAN or the example of sqm-scripts
queues 'br-lan 0 73000 8000' "$wan 1 12500 384"
expect "true; br-lan 0 73000 8000; $wan 1 12500 384"
apply balanced
expect "false; br-lan 0 73000 8000; $wan 0 12500 384"
queues 'eth9 0 85000 10000' "$wan 1 12500 384" "$wan 1 30000 5000"
apply sqm 50000 20000
expect "true; eth9 0 85000 10000; $wan 1 50000 20000; $wan 0 30000 5000"
tc qdisc show dev "$wan" | grep -q 'cake.*bandwidth 20Mbit' || { echo "no CAKE with 20 Mbit/s on $wan"; rc=1; }
# a queue of the LAN alone is not SQM on the WAN, and it stays
queues 'br-lan 1 20000 30000'
expect "false; br-lan 1 20000 30000"
apply sqm 50000 20000
expect "true; br-lan 1 20000 30000; $wan 1 50000 20000"
apply balanced
expect "false; br-lan 1 20000 30000; $wan 0 50000 20000"
ubus call luci.tuning status | grep -q '"sqm_hw_offload"' || { echo "no warning about SQM with hardware offloading"; rc=1; }
# the connection above the WAN device is the WAN too
queues 'pppoe-wan 1 12500 384'
apply sqm
expect "true; $wan 1 12500 384"
# a device that happens to end in -wan is not the WAN; only a protocol device of interface wan is
queues 'backup-wan 1 18000 2200' "$wan 1 12500 384"
expect "true; backup-wan 1 18000 2200; $wan 1 12500 384"
apply balanced
expect "false; backup-wan 1 18000 2200; $wan 0 12500 384"
queues 'backup-wan 1 18000 2200'
expect "false; backup-wan 1 18000 2200"
apply sqm 50000 20000
expect "true; backup-wan 1 18000 2200; $wan 1 50000 20000"
queues 'pptp-wan 1 18000 2200' "$wan 1 12500 384"
expect "true; pptp-wan 1 18000 2200; $wan 1 12500 384"
apply balanced
expect "false; pptp-wan 1 18000 2200; $wan 0 12500 384"
queues 'br-wan 1 18000 2200' "$wan 1 12500 384"
expect "true; br-wan 1 18000 2200; $wan 1 12500 384"
apply balanced
expect "false; br-wan 1 18000 2200; $wan 0 12500 384"
# the protocols of this image (ppp, pppoe, l2tp) name the device of wan
queues 'ppp-wan 1 12500 384'
apply sqm
expect "true; $wan 1 12500 384"
queues 'l2tp-wan 1 12500 384'
apply sqm
expect "true; $wan 1 12500 384"
# a named 8021q device: the queue of its parent is the WAN's too
uci set network.v35=device; uci set network.v35.type=8021q; uci set network.v35.name=line35
uci set network.v35.ifname="$wan"; uci set network.v35.vid=35
uci set network.wan.device=line35; uci commit network
queues "$wan 1 12500 384"
apply sqm 73000 8000
expect "true; line35 1 73000 8000"
# stacked 8021q: the parent of the parent
uci set network.v36=device; uci set network.v36.type=8021q; uci set network.v36.name=line36
uci set network.v36.ifname=line35; uci set network.v36.vid=36
uci set network.wan.device=line36; uci commit network
queues "$wan 1 12500 384"
apply sqm 73000 8000
expect "true; line36 1 73000 8000"
# without a device section the .N suffix is still the parent, as before
uci -q delete network.v36; uci -q delete network.v35
uci set network.wan.device="$wan.35"; uci commit network
queues "$wan 1 12500 384"
apply sqm 73000 8000
expect "true; $wan.35 1 73000 8000"
uci set network.wan.device="$wan"; uci commit network
mv /tmp/sqm /tmp/tuning /etc/config/
apply balanced
exit "$rc"
EOF
}

t_tuning_state() { # the page sends the checksum of the settings it showed
    r 'sh -s' <<'EOF'
state() { ubus call luci.tuning status | sed -n 's/.*"state": "\([0-9a-f]*\)".*/\1/p'; }
apply() { # governor, state
    ubus call luci.tuning apply "{\"profile\":\"custom\",\"settings\":{\"offload\":\"hardware\",\"wed\":true,\"bridger\":false,\"steering\":\"2\",\"governor\":\"$1\",\"sqm\":false},\"sqm_download\":0,\"sqm_upload\":0,\"state\":\"$2\"}"
}
settings() { uci show firewall; uci show network; uci show cpufreq; uci show sqm; uci show tuning; }
q='sqm.@queue[0]'
rc=0
cp /etc/config/sqm /etc/config/tuning /tmp/
shown=$(state)
[ -n "$shown" ] && [ "$(state)" = "$shown" ] || { echo "no lasting checksum: '$shown', '$(state)'"; rc=1; }
# another page sets a rate, then one turns off flow offloading
uci set "$q.download=73000"; uci commit sqm
rate=$(state)
uci set 'firewall.@defaults[0].flow_offloading=0'; uci commit firewall
before=$(settings)
for old in "$shown" "$rate"; do
    apply performance "$old" | grep -q '"changed": true' || { echo "applied over newer settings"; rc=1; }
done
[ "$(settings)" = "$before" ] || { echo "a refused apply changed the settings"; rc=1; }
apply performance "$(state)" | grep -q '"result": "ok"' || { echo "refused with the current checksum"; rc=1; }
[ "$(uci get cpufreq.settings.governor)" = performance ] || { echo "the governor was not set"; rc=1; }
mv /tmp/sqm /tmp/tuning /etc/config/
# with SQM off and only the example queue, the two rates saved by the page are shown and in the state
uci set tuning.settings.sqm_download=90000; uci set tuning.settings.sqm_upload=15000; uci commit tuning
saved=$(state)
uci set tuning.settings.sqm_download=73000; uci set tuning.settings.sqm_upload=8000; uci commit tuning
[ "$saved" != "$(state)" ] || { echo "the saved SQM rates are not in the state"; rc=1; }
before=$(settings)
apply performance "$saved" | grep -q '"changed": true' || { echo "applied over changed saved rates"; rc=1; }
[ "$(settings)" = "$before" ] || { echo "a refused apply changed the settings after a saved rate change"; rc=1; }
ubus call luci.tuning apply '{"profile":"balanced","settings":{},"sqm_download":0,"sqm_upload":0}' | grep -q '"result": "ok"' || rc=1
exit "$rc"
EOF
}

t_tuning_bridger_count() { # nothing is in hardware here, though bridger's BPF program is on eth0
    r 'sh -s' <<'EOF'
rules() { ucode -e 'print(loadfile("/usr/share/rpcd/ucode/tuning.uc")()["luci.tuning"].status.call().bridger_hw_flows)'; }
rc=0
/etc/init.d/bridger start
i=0
until tc filter show dev eth0 ingress | grep -q not_in_hw; do
    i=$((i + 1))
    [ "$i" -lt 15 ] || { echo "no filter of bridger on eth0"; rc=1; break; }
    sleep 1
done
[ "$(rules)" = 0 ] || { echo "rules in hardware: $(rules), expected: 0"; rc=1; }
/etc/init.d/bridger stop
# tc as with one rule in hardware
mkdir /tmp/tc.bench
cat > /tmp/tc.bench/tc <<'EOC'
#!/bin/sh
cat <<EOT
filter protocol all pref 47872 bpf chain 0 handle 0x1 bridger_input:[5] direct-action not_in_hw id 5 name bridger_input jited
filter protocol all pref 49152 flower chain 0
filter protocol all pref 49152 flower chain 0 handle 0x1
  indev eth0
  skip_sw
  in_hw in_hw_count 1
EOT
EOC
chmod +x /tmp/tc.bench/tc
PATH="/tmp/tc.bench:$PATH"
[ "$(rules)" = 1 ] || { echo "rules in hardware: $(rules), expected: 1"; rc=1; }
rm -r /tmp/tc.bench
exit "$rc"
EOF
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
# A client that asks for a time server (udhcpc -O ntpsrv) gets the router's address
t_lan_ntp_dhcp() {
    cat > "$W/udhcpc-ntp.sh" <<EOF
#!/bin/sh
case "\$1" in bound|renew) echo "ntpsrv=\${ntpsrv:-}" > "$W/udhcpc-ntp.out" ;; esac
EOF
    chmod +x "$W/udhcpc-ntp.sh"
    rm -f "$W/udhcpc-ntp.out"
    nsx lan ip addr del 192.168.1.10/24 dev eth0 || return
    local rc=0
    nsx lan udhcpc -i eth0 -n -q -f -t 5 -O ntpsrv -x hostname:benchclient -s "$W/udhcpc-ntp.sh" || rc=$?
    nsx lan ip addr add 192.168.1.10/24 dev eth0 || return
    nsx lan ip route replace default via "$LAN_IP" dev eth0 || return
    [ "$rc" = 0 ] || return "$rc"
    grep -qx "ntpsrv=$LAN_IP" "$W/udhcpc-ntp.out" || { cat "$W/udhcpc-ntp.out"; return 1; }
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
t_nat() {
    wait_for 15 nsx lan ping -c 1 -W 1 198.18.0.1 || true
    nsx lan ping -c 3 -W 2 198.18.0.1
}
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
       test "$(uci -q get wireless.default_radio1.wnm_sleep_mode)" = 1
       test -z "$(uci -q get wireless.default_radio1.wnm_sleep_mode_no_keys)"
       uci -q get wireless.default_radio0.ssid | grep -q -- -2g-0
       uci -q get wireless.default_radio1.ssid | grep -q -- -5g-1'
}
# wnm_sleep_mode_no_keys of earlier releases on a kept configuration: removed once from the default
# networks, kept with the KRACK workaround on, on the user's own networks and after the marker. The
# configuration is put back.
wifi_wnm_keys() {
    r 'sh -s' <<'EOF'
rc=0
cp /etc/config/wireless /tmp/wnm-wireless.bak
# <case> <marker, - for none> <KRACK workaround, - for unset> <expected on default_radio1>
kept() {
    cp /tmp/wnm-wireless.bak /etc/config/wireless
    if [ "$2" = - ]; then uci -q delete ax3200.defaults.wnm_keys; else uci set ax3200.defaults.wnm_keys="$2"; fi
    uci commit ax3200
    uci set wireless.default_radio1.wnm_sleep_mode_no_keys=1
    [ "$3" = - ] || uci set wireless.default_radio1.wpa_disable_eapol_key_retries="$3"
    uci set wireless.wifinet7=wifi-iface; uci set wireless.wifinet7.device=radio1
    uci set wireless.wifinet7.disabled=1; uci set wireless.wifinet7.wnm_sleep_mode_no_keys=1
    uci commit wireless
    uci export wireless | grep -v wnm_sleep_mode_no_keys > /tmp/wnm-before
    sh /rom/etc/uci-defaults/99-custom-settings >/dev/null 2>&1
    uci export wireless | grep -v wnm_sleep_mode_no_keys > /tmp/wnm-after
    got="$(uci -q get wireless.default_radio1.wnm_sleep_mode_no_keys)"
    [ "$got" = "$4" ] || { echo "$1: the option is '$got', expected '$4'"; rc=1; }
    [ "$(uci -q get wireless.default_radio1.wnm_sleep_mode)" = 1 ] || { echo "$1: wnm_sleep_mode is gone"; rc=1; }
    [ "$(uci -q get wireless.wifinet7.wnm_sleep_mode_no_keys)" = 1 ] || { echo "$1: a network of the user's own changed"; rc=1; }
    [ "$(uci -q get ax3200.defaults.wnm_keys)" = 1 ] || { echo "$1: no marker"; rc=1; }
    cmp -s /tmp/wnm-before /tmp/wnm-after || { echo "$1: other Wi-Fi settings changed"; rc=1; }
    [ -z "$(uci changes)" ] || { echo "$1: uci changes left: $(uci changes)"; rc=1; }
}
kept "kept configuration" - - ''
kept "KRACK workaround off" - 0 ''
kept "KRACK workaround on" - 1 1
kept "KRACK workaround on, spelled true" - true 1
kept "set again by the user" 1 - 1
mv /tmp/wnm-wireless.bak /etc/config/wireless
rm -f /tmp/wnm-before /tmp/wnm-after
exit "$rc"
EOF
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
wifi_kept_unchanged() { # <case name> [archive]: guest commands on stdin set up the user's config
    local name="$1" archive="${2:-}"
    {
        printf '%s\n' 'rm -f /sysupgrade.tgz /tmp/sysupgrade.tar'
        printf '%s\n' 'cp /tmp/wifi-defaults.conf /etc/config/wireless'
        cat
        printf '%s\n' 'uci commit wireless'
        [ "$archive" = archive ] && printf '%s\n' ': > /sysupgrade.tgz'
    } | r 'sh -s' >/dev/null || return 1
    r 'uci export wireless' > "$W/wifi-before.txt" || return 1
    if ! r 'sh /rom/etc/uci-defaults/77_wireless' >/dev/null; then
        echo "77_wireless exited with an error ($name)"
        r 'rm -f /sysupgrade.tgz /tmp/sysupgrade.tar' >/dev/null 2>&1 || true
        return 1
    fi
    r 'uci export wireless' > "$W/wifi-after.txt" || return 1
    r 'rm -f /sysupgrade.tgz /tmp/sysupgrade.tar' >/dev/null 2>&1 || true
    if ! cmp -s "$W/wifi-before.txt" "$W/wifi-after.txt"; then
        echo "77_wireless changed the kept Wi-Fi settings ($name):"
        diff -u "$W/wifi-before.txt" "$W/wifi-after.txt" | head -n 20
        return 1
    fi
}
wifi_kept_open() {
    wifi_kept_unchanged open <<'EOS'
uci set wireless.radio0.channel=6
uci set wireless.radio0.htmode=HT40
uci set wireless.radio0.country=US
uci set wireless.default_radio0.ssid=user-open
uci set wireless.default_radio0.encryption=none
uci set wireless.default_radio0.key=
uci set wireless.default_radio0.disabled=0
EOS
}
wifi_kept_owe() {
    wifi_kept_unchanged owe <<'EOS'
uci set wireless.radio0.channel=6
uci set wireless.radio0.country=US
uci set wireless.default_radio0.ssid=user-owe
uci set wireless.default_radio0.encryption=owe
uci set wireless.default_radio0.key=
uci set wireless.default_radio0.disabled=0
EOS
}
wifi_kept_enterprise() {
    wifi_kept_unchanged enterprise <<'EOS'
uci set wireless.radio0.channel=6
uci set wireless.radio0.country=US
uci set wireless.default_radio0.ssid=user-enterprise
uci set wireless.default_radio0.encryption=wpa2
uci set wireless.default_radio0.key=
uci set wireless.default_radio0.auth_server=192.0.2.10
uci set wireless.default_radio0.auth_port=1812
uci set wireless.default_radio0.auth_secret=bench-secret
uci set wireless.default_radio0.disabled=0
EOS
}
wifi_kept_wifinet() {
    wifi_kept_unchanged wifinet <<'EOS'
uci -q delete wireless.default_radio0
uci set wireless.wifinet0=wifi-iface
uci set wireless.wifinet0.device=radio0
uci set wireless.wifinet0.network=lan
uci set wireless.wifinet0.mode=ap
uci set wireless.wifinet0.ssid=user-wifinet
uci set wireless.wifinet0.encryption=psk2
uci set wireless.wifinet0.key=userpass123
uci set wireless.wifinet0.disabled=0
uci set wireless.radio0.disabled=1
uci set wireless.radio0.channel=6
uci set wireless.radio0.country=US
EOS
}
wifi_channel_fallback() { # a forbidden channel and width, then PA as before
    r 'sh -s' <<'EOS'
set -u
fail=0
W=/tmp/wifi-fallback-check
rm -rf "$W"; mkdir -p "$W"
fail() { echo "FAIL: $*"; fail=1; }
wait_ap() {
	local n=0
	while [ "$n" -lt "$2" ]; do
		iw dev phy1-ap0 info 2>/dev/null | grep -Eq "$1" && return 0
		sleep 1; n=$((n + 1))
	done
	return 1
}
wait_log() { # <marker after BEGIN:> <wifi-scripts message>
	local n=0
	while [ "$n" -lt 60 ]; do
		logread | awk -v m="BEGIN:$1" 'index($0, m) { p = 1 } p' | grep -q "$2" && return 0
		sleep 1; n=$((n + 1))
	done
	return 1
}
[ "$(uci -q get wireless.radio1.noscan)" = 1 ] || fail "radio1 noscan is not 1"
cp /var/run/hostapd-phy1.conf "$W/pa-before.conf" 2>/dev/null || true
pa_sum=$(sha256sum /var/run/hostapd-phy1.conf 2>/dev/null | cut -d' ' -f1)
[ -n "$pa_sum" ] || fail "no hostapd-phy1.conf before the check"

# "iw reg set" returns before the kernel applies the country: make that a visible delay. Only
# radio1 changes its country, otherwise radio0 has it applied before radio1 starts.
iw=$(command -v iw)
mv "$iw" "$iw.real"
trap 'mv -f "$iw.real" "$iw"' EXIT
cat > "$iw" <<-EOF
	#!/bin/sh
	[ "\$1 \$2" = "reg set" ] || exec $iw.real "\$@"
	(sleep 0.8; exec $iw.real "\$@") >/dev/null 2>&1 &
EOF
chmod +x "$iw"

uci set wireless.radio1.country=BO
uci commit wireless
logger -t wifi-fallback "BEGIN:BO"
(wifi reload >/tmp/wifi-fallback-bo.log 2>&1 </dev/null &)
if wait_ap 'channel (149|153|157|161) \(.*width: 80 MHz' 90; then :; else
	fail "BO did not start on an allowed 80 MHz channel: $(iw dev phy1-ap0 info 2>/dev/null | tr '\n' ' ')"
fi
[ "$(uci -q get wireless.radio1.channel)" = 36 ] || fail "BO changed the configured channel"
[ "$(uci -q get wireless.radio1.htmode)" = HE80 ] || fail "BO changed the configured width"
grep -q '^channel=0$' /var/run/hostapd-phy1.conf || fail "BO hostapd config has no channel=0"
logread | awk '/BEGIN:BO/{p=1} p' | grep -q 'wifi-scripts: Country BO: channel 36 (HE80) is not allowed, using auto (HE80)' || fail "no BO fallback log line"
cp /var/run/hostapd-phy1.conf "$W/bo.conf" 2>/dev/null || true

# the channel list goes before the width: BO allows 165 at 20 MHz only
uci add_list wireless.radio1.channels=165
uci commit wireless
logger -t wifi-fallback "BEGIN:LIST"
(wifi reload >/tmp/wifi-fallback-list.log 2>&1 </dev/null &)
if wait_ap 'channel 165 \(5825 MHz\), width: 20 MHz' 90; then :; else
	fail "BO with channels 165 did not start on 165 at 20 MHz: $(iw dev phy1-ap0 info 2>/dev/null | tr '\n' ' ')"
fi
grep -q '^chanlist=165$' /var/run/hostapd-phy1.conf || fail "BO dropped the channel list"
uci -q delete wireless.radio1.channels

# channels 52-64 and 165: the 80 MHz block of 52-64 has radar channels, which acs_exclude_dfs
# skips; 165 at 20 MHz works and the list stays
uci add_list wireless.radio1.channels=52-64
uci add_list wireless.radio1.channels=165
uci commit wireless
logger -t wifi-fallback "BEGIN:DFS165"
(wifi reload >/tmp/wifi-fallback-dfs165.log 2>&1 </dev/null &)
wait_log DFS165 'wifi-scripts: Country BO: channel 36 (HE80) is not allowed, acs_exclude_dfs excludes the radar channels, using auto (HE20)' || fail "no log line for the DFS width fallback"
wait_ap 'channel 165 \(5825 MHz\), width: 20 MHz' 90 || fail "BO with channels 52-64 and 165 did not start on 165 at 20 MHz: $(iw dev phy1-ap0 info 2>/dev/null | tr '\n' ' ')"
grep -q '^chanlist=52-64 165$' /var/run/hostapd-phy1.conf || fail "BO with channels 52-64 and 165 dropped the list"
grep -q '^channel=0$' /var/run/hostapd-phy1.conf || fail "BO with channels 52-64 and 165 kept the configured channel"
# the same from automatic selection
uci -q delete wireless.radio1.channels
uci set wireless.radio1.channel=auto
uci add_list wireless.radio1.channels=52-64
uci add_list wireless.radio1.channels=165
uci commit wireless
logger -t wifi-fallback "BEGIN:DFSAUTO"
(wifi reload >/tmp/wifi-fallback-dfsauto.log 2>&1 </dev/null &)
wait_log DFSAUTO 'wifi-scripts: Country BO: acs_exclude_dfs excludes the radar channels, using auto (HE20)' || fail "no auto DFS width fallback log line"
wait_ap 'channel 165 \(5825 MHz\), width: 20 MHz' 90 || fail "BO auto with channels 52-64 and 165 did not start on 165 at 20 MHz: $(iw dev phy1-ap0 info 2>/dev/null | tr '\n' ' ')"
# only the radar channels are left at 20 MHz: keep the result without the exclusion, HE80 and the list
uci -q delete wireless.radio1.channels
uci add_list wireless.radio1.channels=52-64
uci set wireless.radio1.channel=36
uci commit wireless
logger -t wifi-fallback "BEGIN:DFSONLY"
(wifi reload >/tmp/wifi-fallback-dfsonly.log 2>&1 </dev/null &)
n=0
while [ "$n" -lt 60 ]; do
	if grep -q '^chanlist=52-64$' /var/run/hostapd-phy1.conf 2>/dev/null &&
	   logread | awk '/BEGIN:DFSONLY/{p=1} p' | grep -q 'wifi-scripts: Country BO: channel 36 (HE80) is not allowed, using auto (HE80)'; then
		break
	fi
	sleep 1; n=$((n + 1))
done
grep -q '^chanlist=52-64$' /var/run/hostapd-phy1.conf || fail "list 52-64 alone lost its channel list"
grep -q '^vht_oper_chwidth=1$' /var/run/hostapd-phy1.conf || fail "list 52-64 alone narrowed the width"
logread | awk '/BEGIN:DFSONLY/{p=1} p' | grep -q 'wifi-scripts: Country BO: channel 36 (HE80) is not allowed, using auto (HE80)' || fail "list 52-64 alone did not keep the HE80 result"
uci -q delete wireless.radio1.channels
uci set wireless.radio1.channel=36
uci commit wireless

uci set wireless.radio1.country=SV
uci commit wireless
logger -t wifi-fallback "BEGIN:SV"
(wifi reload >/tmp/wifi-fallback-sv.log 2>&1 </dev/null &)
if wait_ap 'channel 36 \(5180 MHz\), width: 20 MHz' 60; then :; else
	fail "SV did not start on 36 at 20 MHz: $(iw dev phy1-ap0 info 2>/dev/null | tr '\n' ' ')"
fi
[ "$(uci -q get wireless.radio1.channel)" = 36 ] || fail "SV changed the configured channel"
[ "$(uci -q get wireless.radio1.htmode)" = HE80 ] || fail "SV changed the configured width"
grep -q '^channel=36$' /var/run/hostapd-phy1.conf || fail "SV hostapd config has no channel=36"
logread | awk '/BEGIN:SV/{p=1} p' | grep -q 'wifi-scripts: Country SV: channel 36 (HE80) is not allowed, using 36 (HE20)' || fail "no SV fallback log line"
cp /var/run/hostapd-phy1.conf "$W/sv.conf" 2>/dev/null || true

uci set wireless.radio1.country=PA
uci commit wireless
logger -t wifi-fallback "BEGIN:PA"
(wifi reload >/tmp/wifi-fallback-pa.log 2>&1 </dev/null &)
if wait_ap 'channel 36 \(5180 MHz\), width: 80 MHz' 60; then :; else
	fail "PA did not return to 36 at 80 MHz: $(iw dev phy1-ap0 info 2>/dev/null | tr '\n' ' ')"
fi
[ "$(sha256sum /var/run/hostapd-phy1.conf 2>/dev/null | cut -d' ' -f1)" = "$pa_sum" ] || fail "PA hostapd config differs from before the check"
logread | awk '/BEGIN:PA/{p=1} p' | grep -q 'wifi-scripts: Country PA:' && fail "PA logged a channel fallback"
exit "$fail"
EOS
}

wifi_kept_archive() {
    wifi_kept_unchanged archive archive <<'EOS'
uci set wireless.default_radio0.ssid=OpenWrt
uci set wireless.default_radio0.encryption=none
uci set wireless.default_radio0.key=
uci set wireless.default_radio0.disabled=1
uci set wireless.default_radio1.ssid=OpenWrt
uci set wireless.default_radio1.encryption=none
uci set wireless.default_radio1.key=
uci set wireless.default_radio1.disabled=1
EOS
}
# --- Wi-Fi defaults with mac80211_hwsim: the stock OpenWrt networks get the AX3200 defaults;
# kept user configurations (open, OWE, WPA-Enterprise, a wifinet without default_radio on an off
# radio) and the untouched networks while an empty /sysupgrade.tgz is present stay identical.
test_wifi_group() {
    group_start
    section "Wi-Fi defaults with mac80211_hwsim"
    # Give both networks the state that "wifi config" creates, so the fixed 77_wireless sets
    # them up again.
    r 'rm -f /sysupgrade.tgz /tmp/sysupgrade.tar
       uci set wireless.radio0.log_level=0; uci set wireless.radio1.log_level=0
       uci set wireless.radio0.band=2g; uci set wireless.radio0.channel=1; uci set wireless.radio0.htmode=HT20
       uci set wireless.radio1.band=5g; uci set wireless.radio1.channel=36; uci set wireless.radio1.htmode=HE80
       uci set wireless.default_radio0.ssid=OpenWrt
       uci set wireless.default_radio0.encryption=none
       uci set wireless.default_radio0.key=
       uci set wireless.default_radio0.disabled=1
       uci set wireless.default_radio1.ssid=OpenWrt
       uci set wireless.default_radio1.encryption=none
       uci set wireless.default_radio1.key=
       uci set wireless.default_radio1.disabled=1
       uci commit wireless; sh /rom/etc/uci-defaults/77_wireless' >/dev/null
    check "77_wireless supplies the AX3200 2.4/5 GHz bands, channel, mode, country, SSID and encryption" wifi_config_valid
    # The first boot saw 6 GHz radios, so the ACS presets of 99-custom-settings matched no band
    # and only set their marker. Clear the marker and run the script again with the AX3200 bands;
    # its other once-per-configuration blocks keep their own markers and stay as they are.
    r 'uci -q delete ax3200.defaults.acs; uci commit ax3200; sh /rom/etc/uci-defaults/99-custom-settings' >/dev/null
    check "99-custom-settings ACS presets for the 2.4 and 5 GHz radios" wifi_acs_presets
    check "99-custom-settings removes wnm_sleep_mode_no_keys of earlier releases once, not with the KRACK workaround on or on the user's own networks" wifi_wnm_keys
    r 'cp /etc/config/wireless /tmp/wifi-defaults.conf' >/dev/null
    check "an open user network keeps its name, channel, width, country and encryption without an archive" wifi_kept_open
    check "an OWE user network keeps its settings without an archive" wifi_kept_owe
    check "a WPA-Enterprise user network keeps its settings without an archive" wifi_kept_enterprise
    check "a wifinet without default_radio stays as it is on a radio that is off" wifi_kept_wifinet
    check "an untouched OpenWrt network stays off and identical while /sysupgrade.tgz exists" wifi_kept_archive
    r 'rm -f /sysupgrade.tgz /tmp/sysupgrade.tar
       cp /tmp/wifi-defaults.conf /etc/config/wireless
       rm -f /tmp/wifi-defaults.conf' >/dev/null
    r 'wifi reload >/tmp/qemu-bench-wifi-reload.log 2>&1 &' >/dev/null
    wait_for 90 wifi_aps_ready || true
    check "hostapd starts APs on both hwsim radios (2.4 GHz WPA2, 5 GHz SAE-mixed)" wifi_aps_ready
    r 'logread | grep -E "hostapd|netifd: radio[01]" | tail -n 80' | while IFS= read -r line; do
        result "INFO  hostapd: $line"
    done
    check "a country that forbids channel 36 starts on an allowed channel, within the channel list and with acs_exclude_dfs skipping the radar blocks (BO), one that forbids the width at 36 starts at 20 MHz (SV), and PA keeps its 36/80 configuration, each applied late by the kernel" wifi_channel_fallback
    group_done Wi-Fi
}

# --- A client that changes the access point: two hwsim access points in br-lan and a station with one
# MAC address, during one routed download. With the router's setting for hardware offloading the ports
# of br-lan are in the flowtable, here without hardware behind them. The flow leaves through the access
# point itself and has to be taken down when the bridge sees the client at the other one (kernel patch
# 991): without that the download keeps going to the one that the client has left. hwsim is like the
# 2.4 GHz radio here. The 5 GHz radio also needs 992, for the path that WED takes: only the router can
# show that. The [OFFLOAD] mark of the connection is no use after a change: 989, which keeps it, is not
# in this kernel.
roam_past_bridge() { # over 2 s: the station receives, and the bridge interface sends next to nothing
    # shellcheck disable=SC2046
    set -- $(r 'sh /tmp/roam-guest.sh counters; sleep 2; sh /tmp/roam-guest.sh counters')
    [ "$#" -eq 4 ] || { echo "no counters: $*"; return 1; }
    [ $(($3 - $1)) -gt 1000000 ] && [ $((($4 - $2) * 10)) -lt $(($3 - $1)) ] ||
        { echo "in 2 s the station received $(($3 - $1)) bytes, br-lan sent $(($4 - $2))"; return 1; }
}
roam_change() { # <ssid> <MHz>: seconds from the association until 1 MB has arrived, at most 15
    r "sh /tmp/roam-guest.sh go $1 $2 || exit 1
       a=\$(sh /tmp/roam-guest.sh counters); a=\${a% *}; t=0
       while [ \$t -lt 15 ]; do
           sleep 1; t=\$((t + 1)); b=\$(sh /tmp/roam-guest.sh counters); b=\${b% *}
           [ \$((b - a)) -gt 1000000 ] && { echo \"data after \$t s\"; exit 0; }
       done
       echo \"\$((b - a)) bytes in 15 s\"; exit 1" > "$W/roam-change.txt" 2>&1 ||
        { cat "$W/roam-change.txt"; return 1; }
}
roam_cleanup() {
    [ -f "$W/roam-server.pid" ] && kill "$(cat "$W/roam-server.pid")" 2>/dev/null
    rm -f "$W/roam-server.pid"
    r 'for p in $(pidof nc); do kill "$p"; done; sh /tmp/roam-guest.sh cleanup' >/dev/null 2>&1 || true
}
test_roam_group() {
    local out i ssid mhz
    group_start
    section "Offloaded download of a client that changes the access point"
    r 'cat > /tmp/roam-guest.sh' < tests/qemu/roam-guest.sh
    if ! out="$(r 'sh /tmp/roam-guest.sh setup' 2>&1)"; then
        result "FAIL  two hwsim access points in br-lan and a station start: $(tail -n 3 <<<"$out" | tr '\n' ' ')"
        FAILS=$((FAILS + 1)); roam_cleanup; group_done Roam; return
    fi
    r 'uci set firewall.@defaults[0].flow_offloading=1; uci set firewall.@defaults[0].flow_offloading_hw=1
       uci commit firewall; fw4 -q reload' >/dev/null 2>&1 || true
    nsx wan python3 -c 'import socket
s = socket.create_server(("198.18.0.1", 5202))
c = s.accept()[0]
while True:
    c.sendall(bytes(65536))' >/dev/null 2>&1 &
    echo "$!" > "$W/roam-server.pid"
    sleep 1
    r 'ip netns exec sta sh -c "sleep 600 | nc 198.18.0.1 5202 >/dev/null 2>&1 &" >/dev/null 2>&1 </dev/null' || true
    wait_for 20 roam_past_bridge || true
    check "an offloaded download to a Wi-Fi client leaves through its access point, not through br-lan" roam_past_bridge
    for i in 1 2 3 4; do
        if [ $((i % 2)) -eq 1 ]; then ssid=roam5 mhz=5180; else ssid=roam2 mhz=2412; fi
        check "change $i, to $ssid: the same download goes on" roam_change "$ssid" "$mhz"
        info "change $i: $(cat "$W/roam-change.txt")"
        wait_for 10 roam_past_bridge || true
        check "change $i, to $ssid: it is offloaded again" roam_past_bridge
    done
    roam_cleanup
    group_done Roam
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
        sleep 1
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
        sleep 1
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

# The router has no battery-backed clock and can boot with one that is months behind. The proxies then
# refuse the certificates, so no name resolves, those of the time servers neither. The image has two
# time servers by address for this. The clock goes 120 days back: first no name may resolve, then,
# with a time server on 162.159.200.1, the clock and the names must come back. ntpd needs about 42 s:
# it first tries the four names twice (RESEARCH.md section 18).
doh_ntp_server() {
    cat > "$W/ntp-server.py" <<'PY'
import socket, struct, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("162.159.200.1", 123))
while True:
    d, a = s.recvfrom(512)
    t = time.time() + 2208988800
    ts = struct.pack("!II", int(t), int(t % 1 * 2 ** 32))
    s.sendto(struct.pack("!BBbbII4s", 0x24, 1, d[2], -20, 0, 0, b"LOCL") + ts + d[40:48] + ts + ts, a)
PY
    nsx wan ip addr add 162.159.200.1/32 dev lo 2>/dev/null || true
    nsx wan python3 -I "$W/ntp-server.py" > "$W/ntp-server.log" 2>&1 &
    echo "$!" > "$W/ntp-server.pid"
}

doh_clock_right() {
    local off
    off="$(( $(date +%s) - $(r 'date +%s') ))"
    [ "${off#-}" -le 5 ]
}

doh_clock_name() { [ "$(nsx lan dig +short +time=2 +tries=1 "$1" @192.168.1.1)" = "198.18.0.1" ]; }

t_doh_clock() {
    local rc=0 start
    r "/etc/init.d/sysntpd stop; /etc/init.d/https-dns-proxy stop; date -s @$(( $(date +%s) - 120 * 86400 ))
       /etc/init.d/https-dns-proxy start" >/dev/null 2>&1
    if ! wait_for 30 r '[ "$(pgrep https-dns-proxy | wc -l)" -ge 4 ]'; then
        echo "the proxies did not start with the clock behind"; rc=1
    elif sleep 3; doh_clock_name clock1.probe.bench.example; then
        echo "a name resolves with the clock 120 days behind, so there is nothing to test"; rc=1
    else
        doh_ntp_server
        start="$(date +%s)"
        r '/etc/init.d/sysntpd start'
        if ! wait_for 120 doh_clock_right; then
            echo "the clock is still behind after 120 s: $(r 'date; uci -q get system.ntp.server' | tr '\n' ' ')"; rc=1
        elif ! wait_for 60 doh_clock_name clock2.probe.bench.example; then
            echo "the clock is right, but no name resolves"; rc=1
        else
            echo "clock and names back after $(( $(date +%s) - start )) s" > "$W/doh-clock.txt"
        fi
        kill "$(cat "$W/ntp-server.pid")" 2>/dev/null || true
        nsx wan ip addr del 162.159.200.1/32 dev lo 2>/dev/null || true
    fi
    [ "$rc" = 0 ] || r "date -s @$(date +%s); /etc/init.d/https-dns-proxy restart; /etc/init.d/sysntpd restart" >/dev/null 2>&1
    return "$rc"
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
    check "with the clock 120 days behind the time server by address brings back the clock and the names" t_doh_clock
    if [ -f "$W/doh-clock.txt" ]; then while IFS= read -r line; do info "$line"; done < "$W/doh-clock.txt"; fi
    group_done DoH
}

# --- The updater (luci-app-fwupdate) with Keep my packages, and sysupgrade with kept settings on
# the UEFI image. The twin must carry a release tag (AX3200_RELEASE on the build); with an empty
# RELEASE in /etc/ax3200_release the group skips. The release server and the build's package
# repositories run on the internet host of the WAN namespace: the router plays the previous
# release r98, the server offers this image as r99. The flash keeps the settings; after it the
# router installs the user's packages again from the served repository and restarts once more.
# One radio has an open user network with its own channel, the other the untouched, off OpenWrt
# network; wireless is compared across the flash with the other settings, and on the downgrade
# group's return from r16 (old 77_wireless) against what r16 left.
# Before the flash the group checks the updater's error answers: an untrusted certificate, an
# https -> http redirect, an HTTP 404, a port with nothing on it and an image that stalls.
# The group needs the doh group's CA and servers for the leak capture of the flash: run it after.
FWU_TAG="v25.12.7-ax3200-r99"
FWU_PREV="v25.12.7-ax3200-r98"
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

fwu_uci_export() { # [wireless]: the settings compared across a flash
    local configs='network system watchcat https-dns-proxy ax3200'
    [ "${1:-}" = wireless ] && configs="$configs wireless"
    r "for c in $configs; do uci export \"\$c\"; done"
}

fwu_release() { # <tag> <out> [support-url] [updater-package]: the release.json the workflow script would publish
    local img extra=()
    img="$FWU_SRV/releases/download/$1/$(basename "$FWU_IMG")"
    mkdir -p "$(dirname "$img")"
    ln -sfn "$PWD/$FWU_IMG" "$img"
    if [ $# -ge 3 ] && [ "$3" != "-" ]; then
        extra+=(--support-url "$3")
    fi
    if [ $# -ge 4 ] && [ -n "$4" ]; then
        extra+=(--updater "$4")
    fi
    bench_git python3 .github/scripts/fwupdate-release-json.py --id ax3200 --tag "$1" \
        --commit "$(bench_git git rev-parse HEAD)" --repo-url "$FWU_URL" --image "$img" \
        "${extra[@]}" > "$2"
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

# The updater's error answers, checked between the download checks and the flash: an untrusted
# certificate, a redirect from https to http, an HTTP 404, a dead port and an image that stalls.
# The https server answers on the WAN host with a certificate from a CA of its own, which the
# router does not trust. The two https checks pin "198.18.0.1 probe.bench.example" in the
# router's /etc/hosts while they run — the bench's plain-DNS path does not answer that name for
# the router's own lookups (only the DoH path does) — and restore the file afterwards; the
# redirect check also adds the CA to the router's CA file and restores it.
FWU_HTTPS_HOST="probe.bench.example"
FWU_HTTPS_PORT=8443
FWU_SLOW_PORT=8099

fwu_write_certs() {
    cat > "$W/fwu-certs.py" <<'PY'
import datetime, sys
from cryptography import x509
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa

W, name = sys.argv[1], sys.argv[2]
now = datetime.datetime.now(datetime.timezone.utc)

def write(path, data):
    with open(path, "wb") as f:
        f.write(data)

ca_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "QEMU bench fwupdate CA")])
ca = (x509.CertificateBuilder()
      .subject_name(ca_name).issuer_name(ca_name).public_key(ca_key.public_key())
      .serial_number(x509.random_serial_number())
      .not_valid_before(now - datetime.timedelta(days=1))
      .not_valid_after(now + datetime.timedelta(days=30))
      .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
      .sign(ca_key, hashes.SHA256()))
srv_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
srv = (x509.CertificateBuilder()
       .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)]))
       .issuer_name(ca_name).public_key(srv_key.public_key())
       .serial_number(x509.random_serial_number())
       .not_valid_before(now - datetime.timedelta(days=1))
       .not_valid_after(now + datetime.timedelta(days=30))
       .add_extension(x509.SubjectAlternativeName([x509.DNSName(name)]), critical=False)
       .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
       .sign(ca_key, hashes.SHA256()))
write(W + "/fwu-ca.pem", ca.public_bytes(serialization.Encoding.PEM))
write(W + "/fwu-server.pem", srv.public_bytes(serialization.Encoding.PEM))
write(W + "/fwu-server.key", srv_key.private_bytes(
    serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL,
    serialization.NoEncryption()))
PY
    python3 "$W/fwu-certs.py" "$W" "$FWU_HTTPS_HOST"
}

fwu_https_start() { # <redirect|serve>: release.json over TLS from the WAN host
    cat > "$W/fwu-https.py" <<'PY'
import http.server, socket, ssl, sys

W, mode, port = sys.argv[1], sys.argv[2], int(sys.argv[3])

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if mode == 'redirect':
            self.send_response(302)
            self.send_header('Location', 'http://198.18.0.1:8080/release.json')
            self.send_header('Content-Length', '0')
            self.end_headers()
        else:
            data = open(W + '/release-https.json', 'rb').read()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        self.wfile.flush()
        # End with a TCP half-close: python's SSLSocket.shutdown() drops the TLS layer without a
        # close_notify, but the FIN keeps the peer from reading an abrupt close. With a plain
        # close curl's OpenSSL backend printed "(56) OpenSSL SSL_read: ... unexpected eof while
        # reading".
        try:
            self.request.shutdown(socket.SHUT_WR)
        except OSError:
            pass
    def log_message(self, fmt, *args):
        sys.stderr.write('fwu-https %s\n' % (fmt % args))

class TLSHTTPServer(http.server.HTTPServer):
    def __init__(self, addr, handler, ctx):
        self.ctx = ctx
        super().__init__(addr, handler)
    def get_request(self):
        sock, addr = self.socket.accept()
        return self.ctx.wrap_socket(sock, server_side=True), addr

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(W + '/fwu-server.pem', W + '/fwu-server.key')
TLSHTTPServer(('198.18.0.1', port), H, ctx).serve_forever()
PY
    nsx wan python3 "$W/fwu-https.py" "$W" "$1" "$FWU_HTTPS_PORT" > "$W/fwu-https-$1.log" 2>&1 &
    echo "$!" > "$W/fwu-https.pid"
    fwu_https_up() { # the status line is the answer; curl may report 56 on other paths later
        local code
        code="$(nsx wan curl -ks -o /dev/null -w '%{http_code}' --max-time 3 \
            --resolve "$FWU_HTTPS_HOST:$FWU_HTTPS_PORT:198.18.0.1" \
            "https://$FWU_HTTPS_HOST:$FWU_HTTPS_PORT/release.json" 2>/dev/null)"
        [ "$code" = 302 ] || [ "$code" = 200 ]
    }
    wait_for 20 fwu_https_up
}

fwu_https_stop() {
    [ -f "$W/fwu-https.pid" ] && kill "$(cat "$W/fwu-https.pid")" 2>/dev/null
    rm -f "$W/fwu-https.pid"
}

fwu_slow_start() { # release.json fast, the image behind its base URL at about 100 bytes/s
    cat > "$W/fwu-slow.py" <<'PY'
import http.server, sys, time

W, port = sys.argv[1], int(sys.argv[2])

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/release.json':
            data = open(W + '/release-slow.json', 'rb').read()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        data = open(W + '/release-slow.img', 'rb')
        size = data.seek(0, 2)
        data.seek(0)
        self.send_response(200)
        self.send_header('Content-Length', str(size))
        self.end_headers()
        try:
            while True:
                chunk = data.read(100)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
                time.sleep(1)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, fmt, *args):
        sys.stderr.write('fwu-slow %s\n' % (fmt % args))

http.server.HTTPServer(('198.18.0.1', port), H).serve_forever()
PY
    nsx wan python3 "$W/fwu-slow.py" "$W" "$FWU_SLOW_PORT" > "$W/fwu-slow.log" 2>&1 &
    echo "$!" > "$W/fwu-slow.pid"
    fwu_slow_up() {
        nsx wan python3 -c "import socket; s = socket.create_connection(('198.18.0.1', $FWU_SLOW_PORT), 2); s.close()"
    }
    wait_for 20 fwu_slow_up
}

fwu_slow_stop() {
    [ -f "$W/fwu-slow.pid" ] && kill "$(cat "$W/fwu-slow.pid")" 2>/dev/null
    rm -f "$W/fwu-slow.pid"
}

fwu_release_slow() { # the release.json of the slow server: image URLs under its own base
    ln -sfn "$PWD/$FWU_IMG" "$W/release-slow.img"
    bench_git python3 .github/scripts/fwupdate-release-json.py --id ax3200 --tag "$FWU_TAG" \
        --commit "$(bench_git git rev-parse HEAD)" \
        --repo-url "http://198.18.0.1:$FWU_SLOW_PORT" \
        --image "$W/release-slow.img" > "$W/release-slow.json"
}

fwu_release_https() { # the release.json the https server serves: URLs under its own base
    bench_git python3 .github/scripts/fwupdate-release-json.py --id ax3200 --tag "$FWU_TAG" \
        --commit "$(bench_git git rev-parse HEAD)" \
        --repo-url "https://$FWU_HTTPS_HOST:$FWU_HTTPS_PORT" \
        --image "$FWU_SRV/releases/download/$FWU_TAG/$(basename "$FWU_IMG")" > "$W/release-https.json"
}

fwu_url() { # <url>: the hidden url option of the check
    r "uci set fwupdate.settings.url='$1'; uci commit fwupdate"
}

fwu_url_reset() { fwu_url "$FWU_URL/release.json"; }

t_fwu_setup() { # the router plays r98 and reads the served package repositories
    r 'sh -s' <<EOS || return 1
grep -E "^(REPO|COMMIT)=" /etc/ax3200_release > /tmp/fwu-release.new
{ echo "RELEASE='$FWU_PREV'"; cat /tmp/fwu-release.new; } > /etc/ax3200_release
rm -f /tmp/fwu-release.new
EOS
    r "uci set fwupdate.settings.url='$FWU_URL/release.json'; uci commit fwupdate" || return 1
    r 'cat > /etc/apk/repositories.d/customfeeds.list' < <(printf '%s\n' $FWU_REPO_URLS) || return 1
    r "echo '# the bench uses its own repositories' > /etc/apk/repositories.d/distfeeds.list
       apk update" | grep -q 'OK: [1-9][0-9]* distinct packages available'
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
       uci set wireless.radio0.band=2g
       uci set wireless.radio0.channel=6
       uci set wireless.radio0.htmode=HT20
       uci set wireless.radio0.country=PA
       uci set wireless.radio0.disabled=0
       uci set wireless.default_radio0.ssid=qemu-bench-open
       uci set wireless.default_radio0.encryption=none
       uci -q delete wireless.default_radio0.key
       uci set wireless.default_radio0.disabled=0
       uci set wireless.radio1.band=5g
       uci set wireless.radio1.channel=36
       uci set wireless.radio1.htmode=HE80
       uci set wireless.radio1.country=PA
       uci set wireless.radio1.disabled=1
       uci set wireless.default_radio1.ssid=OpenWrt
       uci set wireless.default_radio1.encryption=none
       uci set wireless.default_radio1.key=
       uci set wireless.default_radio1.disabled=1
       uci commit wireless
       /etc/init.d/https-dns-proxy restart' >/dev/null || return 1
    fwu_uci_export wireless > "$W/fwu-uci-before.txt" || return 1
    fwu_uci_export > "$W/fwu-uci-before-base.txt"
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

# The progress the page shows while a download runs: what luci.fwupdate status (the rpcd plugin
# the page polls) answers while a watcher on the router samples it. The download starts afresh:
# checking (the release is read again), downloading with bytes of firmware.part, downloading with
# verifying set (the image is checked; the core reports done 0 once firmware.part is renamed),
# ready at the full size. The page treats the verifying flag as busy and at 100 %, and its percent
# never goes back.
t_fwu_progress() {
    r 'rm -f /tmp/fwupdate/download.json /tmp/fwupdate/firmware.bin /tmp/fwu-watch.log' || return 1
    r 'cat > /tmp/fwu-watch.uc' <<'EOS' || return 1
import { writefile } from 'fs';
const methods = loadfile('/usr/share/rpcd/ucode/fwupdate.uc')()['luci.fwupdate'];
let last = '', out = '';
const put = () => writefile('/tmp/fwu-watch.log', out);
for (let i = 0; i < 1500; i++) {
    let d = null;
    try { d = methods.status.call({ args: {} }).download; } catch (e) { }
    if (d) {
        const line = sprintf('%s %d %d %d %d', d.state || '?', d.verifying ? 1 : 0, d.checking ? 1 : 0, d.done || 0, d.size || 0);
        if (line != last) {
            out += line + '\n';
            last = line;
            put();
        }
        if (d.state == 'ready' || d.state == 'error')
            break;
    }
    sleep(30);
}
EOS
    r '(ucode /tmp/fwu-watch.uc) </dev/null >/dev/null 2>&1 &' || return 1
    sleep 1
    r '/usr/libexec/fwupdate download' || return 1
    sleep 1
    r 'cat /tmp/fwu-watch.log' > "$W/fwu-progress.txt" || return 1
    python3 - "$W/fwu-progress.txt" <<'EOS'
import sys
rows = [l.split() for l in open(sys.argv[1]) if l.strip()]
names = []
for s, ver, chk, _, _ in rows:
    names.append(s + ('(check)' if chk == '1' else '(verifying)' if ver == '1' else ''))
print('states:', ' '.join(names))
assert rows and rows[-1][0:3] == ['ready', '0', '0'], 'the last sample is not ready'
assert not any(s == 'verifying' for s, _, _, _, _ in rows), 'state verifying must stay downloading'
assert any(s == 'downloading' and ver == '1' and chk == '0' for s, ver, chk, _, _ in rows), 'no verifying flag seen'
prog = [(s, int(ver), int(done), int(size)) for s, ver, chk, done, size in rows if chk == '0']
assert len(prog) >= 2, 'too few progress samples'
pct, verified, dl_dones = 0, False, []
for s, ver, done, size in prog:
    if s == 'downloading' and ver == 0:
        assert size > 0 and 0 <= done <= size, 'downloading at %d of %d' % (done, size)
        dl_dones.append(done)
        shown = done * 100 // size
    elif s == 'downloading' and ver == 1:
        assert size > 0 and done in (0, size), 'verifying at %d of %d' % (done, size)
        verified = True
        shown = 100
    elif s == 'ready':
        assert ver == 0 and size > 0 and done == size, 'ready at %d of %d' % (done, size)
        shown = 100
    else:
        raise AssertionError('unexpected state %s' % s)
    shown = max(0, min(100, shown))
    assert shown >= pct, 'the page percent went back: %d -> %d' % (pct, shown)
    pct = shown
assert verified, 'no verifying flag in the progress samples'
assert pct == 100, 'the page did not reach 100 %'
assert dl_dones == sorted(dl_dones), 'downloaded bytes went back: %r' % dl_dones
EOS
}

# The error text of a failed restore (the page's "Details" of a waiting restore): apk_error()
# lists the failed repositories and each distinct message once, whole lines, at most 600
# characters; an apk add error keeps its lines from the ERROR line on.
t_fwu_apk_error() {
    r 'cat > /tmp/fwu-apkerr.uc' <<'EOS' || return 1
import { apk_error } from 'fwupdate.packages';
print(apk_error('ERROR: wget: exited with error 4\n' +
    'WARNING: updating and opening https://downloads.openwrt.org/releases/25.12.7/targets/mediatek/mt7622/packages/packages.adb: unexpected end of file\n' +
    'wgetFailed to send request: Operation not permitted\n' +
    'ERROR: wget: exited with error 4\n' +
    'WARNING: updating and opening https://downloads.openwrt.org/releases/25.12.7/targets/mediatek/mt7622/kmods/6.12.122-1-ab/packages.adb: unexpected end of file\n' +
    'wgetFailed to send request: Operation not permitted\n' +
    'WARNING: updating and opening http://198.18.0.1:8080/repo/repo0/packages.adb: unexpected end of file\n' +
    'wgetFailed to send request: Operation not permitted\n' +
    '2 unavailable, 0 stale; 0 distinct packages available\n') + '\n---\n');
print(apk_error('ERROR: unable to select packages:\n  foo (no such package):\n    required by: world[foo]\n') + '\n---\n');
let big = '';
for (let i = 0; i < 30; i++)
    big += 'ERROR: wget: exited with error 4\nWARNING: updating and opening https://downloads.openwrt.org/releases/25.12.7/targets/mediatek/mt7622/r' + i + '/packages.adb: unexpected end of file\nwgetFailed to send request: Operation not permitted\n';
print(apk_error(big) + '\n');
EOS
    r 'ucode -L /usr/share/ucode /tmp/fwu-apkerr.uc' > "$W/fwu-apkerr.txt" || return 1
    python3 - "$W/fwu-apkerr.txt" <<'EOS'
import re, sys
parts = open(sys.argv[1]).read().split('\n---\n')
assert len(parts) == 3, 'expected 3 parts, got %d' % len(parts)
repo_sec, add_sec, big = parts
# failed repositories and distinct messages, once each
lines = repo_sec.strip().split('\n')
assert lines[0] == 'Repositories:' and len(lines) == 7, lines
urls = [l[2:] for l in lines[1:4]]
assert len(set(urls)) == 3 and all(u.startswith('https://downloads.openwrt.org/') or u.startswith('http://198.18.0.1:8080/') for u in urls), urls
assert lines[4] == 'Messages:' and lines[5] == '  unexpected end of file' and lines[6] == '  Failed to send request: Operation not permitted', lines
assert 'wgetFailed' not in repo_sec and 'ERROR' not in repo_sec, repo_sec
# an apk add error keeps the ERROR line and the lines below it, indentation included
assert add_sec.strip().split('\n') == ['ERROR: unable to select packages:', '  foo (no such package):', '    required by: world[foo]'], add_sec
# many repositories: cut on whole lines at 600 characters
bl = big.strip().split('\n')
assert bl[0] == 'Repositories:' and bl[-1] == '...' and len(big) <= 605, (len(big), bl[-1])
assert len(bl) >= 6, bl
assert all(re.match(r'^  https://downloads\.openwrt\.org/releases/25\.12\.7/targets/mediatek/mt7622/r\d+/packages\.adb$', l) for l in bl[1:-1]), bl
EOS
}

fwu_srv_count() { # <fixed substring of the request line>: requests in the release server log
    [ -f "$W/fwu-srv.log" ] || { echo 0; return 0; }
    grep -c "GET .*$1" "$W/fwu-srv.log" || true
}

fwu_srv_requests() { # all requests the release server answered
    [ -f "$W/fwu-srv.log" ] || { echo 0; return 0; }
    grep -c '"GET ' "$W/fwu-srv.log" || true
}

t_fwu_reuse() { # a second download of the same release reuses the verified image
    local sum r0 i0 r1 i1 t0 t1 elapsed
    sum="$(r 'sha256sum /tmp/fwupdate/firmware.bin' | cut -d' ' -f1)" || return 1
    r0="$(fwu_srv_count '/release.json')"
    i0="$(fwu_srv_count '/releases/download/')"
    t0=$(date +%s)
    r '/usr/libexec/fwupdate download' || return 1
    t1=$(date +%s)
    elapsed=$((t1 - t0))
    r1="$(fwu_srv_count '/release.json')"
    i1="$(fwu_srv_count '/releases/download/')"
    [ "$elapsed" -le 15 ] || { echo "the second download took $elapsed s, more than 15 s"; return 1; }
    [ "$r1" -eq "$((r0 + 1))" ] || { echo "release.json requests: $r0 -> $r1, expected one more"; return 1; }
    [ "$i1" -eq "$i0" ] || { echo "image requests: $i0 -> $i1, expected none"; return 1; }
    fwu_json /tmp/fwupdate/download.json \
        "s['state'] == 'ready' and s['tag'] == '$FWU_TAG' and s['sha256'] == '$sum'" || return 1
    [ "$(r 'sha256sum /tmp/fwupdate/firmware.bin' | cut -d' ' -f1)" = "$sum" ] ||
        { echo "firmware.bin changed"; return 1; }
    r "logread | grep -q 'reusing the verified image of $FWU_TAG'" ||
        { echo "logread has no 'reusing the verified image' line"; return 1; }
}

fwu_call() { # <method>: a method of the updater code without arguments, as the page calls it
    r "ubus call luci.fwupdate call '{\"method\":\"$1\",\"args\":{}}'"
}

t_fwu_start_cancel() { # the page's download: started, cancelled, started again to the end, reused
    local out i i0
    # slow enough to be caught in the middle
    r 'rm -f /tmp/fwupdate/firmware.bin /tmp/fwupdate/download.json; echo "limit-rate = 2M" > /root/.curlrc' || return 1
    out="$(r 'sh -s' <<'EOS'
ubus call luci.fwupdate call '{"method":"download_start","args":{}}' | tr -d '\n\t'
i=0
while [ ! -s /tmp/fwupdate/firmware.part ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
[ -s /tmp/fwupdate/firmware.part ] && echo ' part=1'
ubus call luci.fwupdate call '{"method":"download_start","args":{}}' | tr -d '\n\t'
ubus call luci.fwupdate call '{"method":"download_cancel","args":{}}' | tr -d '\n\t'
rm -f /root/.curlrc
EOS
)" || return 1
    printf '%s\n' "$out" > "$W/fwu-start-cancel.txt"
    printf '%s' "$out" | tr -d ' \n' | grep -qF '{"result":"started"}part=1{"result":"busy","rollback":false}{"result":"ok"}' ||
        { cat "$W/fwu-start-cancel.txt"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'error' and s['error'] == 'cancelled' and s['tag'] == '$FWU_TAG'" || return 1
    r 'ls /tmp/fwupdate/firmware.* /tmp/fwupdate/download.pid /tmp/fwupdate/download.cancel 2>/dev/null; pgrep -f "[f]wupdate download"; pgrep -f "[f]wupdate.uc download"; true' > "$W/fwu-cancel-left.txt"
    [ ! -s "$W/fwu-cancel-left.txt" ] || { echo "left after the cancel: $(cat "$W/fwu-cancel-left.txt")"; return 1; }
    ! r "logread | grep -q 'failed in download'" || { echo "the cancel counted as a crash"; return 1; }

    fwu_call download_start | grep -q started || return 1
    fwu_download_ready || return 1
    i0="$(fwu_srv_count '/releases/download/')"
    fwu_call download_start | grep -q started || return 1
    fwu_download_ready || return 1
    i="$(fwu_srv_count '/releases/download/')"
    [ "$i" -eq "$i0" ] || { echo "image requests: $i0 -> $i, expected none"; return 1; }
    fwu_call download_cancel | grep -q ok || return 1
    r 'test -s /tmp/fwupdate/firmware.bin && ! test -e /tmp/fwupdate/download.pid' ||
        { echo "a cancel after the end removed the image, or the pid file stayed"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready' and 'reuse' not in s and 'checking' not in s"
}

fwu_download_ready() { # up to 60 s
    local i
    for i in $(seq 1 60); do
        r 'grep -Eq "\"state\": *\"ready\"" /tmp/fwupdate/download.json' && return 0
        sleep 1
    done
    echo "download.json: $(r 'cat /tmp/fwupdate/download.json')"
    return 1
}

# release.json of $FWU_TAG with a support.url (any string, or none: no support field)
fwu_release_support() { # <url|none> <out>
    fwu_release "$FWU_TAG" "$2" || return 1
    [ "$1" = none ] && return 0
    python3 - "$2" "$1" <<'PY'
import json, sys
p, url = sys.argv[1], sys.argv[2]
with open(p) as f:
    d = json.load(f)
d['support'] = {'url': url}
with open(p, 'w') as f:
    json.dump(d, f, indent=1, ensure_ascii=False)
    f.write('\n')
PY
}

# the normal release.json again and a check, so that the page is back as before
fwu_release_restore() {
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || return 1
    r '/usr/libexec/fwupdate check' || return 1
}

# status.json and luci.fwupdate status both carry support == <want>
fwu_support_is() { # <want>
    local want="$1" ub
    r '/usr/libexec/fwupdate check' || return 1
    fwu_json /tmp/fwupdate/status.json \
        "('support' in s) and s['support'] == '$want'" || return 1
    ub="$(r 'ubus call luci.fwupdate status')" || return 1
    printf '%s' "$ub" | python3 -c 'import json, sys
s = json.load(sys.stdin)
assert "support" in s and s["support"] == sys.argv[1], json.dumps(s)[:400]' "$want"
}

t_fwu_support_link() {
    fwu_release_support "https://example.org/support/" "$FWU_SRV/release.json" || return 1
    if fwu_support_is "https://example.org/support/"; then
        fwu_release_restore
        return $?
    fi
    fwu_release_restore || true
    return 1
}

fwu_support_dropped_one() { # <url>: status.json has no support key, status shows the build's
    local url="$1" bs ub
    fwu_release_support "$url" "$FWU_SRV/release.json" || return 1
    r '/usr/libexec/fwupdate check' || return 1
    bs="$(r 'cat /usr/share/fwupdate/build.json' |
        python3 -c 'import json, sys; print(json.load(sys.stdin).get("support", ""))')" || return 1
    fwu_json /tmp/fwupdate/status.json "not ('support' in s)" ||
        { echo "status.json kept a support key for $url"; return 1; }
    ub="$(r 'ubus call luci.fwupdate status')" || return 1
    printf '%s' "$ub" | python3 -c 'import json, sys
s = json.load(sys.stdin)
assert s.get("support") == sys.argv[1], json.dumps(s)[:400]' "$bs"
}

t_fwu_support_dropped() {
    local url out rc=0
    for url in "http://example.org/support/" "javascript:alert(1)"; do
        if ! out="$(fwu_support_dropped_one "$url" 2>&1)"; then
            printf '%s\n' "$out"
            rc=1
            break
        fi
    done
    fwu_release_restore || rc=1
    return "$rc"
}

t_fwu_support_empty() {
    fwu_release_support "" "$FWU_SRV/release.json" || return 1
    if fwu_support_is ""; then
        fwu_release_restore
        return $?
    fi
    fwu_release_restore || true
    return 1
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
    fwu_release "v25.12.7-ax3200-r100" "$FWU_SRV/release-r100.json" || return 1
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

t_fwu_tls() { # release.json over https, certificate of a CA the router does not trust: tls
    local rc=0 line
    [ -s "$W/fwu-server.pem" ] || fwu_write_certs || return 1
    r 'cp /etc/hosts /tmp/fwu-hosts.orig' || return 1
    if ! r "echo '198.18.0.1 $FWU_HTTPS_HOST' >> /etc/hosts"; then
        r 'rm -f /tmp/fwu-hosts.orig'
        return 1
    fi
    if ! fwu_https_start redirect; then
        fwu_https_stop
        r 'cat /tmp/fwu-hosts.orig > /etc/hosts && rm -f /tmp/fwu-hosts.orig'
        return 1
    fi
    fwu_url "https://$FWU_HTTPS_HOST:$FWU_HTTPS_PORT/release.json" || {
        fwu_https_stop
        r 'cat /tmp/fwu-hosts.orig > /etc/hosts && rm -f /tmp/fwu-hosts.orig'
        return 1; }
    r '/usr/libexec/fwupdate check' || rc=$?
    fwu_url_reset
    fwu_https_stop
    r 'cat /tmp/fwu-hosts.orig > /etc/hosts && rm -f /tmp/fwu-hosts.orig'
    r 'cat /tmp/fwupdate/status.json' > "$W/fwu-tls-status.json" 2>/dev/null
    r 'logread' > "$W/fwu-tls-logread.txt" 2>/dev/null
    [ "$rc" = 2 ] || { echo "check exited $rc, expected 2"; return 1; }
    fwu_json /tmp/fwupdate/status.json "s['error'] == 'tls'" || return 1
    line="$(grep 'check failed: tls (curl: (60)' "$W/fwu-tls-logread.txt" | tail -n 1)"
    [ -n "$line" ] || { echo "logread has no curl TLS line: $(grep 'check failed' "$W/fwu-tls-logread.txt" | tail -n 1)"; return 1; }
    printf '%s\n' "$line" | grep -qi 'certificate' ||
        { echo "curl's line does not speak of the certificate: $line"; return 1; }
}

t_fwu_redirect() { # https -> http is refused; the same server serving the file itself passes
    local rc=0 line ca=/etc/ssl/certs/ca-certificates.crt
    fwu_redirect_restore() { # every way out after the two copies exist ends here
        fwu_https_stop
        fwu_url_reset
        r "cat /tmp/fwu-ca.orig > $ca && rm -f /tmp/fwu-ca.orig"
        r 'cat /tmp/fwu-hosts.orig > /etc/hosts && rm -f /tmp/fwu-hosts.orig'
    }
    [ -s "$W/fwu-server.pem" ] || fwu_write_certs || return 1
    fwu_release_https || return 1
    r "test -s $ca" || { echo "the image has no CA file $ca"; return 1; }
    r "cp $ca /tmp/fwu-ca.orig && cp /etc/hosts /tmp/fwu-hosts.orig" || return 1
    if ! r "cat >> $ca" < "$W/fwu-ca.pem" ||
       ! r "echo '198.18.0.1 $FWU_HTTPS_HOST' >> /etc/hosts"; then
        fwu_redirect_restore
        return 1
    fi
    if ! fwu_https_start redirect ||
       ! fwu_url "https://$FWU_HTTPS_HOST:$FWU_HTTPS_PORT/release.json"; then
        fwu_redirect_restore
        return 1
    fi
    r '/usr/libexec/fwupdate check' || rc=$?
    r 'cat /tmp/fwupdate/status.json' > "$W/fwu-redirect-status.json" 2>/dev/null
    r 'logread' > "$W/fwu-redirect-logread.txt" 2>/dev/null
    if [ "$rc" != 1 ] || ! fwu_json /tmp/fwupdate/status.json "s['error'] == 'response'"; then
        fwu_redirect_restore
        echo "the redirected check exited $rc with status $(r 'cat /tmp/fwupdate/status.json' 2>/dev/null | head -c 300)"
        return 1
    fi
    line="$(grep 'check failed: response (curl: (1)' "$W/fwu-redirect-logread.txt" | tail -n 1)"
    if [ -z "$line" ] || ! printf '%s\n' "$line" | grep -q 'rotocol'; then
        fwu_redirect_restore
        echo "logread does not show curl refusing the protocol: $(grep 'check failed' "$W/fwu-redirect-logread.txt" | tail -n 1)"
        return 1
    fi
    fwu_https_stop
    if ! fwu_https_start serve; then
        fwu_redirect_restore
        return 1
    fi
    rc=0
    r '/usr/libexec/fwupdate check' || rc=$?
    fwu_redirect_restore
    r 'cat /tmp/fwupdate/status.json' > "$W/fwu-redirect-ok.json" 2>/dev/null
    [ "$rc" = 0 ] || { echo "the check against the https server itself exited $rc, expected 0"; return 1; }
    fwu_json /tmp/fwupdate/status.json "s['error'] is None and s['latest']['tag'] == '$FWU_TAG'"
}

t_fwu_http() { # a missing file on the release server: http 404
    local rc=0
    fwu_url "$FWU_URL/no-release.json" || return 1
    r '/usr/libexec/fwupdate check' || rc=$?
    fwu_url_reset
    r 'cat /tmp/fwupdate/status.json' > "$W/fwu-http404-status.json" 2>/dev/null
    [ "$rc" = 1 ] || { echo "check exited $rc, expected 1"; return 1; }
    fwu_json /tmp/fwupdate/status.json "s['error'] == 'http 404'"
}

t_fwu_noserver() { # a port with nothing listening: network
    local rc=0
    fwu_url "http://198.18.0.1:$FWU_SLOW_PORT/release.json" || return 1
    r '/usr/libexec/fwupdate check' || rc=$?
    fwu_url_reset
    r 'cat /tmp/fwupdate/status.json' > "$W/fwu-noserver-status.json" 2>/dev/null
    [ "$rc" = 2 ] || { echo "check exited $rc, expected 2"; return 1; }
    fwu_json /tmp/fwupdate/status.json "s['error'] == 'network'"
}

t_fwu_stall() { # the image at about 100 bytes/s: stalled, no firmware.part left
    local rc=0 t0 t1 elapsed
    # download() now reuses a verified image of the same release, so remove it first: this
    # check has to fetch the image from the slow server again
    r 'rm -f /tmp/fwupdate/firmware.bin /tmp/fwupdate/download.json' || return 1
    fwu_release_slow || return 1
    fwu_slow_start || { fwu_slow_stop; return 1; }
    fwu_url "http://198.18.0.1:$FWU_SLOW_PORT/release.json" || { fwu_slow_stop; return 1; }
    t0=$(date +%s)
    r '/usr/libexec/fwupdate download' || rc=$?
    t1=$(date +%s)
    elapsed=$((t1 - t0))
    fwu_slow_stop
    fwu_url_reset
    r 'cat /tmp/fwupdate/download.json' > "$W/fwu-stall-download.json" 2>/dev/null
    printf 'download ended %s s after the call (the transfer starts 2-3 s in; the server sends about 100 bytes/s)\n' \
        "$elapsed" > "$W/fwu-stall.txt"
    [ "$rc" = 1 ] || { echo "download exited $rc, expected 1"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['error'] == 'stalled'" || return 1
    ! r 'test -e /tmp/fwupdate/firmware.part' >/dev/null 2>&1 ||
        { echo "firmware.part stayed after the stalled download"; return 1; }
    [ "$elapsed" -le 120 ] || { echo "the download ended $elapsed s after the call, more than 120 s"; return 1; }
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
    r 'grep -q "^RELEASE=.v25.12.7-ax3200-r99.$" /etc/ax3200_release' ||
        { echo "/etc/ax3200_release does not say $FWU_TAG: $(r cat /etc/ax3200_release)"; return 1; }
    [ -z "$(r 'find /etc/uci-defaults -maxdepth 1 -type f -print')" ] ||
        { echo "the first-boot scripts did not finish: $(r 'ls /etc/uci-defaults')"; return 1; }
    r 'cmp -s /etc/apk/world /rom/etc/apk/world' ||
        { echo "/etc/apk/world is not the new image's: $(r 'diff -u /rom/etc/apk/world /etc/apk/world | head -n 10')"; return 1; }
    fwu_uci_export wireless > "$W/fwu-uci-after.txt" || return 1
    cmp -s "$W/fwu-uci-before.txt" "$W/fwu-uci-after.txt" ||
        { echo "the settings changed across the flash:"; diff -u "$W/fwu-uci-before.txt" "$W/fwu-uci-after.txt" | head -n 20; return 1; }
    fwu_json /etc/fwupdate/restore.json "(s['state'] in ('pending', 'waiting')) and s['target'] == '$FWU_TAG'" ||
        { echo "restore.json: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"; return 1; }
}

t_fwu_restore() { # the image's distfeeds cannot answer here: empty them, retry, wait for the end
    local old_id new_id st deadline
    old_id="$(r 'cat /proc/sys/kernel/random/boot_id')"
    r "echo '# the bench uses its own repositories' > /etc/apk/repositories.d/distfeeds.list
       /usr/libexec/fwupdate-packages retry" || return 1
    st=""
    deadline=$(( $(date +%s) + 300 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        st="$(r '/usr/libexec/fwupdate-packages status' 2>/dev/null)"
        if printf '%s' "$st" | grep -q '"state": *"failed"'; then
            echo "the restore failed: $st"
            return 1
        fi
        printf '%s' "$st" | grep -q '"state": *"done"' && break
        sleep 2
    done
    printf '%s' "$st" | grep -q '"state": *"done"' ||
        { echo "the restore did not finish within 300 s: $st"; return 1; }
    new_id=""
    deadline=$(( $(date +%s) + 300 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        new_id="$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
        [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] && break
        sleep 1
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


# --- The updater's failure handling, the distfeeds repair and the restart check. The twin is
# at FWU_TAG, with the served repositories and the packages restored.

upd_write() { # <file> <json>
    printf '%s\n' "$2" | r "cat > $1"
}

upd_list() { # <added-json> <removed-json>
    upd_write /etc/fwupdate/packages.json "{\"added\":$1,\"removed\":$2,\"disabled\":[],\"keys\":[],\"repos\":[],\"saved\":1,\"release\":\"$FWU_TAG\"}"
}

upd_pending() {
    upd_write /etc/fwupdate/restore.json "{\"state\":\"pending\",\"target\":\"$FWU_TAG\",\"since\":1,\"attempts\":0}" || return 1
    r 'rm -f /etc/fwupdate/world.before'
}

upd_state() {
    r 'cat /etc/fwupdate/restore.json' 2>/dev/null | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin).get("state", ""))
except Exception:
    print("")'
}

upd_restore_start() {
    r 'mkdir -p /tmp/fwupdate; setsid /usr/libexec/fwupdate-packages restore >/tmp/fwupdate/restore.log 2>&1 < /dev/null &'
}

upd_restore_run() { # <seconds>
    local deadline state
    upd_restore_start || return 1
    deadline=$(( $(date +%s) + ${1:-90} ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        state="$(upd_state)"
        case "$state" in
            done|partial|failed|cancelled)
                upd_restore_gone && return 0 ;;
        esac
        sleep 1
    done
    echo "the restore did not finish: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"
    return 1
}

upd_restore_wait_state() { # <state> <seconds>
    local deadline
    deadline=$(( $(date +%s) + ${2:-60} ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        [ "$(upd_state)" = "$1" ] && return 0
        sleep 1
    done
    echo "the restore did not reach $1: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"
    return 1
}

upd_restore_wait_state_any() { # <seconds> <state>...
    local deadline s x
    deadline=$(( $(date +%s) + ${1:-60} ))
    shift
    while [ "$(date +%s)" -lt "$deadline" ]; do
        s="$(upd_state)"
        for x in "$@"; do
            [ "$s" = "$x" ] && return 0
        done
        sleep 1
    done
    echo "the restore did not reach $*: $(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"
    return 1
}

upd_restore_gone() {
    r '! pgrep -f "^((/usr/bin/)?ucode /usr/libexec/fwupdate-packages|(/usr/bin/)?ucode /usr/share/fwupdate/cmd/fwupdate-packages[.]uc) restore" >/dev/null'
}

upd_restore_wait_done() { # <state> <seconds>: the state and the restore process is gone
    local n=0
    upd_restore_wait_state "$1" "${2:-60}" || return 1
    while [ "$n" -lt 30 ]; do
        upd_restore_gone && return 0
        sleep 1
        n=$((n + 1))
    done
    echo "the restore process is still running"
    return 1
}

upd_kill_restore() {
    # The launcher and the ucode child: match the start of the command line, so the shell
    # running this does not match itself; wait until both are gone.
    r 'P="^(/usr/bin/)?ucode /usr/(libexec/fwupdate-packages|share/fwupdate/cmd/fwupdate-packages[.]uc) restore"; for p in $(pgrep -f "$P"); do kill $p; done; n=0; while [ $n -lt 20 ] && pgrep -f "$P" >/dev/null; do sleep 1; n=$((n+1)); done; true'
}

upd_wget_save() {
    r 'test -e /tmp/wget.real || cp -a /usr/bin/wget /tmp/wget.real'
}

upd_wget_restore() {
    r 'if [ -e /tmp/wget.real ]; then mv /tmp/wget.real /usr/bin/wget; fi'
}

upd_wget_fail() { # <pattern> <message> <exit>
    upd_wget_save || return 1
    printf '#!/bin/sh\ncase "$*" in *packages.adb*) ;; *%s*) echo "%s" >&2; exit %s ;; esac\nexec -a wget /bin/uclient-fetch "$@"\n' "$1" "$2" "$3" > "$W/upd-wget"
    r 'rm -f /usr/bin/wget; cat > /usr/bin/wget; chmod +x /usr/bin/wget' < "$W/upd-wget"
}

upd_wget_log() {
    upd_wget_save || return 1
    printf '#!/bin/sh\necho "$*" >> /tmp/upd-wget.log\nexec -a wget /bin/uclient-fetch "$@"\n' > "$W/upd-wget"
    r 'rm -f /usr/bin/wget; cat > /usr/bin/wget; chmod +x /usr/bin/wget' < "$W/upd-wget"
}

upd_wget_fail_once() { # <pattern> <message> <exit>
    upd_wget_save || return 1
    printf '#!/bin/sh\ncase "$*" in *packages.adb*) ;; *%s*) if [ ! -e /tmp/upd-once ]; then touch /tmp/upd-once; echo "%s" >&2; exit %s; fi ;; esac\nexec -a wget /bin/uclient-fetch "$@"\n' "$1" "$2" "$3" > "$W/upd-wget"
    r 'rm -f /tmp/upd-once; rm -f /usr/bin/wget; cat > /usr/bin/wget; chmod +x /usr/bin/wget' < "$W/upd-wget"
}

upd_wget_fail_all() { # <message> <exit>: every package download fails, the index still works
    upd_wget_save || return 1
    printf '#!/bin/sh\ncase "$*" in *packages.adb*) ;; *apk*) echo "%s" >&2; exit %s ;; esac\nexec -a wget /bin/uclient-fetch "$@"\n' "$1" "$2" > "$W/upd-wget"
    r 'rm -f /usr/bin/wget; cat > /usr/bin/wget; chmod +x /usr/bin/wget' < "$W/upd-wget"
}

upd_pkg_installed() { # <package>: the package itself, not a package that provides it
    r "apk list --installed 2>/dev/null | grep -q '^$1-[0-9]'"
}

upd_service_ok() { # <package> <program>
    local svc
    upd_pkg_installed "$1" || { echo "$1 is not installed"; return 1; }
    r "test -x $2" || { echo "$2 is missing"; return 1; }
    for svc in $(r "sed -n 's#^/etc/init\\.d/##p' /lib/apk/packages/$1.list 2>/dev/null"); do
        r "ls /etc/rc.d/S*$svc >/dev/null 2>&1" ||
            { echo "the service $svc of $1 is not switched on"; return 1; }
    done
}

upd_repo_setup() {
    local apk="$REPO/staging_dir/host/bin/apk" d="$FWU_SRV/upd-repo" pk="$W/fwu-upd-pk"
    local dv wv ov
    mkdir -p "$d" "$pk" || return 1
    if [ ! -f "$W/fwu-upd-key.pem" ]; then
        openssl ecparam -name prime256v1 -genkey -noout -out "$W/fwu-upd-key.pem" || return 1
        openssl ec -in "$W/fwu-upd-key.pem" -pubout -out "$W/fwu-upd-key.pub" || return 1
    fi
    dv="$(ls "$REPO"/bin/packages/aarch64_generic/base/dnsmasq-*.apk | sed 's/.*dnsmasq-\(.*\)\.apk/\1/')"
    wv="$(ls "$REPO"/bin/packages/aarch64_generic/base/wpad-mbedtls-*.apk | sed 's/.*wpad-mbedtls-\(.*\)\.apk/\1/')"
    ov="$(ls "$REPO"/bin/packages/aarch64_generic/base/odhcpd-ipv6only-*.apk | sed 's/.*odhcpd-ipv6only-\(.*\)\.apk/\1/')"
    upd_stub() { # name version origin files provides...
        local n="$1" v="$2" o="$3" files="$4" f
        shift 4
        rm -rf "$pk/$n"; mkdir -p "$pk/$n" || return 1
        for f in $files; do
            mkdir -p "$pk/$n/$(dirname "$f")"
            printf '#!/bin/sh\ncase "$1" in -v*|--version) echo "%s stub"; echo "Compile time options: IPv6 DHCPv6"; exit 0;; esac\nexec sleep 9999\n' "$n" > "$pk/$n/$f"
            # an init script that sleeps blocks apk when the image's package is removed
            case "$f" in etc/init.d/*) printf '#!/bin/sh\nexit 0\n' > "$pk/$n/$f" ;; esac
            chmod 755 "$pk/$n/$f"
        done
        mkdir -p "$pk/$n/lib/apk/packages"
        for f in $files; do echo "/$f"; done > "$pk/$n/lib/apk/packages/$n.list"
        if [ "$#" -gt 0 ]; then
            "$apk" mkpkg --info name:"$n" --info version:"$v" --info arch:aarch64_generic \
                --info origin:"$o" --info license:x --info description:x \
                --info "provides:$*" --files "$pk/$n" \
                --output "$d/$n-$v.apk"
        else
            "$apk" mkpkg --info name:"$n" --info version:"$v" --info arch:aarch64_generic \
                --info origin:"$o" --info license:x --info description:x \
                --files "$pk/$n" --output "$d/$n-$v.apk"
        fi
    }
    upd_stub_big() { # name: 15 MB, unsigned as every OpenWrt package
        local n="$1"
        rm -rf "$pk/$n"; mkdir -p "$pk/$n/usr/share/$n" "$pk/$n/lib/apk/packages" || return 1
        head -c 15000000 /dev/urandom > "$pk/$n/usr/share/$n/data" || return 1
        echo "/usr/share/$n/data" > "$pk/$n/lib/apk/packages/$n.list"
        "$apk" mkpkg --info name:"$n" --info version:1.0-r1 --info arch:aarch64_generic \
            --info origin:feeds/packages/$n --info license:x --info description:x \
            --files "$pk/$n" --output "$d/$n-1.0-r1.apk"
    }
    upd_stub_big_kmod() { # a kernel module of 600 KB: the origin of 131 image kmods
        local n=kmod-big
        rm -rf "$pk/$n"; mkdir -p "$pk/$n/lib/modules" "$pk/$n/lib/apk/packages" || return 1
        head -c 600000 /dev/urandom > "$pk/$n/lib/modules/big.ko" || return 1
        echo "/lib/modules/big.ko" > "$pk/$n/lib/apk/packages/$n.list"
        "$apk" mkpkg --info name:"$n" --info version:6.12.122-r1 --info arch:aarch64_generic \
            --info origin:feeds/base/kernel/linux --info license:x --info description:x \
            --files "$pk/$n" --output "$d/$n-6.12.122-r1.apk"
    }
    upd_stub_split() { # name version provides program: a package of one half of wpad
        local n="$1" v="$2" p="$3" b="$4"
        rm -rf "$pk/$n"; mkdir -p "$pk/$n/usr/sbin" "$pk/$n/lib/apk/packages" || return 1
        printf '#!/bin/sh\nexec sleep 9999\n' > "$pk/$n/usr/sbin/$b"
        chmod 755 "$pk/$n/usr/sbin/$b"
        echo "/usr/sbin/$b" > "$pk/$n/lib/apk/packages/$n.list"
        "$apk" mkpkg --info name:"$n" --info version:"$v" --info arch:aarch64_generic \
            --info origin:feeds/base/network/services/hostapd --info license:x --info description:x \
            --info "depends:hostapd-common=$wv !wpad-mbedtls" --info "provides:$p" \
            --files "$pk/$n" --output "$d/$n-$v.apk"
    }
    upd_real_scripts() { # <apk> <dir> <sed expression>: the package scripts of a real package
        local src="$1" dir="$2" ren="$3" s
        mkdir -p "$dir" || return 1
        for s in post-install pre-deinstall post-upgrade; do
            "$apk" adbdump "$src" | awk -v s="$s" '
                /^scripts:/ { on = 1; next }
                on && /^[^ ]/ { on = 0 }
                on && /^  [a-z-]+: \|/ { cur = $1; sub(":", "", cur); next }
                on && cur == s { sub(/^    /, ""); print }' | sed "$ren" > "$dir/$s" || return 1
            chmod 755 "$dir/$s"
        done
    }
    upd_real_depends() { # <apk>: its depends line
        "$apk" adbdump "$1" | awk '
            /^  depends:/ { on = 1; next }
            on && /^    - / { print $2; next }
            on { exit }' | tr '\n' ' '
    }
    upd_real_odhcpd() { # <version> <out.apk> [upgrade|install]: real files and scripts
        local v="$1" out="$2" fail="${3:-}" src dir deps
        src="$REPO/bin/packages/aarch64_generic/base/odhcpd-ipv6only-$ov.apk"
        dir="$pk/real-odhcpd"; rm -rf "$dir"; mkdir -p "$dir/f" "$dir/s" || return 1
        "$apk" extract --allow-untrusted --destination "$dir/f" "$src" >/dev/null || return 1
        mv "$dir/f/lib/apk/packages/odhcpd-ipv6only.list" "$dir/f/lib/apk/packages/odhcpd.list" || return 1
        upd_real_scripts "$src" "$dir/s" 's/odhcpd-ipv6only/odhcpd/g' || return 1
        case "$fail" in
            up) printf '\nexit 1\n' >> "$dir/s/post-upgrade" ;;
            in) printf '\nexit 1\n' >> "$dir/s/post-install" ;;
        esac
        deps="$(upd_real_depends "$src")" || return 1
        "$apk" mkpkg --info name:odhcpd --info version:"$v" --info arch:aarch64_generic \
            --info origin:feeds/base/network/services/odhcpd --info license:x --info description:x \
            --info "depends:$deps" --info provides:odhcpd-any \
            --script post-install:"$dir/s/post-install" \
            --script pre-deinstall:"$dir/s/pre-deinstall" \
            --script post-upgrade:"$dir/s/post-upgrade" \
            --files "$dir/f" --output "$out"
    }
    upd_real_dnsmasq_full() { # <version> <out.apk>: real files and scripts
        local dir src deps f
        src="$REPO/bin/packages/aarch64_generic/base/dnsmasq-$dv.apk"
        dir="$pk/real-dnsmasq"; rm -rf "$dir"; mkdir -p "$dir/f" "$dir/s" || return 1
        "$apk" extract --allow-untrusted --destination "$dir/f" "$src" >/dev/null || return 1
        for f in "$dir/f/lib/apk/packages/dnsmasq."*; do
            [ -e "$f" ] || continue
            mv "$f" "$dir/f/lib/apk/packages/dnsmasq-full.${f##*/dnsmasq.}" || return 1
        done
        upd_real_scripts "$src" "$dir/s" 's/pkgname="dnsmasq"/pkgname="dnsmasq-full"/' || return 1
        deps="$(upd_real_depends "$src")" || return 1
        "$apk" mkpkg --info name:dnsmasq-full --info version:"$dv" --info arch:aarch64_generic \
            --info origin:feeds/base/network/services/dnsmasq --info license:x --info description:x \
            --info "depends:$deps" --info "provides:dnsmasq=$dv dnsmasq-any" \
            --script post-install:"$dir/s/post-install" \
            --script pre-deinstall:"$dir/s/pre-deinstall" \
            --script post-upgrade:"$dir/s/post-upgrade" \
            --files "$dir/f" --output "$d/dnsmasq-full-$dv.apk"
    }
    upd_real_dnsmasq_full "$dv" || return 1
    upd_stub wpad-openssl "$wv" feeds/base/network/services/hostapd usr/sbin/wpad "hostapd=$wv wpa-supplicant=$wv wpad-openssl-any" || return 1
    upd_stub_split hostapd-openssl "$wv" "hostapd=$wv" hostapd || return 1
    upd_stub_split wpa-supplicant-openssl "$wv" "wpa-supplicant=$wv" wpa_supplicant || return 1
    upd_real_odhcpd "$ov" "$d/odhcpd-$ov.apk" || return 1
    upd_stub_big biga || return 1
    upd_stub_big bigb || return 1
    upd_stub_big_kmod || return 1
    # a kept odhcpd whose post-upgrade / post-install script fails: apk exits non-zero although
    # the packages are changed
    local k dsf
    for k in up in; do
        dsf="$d-sf-$k"; rm -rf "$dsf"; mkdir -p "$dsf" || return 1
        upd_real_odhcpd 2027.02.02~bbbbbbbb-r1 "$dsf/odhcpd-2027.02.02~bbbbbbbb-r1.apk" "$k" || return 1
        "$apk" mkndx --allow-untrusted --sign-key "$W/fwu-upd-key.pem" --output "$dsf/packages.adb" "$dsf"/*.apk || return 1
    done
    "$apk" mkndx --allow-untrusted --sign-key "$W/fwu-upd-key.pem" --output "$d/packages.adb" "$d"/*.apk || return 1
    # a tagged repository with a newer odhcpd: the kept package must keep its tag and version
    local d0="$d"
    d="$d-two"; rm -rf "$d"; mkdir -p "$d" || return 1
    upd_real_odhcpd 2027.01.01~aaaaaaaa-r1 "$d/odhcpd-2027.01.01~aaaaaaaa-r1.apk" || return 1
    "$apk" mkndx --allow-untrusted --sign-key "$W/fwu-upd-key.pem" --output "$d/packages.adb" "$d"/*.apk || return 1
    d="$d0"
    # the same repository without wpad-openssl: a feed that answers but does not have the package
    rm -rf "${d}-nowpad"; mkdir -p "${d}-nowpad" || return 1
    cp "$d/dnsmasq-full-"*.apk "$d/odhcpd-"*.apk "${d}-nowpad/" || return 1
    "$apk" mkndx --allow-untrusted --sign-key "$W/fwu-upd-key.pem" --output "${d}-nowpad/packages.adb" "${d}-nowpad"/*.apk || return 1
    # a package whose post-install script deletes its program and fails
    local db="$d-broken"
    rm -rf "$db" "$pk/broken"; mkdir -p "$db" "$pk/broken/usr/sbin" "$pk/broken/lib/apk/packages" || return 1
    printf '#!/bin/sh\necho stub broken\n' > "$pk/broken/usr/sbin/broken"
    printf '/usr/sbin/broken\n' > "$pk/broken/lib/apk/packages/broken.list"
    chmod 755 "$pk/broken/usr/sbin/broken"
    printf '#!/bin/sh\nrm -f /usr/sbin/broken\nexit 1\n' > "$W/fwu-broken.sh"
    "$apk" mkpkg --info name:broken --info version:1.0-r1 --info arch:aarch64_generic \
        --info origin:feeds/packages/utils/broken --info license:x --info description:x \
        --script post-install:"$W/fwu-broken.sh" --files "$pk/broken" \
        --output "$db/broken-1.0-r1.apk" || return 1
    "$apk" mkndx --allow-untrusted --sign-key "$W/fwu-upd-key.pem" --output "$db/packages.adb" "$db"/broken-1.0-r1.apk || return 1
    r 'cat > /etc/apk/keys/fwu-upd.pub' < "$W/fwu-upd-key.pub" || return 1
    r "grep -q 'upd-repo' /etc/apk/repositories.d/customfeeds.list || echo '$FWU_URL/upd-repo/packages.adb' >> /etc/apk/repositories.d/customfeeds.list" || return 1
    r 'apk update' | grep -q 'OK: [1-9][0-9]* distinct packages available'
}

upd_world_save() {
    r 'cp /etc/apk/world /tmp/upd-world.save'
}

upd_reset() {
    local rc=0
    upd_kill_restore
    upd_wget_restore || rc=1
    r 'rm -f /etc/fwupdate/restore.json /etc/fwupdate/world.before' || rc=1
    r 'cp /tmp/upd-world.save /etc/apk/world; apk add >/tmp/upd-reset.log 2>&1' || { r 'tail -5 /tmp/upd-reset.log'; rc=1; }
    r 'rm -rf /var/cache/apk/*'
    r 'for s in dnsmasq odhcpd wpad; do if [ -x /etc/init.d/$s ]; then /etc/init.d/$s enable; /etc/init.d/$s restart; fi; done'
    return "$rc"
}

upd_finish() { # <rc>: restore the saved world and the real wget, then return <rc>
    local rc="$1"
    upd_reset || rc=1
    return "$rc"
}

upd_modal_test() {
    local rc=0
    r 'cat /www/luci-static/resources/fwupdate/common.js' > "$W/fwu-common.min.js" || return 1
    python3 - "$W/fwu-common.min.js" "$W/fwu-modal-test.uc" <<'PY' || return 1
import re, sys
src = open(sys.argv[1]).read()
out = open(sys.argv[2], 'w')
names = ['restartText', 'rebootPending', 'restoreStep', 'createRestoreModal']
funcs = []
for name in names:
    m = re.search(r'function\s+' + re.escape(name) + r'\s*\(', src)
    if not m:
        sys.stderr.write('missing ' + name + '\n'); sys.exit(1)
    i = src.index('{', m.end())
    depth = 0; j = i; quote = None; esc = False
    while j < len(src):
        c = src[j]
        if quote:
            if esc: esc = False
            elif c == '\\': esc = True
            elif c == quote: quote = None
        else:
            if c in '\"\'`': quote = c
            elif c == '{': depth += 1
            elif c == '}':
                depth -= 1
                if depth == 0:
                    j += 1; break
        j += 1
    funcs.append(src[m.start():j])
# ucode has no typeof; the harness uses this only for the status check inside update().
# The installed common.js is minified (typeof d!='object').
funcs = [re.sub(r"typeof d\s*!=\s*'object'", '!is_obj(d)', f) for f in funcs]
out.write(r'''let log = [];
let shown = false;
let waits = [];
let error = null;
function _(s) { return { text: s, format: function(x) { return s + " " + x; } }; }
function is_obj(v) { return type(v) == "object"; }
function E(tag, a, b) { return { style: {}, firstElementChild: { style: {} } }; }
let ui = { showModal: function(t, c) { shown = true; push(log, "show"); }, hideModal: function() { shown = false; push(log, "hide"); } };
let dom = { content: function() {} };
let window = { clearInterval: function() {}, setInterval: function() { return 1; }, location: { host: "h", href: "" } };
function waitForRestart(hosts, cb) { return { then: function(ok, fail) { push(waits, [ok, fail]); } }; }
function updatePageUrl(o) { return o + "/x"; }
function showWaitError(w, r) { shown = true; error = w; push(log, "error " + w); }
function secondsLeft() { return 1; }
function installLater() { return { then: function(a, b) {} }; }
''')
out.write('\n'.join(funcs))
out.write(r'''
function reset() {
    log = [];
    shown = false;
    waits = [];
    error = null;
    window.location.href = "";
    return createRestoreModal();
}
function fail(msg) { print("FAIL ", msg, "\n"); die(msg); }
function ok(cond, msg) { if (!cond) fail(msg); }
function p(state, reboot, finished, boot_id) {
    let r = { state: state, reboot: reboot, finished: finished };
    if (boot_id) r.boot_id = boot_id;
    return r;
}
function st(pk, extra) {
    let r = { off: false, booted: 1000, boot_id: "B", packages: pk };
    if (extra) for (let k in extra) r[k] = extra[k];
    return r;
}

let m = reset();
m.update(st(p("done", true, 2000, "B")));
ok(shown, "restart: modal shown");
ok(length(waits) == 1, "restart: waiting for the router");
waits[0][0]("http://r");
ok(window.location.href == "http://r/x", "restart: redirects to the update page");

m = reset();
m.update(st(p("done", true, 2000, "B")));
waits[0][1]("down");
ok(error == "down", "restart that does not happen: error down");
let l = length(log);
m.update(st(p("done", true, 2000, "B")));
ok(length(log) == l, "restart that does not happen: later polls do not change the error");

m = reset();
m.update(st(p("done", true, 2000, "B")));
m.update(7);
ok(shown, "bare rpc answer while restarting: modal stays");
waits[0][0]("http://r");
ok(window.location.href == "http://r/x", "bare rpc answer: still redirects");

m = reset();
m.update(st(p("done", true, 2000, "B")));
m.update(null);
ok(shown, "update(null) while restarting: modal stays");
waits[0][0]("http://r");
ok(window.location.href == "http://r/x", "update(null) while restarting: still redirects");

m = reset();
m.update(st(p("pending", false, 0, null)));
ok(shown, "pending: modal shown");
m.update(null);
ok(!shown, "update(null) while not restarting: modal closes");

m = reset();
m.update(st(p("done", true, 2000, "B")));
m.update(st(p("done", true, 2000, "B"), { boot_id: "C" }));
ok(!shown, "new boot id: modal closes");
ok(window.location.href == "", "new boot id: no redirect");

ok(rebootPending({ booted: 1000, packages: { state: "done", reboot: true, finished: 2000 } }), "older core, clock behind: pending");
ok(!rebootPending({ booted: 3000, packages: { state: "done", reboot: true, finished: 2000 } }), "older core, clock ahead: not pending");
ok(rebootPending({ booted: 3000, boot_id: "B", packages: { state: "done", reboot: true, finished: 2000, boot_id: "B" } }), "new core, same boot id, clock behind: pending");
ok(!rebootPending({ booted: 1000, boot_id: "B", packages: { state: "done", reboot: true, finished: 2000, boot_id: "C" } }), "new core, other boot id, clock behind: not pending");
ok(!rebootPending({ booted: 1000 }), "status without packages: not pending");
ok(rebootPending({ booted: 1000, boot_id: "B", packages: { state: "failed", reboot: true, finished: 2000, boot_id: "B" } }), "failed with a restart: pending");

m = reset();
m.update(st(p("failed", true, 2000, "B")));
ok(shown, "failed with a restart: modal shown");
ok(length(waits) == 1, "failed with a restart: waiting for the router");

m = reset();
m.update(st(p("done", true, 2000, "B")));
m.update({ off: true, installed: {}, build: { name: "x", features: {} }, support: "" });
ok(!shown, "off while restarting: modal closes");

m = reset();
m.update(st(p("done", true, 2000, "B")));
m.update(st(null));
ok(!shown, "a status without packages while restarting: modal closes");

m = reset();
m.update(st(p("done", true, 2000, "B")));
ok(shown, "restart window: modal shown");
m.close();
ok(!shown, "leaving the page: modal hidden");
m.update(st(p("done", true, 2000, "B")));
ok(shown, "coming back during the restart window: modal shown again");
ok(length(waits) == 2, "coming back during the restart window: waiting again for the router");
print("ok\n");
''')
out.close()
PY
    r 'cat > /tmp/fwupdate-modal-test.uc' < "$W/fwu-modal-test.uc" || return 1
    r 'ucode /tmp/fwupdate-modal-test.uc' > "$W/fwu-modal-test.txt" 2>&1 || rc=1
    r 'rm -f /tmp/fwupdate-modal-test.uc'
    if [ "$rc" -ne 0 ] || ! grep -q '^ok$' "$W/fwu-modal-test.txt"; then
        cat "$W/fwu-modal-test.txt"
        return 1
    fi
    return 0
}

t_upd_missing_package() {
    local rc=0
    upd_list '[{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '["kmod-amazon-ena"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(f['name'] == 'no-such-package' and f['action'] == 'install' for f in s['result']['failed']) and any(f['name'] == 'kmod-amazon-ena' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
    upd_pkg_installed kmod-amazon-ena || { echo "kmod-amazon-ena was removed"; rc=1; }
    upd_finish "$rc"
}

t_upd_unrelated_failure() {
    local rc=0
    upd_list '[{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["kmod-amazon-ena"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(f['name'] == 'no-such-package' for f in s['result']['failed']) and any(f['name'] == 'kmod-amazon-ena' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
    upd_pkg_installed tree || { echo "tree was not installed"; rc=1; }
    upd_pkg_installed kmod-amazon-ena || { echo "kmod-amazon-ena was removed after a failure"; rc=1; }
    upd_finish "$rc"
}

t_upd_service_removal() {
    local rc=0
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and 'odhcpd-ipv6only' in s['result']['removed']" || rc=1
    ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only was not removed without a failed addition"; rc=1; }
    upd_finish "$rc"
}

t_upd_replacement_missing() {
    local rc=0
    upd_list '[{"name":"wpad-basic-openssl","entry":"wpad-basic-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["wpad-mbedtls"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] in ('partial', 'failed') and any(f['name'] == 'wpad-basic-openssl' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed']) and any(f['name'] == 'wpad-mbedtls' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
    upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1
    ! upd_pkg_installed wpad-basic-openssl || { echo "wpad-basic-openssl was installed"; rc=1; }
    upd_finish "$rc"
}

t_upd_replacement_missing_dnsmasq() {
    local rc=0
    upd_list '[{"name":"dnsmasq-dhcpv6","entry":"dnsmasq-dhcpv6","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] in ('partial', 'failed') and any(f['name'] == 'dnsmasq-dhcpv6' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed']) and any(f['name'] == 'dnsmasq' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
    upd_service_ok dnsmasq /usr/sbin/dnsmasq || rc=1
    ! upd_pkg_installed dnsmasq-dhcpv6 || { echo "dnsmasq-dhcpv6 was installed"; rc=1; }
    upd_finish "$rc"
}

t_upd_replacement_missing_unknown() {
    local rc=0 pair pkg add
    for pair in 'wpad-mbedtls:my-wifi' 'dnsmasq:my-dns' 'odhcpd-ipv6only:my-dhcp'; do
        pkg="${pair%%:*}"; add="${pair#*:}"
        upd_list "[{\"name\":\"$add\",\"entry\":\"$add\",\"conflict\":false,\"tag\":\"\",\"version\":\"1\",\"source\":\"repo\"},{\"name\":\"tree\",\"entry\":\"tree\",\"conflict\":false,\"tag\":\"\",\"version\":\"1\",\"source\":\"repo\"}]" "[\"$pkg\"]" || { rc=1; break; }
        upd_pending || { rc=1; break; }
        upd_restore_run 90 || { rc=1; break; }
        fwu_json /etc/fwupdate/restore.json "s['state'] in ('partial', 'failed') and any(f['name'] == '$add' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed']) and any(f['name'] == '$pkg' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
        case "$pkg" in
            wpad-mbedtls) upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1 ;;
            dnsmasq) upd_service_ok dnsmasq /usr/sbin/dnsmasq || rc=1 ;;
            odhcpd-ipv6only) upd_service_ok odhcpd-ipv6only /usr/sbin/odhcpd || rc=1 ;;
        esac
        upd_reset || rc=1
        [ "$rc" -eq 0 ] || break
    done
    return "$rc"
}

t_upd_repl_download_network() {
    local rc=0
    upd_wget_fail_all 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"dnsmasq-full","entry":"dnsmasq-full","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        upd_service_ok dnsmasq /usr/sbin/dnsmasq || rc=1
        ! upd_pkg_installed dnsmasq-full || { echo "dnsmasq-full was installed despite the broken download"; rc=1; }
        r 'grep -qx dnsmasq /etc/apk/world' || { echo "the world lost dnsmasq after the broken download"; rc=1; }
        r 'apk add --simulate tree >/dev/null 2>&1' || { echo "apk add fails after the broken download"; rc=1; }
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_service_ok dnsmasq-full /usr/sbin/dnsmasq || rc=1
        ! upd_pkg_installed dnsmasq || { echo "dnsmasq is still installed after the replacement"; rc=1; }
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'dnsmasq-full' for i in s['result']['installed']) and 'dnsmasq' in s['result']['removed']" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_repl_download_space() {
    local rc=0
    upd_wget_fail_all 'No space left on device' 1 || return 1
    upd_list '[{"name":"wpad-openssl","entry":"wpad-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["wpad-mbedtls"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state failed 60 || rc=1
        upd_kill_restore
        upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1
        ! upd_pkg_installed wpad-openssl || { echo "wpad-openssl was installed despite the failed download"; rc=1; }
        r 'grep -qx wpad-mbedtls /etc/apk/world' || { echo "the world lost wpad-mbedtls after the failed download"; rc=1; }
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_service_ok wpad-openssl /usr/sbin/wpad || rc=1
        ! upd_pkg_installed wpad-mbedtls || { echo "wpad-mbedtls is still installed after the replacement"; rc=1; }
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'wpad-openssl' for i in s['result']['installed']) and 'wpad-mbedtls' in s['result']['removed']" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_no_double_download() {
    local rc=0 before peak n
    upd_wget_log || return 1
    upd_list '[{"name":"biga","entry":"biga","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"bigb","entry":"bigb","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        r 'rm -f /tmp/upd-wget.log /tmp/upd-tmp-max /tmp/upd-sampler.pid; rm -rf /tmp/fwupdate/files; cat > /tmp/upd-sampler.sh <<"EOS"
#!/bin/sh
echo $$ > /tmp/upd-sampler.pid
n=0
while [ $n -lt 300 ]; do
    v=$(du -sk /tmp | cut -f1)
    if [ ! -e /tmp/upd-tmp-max ] || [ "$v" -gt "$(cat /tmp/upd-tmp-max)" ]; then
        echo "$v" > /tmp/upd-tmp-max
    fi
    sleep 1
    n=$((n+1))
done
EOS
chmod +x /tmp/upd-sampler.sh
setsid /tmp/upd-sampler.sh >/dev/null 2>&1 < /dev/null &' || rc=1
        before="$(r 'du -sk /tmp | cut -f1')" || rc=1
        upd_restore_run 240 || rc=1
        r 'if [ -e /tmp/upd-sampler.pid ]; then kill $(cat /tmp/upd-sampler.pid) 2>/dev/null; fi; true'
        if [ "$rc" -eq 0 ]; then
            n="$(r 'grep -c "biga-" /tmp/upd-wget.log 2>/dev/null || true')"
            [ "$n" = 1 ] || { echo "biga was downloaded $n times, expected once"; rc=1; }
            n="$(r 'grep -c "bigb-" /tmp/upd-wget.log 2>/dev/null || true')"
            [ "$n" = 1 ] || { echo "bigb was downloaded $n times, expected once"; rc=1; }
            peak="$(r 'cat /tmp/upd-tmp-max 2>/dev/null || echo 0')"
            [ "$peak" -lt $(( before + 45000 )) ] || { echo "/tmp grew from $before to $peak KB"; rc=1; }
            ! r 'test -e /tmp/fwupdate/files' || { echo "the extract directory is left in /tmp"; rc=1; }
            upd_pkg_installed biga || rc=1
            upd_pkg_installed bigb || rc=1
            fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" || rc=1
        fi
    fi
    upd_wget_restore
    upd_finish "$rc"
}

t_upd_cache_full() {
    local rc=0
    # a package of the image's origin (feeds/base/kernel/linux) in a cache smaller than the
    # package: no file-list download before the transaction any more
    upd_list '[{"name":"kmod-big","entry":"kmod-big","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    r 'mkdir -p /var/cache/apk; mount -t tmpfs -o size=300k tmpfs /var/cache/apk' || return 1
    r 'apk update >/tmp/upd-cache-update.log 2>&1' || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 240 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'kmod-big' for i in s['result']['installed']) and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
        upd_pkg_installed kmod-big || rc=1
        upd_pkg_installed tree || rc=1
    fi
    r 'umount /var/cache/apk' || rc=1
    upd_finish "$rc"
}

t_upd_repl_feed_down() {
    local rc=0
    r "echo 'http://198.18.0.1:8080/upd-repo-down/packages.adb' >> /etc/apk/repositories.d/customfeeds.list" || return 1
    upd_list '[{"name":"wpad-openssl","entry":"wpad-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["wpad-mbedtls"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1
        ! upd_pkg_installed wpad-openssl || { echo "wpad-openssl was installed although a feed did not answer"; rc=1; }
    fi
    r "sed -i '\,upd-repo-down/packages.adb,d' /etc/apk/repositories.d/customfeeds.list" || rc=1
    # the feed answers, but its index no longer has the replacement (a feed that did not
    # answer during the last update leaves every package of it missing in the same way)
    if [ "$rc" -eq 0 ]; then
        r "sed -i 's#/upd-repo/packages.adb#/upd-repo-nowpad/packages.adb#' /etc/apk/repositories.d/customfeeds.list" || rc=1
        upd_pending || rc=1
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] in ('partial', 'failed') and any(f['name'] == 'wpad-openssl' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed']) and any(f['name'] == 'wpad-mbedtls' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
        upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1
        ! upd_pkg_installed wpad-openssl || { echo "wpad-openssl was installed from a feed without it"; rc=1; }
    fi
    r "sed -i 's#/upd-repo-nowpad/packages.adb#/upd-repo/packages.adb#' /etc/apk/repositories.d/customfeeds.list" || rc=1
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
        upd_service_ok wpad-openssl /usr/sbin/wpad || rc=1
        ! upd_pkg_installed wpad-mbedtls || { echo "wpad-mbedtls is still installed after the replacement"; rc=1; }
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'wpad-openssl' for i in s['result']['installed']) and 'wpad-mbedtls' in s['result']['removed']" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_power_loss_replacement() {
    local rc=0
    upd_wget_fail 'dnsmasq-full' 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"dnsmasq-full","entry":"dnsmasq-full","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        # a power loss after the image's package was removed and before the replacement came
        r 'cp /tmp/upd-world.save /etc/fwupdate/world.before' || rc=1
        r 'apk del dnsmasq >/dev/null 2>&1' || rc=1
        r 'sed "/^dnsmasq$/d" /tmp/upd-world.save > /tmp/upd-world.target; echo dnsmasq-full >> /tmp/upd-world.target; cp /tmp/upd-world.target /etc/apk/world' || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        upd_service_ok dnsmasq /usr/sbin/dnsmasq || rc=1
        ! upd_pkg_installed dnsmasq-full || { echo "dnsmasq-full was installed despite the broken download"; rc=1; }
        r 'grep -qx dnsmasq /etc/apk/world' || { echo "dnsmasq is not back in the world after the power loss"; rc=1; }
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
        upd_service_ok dnsmasq-full /usr/sbin/dnsmasq || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'dnsmasq-full' for i in s['result']['installed']) and 'dnsmasq' in s['result']['removed']" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_result_after_retry() {
    local rc=0
    upd_list '[{"name":"dnsmasq-full","entry":"dnsmasq-full","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    if [ "$rc" -eq 0 ]; then
        # the replacement is installed; a second attempt must still report the whole result
        r 'rm -f /etc/fwupdate/restore.json /etc/fwupdate/world.before' || rc=1
        upd_pending || rc=1
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'dnsmasq-full' for i in s['result']['installed']) and 'dnsmasq' in s['result']['removed']" || rc=1
        upd_service_ok dnsmasq-full /usr/sbin/dnsmasq || rc=1
    fi
    upd_finish "$rc"
}

t_upd_retry_no_restart() {
    local rc=0
    r 'apk del tree >/dev/null 2>&1' || rc=1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and s['reboot'] is True and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done partial 120 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and s['reboot'] is False" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_stopped_after_transaction() {
    local rc=0 boot
    r 'apk del tree >/dev/null 2>&1' || rc=1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    if [ "$rc" -eq 0 ]; then
        boot="$(r 'cat /proc/sys/kernel/random/boot_id')" || rc=1
        upd_write /etc/fwupdate/restore.json "{\"state\":\"pending\",\"target\":\"$FWU_TAG\",\"since\":1,\"attempts\":0,\"tx_boot_id\":\"$boot\"}" || rc=1
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and s['reboot'] is True" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_broken_r19_list() {
    local rc=0
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'odhcpd' for i in s['result']['installed']) and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced'])" || rc=1
    upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
    ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
    r 'grep -qx odhcpd /etc/apk/world' || { echo "odhcpd is not in the world"; rc=1; }
    ! r 'grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "odhcpd-ipv6only is still in the world"; rc=1; }
    r 'apk add --simulate tree >/dev/null 2>&1' || { echo "apk add fails after the list from the broken router"; rc=1; }
    upd_finish "$rc"
}

t_upd_broken_tagged_list() {
    local rc=0
    # the same with the replacement in a tagged repository of the user
    r "sed -i 's#^http.*/upd-repo/packages.adb#@upd &#' /etc/apk/repositories.d/customfeeds.list" || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd@upd","conflict":false,"tag":"@upd","version":"1","source":"tag"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and {'odhcpd', 'tree'} <= {i['name'] for i in s['result']['installed']} and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced'])" || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
        r 'grep -qx odhcpd@upd /etc/apk/world' || { echo "the world lost the tag of odhcpd"; rc=1; }
    fi
    upd_finish "$rc" || rc=1
    r "sed -i 's#^@upd \(http.*/upd-repo/packages.adb\)#\1#' /etc/apk/repositories.d/customfeeds.list; apk update >/dev/null 2>&1; true"
    return "$rc"
}

t_upd_broken_ru_list() {
    local rc=0
    # R19 left two -ru names in the world, not installed and not in any repository, and the
    # saved list still removes them: they must not stop the good packages
    r 'printf "fake-img-ru-1\nfake-img-ru-2\n" >> /etc/apk/world' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '["fake-img-ru-1","fake-img-ru-2"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'odhcpd' for i in s['result']['installed']) and any(i['name'] == 'tree' for i in s['result']['installed']) and any(f['name'] == 'no-such-package' for f in s['result']['failed']) and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced'])" || rc=1
    upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
    upd_pkg_installed tree || { echo "tree was not installed with the broken -ru names in the world"; rc=1; }
    ! r 'grep -qx fake-img-ru-1 /etc/apk/world' || { echo "fake-img-ru-1 is still in the world"; rc=1; }
    ! r 'grep -qx fake-img-ru-2 /etc/apk/world' || { echo "fake-img-ru-2 is still in the world"; rc=1; }
    r 'apk add --simulate tree >/dev/null 2>&1' || { echo "apk add fails after the list with the -ru names missing"; rc=1; }
    upd_finish "$rc"
}

t_upd_empty_world_before() {
    local rc=0
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    r ': > /etc/fwupdate/world.before' || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
        upd_pkg_installed tree || { echo "tree was not installed"; rc=1; }
        r 'test -x /usr/sbin/dnsmasq' || { echo "/usr/sbin/dnsmasq is missing"; rc=1; }
        { upd_pkg_installed dnsmasq || upd_pkg_installed dnsmasq-full; } || { echo "no dnsmasq package"; rc=1; }
        upd_service_ok odhcpd-ipv6only /usr/sbin/odhcpd || rc=1
        upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1
        r '{ grep -qx dnsmasq /etc/apk/world || grep -qx dnsmasq-full /etc/apk/world; } && grep -qx odhcpd-ipv6only /etc/apk/world && grep -qx wpad-mbedtls /etc/apk/world' || { echo "the world lost image packages after an empty world.before: $(r 'grep -E "^(dnsmasq|wpad|odhcpd|tree)" /etc/apk/world' | tr '\n' ' ')"; rc=1; }
        r 'apk add --simulate tree >/dev/null 2>&1' || { echo "apk add fails after an empty world.before"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_conflict_entries() {
    local rc=0 pair pkg rest add conflict cname
    # a !name entry must not be a reason to remove the image's package nor count as its provider
    for pair in 'wpad-mbedtls:wpad-basic-openssl:!wpad-mbedtls' 'wpad-mbedtls:my-wifi:!wpad-openssl'; do
        pkg="${pair%%:*}"; rest="${pair#*:}"; add="${rest%%:*}"; conflict="${rest#*:}"
        cname="${conflict#!}"
        upd_list "[{\"name\":\"$add\",\"entry\":\"$add\",\"conflict\":false,\"tag\":\"\",\"version\":\"1\",\"source\":\"repo\"},{\"name\":\"$cname\",\"entry\":\"$conflict\",\"conflict\":true,\"tag\":\"\",\"version\":null,\"source\":\"repo\"}]" "[\"$pkg\"]" || { rc=1; break; }
        upd_pending || { rc=1; break; }
        upd_restore_run 90 || { rc=1; break; }
        fwu_json /etc/fwupdate/restore.json "s['state'] in ('partial', 'failed') and any(f['name'] == '$add' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed']) and any(f['name'] == '$pkg' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed'])" || rc=1
        upd_service_ok "$pkg" /usr/sbin/wpad || rc=1
        if [ "$conflict" = '!wpad-mbedtls' ]; then
            fwu_json /etc/fwupdate/restore.json "any(f['name'] == 'wpad-mbedtls' and f['action'] == 'conflict' for f in s['result']['failed'])" || rc=1
        fi
        upd_reset || rc=1
        [ "$rc" -eq 0 ] || break
    done
    return "$rc"
}

t_upd_query_warning() {
    local rc=0
    upd_wget_fail 'dnsmasq-full' 'wget: Failed to send request: Operation not permitted' 4 || return 1
    r "echo /nonexistent/packages.adb >> /etc/apk/repositories.d/customfeeds.list" || rc=1
    upd_list '[{"name":"dnsmasq-full","entry":"dnsmasq-full","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        # a power loss after dnsmasq was removed, with a repository that makes apk query warn
        r 'cp /tmp/upd-world.save /etc/fwupdate/world.before' || rc=1
        r 'apk del dnsmasq >/dev/null 2>&1' || rc=1
        r 'sed "/^dnsmasq$/d" /tmp/upd-world.save > /tmp/upd-world.target; echo dnsmasq-full >> /tmp/upd-world.target; echo tree >> /tmp/upd-world.target; cp /tmp/upd-world.target /etc/apk/world' || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        upd_service_ok dnsmasq /usr/sbin/dnsmasq || rc=1
        r 'grep -qx dnsmasq /etc/apk/world' || { echo "the world lost dnsmasq with a warning from apk query"; rc=1; }
    fi
    upd_wget_restore
    r "sed -i '\,/nonexistent/packages.adb,d' /etc/apk/repositories.d/customfeeds.list" || rc=1
    upd_finish "$rc"
}

t_upd_tagged_installed() {
    local rc=0
    r "sed -i 's#^http.*/upd-repo/packages.adb#@upd $FWU_URL/upd-repo-two/packages.adb#' /etc/apk/repositories.d/customfeeds.list" || return 1
    r 'apk update >/dev/null 2>&1' || rc=1
    r 'apk add odhcpd@upd >/dev/null 2>&1' || rc=1
    upd_list '[{"name":"odhcpd","entry":"odhcpd@upd","conflict":false,"tag":"@upd","version":"1","source":"tag"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced'])" || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
        r 'grep -qx odhcpd@upd /etc/apk/world' || { echo "the world lost the tag of the already-installed odhcpd"; rc=1; }
        r "apk list --installed odhcpd 2>/dev/null | grep -q '^odhcpd-2027'" || { echo "odhcpd was downgraded"; rc=1; }
    fi
    upd_finish "$rc" || rc=1
    r "sed -i 's#^@upd \(http.*\)/upd-repo-two/packages.adb#\1/upd-repo/packages.adb#' /etc/apk/repositories.d/customfeeds.list; apk update >/dev/null 2>&1; true"
    return "$rc"
}

t_upd_tx_boot_id_failed() {
    local rc=0
    upd_wget_fail 'dnsmasq-full' 'No space left on device' 1 || return 1
    upd_list '[{"name":"dnsmasq-full","entry":"dnsmasq-full","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'failed' and not ('tx_boot_id' in s)" || rc=1
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        upd_list '[{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_state_any 120 failed partial || rc=1
        local n=0
        while [ "$n" -lt 30 ] && ! upd_restore_gone; do sleep 1; n=$((n + 1)); done
        upd_restore_gone || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] in ('failed', 'partial') and s['reboot'] is False and not ('tx_boot_id' in s)" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_removed_in_world() {
    local rc=0 p
    p="$(r 'grep -m1 "^luci-i18n-.*-ru$" /rom/etc/apk/world')" || return 1
    [ -n "$p" ] || { echo "no luci-i18n-*-ru package in the image"; return 1; }
    r "apk del $p >/dev/null 2>&1; echo $p >> /etc/apk/world" || rc=1
    upd_list '[]' "[\"$p\"]" || rc=1
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages list' > "$W/upd-list1.json" || rc=1
        python3 - "$W/upd-list1.json" "$p" <<'PY' || rc=1
import json, sys
d = json.load(open(sys.argv[1]))
assert sys.argv[2] in d.get("removed", []), d
PY
    fi
    upd_list '[]' '[]' || rc=1
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages list' > "$W/upd-list2.json" || rc=1
        python3 - "$W/upd-list2.json" "$p" <<'PY' || rc=1
import json, sys
d = json.load(open(sys.argv[1]))
assert sys.argv[2] not in d.get("removed", []), d
PY
    fi
    r "sed -i '/^$p$/d' /etc/apk/world" || rc=1
    upd_finish "$rc"
}

t_upd_drop_installed() {
    local rc=0
    upd_write /etc/fwupdate/restore.json "{\"state\":\"partial\",\"target\":\"$FWU_TAG\",\"attempts\":1,\"finished\":1,\"reboot\":false,\"result\":{\"installed\":[{\"name\":\"tree\",\"version\":\"2.0-r1\"}],\"deps\":0,\"removed\":[],\"replaced\":[],\"disabled\":[],\"failed\":[{\"name\":\"odhcpd\",\"action\":\"install\",\"reason\":\"not_found\",\"message\":\"no such package\"},{\"name\":\"odhcpd-ipv6only\",\"action\":\"remove\",\"reason\":\"replacement\",\"message\":\"\"}],\"manual\":[],\"changed\":[]}}" || return 1
    r 'apk del odhcpd-ipv6only >/dev/null 2>&1; apk add odhcpd >/dev/null 2>&1' || return 1
    r 'ubus call luci.fwupdate status' > "$W/upd-status.json" || rc=1
    if [ "$rc" -eq 0 ]; then
        python3 - "$W/upd-status.json" <<'PY' || rc=1
import json, sys
s = json.load(open(sys.argv[1]))
p = s.get("packages") or {}
assert p.get("state") == "done", p.get("state")
assert (p.get("result") or {}).get("failed") == [], (p.get("result") or {}).get("failed")
PY
    fi
    upd_finish "$rc"
}

t_upd_revert_files() {
    local rc=0
    # An apk without the cache options downloads while it installs: odhcpd is over the files of
    # odhcpd-ipv6only when the download of tree breaks, and goes again. The image's files come
    # back from /rom, but not the first boot's scripts, which delete themselves.
    r 'apk del tree >/dev/null 2>&1; ! grep -q "^P:tree$" /lib/apk/db/installed' || return 1
    r 'rm -f /etc/uci-defaults/*' || return 1
    r 'cp -a /usr/bin/apk /tmp/apk.real' || return 1
    r 'sh -s' <<'EOS' || rc=1
rm -f /usr/bin/apk
cat > /usr/bin/apk <<'W'
#!/bin/sh
case "$*" in *--cache-packages*) echo "ERROR: command line: unrecognized option 'cache-packages'" >&2; exit 1 ;; esac
exec /tmp/apk.real "$@"
W
chmod +x /usr/bin/apk
EOS
    upd_wget_fail 'tree-' 'wget: Failed to send request: Operation not permitted' 4 || rc=1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 90 || rc=1
        upd_kill_restore
        upd_service_ok odhcpd-ipv6only /usr/sbin/odhcpd || rc=1
        r 'test -x /etc/init.d/odhcpd && ls /etc/rc.d/S*odhcpd >/dev/null' || { echo "the odhcpd service is gone"; rc=1; }
        [ -z "$(r 'ls /etc/uci-defaults 2>/dev/null')" ] || { echo "scripts of the first boot came back: $(r 'ls /etc/uci-defaults | wc -l')"; rc=1; }
    fi
    upd_wget_restore
    r 'rm -f /usr/bin/apk; mv /tmp/apk.real /usr/bin/apk' || rc=1
    upd_finish "$rc"
}
t_upd_user_change_kept() {
    local rc=0
    # the user adds a package while the download breaks: the next attempt must not take it away
    r 'apk del luci-app-wol >/dev/null 2>&1; apk del tree >/dev/null 2>&1; ! grep -q "^P:tree$" /lib/apk/db/installed' || return 1
    upd_wget_save || return 1
    r 'rm -f /usr/bin/wget; cat > /usr/bin/wget; chmod +x /usr/bin/wget' <<'EOS' || rc=1
#!/bin/sh
case "$*" in *packages.adb*) ;; *tree-*) echo luci-app-wol >> /etc/apk/world; echo 'wget: Failed to send request: Operation not permitted' >&2; exit 4 ;; esac
exec -a wget /bin/uclient-fetch "$@"
EOS
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
        r 'grep -qx luci-app-wol /etc/apk/world' || { echo "the user's package left the world"; rc=1; }
        upd_pkg_installed tree || { echo "tree was not installed"; rc=1; }
    fi
    upd_finish "$rc"
}
t_upd_config_user_edit() {
    local rc=0
    # the first attempt installs a package that changes no settings; what the user edits before
    # the next attempt is not a change of the packages
    r 'apk del tree >/dev/null 2>&1; rm -rf /etc/fwupdate/config-before; cp /etc/config/system /tmp/upd-system.save; ! grep -q "^P:tree$" /lib/apk/db/installed' || rc=1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['reboot'] is True and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
        ! r 'test -d /etc/fwupdate/config-before' || { echo "copies are kept although no settings file changed"; rc=1; }
        r 'uci set system.@system[0].description=mine; uci commit system' || rc=1
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done partial 120 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['result']['changed'] == []" || rc=1
    fi
    r 'cp /tmp/upd-system.save /etc/config/system; rm -rf /etc/fwupdate/config-before' || rc=1
    upd_finish "$rc"
}
t_upd_config_before() {
    local rc=0
    r 'apk del tree >/dev/null 2>&1' || rc=1
    r 'mkdir -p /etc/fwupdate/config-before; echo original > /etc/config/testcfg; echo original > /etc/fwupdate/config-before/testcfg; echo modified > /etc/config/testcfg' || rc=1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and 'testcfg' in s['result']['changed']" || rc=1
        r 'grep -qx original /etc/fwupdate/config-before/testcfg' || { echo "config-before/testcfg was overwritten"; rc=1; }
    fi
    r 'rm -f /etc/config/testcfg' || rc=1
    r 'rm -rf /etc/fwupdate/config-before' || rc=1
    upd_finish "$rc"
}

t_upd_shared_files_revert() {
    local rc=0
    # a kept odhcpd whose post-install script fails: apk exits non-zero although the packages
    # are changed. The old code went back and took odhcpd-ipv6only's files with it.
    r "echo '$FWU_URL/upd-repo-sf-in/packages.adb' > /etc/apk/repositories.d/sf.list; apk update >/dev/null 2>&1" || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 120 || rc=1
        r 'test -x /usr/sbin/odhcpd && test -x /etc/init.d/odhcpd && test -x /usr/sbin/odhcpd-update' || { echo "the files of odhcpd are gone"; rc=1; }
        upd_pkg_installed odhcpd || { echo "odhcpd is not installed"; rc=1; }
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
    fi
    r 'rm -f /etc/apk/repositories.d/sf.list' || rc=1
    upd_finish "$rc"
}

t_upd_script_error() {
    local rc=0 k
    for k in up in; do
        r "echo '$FWU_URL/upd-repo-sf-$k/packages.adb' > /etc/apk/repositories.d/sf.list; apk update >/dev/null 2>&1" || { rc=1; break; }
        upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || { rc=1; break; }
        upd_pending || { rc=1; break; }
        upd_restore_run 120 || { rc=1; break; }
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced']) and s['result']['failed'] == []" || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed after $k"; rc=1; }
        r 'grep -qx odhcpd /etc/apk/world && ! grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "the world is wrong after $k"; rc=1; }
        r 'rm -f /etc/apk/repositories.d/sf.list' || rc=1
        upd_reset || rc=1
        [ "$rc" -eq 0 ] || break
    done
    return "$rc"
}

t_upd_write_json_full() {
    local rc=0 out
    r 'sh -s' <<'EOS' > "$W/upd-wj.txt" 2>&1 || return 1
rm -rf /tmp/full; mkdir -p /tmp/full; mount -t tmpfs -o size=8k tmpfs /tmp/full
echo '{"state":"pending"}' > /tmp/full/a.json
dd if=/dev/zero of=/tmp/full/fill bs=4k count=2 2>/dev/null
ucode -e 'import { write_json } from "fwupdate.common"; import { stat } from "fs"; print(write_json("/tmp/full/a.json", { state: "running" }, true), " ", stat("/tmp/full/a.json").size, "\n");'
umount /tmp/full; rm -rf /tmp/full
EOS
    out="$(cat "$W/upd-wj.txt")"
    echo "$out" | grep -q '^false 20$' || { echo "write_json on a full file system: $out"; rc=1; }
    return "$rc"
}

t_upd_config_after_failed() {
    local rc=0
    r 'apk del tree >/dev/null 2>&1; rm -rf /etc/fwupdate/config-before' || rc=1
    upd_wget_fail 'tree-' 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        ! r 'test -d /etc/fwupdate/config-before' || { echo "the failed attempt kept its settings copy"; rc=1; }
        r 'uci set system.@system[0].description=mine; uci commit system' || rc=1
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and 'system' not in s['result']['changed']" || rc=1
    fi
    r 'rm -rf /etc/fwupdate/config-before' || true
    upd_finish "$rc"
}

t_upd_tx_mark_old_boot() {
    local rc=0
    r 'apk del tree >/dev/null 2>&1' || rc=1
    upd_wget_fail 'tree-' 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_write /etc/fwupdate/restore.json "{\"state\":\"running\",\"target\":\"$FWU_TAG\",\"since\":1,\"attempts\":1,\"tx_boot_id\":\"11111111-2222-3333-4444-555555555555\"}" || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'waiting' and not ('tx_boot_id' in s)" || rc=1
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        upd_list '[]' '[]' || rc=1
        upd_pending || rc=1
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and s['reboot'] is False" || rc=1
    fi
    upd_finish "$rc"
}

t_upd_odd_entries() {
    local rc=0 o
    for o in 'null' '"abc"' '5'; do
        r 'apk del tree >/dev/null 2>&1; mkdir -p /etc/fwupdate' || { rc=1; break; }
        r "echo '{\"added\":[$o,{\"name\":\"tree\",\"entry\":\"tree\",\"conflict\":false,\"tag\":\"\",\"version\":\"1\",\"source\":\"repo\"}],\"removed\":[],\"disabled\":[],\"keys\":[],\"repos\":[],\"saved\":1,\"release\":\"x\"}' > /etc/fwupdate/packages.json" || { rc=1; break; }
        upd_pending || { rc=1; break; }
        upd_restore_run 90 || { rc=1; break; }
        fwu_json /etc/fwupdate/restore.json "s['state'] in ('done', 'partial') and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
        upd_finish 0 || rc=1
        [ "$rc" -eq 0 ] || break
    done
    if [ "$rc" -eq 0 ]; then
        r 'apk del tree >/dev/null 2>&1' || rc=1
        upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
        r 'echo 123 > /etc/fwupdate/restore.json' || rc=1
        out="$(r '/usr/libexec/fwupdate-packages restore </dev/null 2>&1; echo rc=$?')" || rc=1
        echo "$out" | grep -q '^rc=0$' || { echo "restore with restore.json=123: $out"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_conflict_stays() {
    local rc=0
    upd_write /etc/fwupdate/restore.json "{\"state\":\"partial\",\"target\":\"$FWU_TAG\",\"attempts\":1,\"finished\":1,\"reboot\":false,\"result\":{\"installed\":[],\"deps\":0,\"removed\":[],\"replaced\":[],\"disabled\":[],\"failed\":[{\"name\":\"wpad-mbedtls\",\"action\":\"conflict\",\"reason\":\"conflict\",\"message\":\"x\"}],\"manual\":[],\"changed\":[]}}" || return 1
    r 'ubus call luci.fwupdate status' > "$W/upd-status.json" || rc=1
    if [ "$rc" -eq 0 ]; then
        python3 - "$W/upd-status.json" <<'PY' || rc=1
import json, sys
s = json.load(open(sys.argv[1]))
p = s.get("packages") or {}
f = (p.get("result") or {}).get("failed") or []
assert p.get("state") == "partial", p.get("state")
assert any(x.get("name") == "wpad-mbedtls" and x.get("action") == "conflict" for x in f), f
PY
    fi
    r 'apk del wpad-mbedtls >/dev/null 2>&1' || rc=1
    r 'ubus call luci.fwupdate status' > "$W/upd-status.json" || rc=1
    if [ "$rc" -eq 0 ]; then
        python3 - "$W/upd-status.json" <<'PY' || rc=1
import json, sys
s = json.load(open(sys.argv[1]))
p = s.get("packages") or {}
assert p.get("state") == "done", p.get("state")
assert (p.get("result") or {}).get("failed") == [], (p.get("result") or {}).get("failed")
PY
    fi
    upd_finish "$rc"
}

t_upd_broken_download() {
    local rc=0
    upd_wget_fail_all 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"luci-app-wol","entry":"luci-app-wol","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 60 || rc=1
        upd_kill_restore
        upd_service_ok odhcpd-ipv6only /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed luci-app-wol || { echo "luci-app-wol was installed despite the broken download"; rc=1; }
        r 'apk add --simulate tree >/dev/null 2>&1' || { echo "apk add fails after a broken download"; rc=1; }
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
        upd_pkg_installed luci-app-wol || { echo "luci-app-wol was not installed after the retry"; rc=1; }
        ! upd_pkg_installed odhcpd-ipv6only || { echo "the retry kept the package the user removed"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_power_loss() {
    local rc=0
    # no-such-package stands for an image package the new release no longer has: it is in
    # the world the user removed and in the world before the run, not in the database
    upd_list '[{"name":"luci-app-wol","entry":"luci-app-wol","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only","no-such-package"]' || return 1
    upd_pending || return 1
    r 'cp /etc/apk/world /etc/fwupdate/world.before; echo no-such-package >> /etc/fwupdate/world.before' || rc=1
    r 'apk del odhcpd-ipv6only >/dev/null 2>&1' || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "the power-loss revert reinstalled the package the user removed"; rc=1; }
        upd_pkg_installed luci-app-wol || { echo "luci-app-wol was not installed after the power-loss revert"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_old_list() {
    local rc=0
    upd_list '[{"name":"luci-app-wol","entry":"luci-app-wol","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || return 1
    r 'cat /etc/fwupdate/packages.json' | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert set(d) == {"added", "removed", "disabled", "keys", "repos", "saved", "release"}, d
assert all(set(a) == {"name", "entry", "conflict", "tag", "version", "source"} for a in d["added"]), d
' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" || rc=1
    upd_pkg_installed luci-app-wol || rc=1
    upd_finish "$rc"
}

t_upd_apk_fallback() {
    local rc=0
    r 'cp -a /usr/bin/apk /tmp/apk.real' || return 1
    r 'sh -s' <<'EOS' || rc=1
rm -f /usr/bin/apk
cat > /usr/bin/apk <<'W'
#!/bin/sh
for a in "$@"; do
    case "$a" in
        --cache-packages|--cache-predownload)
            echo "ERROR: command line: unrecognized option '${a#--}'" >&2
            exit 1 ;;
    esac
done
exec /tmp/apk.real "$@"
W
chmod +x /usr/bin/apk
EOS
    if [ "$rc" -eq 0 ]; then
        upd_list '[{"name":"kmod-big","entry":"kmod-big","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
        upd_pending || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'kmod-big' for i in s['result']['installed']) and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
        upd_pkg_installed kmod-big || { echo "kmod-big was not installed through the fallback"; rc=1; }
        upd_pkg_installed tree || { echo "tree was not installed through the fallback"; rc=1; }
        r 'logread | grep -q "apk does not know --cache-packages/--cache-predownload"' || { echo "the fallback was not logged"; rc=1; }
    fi
    r 'rm -f /usr/bin/apk; mv /tmp/apk.real /usr/bin/apk' || rc=1
    upd_finish "$rc"
}

t_upd_rule_repo_failure() {
    local rc=0
    r 'echo fake-img-ru >> /etc/apk/world' || return 1
    upd_list '[{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"wpad-openssl","entry":"wpad-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["wpad-mbedtls","odhcpd-ipv6only","fake-img-ru"]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 120 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'tree' for i in s['result']['installed']) and any(i['name'] == 'wpad-openssl' for i in s['result']['installed']) and any(f['name'] == 'no-such-package' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed']) and any(f['name'] == 'odhcpd-ipv6only' and f['action'] == 'remove' and f['reason'] == 'skipped' for f in s['result']['failed']) and not any(f['name'] == 'fake-img-ru' for f in s['result']['failed'])" || rc=1
        upd_service_ok wpad-openssl /usr/sbin/wpad || rc=1
        upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only was removed"; rc=1; }
        ! upd_pkg_installed wpad-mbedtls || { echo "wpad-mbedtls is still installed"; rc=1; }
        ! r 'grep -qx fake-img-ru /etc/apk/world' || { echo "fake-img-ru is still in the world"; rc=1; }
        r 'grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "odhcpd-ipv6only left the world"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_rule_file_package() {
    local rc=0
    # a package from a file that is missing does not stop an unrelated removal
    upd_list '[{"name":"zapret","entry":"zapret><abc","conflict":false,"tag":"","version":"1","source":"file"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || return 1
    upd_pending || return 1
    upd_restore_run 90 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'tree' for i in s['result']['installed']) and 'odhcpd-ipv6only' in s['result']['removed'] and any(m['name'] == 'zapret' for m in s['result']['manual']) and s['result']['failed'] == []" || rc=1
        upd_pkg_installed tree || { echo "tree was not installed"; rc=1; }
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only was not removed"; rc=1; }
    fi
    upd_reset || rc=1
    # a package from a file of the same service family keeps the image's package
    if [ "$rc" -eq 0 ]; then
        upd_list '[{"name":"wpad-custom","entry":"wpad-custom><abc","conflict":false,"tag":"","version":"1","source":"file"},{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '["wpad-mbedtls","odhcpd-ipv6only"]' || rc=1
        upd_pending || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'tree' for i in s['result']['installed']) and 'odhcpd-ipv6only' in s['result']['removed'] and any(m['name'] == 'wpad-custom' for m in s['result']['manual']) and any(f['name'] == 'wpad-mbedtls' and f['action'] == 'remove' and f['reason'] == 'replacement' for f in s['result']['failed'])" || rc=1
        upd_service_ok wpad-mbedtls /usr/sbin/wpad || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only was not removed"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_odhcpd_conflict_missing() {
    local rc=0
    # #22 cause (b): the removal waits in the first transaction, the second one takes it
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'odhcpd' for i in s['result']['installed']) and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced']) and any(f['name'] == 'no-such-package' for f in s['result']['failed']) and not any(f['name'] == 'odhcpd-ipv6only' for f in s['result']['failed'])" || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
        ! r 'grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "odhcpd-ipv6only is still in the world"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_service_kept() {
    local rc=0
    # a router broken by R19 saved both odhcpd packages: the second transaction takes the
    # image's package out and must leave its service switched on
    r '/etc/init.d/odhcpd enable' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'odhcpd' for i in s['result']['installed']) and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced'])" || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
        r 'grep -qx odhcpd /etc/apk/world && ! grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "the world is wrong after the second transaction"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_service_missing() {
    local rc=0
    # the same with a package that cannot be installed: the second transaction still takes
    # odhcpd-ipv6only and the service stays on
    r '/etc/init.d/odhcpd enable' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'odhcpd' for i in s['result']['installed']) and any(r['name'] == 'odhcpd-ipv6only' and r['by'] == 'odhcpd' for r in s['result']['replaced']) and any(f['name'] == 'no-such-package' for f in s['result']['failed']) and not any(f['name'] == 'odhcpd-ipv6only' for f in s['result']['failed'])" || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
        r 'grep -qx odhcpd /etc/apk/world && ! grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "the world is wrong after the second transaction"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_service_off_saved() {
    local rc=0
    # the saved list says the user had the service off: it stays off
    r '/etc/init.d/odhcpd enable' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    r "sed -i 's/\"disabled\":\[\]/\"disabled\":[\"odhcpd\"]/' /etc/fwupdate/packages.json" || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    upd_pkg_installed odhcpd || { echo "odhcpd was not installed"; rc=1; }
    ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
    r '! ls /etc/rc.d/S*odhcpd >/dev/null 2>&1' || { echo "the service the user had switched off is on again"; rc=1; }
    upd_finish "$rc"
}

t_upd_service_off_between() {
    local rc=0
    # the user switched the service off between two attempts: the second transaction must
    # not switch it on again
    r '/etc/init.d/odhcpd enable' || return 1
    r 'apk add odhcpd >/dev/null 2>&1' || return 1
    r '/etc/init.d/odhcpd disable' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    upd_pkg_installed odhcpd || { echo "odhcpd was not installed"; rc=1; }
    ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
    r '! ls /etc/rc.d/S*odhcpd >/dev/null 2>&1' || { echo "the service the user switched off is on again"; rc=1; }
    upd_finish "$rc"
}

t_upd_tx2_download() {
    local rc=0
    # the second transaction needs a download: it happens before the image's package is
    # taken out; both packages stay and the next attempt finishes
    r '/etc/init.d/odhcpd enable' || return 1
    r 'apk add odhcpd >/dev/null 2>&1' || return 1
    r 'rm -f /var/cache/apk/*.apk' || return 1
    upd_wget_fail_all 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 120 || rc=1
        upd_pkg_installed odhcpd || { echo "odhcpd is gone after the failed download"; rc=1; }
        upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is gone after the failed download"; rc=1; }
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_done done 120 || rc=1
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed after the second attempt"; rc=1; }
        r 'grep -qx odhcpd /etc/apk/world && ! grep -qx odhcpd-ipv6only /etc/apk/world' || { echo "the world is wrong after the second attempt"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_tx2_failed_entry() {
    local rc=0
    # an uncached first transaction, then a failed download in the second one: the image's
    # package is listed once, as the package the failed second transaction had to take out
    r 'cp -a /usr/bin/apk /tmp/upd-apk-real' || return 1
    printf '#!/bin/sh\ncase "$*" in *--cache-predownload*add*) /tmp/upd-apk-real "$@"; rc=$?; cp /tmp/upd-wget-fail /usr/bin/wget; chmod +x /usr/bin/wget; rm -f /var/cache/apk/*.apk; exit $rc;; esac\nexec /tmp/upd-apk-real "$@"\n' > "$W/upd-apk"
    r 'rm -f /usr/bin/apk; cat > /usr/bin/apk; chmod +x /usr/bin/apk' < "$W/upd-apk" || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_wget_save || rc=1
        printf '#!/bin/sh\ncase "$*" in *packages.adb*) ;; *apk*) echo "wget: Failed to send request: Operation not permitted" >&2; exit 4 ;; esac\nexec -a wget /bin/uclient-fetch "$@"\n' > "$W/upd-wget-fail"
        r 'cat > /tmp/upd-wget-fail' < "$W/upd-wget-fail" || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"no-such-package","entry":"no-such-package","conflict":false,"tag":"","version":"1","source":"repo"}]' '["odhcpd-ipv6only"]' || rc=1
        upd_pending || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 120 || rc=1
        upd_pkg_installed odhcpd || { echo "odhcpd is gone after the failed second transaction"; rc=1; }
        upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is gone after the failed second transaction"; rc=1; }
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
        fwu_json /etc/fwupdate/restore.json "len([f for f in s['result']['failed'] if f['name'] == 'odhcpd-ipv6only']) == 1 and any(f['name'] == 'odhcpd-ipv6only' and f['reason'] == 'shared' for f in s['result']['failed'])" || rc=1
    fi
    upd_wget_restore
    r 'rm -f /usr/bin/apk; mv /tmp/upd-apk-real /usr/bin/apk' || rc=1
    if [ "$rc" -eq 0 ]; then
        r '/usr/libexec/fwupdate-packages retry' || rc=1
        upd_restore_wait_state_any 120 partial done || rc=1
        local n=0
        while [ "$n" -lt 30 ] && ! upd_restore_gone; do sleep 1; n=$((n + 1)); done
        upd_restore_gone || rc=1
        upd_pkg_installed odhcpd || { echo "odhcpd was not installed after the retry"; rc=1; }
        ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed after the retry"; rc=1; }
        upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
    fi
    upd_finish "$rc"
}

t_upd_split_removal() {
    local rc=0
    # two packages share one removal, a third package is missing: the removal they do not
    # need (dnsmasq) stays
    upd_list '[{"name":"hostapd-openssl","entry":"hostapd-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"wpa-supplicant-openssl","entry":"wpa-supplicant-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"dnsmasq-missing","entry":"dnsmasq-missing","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq","wpad-mbedtls"]' || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'hostapd-openssl' for i in s['result']['installed']) and any(i['name'] == 'wpa-supplicant-openssl' for i in s['result']['installed']) and any(f['name'] == 'dnsmasq-missing' and f['action'] == 'install' and f['reason'] == 'not_found' for f in s['result']['failed'])" || rc=1
        upd_pkg_installed hostapd-openssl || { echo "hostapd-openssl was not installed"; rc=1; }
        upd_pkg_installed wpa-supplicant-openssl || { echo "wpa-supplicant-openssl was not installed"; rc=1; }
        upd_pkg_installed dnsmasq || { echo "dnsmasq was removed"; rc=1; }
        ! upd_pkg_installed wpad-mbedtls || { echo "wpad-mbedtls is still installed"; rc=1; }
        r 'grep -qx dnsmasq /etc/apk/world' || { echo "dnsmasq left the world"; rc=1; }
        upd_service_ok dnsmasq /usr/sbin/dnsmasq || rc=1
    fi
    upd_finish "$rc"
}

t_upd_hostapd_utils_file() {
    local rc=0
    # hostapd-utils is a helper, not a Wi-Fi daemon: a package from a file with that name
    # does not keep wpad-mbedtls and does not stop wpad-openssl
    upd_list '[{"name":"wpad-openssl","entry":"wpad-openssl","conflict":false,"tag":"","version":"1","source":"repo"},{"name":"hostapd-utils","entry":"hostapd-utils><abc","conflict":false,"tag":"","version":"1","source":"file"}]' '["wpad-mbedtls"]' || return 1
    upd_pending || return 1
    upd_restore_run 120 || rc=1
    if [ "$rc" -eq 0 ]; then
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'partial' and any(i['name'] == 'wpad-openssl' for i in s['result']['installed']) and any(m['name'] == 'hostapd-utils' for m in s['result']['manual'])" || rc=1
        upd_pkg_installed wpad-openssl || { echo "wpad-openssl was not installed"; rc=1; }
        ! upd_pkg_installed wpad-mbedtls || { echo "wpad-mbedtls is still installed"; rc=1; }
        upd_service_ok wpad-openssl /usr/sbin/wpad || rc=1
    fi
    upd_finish "$rc"
}

t_upd_lost_dnsmasq() {
    local rc=0
    # an earlier failure took dnsmasq, and its download fails again: the name in the world
    # stays and the next attempt installs it
    r 'cp /etc/apk/world /etc/fwupdate/world.before' || return 1
    r 'apk del dnsmasq >/dev/null 2>&1' || return 1
    upd_wget_fail 'dnsmasq-' 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_list '[{"name":"dnsmasq-missing","entry":"dnsmasq-missing","conflict":false,"tag":"","version":"1","source":"repo"}]' '["dnsmasq"]' || rc=1
    upd_write /etc/fwupdate/restore.json "{\"state\":\"pending\",\"target\":\"$FWU_TAG\",\"since\":1,\"attempts\":0}" || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state waiting 90 || rc=1
        upd_kill_restore
        r 'grep -qx dnsmasq /etc/apk/world' || { echo "dnsmasq is not back in the world after the failed attempt"; rc=1; }
    fi
    upd_wget_restore
    if [ "$rc" -eq 0 ]; then
        upd_pending || rc=1
        upd_restore_run 120 || rc=1
        upd_pkg_installed dnsmasq || { echo "dnsmasq did not come back"; rc=1; }
        r 'test -x /usr/sbin/dnsmasq && grep -qx dnsmasq /etc/apk/world' || { echo "dnsmasq is not installed and in the world"; rc=1; }
    fi
    upd_finish "$rc"
}

t_upd_repaired_world() {
    local rc=0
    r 'apk del wpad-mbedtls >/dev/null 2>&1' || return 1
    r 'apk add wpad-openssl >/dev/null 2>&1' || return 1
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    r ': > /etc/apk/world' || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
        upd_pkg_installed tree || { echo "tree was not installed"; rc=1; }
        upd_pkg_installed wpad-openssl || { echo "wpad-openssl was lost"; rc=1; }
        ! upd_pkg_installed wpad-mbedtls || { echo "wpad-mbedtls came back"; rc=1; }
        r '! grep -qx wpad-mbedtls /etc/apk/world && grep -qx wpad-openssl /etc/apk/world' || { echo "the repaired world is wrong: $(r 'grep ^wpad /etc/apk/world')"; rc=1; }
        r 'apk add --simulate tree >/dev/null 2>&1' || { echo "apk add fails after the repaired world"; rc=1; }
    fi
    r 'apk del wpad-openssl >/dev/null 2>&1' || true
    upd_finish "$rc"
}

t_upd_outcome_download() {
    local rc=0
    # an already-installed package (not in the world) whose tagged upgrade download fails
    r 'apk add odhcpd >/dev/null 2>&1' || return 1
    r 'sed -i "/^odhcpd$/d" /etc/apk/world' || return 1
    r "echo '@upd $FWU_URL/upd-repo-two/packages.adb' >> /etc/apk/repositories.d/customfeeds.list" || return 1
    r 'apk update >/dev/null 2>&1' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd@upd","conflict":false,"tag":"@upd","version":"1","source":"tag"}]' '[]' || rc=1
    upd_pending || rc=1
    upd_wget_fail 'upd-repo-two/odhcpd' 'wget: Failed to send request: Operation not permitted' 4 || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_start || rc=1
        upd_restore_wait_state_any 90 waiting partial failed done || rc=1
        upd_kill_restore
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'waiting'" || { echo "a failed download counted as done: $(r 'cat /etc/fwupdate/restore.json')"; rc=1; }
        ! r 'grep -q "^odhcpd@" /etc/apk/world' || { echo "the failed tagged upgrade stayed in the world"; rc=1; }
    fi
    upd_wget_restore
    r "sed -i '\\,@upd .*/upd-repo-two/packages.adb,d' /etc/apk/repositories.d/customfeeds.list" || rc=1
    r 'apk update >/dev/null 2>&1' || rc=1
    r 'apk del odhcpd >/dev/null 2>&1' || true
    upd_finish "$rc"
}

t_upd_outcome_conflict() {
    local rc=0
    upd_list '[{"name":"biga","entry":"!biga","conflict":true,"tag":"","version":null,"source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    r 'cp -a /usr/bin/apk /tmp/upd-apk-real' || return 1
    cat > "$W/upd-apk" <<'EOS'
#!/bin/sh
case "$*" in
  *--simulate*|*update*|*query*|*list*|*info*) exec /tmp/upd-apk-real "$@" ;;
  *add*) echo "ERROR: simulated apk add failure" >&2; exit 1 ;;
esac
exec /tmp/upd-apk-real "$@"
EOS
    r 'rm -f /usr/bin/apk; cat > /usr/bin/apk; chmod +x /usr/bin/apk' < "$W/upd-apk" || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'failed'" || rc=1
        ! r 'grep -qx "!biga" /etc/apk/world' || { echo "the failed !name entry stayed in the world"; rc=1; }
    fi
    r 'rm -f /usr/bin/apk; mv /tmp/upd-apk-real /usr/bin/apk' || rc=1
    upd_finish "$rc"
}

t_upd_outcome_whole() {
    local rc=0
    # a script error counts as done only when the files of the package are there
    r "echo '$FWU_URL/upd-repo-broken/packages.adb' > /etc/apk/repositories.d/broken.list; apk update >/dev/null 2>&1" || return 1
    upd_list '[{"name":"broken","entry":"broken","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
    upd_pending || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 90 || rc=1
        fwu_json /etc/fwupdate/restore.json "s['state'] == 'failed' and 'lib/apk/exec/' in s.get('error', '')" || rc=1
        ! upd_pkg_installed broken || { echo "broken stayed installed without its file"; rc=1; }
    fi
    r 'rm -f /etc/apk/repositories.d/broken.list' || rc=1
    r 'apk update >/dev/null 2>&1' || rc=1
    r 'if apk info -e broken >/dev/null 2>&1; then apk del broken >/dev/null 2>&1; fi' || rc=1
    upd_finish "$rc"
}

t_upd_restore_takeover() {
    local rc=0 n
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    r 'apk del tree >/dev/null 2>&1' || return 1
    upd_wget_fail_all 'wget: Failed to send request: Operation not permitted' 4 || return 1
    upd_restore_start || rc=1
    upd_restore_wait_state_any 90 waiting done partial failed || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'waiting'" || rc=1
    r 'rm -f /tmp/fwupdate/restore.pid' || rc=1
    sleep 3
    n="$(r 'pgrep -f "^(/usr/bin/)?ucode /usr/(libexec/fwupdate-packages|share/fwupdate/cmd/fwupdate-packages[.]uc) restore" | wc -l')" || rc=1
    [ "${n:-0}" -ge 1 ] || { echo "the restore stopped when its pid file was deleted"; rc=1; }
    upd_restore_start || rc=1
    sleep 5
    n="$(r 'pgrep -f "^(/usr/bin/)?ucode /usr/(libexec/fwupdate-packages|share/fwupdate/cmd/fwupdate-packages[.]uc) restore" | wc -l')" || rc=1
    [ "${n:-0}" -le 2 ] || { echo "a superseded restore is still running: $n processes"; rc=1; }
    upd_kill_restore
    upd_wget_restore
    upd_finish "$rc"
}

t_upd_boot_twice() {
    local rc=0
    upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_write /etc/fwupdate/restore.json "{\"state\":\"requested\",\"target\":\"$FWU_TAG\",\"requested\":1}" || return 1
    r '/usr/libexec/fwupdate-packages boot >/dev/null 2>&1' || return 1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'pending' and s['target'] == '$FWU_TAG'" || rc=1
    r '/usr/libexec/fwupdate-packages boot >/dev/null 2>&1' || rc=1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'pending' and s['target'] == '$FWU_TAG'" || { echo "the second boot removed the pending restore"; rc=1; }
    upd_write /etc/fwupdate/restore.json '{"state":"pending","target":"other","since":1,"attempts":0}' || rc=1
    r '/usr/libexec/fwupdate-packages boot >/dev/null 2>&1' || rc=1
    ! r 'test -e /etc/fwupdate/restore.json' || { echo "another release did not clear the pending restore"; rc=1; }
    upd_write /etc/fwupdate/restore.json "{\"state\":\"pending\",\"target\":\"$FWU_TAG\",\"since\":1,\"attempts\":1}" || rc=1
    r '/usr/libexec/fwupdate-packages boot >/dev/null 2>&1' || rc=1
    ! r 'test -e /etc/fwupdate/restore.json' || { echo "a tried restore was not cleared"; rc=1; }
    upd_finish "$rc"
}

t_upd_save_full() {
    local rc=0 save_rc req_rc
    r 'mount -t tmpfs -o size=4k tmpfs /etc/fwupdate' || return 1
    r 'dd if=/dev/zero of=/etc/fwupdate/fill bs=1k count=4 2>/dev/null || true' || true
    save_rc=0
    r '/usr/libexec/fwupdate-packages save >/tmp/upd-save.out 2>&1' || save_rc=1
    [ "$save_rc" -ne 0 ] || { echo "save succeeded on a full /etc/fwupdate"; rc=1; }
    req_rc=0
    r "/usr/libexec/fwupdate-packages request $FWU_TAG >/tmp/upd-req.out 2>&1" || req_rc=1
    [ "$req_rc" -ne 0 ] || { echo "request succeeded on a full /etc/fwupdate"; rc=1; }
    r 'test ! -e /etc/fwupdate/restore.json' || { echo "a failed request wrote restore.json"; rc=1; }
    r 'umount /etc/fwupdate' || rc=1
    # a state file that cannot be written is reported too
    r 'mount -t tmpfs -o size=64k tmpfs /etc/fwupdate' || rc=1
    r 'mkdir -p /etc/fwupdate/restore.json' || rc=1
    if [ "$rc" -eq 0 ]; then
        req_rc=0
        r "/usr/libexec/fwupdate-packages request $FWU_TAG >/tmp/upd-req2.out 2>&1" || req_rc=1
        [ "$req_rc" -ne 0 ] || { echo "request succeeded without writing its state"; rc=1; }
        r 'test -d /etc/fwupdate/restore.json' || { echo "the unwritable state path was replaced"; rc=1; }
    fi
    r 'umount /etc/fwupdate' || rc=1
    upd_finish "$rc"
}

t_upd_world_before_second() {
    local rc=0
    r 'apk del tree >/dev/null 2>&1' || return 1
    upd_wget_save || return 1
    printf '#!/bin/sh\ncase "$*" in *packages.adb*) ;; *tree-*) dd if=/dev/zero of=/etc/fwupdate/fill bs=1k count=120 2>/dev/null || true;; esac\nexec -a wget /bin/uclient-fetch "$@"\n' > "$W/upd-wget"
    r 'rm -f /usr/bin/wget; cat > /usr/bin/wget; chmod +x /usr/bin/wget' < "$W/upd-wget" || rc=1
    if [ "$rc" -eq 0 ]; then
        r 'mount -t tmpfs -o size=128k tmpfs /etc/fwupdate' || rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        upd_list '[{"name":"tree","entry":"tree","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || rc=1
        upd_pending || rc=1
        if [ "$rc" -eq 0 ]; then
            upd_restore_run 120 || rc=1
            if [ "$rc" -eq 0 ]; then
                fwu_json /etc/fwupdate/restore.json "s['state'] == 'done' and any(i['name'] == 'tree' for i in s['result']['installed'])" || rc=1
                upd_pkg_installed tree || { echo "tree was not installed"; rc=1; }
            fi
        fi
        r 'umount /etc/fwupdate' || rc=1
    fi
    upd_wget_restore
    upd_finish "$rc"
}

t_upd_tx_boot_id_second() {
    local rc=0
    r 'apk add odhcpd >/dev/null 2>&1' || return 1
    upd_list '[{"name":"odhcpd","entry":"odhcpd","conflict":false,"tag":"","version":"1","source":"repo"}]' '[]' || return 1
    upd_pending || return 1
    r 'cp -a /usr/bin/apk /tmp/upd-apk-real' || return 1
    printf '%s\n' '#!/bin/sh' 'case "$*" in *--force-reinstall*) cp /etc/fwupdate/restore.json /tmp/upd-tx2.json 2>/dev/null;; esac' 'exec /tmp/upd-apk-real "$@"' > "$W/upd-apk"
    r 'rm -f /usr/bin/apk; cat > /usr/bin/apk; chmod +x /usr/bin/apk' < "$W/upd-apk" || rc=1
    if [ "$rc" -eq 0 ]; then
        upd_restore_run 120 || rc=1
        if [ "$rc" -eq 0 ]; then
            fwu_json /tmp/upd-tx2.json "'tx_boot_id' in s and s['state'] == 'running'" || { echo "no transaction mark during the second transaction"; rc=1; }
            fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" || rc=1
            upd_service_ok odhcpd /usr/sbin/odhcpd || rc=1
            ! upd_pkg_installed odhcpd-ipv6only || { echo "odhcpd-ipv6only is still installed"; rc=1; }
        fi
    fi
    r 'rm -f /usr/bin/apk; mv /tmp/upd-apk-real /usr/bin/apk' || rc=1
    upd_finish "$rc"
}

t_upd_page_conflict_text() {
    local rc=0
    r 'cat /www/luci-static/resources/fwupdate/packages.js' > "$W/upd-packages.js" || return 1
    r 'cat /www/luci-static/resources/fwupdate/notice.js' > "$W/upd-notice.js" || return 1
    python3 - "$W/upd-packages.js" "$W/upd-notice.js" <<'PY' || rc=1
import re
import sys
p = open(sys.argv[1]).read()
n = open(sys.argv[2]).read()
label = "Still installed, although your package list excludes them"
heading = "Some firmware packages you removed are still installed."
for text, name in ((p, 'packages.js'), (n, 'notice.js')):
    if label not in text:
        print('%s: no wording for a !name entry that stays installed' % name)
        sys.exit(1)
    if re.search(r"_\s*\(\s*['\"]Still installed['\"]\s*\)", text):
        print('%s: the old wording for a !name entry is still there' % name)
        sys.exit(1)
    if re.search(r"action\s*!=\s*['\"]remove['\"]", text):
        print('%s: a failed !name entry is still listed as not installed' % name)
        sys.exit(1)
    if not re.search(r"action\s*==\s*['\"]install['\"]", text):
        print('%s: only install failures may be called not installed' % name)
        sys.exit(1)
    for old in ("Your packages could not be removed.", "Some of your packages could not be removed."):
        if old in text:
            print('%s: the old heading is still there: %s' % (name, old))
            sys.exit(1)
if heading not in p:
    print('packages.js: no heading for a result without failed installations')
    sys.exit(1)
if not re.search(r"packageList\s*\(\s*_\s*\(\s*['\"]" + re.escape(label) + r"['\"]\s*\)", p):
    print('packages.js: the !name entries are not listed as names only')
    sys.exit(1)
if not re.search(r"namesLine\s*\(\s*_\s*\(\s*['\"]" + re.escape(label) + r"['\"]\s*\)", n):
    print('notice.js: the !name entries are not listed as names only')
    sys.exit(1)
PY
    return "$rc"
}

t_upd_distfeeds() {
    local rom=/rom/etc/apk/repositories.d/distfeeds.list
    r 'cp /etc/apk/repositories.d/distfeeds.list /etc/fwupdate/distfeeds.bench' || return 1
    r ': > /etc/apk/repositories.d/distfeeds.list' || return 1
    r '/etc/init.d/fwupdate restart' || return 1
    r "cmp -s /etc/apk/repositories.d/distfeeds.list $rom" || { echo "an empty list was not restored"; return 1; }
    r 'rm -f /etc/apk/repositories.d/distfeeds.list' || return 1
    r '/etc/init.d/fwupdate restart' || return 1
    r "cmp -s /etc/apk/repositories.d/distfeeds.list $rom" || { echo "a missing list was not restored"; return 1; }
    r 'printf "# a comment\n" > /etc/apk/repositories.d/distfeeds.list' || return 1
    r '/etc/init.d/fwupdate restart' || return 1
    r 'grep -q "^# a comment$" /etc/apk/repositories.d/distfeeds.list' || { echo "a comment list was changed"; return 1; }
    r 'uci set fwupdate.settings.disabled=1; uci commit fwupdate; : > /etc/apk/repositories.d/distfeeds.list; /etc/init.d/fwupdate restart; test ! -s /etc/apk/repositories.d/distfeeds.list' || { echo "the list was restored with build updates off"; return 1; }
    r 'uci delete fwupdate.settings.disabled; uci commit fwupdate' || return 1
    # a failed copy must not replace the old list
    local rc=0
    r 'mount -t tmpfs -o size=1k tmpfs /etc/apk/repositories.d' || return 1
    r ': > /etc/apk/repositories.d/distfeeds.list' || rc=1
    r 'dd if=/dev/zero of=/etc/apk/repositories.d/fill bs=1k count=1' || rc=1
    r '/etc/init.d/fwupdate restart' || rc=1
    if [ "$rc" -eq 0 ]; then
        r 'test ! -s /etc/apk/repositories.d/distfeeds.list' || { echo "a failed copy replaced the empty list"; rc=1; }
        r 'test ! -e /etc/apk/repositories.d/distfeeds.new' || { echo "the failed copy left its temporary file"; rc=1; }
    fi
    r 'umount /etc/apk/repositories.d' || rc=1
    [ "$rc" -eq 0 ] || return 1
    r 'logread | grep -q "could not restore the distfeeds.list from /rom"' || { echo "no failed-repair log line"; return 1; }
    r 'cp /etc/fwupdate/distfeeds.bench /etc/apk/repositories.d/distfeeds.list' || return 1
    r 'rm -f /etc/fwupdate/restore.json' || return 1
    r ': > /etc/apk/repositories.d/distfeeds.list' || return 1
    self_reboot_wait 'reboot' || return 1
    wait_for 60 r true || return 1
    wait_for 60 r "cmp -s /etc/apk/repositories.d/distfeeds.list $rom" || { echo "an empty list was not restored after a reboot"; return 1; }
    r 'cp /etc/fwupdate/distfeeds.bench /etc/apk/repositories.d/distfeeds.list' || return 1
    r 'logread | grep -q "the distfeeds.list was restored from /rom"' || { echo "no repair log line"; return 1; }
}

t_upd_restart_boot_id() {
    local now old_id out
    old_id="$(r 'cat /proc/sys/kernel/random/boot_id')" || return 1
    now="$(r 'date +%s')" || return 1
    printf '%s\n' "{\"state\":\"done\",\"target\":\"$FWU_TAG\",\"attempts\":1,\"finished\":$now,\"reboot\":true,\"boot_id\":\"old-boot\",\"result\":{\"installed\":[],\"deps\":0,\"removed\":[],\"replaced\":[],\"disabled\":[],\"failed\":[],\"manual\":[],\"changed\":[]}}" | r 'cat > /etc/fwupdate/restore.json' || return 1
    r '/etc/init.d/sysntpd stop' >/dev/null 2>&1 || true
    r "date -s @$((now - 120 * 86400))" >/dev/null 2>&1 || return 1
    out="$(r 'ubus call luci.fwupdate status')" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
s = json.load(sys.stdin); p = s.get("packages") or {}
assert s.get("boot_id") and p.get("boot_id") == "old-boot", s
assert s["boot_id"] != p["boot_id"]
assert p.get("finished", 0) >= s.get("booted", 0), s
' || return 1
    printf '%s\n' "{\"state\":\"done\",\"target\":\"$FWU_TAG\",\"attempts\":1,\"finished\":$now,\"reboot\":true,\"boot_id\":\"$old_id\",\"result\":{\"installed\":[],\"deps\":0,\"removed\":[],\"replaced\":[],\"disabled\":[],\"failed\":[],\"manual\":[],\"changed\":[]}}" | r 'cat > /etc/fwupdate/restore.json' || return 1
    out="$(r 'ubus call luci.fwupdate status')" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
s = json.load(sys.stdin); p = s.get("packages") or {}
assert s.get("boot_id") and p.get("boot_id") == s.get("boot_id"), s
' || return 1
    upd_modal_test || return 1
    r "date -s @$now" >/dev/null 2>&1 || return 1
    r '/etc/init.d/sysntpd start' >/dev/null 2>&1 || true
    r 'rm -f /etc/fwupdate/restore.json' || return 1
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
    check "the download shows checking, downloading, verifying and ready; the bytes never go back" t_fwu_progress
    check "a second download of the same release reuses the verified image" t_fwu_reuse
    check "the page's download: started, cancelled without a trace, started again to the end, then reused" t_fwu_start_cancel
    check "the restore error text lists repositories and distinct messages once, whole lines" t_fwu_apk_error
    check "a wrong SHA256 in release.json fails with checksum and leaves no image" t_fwu_checksum
    check "a release.json that changes between check and download fails with changed" t_fwu_changed
    check "check and download again after the error cases" t_fwu_download_again
    check "an untrusted TLS certificate fails the check with tls" t_fwu_tls
    check "an https to http redirect is refused with response; the same server serving the file passes" t_fwu_redirect
    check "a missing release.json on the server fails the check with http 404" t_fwu_http
    check "a port with nothing listening fails the check with network" t_fwu_noserver
    check "an image below 1 KiB/s fails the download with stalled and leaves no part file" t_fwu_stall
    check "check and download again after the error answers" t_fwu_download_again
    check "the support link of release.json reaches status.json and luci.fwupdate status" t_fwu_support_link
    check "an http or javascript: support link is dropped and the build's link is shown" t_fwu_support_dropped
    check "an empty support link hides the line" t_fwu_support_empty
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
    if upd_repo_setup; then
        result "PASS  the updater's test repository with replacement stubs is served"
    else
        result "FAIL  the updater's test repository with replacement stubs is served"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Update
        return
    fi
    r '/etc/init.d/fwupdate stop' || true
    upd_world_save || true
    r 'cp /etc/fwupdate/packages.json /etc/fwupdate/packages.user.json' || true
    r 'mv /sbin/reboot /sbin/reboot.real; printf "#!/bin/sh\nexit 0\n" > /sbin/reboot; chmod +x /sbin/reboot' || true
    check "Keep my packages: a missing package keeps the removals waiting" t_upd_missing_package
    check "Keep my packages: an unrelated failure keeps the other removals waiting" t_upd_unrelated_failure
    check "Keep my packages: a package removed on purpose goes when nothing failed" t_upd_service_removal
    check "Keep my packages: a missing wpad replacement keeps wpad-mbedtls" t_upd_replacement_missing
    check "Keep my packages: a missing dnsmasq replacement keeps dnsmasq" t_upd_replacement_missing_dnsmasq
    check "Keep my packages: a missing replacement with an unrelated name keeps the service package" t_upd_replacement_missing_unknown
    check "Keep my packages: a broken download of dnsmasq-full leaves dnsmasq; the next attempt finishes" t_upd_repl_download_network
    check "Keep my packages: a failed download of wpad-openssl leaves wpad-mbedtls; the next attempt finishes" t_upd_repl_download_space
    check "Keep my packages: two 15 MB packages are downloaded once each and leave only the cache in RAM" t_upd_no_double_download
    check "Keep my packages: a full package cache falls back to installing during the transaction" t_upd_cache_full
    check "Keep my packages: a feed that does not answer leaves wpad-mbedtls; the next attempt finishes" t_upd_repl_feed_down
    check "Keep my packages: after a power loss before the replacement dnsmasq is back; the next attempt finishes" t_upd_power_loss_replacement
    check "Keep my packages: a second attempt reports the whole result" t_upd_result_after_retry
    check "Keep my packages: Try again without a change does not restart the router" t_upd_retry_no_restart
    check "Keep my packages: a run stopped after the transaction restarts at the next attempt" t_upd_stopped_after_transaction
    check "Keep my packages: a list saved on a router broken by R19 replaces odhcpd-ipv6only" t_upd_broken_r19_list
    check "Keep my packages: the same with a replacement from a tagged repository" t_upd_broken_tagged_list
    check "Keep my packages: two -ru names in the world do not stop the good packages" t_upd_broken_ru_list
    check "Keep my packages: an empty world.before does not wipe the world" t_upd_empty_world_before
    check "Keep my packages: a !name entry neither removes the service package nor counts as its replacement" t_upd_conflict_entries
    check "Keep my packages: a warning from apk query does not drop dnsmasq" t_upd_query_warning
    check "Keep my packages: an already-installed tagged replacement keeps its tag and version" t_upd_tagged_installed
    check "Keep my packages: a failed attempt that changed nothing leaves no transaction mark" t_upd_tx_boot_id_failed
    check "Keep my packages: a package removed before and back in the world stays removed" t_upd_removed_in_world
    check "Keep my packages: a kept package that is no longer installed leaves the result" t_upd_drop_installed
    check "Keep my packages: a second attempt keeps the settings files of the first" t_upd_config_before
    check "Keep my packages: a failing script of a package does not undo the restore" t_upd_shared_files_revert
    check "Keep my packages: a failing script of a package does not undo the transaction" t_upd_script_error
    check "Keep my packages: a full flash keeps the old JSON file" t_upd_write_json_full
    check "Keep my packages: a failed attempt drops its settings copy" t_upd_config_after_failed
    check "Keep my packages: a failed attempt without a cache leaves the image's files and no first-boot script" t_upd_revert_files
    check "Keep my packages: what the user installs during a failed attempt stays" t_upd_user_change_kept
    check "Keep my packages: a setting the user edits between two attempts is not reported" t_upd_config_user_edit
    check "Keep my packages: a transaction mark of an earlier boot does not restart the router" t_upd_tx_mark_old_boot
    check "Keep my packages: odd entries in the saved list are left out and named" t_upd_odd_entries
    check "Keep my packages: a !name entry stays in the result while its package is installed" t_upd_conflict_stays
    check "Keep my packages: a broken download leaves a package list apk can fulfil" t_upd_broken_download
    check "Keep my packages: a power loss after the removals leaves a package list apk can fulfil" t_upd_power_loss
    check "Keep my packages: a list from an older release works" t_upd_old_list
    check "the updater falls back when apk does not know the cache options" t_upd_apk_fallback
    check "Keep my packages: a failing repository package leaves unrelated removals and takes the one it replaces" t_upd_rule_repo_failure
    check "Keep my packages: a missing package from a file leaves unrelated removals and keeps its service family" t_upd_rule_file_package
    check "Keep my packages: the removal of odhcpd-ipv6only waits and the second transaction takes it" t_upd_odhcpd_conflict_missing
    check "Keep my packages: the second transaction leaves the service of odhcpd switched on" t_upd_service_kept
    check "Keep my packages: the service of odhcpd stays on when another package is missing" t_upd_service_missing
    check "Keep my packages: a service the user had switched off in the saved list stays off" t_upd_service_off_saved
    check "Keep my packages: a service switched off between the attempts stays off" t_upd_service_off_between
    check "Keep my packages: the second transaction downloads before it takes the image's package out" t_upd_tx2_download
    check "Keep my packages: a failed second transaction lists odhcpd-ipv6only once" t_upd_tx2_failed_entry
    check "Keep my packages: two packages for one removal while a third is missing keep dnsmasq" t_upd_split_removal
    check "Keep my packages: hostapd-utils from a file does not hold up wpad-openssl" t_upd_hostapd_utils_file
    check "Keep my packages: a dnsmasq an earlier failure took comes back with the next attempt" t_upd_lost_dnsmasq
    check "Keep my packages: an empty world with wpad-openssl installed is rebuilt from the installed packages" t_upd_repaired_world
    check "Keep my packages: a failed download of an installed tagged upgrade is not a success" t_upd_outcome_download
    check "Keep my packages: a conflict-only plan that fails is not done" t_upd_outcome_conflict
    check "Keep my packages: a failing script without its files is not done" t_upd_outcome_whole
    check "Keep my packages: a second restore takes over from the first" t_upd_restore_takeover
    check "Keep my packages: the first boot scripts may leave a pending restore for the installed release" t_upd_boot_twice
    check "Keep my packages: save and request report a failed write" t_upd_save_full
    check "Keep my packages: a full flash after the first transaction does not fail a finished restore" t_upd_world_before_second
    check "Keep my packages: the second transaction has its transaction mark when the first was empty" t_upd_tx_boot_id_second
    check "Keep my packages: the page lists a !name entry that stays installed as still installed" t_upd_page_conflict_text
    r 'sleep 12; mv /sbin/reboot.real /sbin/reboot' || true
    r "sed -i '\\,upd-repo/packages.adb,d; \\,upd-repo-nowpad/packages.adb,d; \\,upd-repo-down/packages.adb,d' /etc/apk/repositories.d/customfeeds.list" || true
    r 'rm -f /etc/apk/keys/fwu-upd.pub' || true
    check "an empty or missing distfeeds.list comes back from /rom; comments stay; nothing with build updates off; again after a reboot" t_upd_distfeeds
    check "the restart notice uses the boot id, not the clock before NTP" t_upd_restart_boot_id
    r 'cp /etc/fwupdate/packages.user.json /etc/fwupdate/packages.json; rm -f /etc/fwupdate/packages.user.json /etc/fwupdate/restore.json; true'
    if [ -f "$W/doh-flash-own.txt" ]; then while IFS= read -r line; do info "flash capture: $line"; done < "$W/doh-flash-own.txt"; fi
    [ "$FAILS" -eq "$f0" ] && FWU_UPDATE_DONE=1
    fwu_stop
    group_done Update
}

# --- The updater updates itself: a signed package with each release, its verification and
# activation, the bad marks and the flash cache. The router plays r98 for S1-S6; S7 flashes
# r99 through the active package with Keep my packages. The bench makes a throwaway usign key
# pair under $W and builds test packages from a copy of the source tree; neither key enters
# the repository or logs/.
SELF_R100="v25.12.7-ax3200-r100"
SELF_R101="v25.12.7-ax3200-r101"
SELF_R102="v25.12.7-ax3200-r102"
SELF_DIR="$W/fwu-self"
SELF_USIGN="$REPO/staging_dir/host/bin/usign"

self_install_key() {
    local fp
    fp="$("$SELF_USIGN" -F -p "$SELF_DIR/pub")" || return 1
    r "mkdir -p /usr/share/fwupdate/keys && cat > /usr/share/fwupdate/keys/$fp" < "$SELF_DIR/pub"
}

self_serve_pkg() { # <tag> <archive>: serve the archive under the URL of the generator
    local dir="$FWU_SRV/releases/download/$1"
    mkdir -p "$dir" || return 1
    ln -sfn "$(realpath "$2")" "$dir/fwupdate-$1.tar.gz"
}

self_write_release() { # <tag> <archive|->: release.json with updater set to the archive
    if [ "$2" = - ]; then
        fwu_release "$1" "$FWU_SRV/release.json"
    else
        self_serve_pkg "$1" "$2" || return 1
        fwu_release "$1" "$FWU_SRV/release.json" "-" "$2"
    fi
}

self_prepare_host() {
    local spec name tag
    [ -x "$SELF_USIGN" ] || { echo "missing usign at $SELF_USIGN"; return 1; }
    rm -rf "$SELF_DIR"
    mkdir -p "$SELF_DIR"
    chmod 700 "$SELF_DIR"
    (umask 077; "$SELF_USIGN" -G -p "$SELF_DIR/pub" -s "$SELF_DIR/sec" -c "QEMU bench updater key") || return 1
    (umask 077; "$SELF_USIGN" -G -p "$SELF_DIR/other.pub" -s "$SELF_DIR/other.sec" -c "QEMU bench other key") || return 1
    cat > "$SELF_DIR/archive_tool.py" <<'PY'
import gzip, io, json, os, subprocess, sys, tarfile, tempfile

def read_archive(path):
    entries = []
    with tarfile.open(path, 'r:gz') as t:
        for m in t.getmembers():
            if m.isdir():
                entries.append((m.name, True, b''))
            elif m.isfile():
                entries.append((m.name, False, t.extractfile(m).read()))
            else:
                raise SystemExit('unexpected entry ' + m.name)
    return entries

def write_archive(path, entries, links=()):
    with open(path, 'wb') as raw:
        with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode='w', format=tarfile.USTAR_FORMAT) as t:
                for name, isdir, data in sorted(entries, key=lambda e: e[0]):
                    ti = tarfile.TarInfo(name)
                    ti.mtime = 0; ti.uid = 0; ti.gid = 0; ti.uname = ''; ti.gname = ''
                    if isdir:
                        ti.type = tarfile.DIRTYPE; ti.mode = 0o755; ti.size = 0; t.addfile(ti)
                    else:
                        ti.type = tarfile.REGTYPE; ti.mode = 0o644; ti.size = len(data); t.addfile(ti, io.BytesIO(data))
                for name, target in links:
                    ti = tarfile.TarInfo(name)
                    ti.mtime = 0; ti.uid = 0; ti.gid = 0; ti.uname = ''; ti.gname = ''
                    ti.type = tarfile.LNKTYPE; ti.linkname = target; ti.mode = 0o644; ti.size = 0
                    t.addfile(ti)

cmd, src, dst = sys.argv[1], sys.argv[2], sys.argv[3]
entries = read_archive(src)
links = []
if cmd == 'change-file':
    target = sys.argv[4]
    found = False
    for i, (name, isdir, data) in enumerate(entries):
        if name == target:
            entries[i] = (name, isdir, data + b'\n// changed after signing\n')
            found = True
    if not found:
        raise SystemExit('entry not found: ' + target)
elif cmd == 'set-api':
    usign, sec, value = sys.argv[4], sys.argv[5], sys.argv[6]
    with tempfile.TemporaryDirectory() as td:
        mp = os.path.join(td, 'manifest.json'); sp = os.path.join(td, 'manifest.sig')
        mbytes = None
        for name, isdir, data in entries:
            if name == 'manifest.json':
                mbytes = data
        if mbytes is None:
            raise SystemExit('manifest.json not found')
        d = json.loads(mbytes); d['api'] = json.loads(value)
        mb = json.dumps(d, separators=(',', ':')).encode()
        with open(mp, 'wb') as f: f.write(mb)
        subprocess.run([usign, '-S', '-m', mp, '-s', sec, '-x', sp], check=True, capture_output=True)
        with open(sp, 'rb') as f: sb = f.read()
        for i, (name, isdir, data) in enumerate(entries):
            if name == 'manifest.json':
                entries[i] = (name, isdir, mb)
            elif name == 'manifest.sig':
                entries[i] = (name, isdir, sb)
elif cmd == 'add-hardlink':
    links.append((sys.argv[4], sys.argv[5]))
else:
    raise SystemExit('unknown command')
write_archive(dst, entries, links)
PY
    for spec in "good $FWU_TAG" "broken $SELF_R100" "badpage $SELF_R101"; do
        name="${spec%% *}"; tag="${spec#* }"
        rm -rf "$SELF_DIR/src-$name"
        cp -a package/ax3200/luci-app-fwupdate "$SELF_DIR/src-$name" || return 1
        python3 - "$SELF_DIR/src-$name" "$name" <<'PY' || return 1
import sys
from pathlib import Path
d, name = Path(sys.argv[1]), sys.argv[2]
marker = f"warn('fwupdate-package {name} ' + (args[0] || '') + '\\n');"
for fn in ('cli_fwupdate.uc', 'cli_packages.uc'):
    p = d / 'root/usr/share/ucode/fwupdate' / fn
    s = p.read_text()
    old = 'export function main(args) {\n'
    assert old in s
    s = s.replace(old, old + '  ' + marker + '\n', 1)
    if fn == 'cli_fwupdate.uc':
        assert 'const rpc_methods = {};' in s
        s = s.replace('const rpc_methods = {};', "const rpc_methods = { ping: (args) => ({ pong: true }) };", 1)
        if name == 'broken':
            assert 'return check();' in s
            s = s.replace('return check();', "die('broken package check');", 1)
    p.write_text(s)
p = d / 'htdocs/luci-static/resources/fwupdate/page.js'
s = p.read_text()
h2 = "E('h2', name ? _('%s build updates').format(name) : _('Build updates')),"
assert h2 in s
plain = "E('div', { 'class': 'cbi-map-descr' }, _('This page comes from the updater package')),"
if plain not in s:
    s = s.replace(h2, h2 + '\n\t\t\t\t\t' + plain, 1)
if name == 'badpage':
    old = '\trender: function() {\n'
    assert old in s
    s = s.replace(old, old + "\t\tthrow new Error('badpage render');\n", 1)
p.write_text(s)
p = d / 'po/ru/fwupdate.po'
s = p.read_text()
if 'This page comes from the updater package' not in s:
    s += '\nmsgid "This page comes from the updater package"\nmsgstr "Эта страница пришла из пакета апдейтера"\n'
    p.write_text(s)
PY
        python3 .github/scripts/fwupdate-updater.py --src "$SELF_DIR/src-$name" \
            --config ax3200.config --tag "$tag" --out "$SELF_DIR/fwupdate-$tag.tar.gz" \
            --sign-key "$SELF_DIR/sec" --verify-keys "$(tail -n 1 "$SELF_DIR/pub")" \
            --usign "$SELF_USIGN" || return 1
    done
    python3 .github/scripts/fwupdate-updater.py --src "$SELF_DIR/src-good" \
        --config ax3200.config --tag "$SELF_R102" --out "$SELF_DIR/fwupdate-$SELF_R102.tar.gz" \
        --sign-key "$SELF_DIR/sec" --verify-keys "$(tail -n 1 "$SELF_DIR/pub")" \
        --usign "$SELF_USIGN" || return 1
    python3 .github/scripts/fwupdate-updater.py --src "$SELF_DIR/src-good" \
        --config ax3200.config --tag "$FWU_TAG" --out "$SELF_DIR/wrongsig.tar.gz" \
        --sign-key "$SELF_DIR/other.sec" --usign "$SELF_USIGN" || return 1
    python3 "$SELF_DIR/archive_tool.py" change-file "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" \
        "$SELF_DIR/changed.tar.gz" htdocs/fwupdate/page.js || return 1
    python3 "$SELF_DIR/archive_tool.py" add-hardlink "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" \
        "$SELF_DIR/hardlink.tar.gz" ucode/fwupdate/link.uc ucode/fwupdate/common.uc || return 1
    python3 "$SELF_DIR/archive_tool.py" set-api "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" \
        "$SELF_DIR/api2.tar.gz" "$SELF_USIGN" "$SELF_DIR/sec" '[2]' || return 1
    self_serve_pkg "$FWU_TAG" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    self_serve_pkg "$SELF_R100" "$SELF_DIR/fwupdate-$SELF_R100.tar.gz" || return 1
    self_serve_pkg "$SELF_R101" "$SELF_DIR/fwupdate-$SELF_R101.tar.gz" || return 1
    self_serve_pkg "$SELF_R102" "$SELF_DIR/fwupdate-$SELF_R102.tar.gz" || return 1
}

self_disable_daemon() {
    r "uci set fwupdate.settings.enabled='0'; uci commit fwupdate; /etc/init.d/fwupdate restart >/dev/null 2>&1" >/dev/null
}

self_enable_daemon() {
    r "uci delete fwupdate.settings.disabled 2>/dev/null || true
       uci set fwupdate.settings.enabled='1'
       uci set fwupdate.settings.notify='1'
       uci commit fwupdate
       /etc/init.d/fwupdate restart >/dev/null 2>&1" >/dev/null
}

self_new_boot_wait() { # <old boot id> <limit-s>
    local old="$1" limit="${2:-600}" id deadline
    deadline=$(( $(date +%s) + limit ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        id="$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
        [ -n "$id" ] && [ "$id" != "$old" ] && return 0
        sleep 1
    done
    echo "the router did not come back with a new boot id within $limit s"
    return 1
}

self_reboot_wait() { # <command>: run it on the guest and wait for a new boot
    local old
    old="$(r 'cat /proc/sys/kernel/random/boot_id')" || return 1
    r "$1" >/dev/null 2>&1 || true
    self_new_boot_wait "$old" 600
}

self_updater_json() { # <python expression of s>
    local out
    out="$(r '/usr/libexec/fwupdate updater status')" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
try:
    s = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not eval("(" + sys.argv[1] + ")"):
    print(json.dumps(s)[:600])
    sys.exit(1)' "$1"
}

self_refused() { # <tag> <code> <name>: the check refuses the tag with the code and leaves nothing
    local tag="$1" code="$2" name="$3" rc=0 out
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "$name: check exited $rc: $out"; return 1; }
    self_updater_json "s['active'] is None and s['error'] == '$code'" || return 1
    r "logread | grep -q 'updater $tag refused: $code'" ||
        { echo "$name: no 'updater $tag refused: $code' log line: $(r 'logread -e fwupdate | tail -n 5')"; return 1; }
    r 'test ! -e /tmp/fwupdate/updater && test ! -e /tmp/fwupdate/updater.new && test ! -e /tmp/fwupdate/updater.tar.gz' ||
        { echo "$name: package files left in /tmp/fwupdate: $(r 'find /tmp/fwupdate -maxdepth 1 -name "updater*"')"; return 1; }
}

# --- The off switch of luci-app-fwupdate: off, the module does nothing at all. The release
# server runs and fwupdate.settings.url points at it, so that every request would show in its
# log. The group leaves the module on again.
fwu_onoff_restore_wait() { # tree saved, then removed again back to the image; restore waiting
    r 'sh -s' <<EOS || return 1
set -e
apk add tree >/dev/null 2>&1 || true
/usr/libexec/fwupdate-packages save >/dev/null
cp /rom/etc/apk/world /etc/apk/world
apk add >/dev/null
tag=\$(sed -n "s/^RELEASE=.//p" /etc/ax3200_release | tr -d "'")
now=\$(date +%s)
printf '{"state":"waiting","target":"%s","attempts":1,"tried":%s,"next":%s,"error":"no connection to the package repositories"}\n' "\$tag" "\$now" "\$((now + 300))" > /etc/fwupdate/restore.json
EOS
}

t_onoff_wait_restore() { # a waiting restore lists its saved packages in status, and turning off cancels it
    local out
    fwu_onoff_restore_wait || return 1
    out="$(r 'ubus call luci.fwupdate status')" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
s = json.load(sys.stdin)
p = s.get("packages") or {}
assert p.get("state") == "waiting", json.dumps(p)[:400]
assert "tree" in (p.get("saved") or []), json.dumps(p)[:400]' || return 1
    ! r 'apk info -e tree >/dev/null 2>&1' >/dev/null 2>&1 ||
        { echo "tree is still installed"; return 1; }
    out="$(r "ubus call luci.fwupdate module '{\"on\":false}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    r 'cat /etc/fwupdate/restore.json' > "$W/onoff-wait-restore.json" 2>/dev/null || true
    python3 - "$W/onoff-wait-restore.json" <<'PY' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("state") == "cancelled", d
PY
    # put the module back on so that the group goes on as before
    out="$(r "ubus call luci.fwupdate module '{\"on\":true}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    r 'for i in 1 2 3 4 5 6 7 8 9 10; do [ -f /tmp/fwupdate/status.json ] && break; sleep 1; done; true' || true
    r 'test -f /tmp/fwupdate/status.json' || { echo "no /tmp/fwupdate/status.json after turning on"; return 1; }
}

t_onoff_give_up() { # the restore the check above left cancelled: its packages in status, then given up
    r 'ubus call luci.fwupdate status' | python3 -c 'import json, sys
p = json.load(sys.stdin).get("packages") or {}
assert p.get("state") == "cancelled" and "tree" in (p.get("saved") or []), json.dumps(p)[:400]
assert p.get("saved_hand") == [] and type(p.get("saved_removed")) == list, json.dumps(p)[:400]' || return 1
    r 'ubus call luci.fwupdate packages_dismiss' | grep -q '"ok"' || return 1
    r 'ls -d /etc/fwupdate/packages.json /etc/fwupdate/restore.json /etc/fwupdate/keys /etc/fwupdate/repos 2>/dev/null; true' > "$W/onoff-give-up.txt"
    [ ! -s "$W/onoff-give-up.txt" ] || { echo "left: $(cat "$W/onoff-give-up.txt")"; return 1; }
}

fwu_left() { # <python expression of p, the packages of status>
    r 'ubus call luci.fwupdate status' | python3 -c 'import json, sys
p = json.load(sys.stdin).get("packages") or {}
r = p.get("result") or {}
hand = [x["name"] for x in r.get("manual") or []]
failed = [x["name"] for x in r.get("failed") or []]
assert eval(sys.argv[1]), json.dumps(p)[:400]' "$1"
}

t_onoff_left() { # the result of a restore: closing its notice stays, packages installed since leave it for good
    local rc=0
    r 'sh -s' <<'EOS' || return 1
set -e
mkdir -p /etc/fwupdate
apk del tree >/dev/null 2>&1 || true
tag=$(sed -n "s/^RELEASE=.//p" /etc/ax3200_release | tr -d "'")
now=$(date +%s)
printf '{"state":"partial","target":"%s","attempts":1,"finished":%s,"reboot":false,"result":{"installed":[],"deps":0,"removed":[],"replaced":[],"disabled":[],"changed":[],"failed":[{"name":"no-such-package","action":"install","reason":"not_found","message":""}],"manual":[{"name":"tree","version":"1"}]}}\n' "$tag" "$now" > /etc/fwupdate/restore.json
EOS
    fwu_left 'p["state"] == "partial" and hand == ["tree"] and failed == ["no-such-package"] and not p.get("closed")' || rc=1
    r "ubus call luci.fwupdate call '{\"method\":\"packages_close\",\"args\":{}}'" | grep -q '"ok"' ||
        { echo "packages_close did not answer ok"; rc=1; }
    fwu_left 'p["state"] == "partial" and hand == ["tree"] and p.get("closed") is True' || rc=1
    r 'apk add tree >/dev/null 2>&1' || { echo "tree did not install"; rc=1; }
    fwu_left 'p["state"] == "partial" and hand == [] and failed == ["no-such-package"]' || rc=1
    r 'apk del tree >/dev/null 2>&1' || rc=1
    fwu_left 'hand == [] and failed == ["no-such-package"]' || rc=1
    # the last one: the restore is done
    r 'apk add tree >/dev/null 2>&1; sed -i "s/no-such-package/tree/" /etc/fwupdate/restore.json' || rc=1
    fwu_left 'p["state"] == "done" and hand == [] and failed == []' || rc=1
    r '/usr/libexec/fwupdate-packages close' && { echo "close works on a restore that is done"; rc=1; }
    r '/usr/libexec/fwupdate-packages dismiss; apk del tree >/dev/null 2>&1; test ! -e /etc/fwupdate/restore.json' || rc=1
    return "$rc"
}

t_onoff_early() { # no connection, then it is back: the restore starts before its next attempt is due
    local st next tried rc=0
    fwu_onoff_restore_wait || return 1
    r "echo '# the bench uses its own repositories' > /etc/apk/repositories.d/distfeeds.list"
    fwu_stop
    r '/usr/libexec/fwupdate-packages retry' || rc=1
    st=""
    for _ in $(seq 60); do
        st="$(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"
        printf '%s' "$st" | grep -q '"state": *"waiting"' && printf '%s' "$st" | grep -q '"next": *[0-9]' && break
        sleep 1
    done
    next="$(printf '%s' "$st" | sed -n 's/.*"next": *\([0-9]*\).*/\1/p')"
    fwu_serve || return 1
    for _ in $(seq 60); do
        st="$(r 'cat /etc/fwupdate/restore.json' 2>/dev/null)"
        printf '%s' "$st" | grep -Eq '"state": *"(done|failed|partial)"' && break
        sleep 1
    done
    # the packages are installed: keep the group's guest from its restart
    r 'for p in $(pgrep -f "[s]leep 10; reboot"); do kill "$p"; done; /usr/libexec/fwupdate-packages dismiss' || rc=1
    tried="$(printf '%s' "$st" | sed -n 's/.*"tried": *\([0-9]*\).*/\1/p')"
    printf '%s' "$st" | grep -q '"state": *"done"' && [ -n "$next" ] && [ "$tried" -lt "$((next - 10))" ] && [ "$rc" = 0 ] ||
        { echo "next attempt due at ${next:-?}, tried at ${tried:-?}: $st"; return 1; }
}

t_onoff_busy() { # turning off is refused while a download runs
    local out
    r 'sh -s' <<EOS || return 1
mkdir -p /tmp/fwupdate
now=\$(date +%s)
printf '{"state":"downloading","started":%s,"tag":"%s"}\n' "\$now" "$FWU_TAG" > /tmp/fwupdate/download.json
EOS
    if ! out="$(r "ubus call luci.fwupdate module '{\"on\":false}'")"; then
        r 'rm -f /tmp/fwupdate/download.json' || true
        return 1
    fi
    r 'rm -f /tmp/fwupdate/download.json' || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"error": "busy"}, d'
}

t_onoff_off() { # off: uci options, no instance, no /tmp/fwupdate
    local out
    r 'test -d /tmp/fwupdate' || { echo "/tmp/fwupdate is missing before turning off"; return 1; }
    out="$(r "ubus call luci.fwupdate module '{\"on\":false}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    [ "$(r 'uci -q get fwupdate.settings.disabled')" = 1 ] ||
        { echo "disabled is $(r 'uci -q get fwupdate.settings.disabled')"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.enabled')" = 0 ] || { echo "enabled is not 0"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.notify')" = 0 ] || { echo "notify is not 0"; return 1; }
    r 'test ! -e /tmp/fwupdate' || { echo "/tmp/fwupdate is still there"; return 1; }
    r "ubus call service list '{\"name\":\"fwupdate\"}'" | python3 -c 'import json, sys
d = json.load(sys.stdin)
inst = d.get("fwupdate", {}).get("instances", {})
assert not inst, d'
}

t_onoff_methods() { # off: status only off/installed/build/support, every other method says off
    local m out bs
    bs="$(r 'cat /usr/share/fwupdate/build.json' |
        python3 -c 'import json, sys; print(json.load(sys.stdin).get("support", ""))')" || return 1
    out="$(r 'ubus call luci.fwupdate status')" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
s = json.load(sys.stdin)
assert s.get("off") is True, s
assert isinstance(s.get("installed"), dict), s
assert isinstance(s.get("build"), dict) and "name" in s["build"] and "features" in s["build"], s
assert s.get("support") == sys.argv[1], s' "$bs" || return 1
    for m in check download discard upgrade packages packages_save packages_retry \
             packages_cancel packages_dismiss skip asu_off; do
        out="$(r "ubus call luci.fwupdate $m '{}'")" || { echo "ubus $m failed"; return 1; }
        printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"error": "off"}, (sys.argv[1], d)' "$m" || return 1
    done
}

t_onoff_refuse() { # off: the commands that do updates exit 1 and log
    local cmd rc n
    for cmd in "fwupdate check" "fwupdate download" "fwupdate-packages restore" \
               "fwupdate-packages retry" "fwupdate-packages save" "fwupdate-packages request $FWU_TAG"; do
        rc=0
        r "/usr/libexec/$cmd" >/dev/null 2>&1 || rc=$?
        [ "$rc" = 1 ] || { echo "$cmd exited $rc, expected 1"; return 1; }
    done
    n="$(r 'logread | grep -c "build updates are off"' || true)"
    [ "${n:-0}" -ge 6 ] || { echo "logread has ${n:-0} 'build updates are off' lines, expected 6"; return 1; }
}

t_onoff_script() { # off: ax3200-update.sh says so and makes no request
    local n0 n1 out_ru out_en rc_ru=0 rc_en=0
    n0="$(fwu_srv_requests)"
    r 'cat > /tmp/ax3200-update.sh' < ax3200-update.sh || return 1
    r 'mkdir -p /tmp/sysinfo
       cp /tmp/sysinfo/board_name /tmp/board_name.orig 2>/dev/null || true
       echo xiaomi,redmi-router-ax6s > /tmp/sysinfo/board_name' || return 1
    out_ru="$(r 'sh /tmp/ax3200-update.sh --lang=ru' 2>&1)" || rc_ru=$?
    out_en="$(r 'sh /tmp/ax3200-update.sh --lang=en' 2>&1)" || rc_en=$?
    n1="$(fwu_srv_requests)"
    r 'if [ -f /tmp/board_name.orig ]; then cp /tmp/board_name.orig /tmp/sysinfo/board_name; else rm -f /tmp/sysinfo/board_name; fi
       rm -f /tmp/ax3200-update.sh /tmp/board_name.orig' || true
    [ "$rc_ru" = 2 ] || { echo "ax3200-update.sh --lang=ru exited $rc_ru: $out_ru"; return 1; }
    [ "$rc_en" = 2 ] || { echo "ax3200-update.sh --lang=en exited $rc_en: $out_en"; return 1; }
    printf '%s' "$out_ru" | grep -q 'На этом роутере обновления сборки выключены' ||
        { echo "no Russian message: $out_ru"; return 1; }
    printf '%s' "$out_en" | grep -q 'Build updates are turned off on this router' ||
        { echo "no English message: $out_en"; return 1; }
    [ "$n1" -eq "$n0" ] || { echo "the script made a request to the release server ($n0 -> $n1)"; return 1; }
}

t_onoff_quiet() { # off for 90 s, a reboot, 90 more s: nothing asks the server
    local n0 n1
    no_off_triggers || return 1
    n0="$(fwu_srv_requests)"
    sleep 90
    [ "$(fwu_srv_requests)" -eq "$n0" ] ||
        { echo "requests in the first 90 seconds: $n0 -> $(fwu_srv_requests)"; return 1; }
    r 'sync' || return 1
    r 'reboot' || true
    sleep 10
    wait_ssh || return 1
    n1="$(fwu_srv_requests)"
    sleep 90
    [ "$(fwu_srv_requests)" -eq "$n1" ] ||
        { echo "requests after the reboot: $n1 -> $(fwu_srv_requests)"; return 1; }
    [ "$(fwu_srv_requests)" -eq "$n0" ] ||
        { echo "requests over the reboot: $n0 -> $(fwu_srv_requests)"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.disabled')" = 1 ] ||
        { echo "disabled is not 1 after the reboot"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.enabled')" = 0 ] ||
        { echo "enabled is not 0 after the reboot"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.notify')" = 0 ] ||
        { echo "notify is not 0 after the reboot"; return 1; }
    r 'test ! -e /tmp/fwupdate' || { echo "/tmp/fwupdate exists after the reboot"; return 1; }
    r "ubus call service list '{\"name\":\"fwupdate\"}'" | python3 -c 'import json, sys
d = json.load(sys.stdin)
inst = d.get("fwupdate", {}).get("instances", {})
assert not inst, d' || return 1
    no_off_triggers
}

t_onoff_on() { # on: uci options, the daemon runs, a check reaches the server within 60 s
    local out n deadline
    # count before the call: turning on starts a check at once, which can reach the server
    # before the uci and service checks below are done
    n="$(grep -c 'GET /release.json ' "$W/fwu-srv.log" 2>/dev/null || true)"
    out="$(r "ubus call luci.fwupdate module '{\"on\":true}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    [ -z "$(r 'uci -q get fwupdate.settings.disabled || true')" ] ||
        { echo "disabled is $(r 'uci -q get fwupdate.settings.disabled')"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.enabled')" = 1 ] || { echo "enabled is not 1"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.notify')" = 1 ] || { echo "notify is not 1"; return 1; }
    r "ubus call service list '{\"name\":\"fwupdate\"}'" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert "check" in d.get("fwupdate", {}).get("instances", {}), d' || return 1
    deadline=$(( $(date +%s) + 60 ))
    while [ "$(date +%s)" -le "$deadline" ]; do
        if [ "$(grep -c 'GET /release.json ' "$W/fwu-srv.log" 2>/dev/null || true)" -gt "$n" ]; then
            return 0
        fi
        sleep 1
    done
    echo "no release.json request reaches the server within 60 s after turning on"
    return 1
}

test_onoff_group() {
    local out
    group_start
    section "The off switch of build updates"
    mkdir -p "$FWU_SRV"
    if [ -z "$FWU_REPO_URLS" ] && ! fwu_repos; then
        result "FAIL  the served package repositories for the onoff group"
        FAILS=$((FAILS + 1))
        group_done Onoff
        return
    fi
    if ! fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || ! fwu_serve || ! fwu_url_reset; then
        result "FAIL  the release server and fwupdate.settings.url for the onoff group"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Onoff
        return
    fi
    if ! r "cat > /etc/apk/repositories.d/customfeeds.list" < <(printf '%s\n' $FWU_REPO_URLS) ||
       ! r "echo '# the bench uses its own repositories' > /etc/apk/repositories.d/distfeeds.list"; then
        result "FAIL  the onoff group points apk at the served repositories"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Onoff
        return
    fi
    out="$(r 'apk update' 2>&1 || true)"
    if ! printf '%s' "$out" | grep -q 'OK: [1-9][0-9]* distinct packages available'; then
        result "FAIL  apk reads the served repositories in the onoff group"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Onoff
        return
    fi
    if ! out="$(r '/usr/libexec/fwupdate check' 2>&1)"; then
        result "FAIL  fwupdate check before the switch tests"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
        fwu_stop
        group_done Onoff
        return
    fi
    check "a waiting restore lists its saved packages in status, and turning off cancels it" t_onoff_wait_restore
    check "a restore that was put off lists its packages in status, and giving it up deletes the list" t_onoff_give_up
    check "packages installed by hand leave the result of a restore, and its closed notice stays closed" t_onoff_left
    check "a restore without a connection starts as soon as the connection is back" t_onoff_early
    check "turning off is refused while a download runs" t_onoff_busy
    check "turning off: disabled 1, enabled 0, notify 0, no fwupdate instance, no /tmp/fwupdate" t_onoff_off
    check "with the module off, every luci.fwupdate method but status and module answers off, and status answers off with the build and the support link" t_onoff_methods
    check "with the module off, fwupdate check and download and fwupdate-packages restore, retry, save and request exit 1 and log that build updates are off" t_onoff_refuse
    check "with the module off, ax3200-update.sh says so and stops without a request" t_onoff_script
    check "off for 90 seconds, through a reboot and 90 more seconds: no request in the server log, no fwupdate instance, no cron or hotplug trigger, /tmp/fwupdate absent" t_onoff_quiet
    check "turning on: no disabled option, enabled and notify 1, the daemon runs, and a check reaches the server within 60 s" t_onoff_on
    fwu_stop
    group_done Onoff
}

t_self_s1() { # a newer signed package becomes active
    local out
    self_write_release "$FWU_TAG" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check failed: $out"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'download' and s['error'] is None" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "second check failed: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package good check' ||
        { echo "the package check marker is missing: $out"; return 1; }
    out="$(r "ubus call luci.fwupdate source '{\"path\":\"htdocs/fwupdate/page.js\"}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d.get("tag") == sys.argv[1], d
assert "This page comes from the updater package" in d.get("source", ""), d' "$FWU_TAG" || return 1
    out="$(r "ubus call luci.fwupdate call '{\"method\":\"ping\",\"args\":{}}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d.get("pong") is True, d' || return 1
    r "logread | grep -q 'updater $FWU_TAG active'" ||
        { echo "no active log line: $(r 'logread -e fwupdate | tail -n 5')"; return 1; }
}

t_self_s1_reload() { # a settings reload keeps the active package
    local n0 n1 out
    n0="$(r "logread | grep -c 'updater $FWU_TAG active'" || true)"
    r "uci set fwupdate.settings.interval='12'; uci commit fwupdate; reload_config" >/dev/null || return 1
    sleep 3
    n1="$(r "logread | grep -c 'updater $FWU_TAG active'" || true)"
    [ "${n1:-0}" -eq "${n0:-0}" ] ||
        { echo "a reload logged active again: $n0 -> $n1"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and '$FWU_TAG' not in s['bad'] and s['error'] is None" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check after reload failed: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package good check' ||
        { echo "package check marker missing after reload: $out"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and '$FWU_TAG' not in s['bad']" || return 1
}

t_self_s1_parallel() { # two checks at once take a new package once
    local out n0 n1 man sums
    self_write_release "$SELF_R102" "$SELF_DIR/fwupdate-$SELF_R102.tar.gz" || return 1
    n0="$(r "logread | grep -c 'updater $SELF_R102 active'" || true)"
    out="$(r 'sh -s' <<'EOS'
/usr/libexec/fwupdate check >/tmp/par1.out 2>&1 & p1=$!
/usr/libexec/fwupdate check >/tmp/par2.out 2>&1 & p2=$!
wait $p1; r1=$?
wait $p2; r2=$?
echo "$r1 $r2"
rm -f /tmp/par1.out /tmp/par2.out
EOS
)" || return 1
    [ "$out" = "0 0" ] || { echo "parallel checks exited: $out"; return 1; }
    n1="$(r "logread | grep -c 'updater $SELF_R102 active'" || true)"
    [ "$(( n1 - n0 ))" -eq 1 ] || { echo "active log lines: $n0 -> $n1"; return 1; }
    self_updater_json "s['active'] == '$SELF_R102' and s['source'] == 'download' and s['error'] is None" || return 1
    self_updater_json "'$SELF_R102' not in s['bad']" || return 1
    r 'test ! -e /tmp/fwupdate/updater.new && test ! -e /tmp/fwupdate/updater.old && test ! -e /tmp/fwupdate/updater.tar.gz && test ! -e /tmp/fwupdate/updater.lock' ||
        { echo "left in /tmp/fwupdate: $(r 'find /tmp/fwupdate -maxdepth 1 -name "updater*"')"; return 1; }
    man="$(r 'cat /tmp/fwupdate/updater/manifest.json')" || return 1
    sums="$(r 'cd /tmp/fwupdate/updater && find . -type f | sed "s|^\./||" | sort | xargs sha256sum')" || return 1
    python3 - "$man" "$sums" <<'PY' || return 1
import json, sys
m = json.loads(sys.argv[1])
files = dict(m['files'])
files['manifest.json'] = None
files['manifest.sig'] = None
got = {}
for line in sys.argv[2].splitlines():
    h, p = line.split(None, 1)
    got[p.strip()] = h
if set(got) != set(files):
    print('files differ:', sorted(set(got) ^ set(files)))
    sys.exit(1)
for p, h in m['files'].items():
    if got[p] != h:
        print('hash differs:', p)
        sys.exit(1)
PY
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check after parallel take failed: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package good check' ||
        { echo "package check marker missing after parallel take: $out"; return 1; }
}

t_self_s2() { # a package with a wrong signature, a file changed after signing or a wrong SHA256 is refused
    r '/usr/libexec/fwupdate updater drop' >/dev/null 2>&1 || true
    self_updater_json "s['active'] is None" || return 1
    self_write_release "$FWU_TAG" "$SELF_DIR/wrongsig.tar.gz" || return 1
    self_refused "$FWU_TAG" signature "wrong signature" || return 1
    self_write_release "$FWU_TAG" "$SELF_DIR/hardlink.tar.gz" || return 1
    self_refused "$FWU_TAG" archive "hard link entry" || return 1
    self_write_release "$FWU_TAG" "$SELF_DIR/changed.tar.gz" || return 1
    self_refused "$FWU_TAG" files "changed after signing" || return 1
    self_serve_pkg "$FWU_TAG" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" "-" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    python3 - "$FWU_SRV/release.json" <<'PY' || return 1
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['updater']['sha256'] = '0' * 64
with open(p, 'w') as f:
    json.dump(d, f, ensure_ascii=False, indent=1)
    f.write('\n')
PY
    self_refused "$FWU_TAG" hash "wrong SHA256" || return 1
}

t_self_s3() { # a package for another API level is not taken
    r '/usr/libexec/fwupdate updater drop' >/dev/null 2>&1 || true
    self_write_release "$FWU_TAG" "$SELF_DIR/api2.tar.gz" || return 1
    self_refused "$FWU_TAG" api "api [2]" || return 1
    self_updater_json "'$FWU_TAG' not in s['bad']" || return 1
}

t_self_s4() { # with the module off no package is fetched or run
    local out rc=0 n0 n1
    self_write_release "$FWU_TAG" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    r '/usr/libexec/fwupdate check' >/dev/null 2>&1 || { echo "check before turning off failed"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'download'" || return 1
    r 'test -f /usr/lib/fwupdate/updater.tar.gz && test -f /usr/lib/fwupdate/updater.json' ||
        { echo "the cache is missing before turning off"; return 1; }
    out="$(r "ubus call luci.fwupdate module '{\"on\":false}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    r 'test ! -e /tmp/fwupdate && test ! -e /usr/lib/fwupdate/updater.tar.gz && test ! -e /usr/lib/fwupdate/updater.json' ||
        { echo "turning off left the active package or cache"; return 1; }
    n0="$(fwu_srv_count '/fwupdate-')"
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || rc=$?
    n1="$(fwu_srv_count '/fwupdate-')"
    [ "$rc" -eq 1 ] || { echo "check with the module off exited $rc: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package' && { echo "package code ran while off: $out"; return 1; }
    [ "$n1" -eq "$n0" ] || { echo "package requests while off: $n0 -> $n1"; return 1; }
    r 'logread | grep -q "build updates are off"' || { echo "no off log line"; return 1; }
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || return 1
    out="$(r "ubus call luci.fwupdate module '{\"on\":true}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    r 'for i in 1 2 3 4 5 6 7 8 9 10; do [ -f /tmp/fwupdate/status.json ] && [ ! -e /tmp/fwupdate/checking ] && break; sleep 1; done; true' >/dev/null
    r 'test -f /tmp/fwupdate/status.json' || { echo "no status after turning on"; return 1; }
    self_disable_daemon || return 1
}

t_self_s5() { # a package that crashes in check falls back to the built-in code in the same run
    local out rc=0 n0 n1
    self_write_release "$SELF_R100" "$SELF_DIR/fwupdate-$SELF_R100.tar.gz" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check to take r100 failed: $out"; return 1; }
    self_updater_json "s['active'] == '$SELF_R100' and s['source'] == 'download'" || return 1
    r 'test -f /usr/lib/fwupdate/updater.tar.gz' || { echo "no cache for r100"; return 1; }
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "check after the crash exited $rc: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package broken check' || { echo "the broken package did not run: $out"; return 1; }
    fwu_json /tmp/fwupdate/status.json "s['update'] is True and s['latest']['tag'] == '$SELF_R100' and s['error'] is None" || return 1
    r "logread | grep -Eq 'updater $SELF_R100 failed in check: exit [0-9]+'" ||
        { echo "no crash log line: $(r 'logread -e fwupdate | tail -n 5')"; return 1; }
    self_updater_json "s['active'] is None and '$SELF_R100' in s['bad']" || return 1
    r 'test ! -e /usr/lib/fwupdate/updater.tar.gz' || { echo "cache stayed after the crash"; return 1; }
    n0="$(fwu_srv_count "fwupdate-$SELF_R100.tar.gz")"
    self_reboot_wait 'reboot' || return 1
    self_updater_json "s['active'] is None and '$SELF_R100' in s['bad']" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "check after reboot exited $rc: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package' && { echo "a package ran after the crash mark: $out"; return 1; }
    n1="$(fwu_srv_count "fwupdate-$SELF_R100.tar.gz")"
    [ "$n1" -eq "$n0" ] || { echo "the bad tag was fetched again: $n0 -> $n1"; return 1; }
    self_updater_json "s['active'] is None and '$SELF_R100' in s['bad']" || return 1
}

t_self_s6_cache() { # after a reboot without a connection the cached package is checked and active again
    local out a rc n0 n1
    self_write_release "$FWU_TAG" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check to take good failed: $out"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'download'" || return 1
    r 'test -f /usr/lib/fwupdate/updater.tar.gz && test -f /usr/lib/fwupdate/updater.json' ||
        { echo "cache missing before the boot time measurement"; return 1; }
    n0="$(r "logread | grep -c 'updater $FWU_TAG active'" || true)"
    r '/usr/libexec/fwupdate updater boot' >/dev/null || { echo "boot while active failed"; return 1; }
    n1="$(r "logread | grep -c 'updater $FWU_TAG active'" || true)"
    [ "${n1:-0}" -eq "${n0:-0}" ] ||
        { echo "boot while active logged active again: $n0 -> $n1"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'download'" || return 1
    r 'rm -rf /tmp/fwupdate/updater /tmp/fwupdate/updater.json' || return 1
    out="$(r 'a=$(cut -d" " -f1 /proc/uptime); /usr/libexec/fwupdate updater boot; rc=$?; b=$(cut -d" " -f1 /proc/uptime); echo "$rc $a $b"')" || return 1
    set -- $out
    [ "$1" = 0 ] || { echo "updater boot exited $1"; return 1; }
    echo "$2 $3" > "$SELF_DIR/boot-time.txt"
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'cache'" || return 1
    fwu_stop
    self_reboot_wait 'reboot' || return 1
    for a in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'cache'" 2>/dev/null && break
        sleep 2
    done
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'cache' and s['error'] is None" || return 1
    r 'test -f /usr/lib/fwupdate/updater.tar.gz' || { echo "cache gone after a clean boot"; return 1; }
    out="$(r "ubus call luci.fwupdate source '{\"path\":\"htdocs/fwupdate/page.js\"}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d.get("tag") == sys.argv[1] and "This page comes from" in d.get("source", ""), d' "$FWU_TAG" || return 1
}

t_self_s6_corrupt() { # a changed file in the cache removes the cache and the built-in code runs
    local out rc=0 a
    r 'printf x >> /usr/lib/fwupdate/updater.tar.gz' || return 1
    self_reboot_wait 'reboot' || return 1
    for a in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [ "$(r 'test -e /usr/lib/fwupdate/updater.tar.gz && echo y || echo n' 2>/dev/null)" = n ] && break
        sleep 2
    done
    sleep 2
    self_updater_json "s['active'] is None" || return 1
    r 'test ! -e /usr/lib/fwupdate/updater.tar.gz && test ! -e /usr/lib/fwupdate/updater.json' ||
        { echo "the changed cache was not removed"; return 1; }
    r "logread | grep -q 'updater $FWU_TAG cache refused: hash'" ||
        { echo "no cache refusal log line: $(r 'logread -e fwupdate | tail -n 5')"; return 1; }
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || { echo "check without a connection exited $rc: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package' && { echo "a package ran after the cache failure: $out"; return 1; }
    fwu_json /tmp/fwupdate/status.json "s['error'] == 'network'" || return 1
    fwu_serve || return 1
}

t_self_s7() { # an update r98 -> r99 through the package's code with Keep my packages
    local out old_id
    self_write_release "$FWU_TAG" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check to take good before the flash failed: $out"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'download'" || return 1
    r 'apk info -e tree >/dev/null || apk add tree' >/dev/null || return 1
    out="$(r '/usr/libexec/fwupdate download' 2>&1)" || { echo "download through the package failed: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package good download' || { echo "the package download marker is missing: $out"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready' and s['tag'] == '$FWU_TAG'" || return 1
    old_id="$(r 'cat /proc/sys/kernel/random/boot_id')" || return 1
    r 'ubus call luci.fwupdate upgrade "{\"keep\":true,\"packages\":true}"' >/dev/null 2>&1 || true
    self_new_boot_wait "$old_id" 600 || return 1
    [ "$(r 'sed -n "s/^RELEASE=.//p" /etc/ax3200_release' | tr -d "'")" = "$FWU_TAG" ] ||
        { echo "the release after the flash is not $FWU_TAG"; return 1; }
    fwu_json /etc/fwupdate/restore.json "(s['state'] in ('pending', 'waiting')) and s['target'] == '$FWU_TAG'" ||
        { echo "restore.json: $(r 'cat /etc/fwupdate/restore.json 2>/dev/null')"; return 1; }
    r 'test ! -e /usr/lib/fwupdate/updater.tar.gz && test ! -e /tmp/fwupdate/updater' ||
        { echo "the updater cache or active package survived the flash"; return 1; }
    out="$(r '/usr/libexec/fwupdate selftest' 2>&1)" || { echo "built-in selftest failed after the flash: $out"; return 1; }
    printf '%s' "$out" | grep -q 'fwupdate-package' && { echo "package code ran after the flash: $out"; return 1; }
    t_fwu_restore || return 1
    fwu_json /etc/fwupdate/restore.json "s['state'] == 'done'" || return 1
    r 'apk info -e tree >/dev/null' || { echo "tree not installed after the restore"; return 1; }
    r 'test ! -e /usr/lib/fwupdate/updater.tar.gz && test ! -e /tmp/fwupdate/updater' ||
        { echo "updater cache or active package exists after the restore"; return 1; }
    self_install_key || return 1
    out="$(r '/usr/libexec/fwupdate check' 2>&1)" || { echo "check after the flash failed: $out"; return 1; }
    self_updater_json "s['active'] == '$FWU_TAG' and s['source'] == 'download' and s['error'] is None" || return 1
    fwu_json /tmp/fwupdate/status.json "s['latest']['tag'] == '$FWU_TAG'" || return 1
}

t_self_s8() { # the archive is the same for the same tree
    local a b
    python3 .github/scripts/fwupdate-updater.py --src "$SELF_DIR/src-good" \
        --config ax3200.config --tag "$FWU_TAG" --out "$SELF_DIR/s8-a.tar.gz" \
        --sign-key "$SELF_DIR/sec" --usign "$SELF_USIGN" || return 1
    python3 .github/scripts/fwupdate-updater.py --src "$SELF_DIR/src-good" \
        --config ax3200.config --tag "$FWU_TAG" --out "$SELF_DIR/s8-b.tar.gz" \
        --sign-key "$SELF_DIR/sec" --usign "$SELF_USIGN" || return 1
    a="$(sha256sum "$SELF_DIR/s8-a.tar.gz" | cut -d' ' -f1)"
    b="$(sha256sum "$SELF_DIR/s8-b.tar.gz" | cut -d' ' -f1)"
    [ "$a" = "$b" ] || { echo "the two builds differ: $a vs $b"; return 1; }
}

test_self_group() {
    local out rel a b ms size
    group_start
    section "The updater updates itself"
    rel="$(r 'sed -n "s/^RELEASE=.//p" /etc/ax3200_release' 2>/dev/null | tr -d "'")"
    if [ "$rel" != "$FWU_TAG" ]; then
        skip "the self-update of the updater" "the twin is release '$rel'; the group needs the twin built as $FWU_TAG"
        group_done Self
        return
    fi
    if [ -z "$FWU_REPO_URLS" ] && ! fwu_repos; then
        result "FAIL  the served package repositories for the self group"
        FAILS=$((FAILS + 1)); group_done Self; return
    fi
    mkdir -p "$FWU_SRV"
    if ! self_prepare_host; then
        result "FAIL  building the bench's updater test packages"
        FAILS=$((FAILS + 1)); group_done Self; return
    fi
    if ! fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || ! fwu_serve; then
        result "FAIL  the release server for the self group"
        FAILS=$((FAILS + 1)); fwu_stop; group_done Self; return
    fi
    if ! out="$(t_fwu_setup 2>&1)"; then
        result "FAIL  the router plays $FWU_PREV and apk reads the served repositories for the self group"
        printf '%s\n' "$out" | tail -n 8 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1)); fwu_stop; group_done Self; return
    fi
    r 'rm -rf /tmp/fwupdate /usr/lib/fwupdate /usr/share/fwupdate/keys' >/dev/null 2>&1 || true
    if ! self_install_key || ! self_disable_daemon; then
        result "FAIL  preparing the guest for the self-update checks"
        FAILS=$((FAILS + 1)); fwu_stop; group_done Self; return
    fi
    r 'apk info -e tree >/dev/null || apk add tree' >/dev/null || true
    check "a newer signed package becomes active" t_self_s1
    check "a settings reload keeps the active package" t_self_s1_reload
    check "two checks at once take a new package once" t_self_s1_parallel
    check "a package with a wrong signature, a file changed after signing or a wrong SHA256 is refused" t_self_s2
    check "a package for another API level is not taken" t_self_s3
    check "with the module off no package is fetched or run" t_self_s4
    check "a package that crashes in check falls back to the built-in code in the same run" t_self_s5
    check "after a reboot without a connection the cached package is checked and active again" t_self_s6_cache
    check "a changed file in the cache removes the cache and the built-in code runs" t_self_s6_corrupt
    check "an update r98 → r99 through the package's code with Keep my packages" t_self_s7
    check "the archive is the same for the same tree" t_self_s8
    if [ -s "$SELF_DIR/boot-time.txt" ]; then
        read -r a b < "$SELF_DIR/boot-time.txt"
        ms="$(awk -v a="$a" -v b="$b" 'BEGIN { printf "%d", (b - a) * 1000 }')"
        info "updater boot: ${ms} ms in the guest (cache checks, selftest and activation)"
    fi
    size="$(stat -c %s "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz" 2>/dev/null || echo 0)"
    info "updater package size: $size bytes"
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" >/dev/null 2>&1 || true
    fwu_stop
    self_enable_daemon || true
    group_done Self
}

# --- Rollback to earlier releases: the older twin images under /work/r15, /work/r16 and
# /work/r17 served as their own releases next to release.json (with rollback_min in it), and
# the checks of the page's rollback path: the error answers, then each target with the settings
# and packages kept and the target's own page returning to this twin.
RB_BASE="${RB_BASE:-/work}"
RB_MIN_TAG="${RB_MIN_TAG:-v25.12.6-ax3200-r15}"
RB_TARGETS="${RB_TARGETS:-r15}"
RB_TARGETS="${RB_TARGETS//,/ }"
RB_PREPARE="r15 r16 r17"
# kernel-matched kmod-dummy packages for the target kernels (the bench is offline, so it
# serves what a target's own distfeeds would): r15 and r16 share one kernel, r17 another
RB_KMOD_BASE="${RB_KMOD_BASE:-/work/kmods}"
RB_KMOD_DIRS="r15-r16 r17"
rb_tag() { echo "v25.12.6-ax3200-$1"; }
rb_image() { echo "$RB_BASE/$1/openwrt-armsr-armv8-generic-squashfs-combined-efi.img.gz"; }
rb_release() { r 'sed -n "s/^RELEASE=.//p" /etc/ax3200_release' 2>/dev/null | tr -d "'"; }

rb_prepare_targets() {
    local t tag img
    [ -f "$FWU_SRV/release.json" ] || { echo "no latest release.json at $FWU_SRV/release.json"; return 1; }
    for t in $RB_PREPARE; do
        tag="$(rb_tag "$t")"
        img="$(rb_image "$t")"
        [ -f "$img" ] || { echo "rollback target image is missing: $img"; return 1; }
        mkdir -p "$FWU_SRV/releases/download/$tag" || return 1
        ln -sfn "$img" "$FWU_SRV/releases/download/$tag/$(basename "$img")" || return 1
        bench_git python3 .github/scripts/fwupdate-release-json.py --id ax3200 --tag "$tag" \
            --commit "$(bench_git git rev-parse HEAD)" --repo-url "$FWU_URL" --image "$img" \
            --date "2026-12-14T12:00:00Z" > "$FWU_SRV/releases/download/$tag/release.json" || return 1
    done
    python3 - "$FWU_SRV/release.json" "$FWU_SRV" "$RB_MIN_TAG" $RB_PREPARE <<'PY' || return 1
import json, sys
p, srv, min_tag = sys.argv[1:4]
targets = sys.argv[4:]
d = json.load(open(p))
d['rollback_min'] = min_tag
have = {r.get('tag') for r in d.get('releases', [])}
for t in targets:
    tag = 'v25.12.6-ax3200-' + t
    tr = json.load(open(f'{srv}/releases/download/{tag}/release.json'))
    e = tr['releases'][0]
    if tag not in have:
        d.setdefault('releases', []).append({'tag': e['tag'], 'date': e['date'], 'url': e['url'],
                                              'upgrade': e.get('upgrade', 'auto'), 'changes': []})
json.dump(d, open(p, 'w'), ensure_ascii=False, indent=1)
PY
}

rb_missing_fixtures() {
    local t d miss=""
    for t in $RB_PREPARE; do
        [ -f "$(rb_image "$t")" ] || miss="$miss $(rb_image "$t")"
    done
    [ -f "$RB_KMOD_BASE/sign-pub.pem" ] || miss="$miss $RB_KMOD_BASE/sign-pub.pem"
    for d in $RB_KMOD_DIRS; do
        [ -f "$RB_KMOD_BASE/$d/packages.adb" ] || miss="$miss $RB_KMOD_BASE/$d/packages.adb"
        ls "$RB_KMOD_BASE/$d"/kmod-dummy-*.apk >/dev/null 2>&1 || miss="$miss $RB_KMOD_BASE/$d/kmod-dummy-*.apk"
    done
    printf '%s' "${miss# }"
}

rb_prepare_kmods() {
    local d
    [ -f "$RB_KMOD_BASE/sign-pub.pem" ] || { echo "missing target-kernel kmod signing key $RB_KMOD_BASE/sign-pub.pem"; return 1; }
    for d in $RB_KMOD_DIRS; do
        [ -f "$RB_KMOD_BASE/$d/packages.adb" ] || { echo "missing target-kernel kmod repository $RB_KMOD_BASE/$d"; return 1; }
        mkdir -p "$FWU_SRV/rollback-kmods/$d" || return 1
        for f in "$RB_KMOD_BASE/$d"/*; do
            ln -sfn "$f" "$FWU_SRV/rollback-kmods/$d/$(basename "$f")" || return 1
        done
    done
}

rb_guest_kmod_repos() {
    local d urls=""
    for d in $RB_KMOD_DIRS; do
        urls="$urls$FWU_URL/rollback-kmods/$d/packages.adb\n"
    done
    r 'mkdir -p /etc/apk/keys && cat > /etc/apk/keys/rollback-kmods.pem' < "$RB_KMOD_BASE/sign-pub.pem" || return 1
    r "grep -q rollback-kmods /etc/apk/repositories.d/customfeeds.list 2>/dev/null || printf '%b' '$urls' >> /etc/apk/repositories.d/customfeeds.list
       apk update" | grep -q 'OK: [1-9][0-9]* distinct packages available'
}

rb_call() { # <method> <json-args>
    r "ubus call luci.fwupdate call '{\"method\":\"$1\",\"args\":$2}'"
}

rb_download_wait() { # print download.json once its state is ready or error (up to 120 s)
    local i
    for i in $(seq 1 120); do
        if r 'test -f /tmp/fwupdate/download.json && grep -Eq "\"state\"[[:space:]]*:[[:space:]]*\"(ready|error)\"" /tmp/fwupdate/download.json'; then
            r 'cat /tmp/fwupdate/download.json'
            return 0
        fi
        sleep 1
    done
    return 1
}

rb_wait_check() {
    local i
    for i in $(seq 1 90); do
        if r 'test ! -e /tmp/fwupdate/checking && test -f /tmp/fwupdate/status.json && grep -q "\"rollback\"" /tmp/fwupdate/status.json'; then
            return 0
        fi
        sleep 1
    done
    return 1
}

rb_install_call() {
    local tag="$1" out
    out="$(r "ubus call luci.fwupdate call '{\"method\":\"rollback_install\",\"args\":{\"tag\":\"$tag\",\"packages\":true}}'" 2>&1 || true)"
    printf '%s\n' "$out" > "$W/rb-install.json"
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"ok"' || { echo "rollback_install: $out"; return 1; }
}

rb_upgrade_call() {
    r 'ubus call luci.fwupdate upgrade "{\"keep\":true,\"packages\":true}"'
}

rb_restore_after_flash() { # <label>: packages restore in the image now running, then its restart
    local label="$1" old_id new_id st deadline
    old_id="$(r 'cat /proc/sys/kernel/random/boot_id')"
    # first-boot scripts turn the request for this release into a pending restore
    deadline=$(( $(date +%s) + 90 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        st="$(r '/usr/libexec/fwupdate-packages status' 2>/dev/null)"
        printf '%s' "$st" | grep -Eq '"state"[[:space:]]*:[[:space:]]*"(pending|waiting|running)"' && break
        printf '%s' "$st" | grep -Eq '"state"[[:space:]]*:[[:space:]]*"(done|partial|failed|cancelled)"' && break
        sleep 2
    done
    # the image's own distfeeds cannot answer here: empty them, retry, wait for the end
    r "echo '# the bench uses its own repositories' > /etc/apk/repositories.d/distfeeds.list
       /usr/libexec/fwupdate-packages retry" || return 1
    st=""
    deadline=$(( $(date +%s) + 360 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        st="$(r '/usr/libexec/fwupdate-packages status' 2>/dev/null)"
        if printf '%s' "$st" | grep -Eq '"state"[[:space:]]*:[[:space:]]*"(failed|partial)"'; then
            echo "the restore on $label ended $st"
            return 1
        fi
        printf '%s' "$st" | grep -Eq '"state"[[:space:]]*:[[:space:]]*"done"' && break
        sleep 2
    done
    printf '%s' "$st" | grep -Eq '"state"[[:space:]]*:[[:space:]]*"done"' ||
        { echo "the restore on $label did not finish within 360 s: $st"; return 1; }
    printf '%s\n' "$st" > "$W/rb-restore-$label.json"
    # the image restarts after the packages changed; wait for the new boot
    new_id=""
    deadline=$(( $(date +%s) + 300 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        new_id="$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)"
        if [ -n "$new_id" ] && [ "$new_id" != "$old_id" ]; then break; fi
        sleep 1
    done
    [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] || { echo "the router did not restart after the restore on $label"; return 1; }
    true
}

rb_err_missing_release() {
    local tag f out
    tag="$(rb_tag r17)"
    f="$FWU_SRV/releases/download/$tag/release.json"
    mv "$f" "$f.bak" || return 1
    out="$(rb_call rollback_start "{\"tag\":\"$tag\"}")" || { mv "$f.bak" "$f"; return 1; }
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"started"' || { mv "$f.bak" "$f"; echo "rollback_start: $out"; return 1; }
    rb_download_wait > "$W/rb-missing.json" || { mv "$f.bak" "$f"; return 1; }
    mv "$f.bak" "$f" || return 1
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'error' and s['error'] == 'release_missing' and s.get('rollback') is True" || { cat "$W/rb-missing.json"; return 1; }
    r 'test ! -e /tmp/fwupdate/firmware.part && test ! -e /tmp/fwupdate/firmware.bin' ||
        { echo "a part or image stayed after the missing release.json"; return 1; }
}

rb_err_wrong_sha() {
    local tag f out
    tag="$(rb_tag r16)"
    f="$FWU_SRV/releases/download/$tag/release.json"
    cp "$f" "$f.bak" || return 1
    python3 - "$f" <<'PY' || { mv "$f.bak" "$f"; return 1; }
import json, sys
d = json.load(open(sys.argv[1]))
d['sysupgrade']['sha256'] = '0' * 64
json.dump(d, open(sys.argv[1], 'w'), indent=1)
PY
    out="$(rb_call rollback_start "{\"tag\":\"$tag\"}")" || { mv "$f.bak" "$f"; return 1; }
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"started"' || { mv "$f.bak" "$f"; echo "rollback_start: $out"; return 1; }
    rb_download_wait > "$W/rb-checksum.json" || { mv "$f.bak" "$f"; return 1; }
    mv "$f.bak" "$f" || return 1
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'error' and s['error'] == 'checksum' and s.get('rollback') is True" || { cat "$W/rb-checksum.json"; return 1; }
    r 'test ! -e /tmp/fwupdate/firmware.part && test ! -e /tmp/fwupdate/firmware.bin' ||
        { echo "a part or image stayed after the checksum error"; return 1; }
}

rb_err_cancel() {
    local tag out
    tag="$(rb_tag r17)"
    out="$(r 'sh -s' <<EOS
ubus call luci.fwupdate call '{"method":"rollback_start","args":{"tag":"$tag"}}' > /tmp/rb-start.json
i=0; seen=0
while [ "\$i" -lt 400 ]; do
    if [ -f /tmp/fwupdate/firmware.part ]; then seen=1; break; fi
    grep -Eq '"state"[[:space:]]*:[[:space:]]*"error"' /tmp/fwupdate/download.json 2>/dev/null && break
    sleep 0.05
    i=\$((i+1))
done
ubus call luci.fwupdate call '{"method":"rollback_cancel","args":{}}' > /tmp/rb-cancel.json
echo seen_part=\$seen start=\$(cat /tmp/rb-start.json) cancel=\$(cat /tmp/rb-cancel.json)
EOS
)" || return 1
    printf '%s\n' "$out" > "$W/rb-cancel.txt"
    printf '%s' "$out" | grep -q 'seen_part=1' || { cat "$W/rb-cancel.txt"; return 1; }
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"ok"' || { cat "$W/rb-cancel.txt"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'error' and s['error'] == 'cancelled' and s.get('rollback') is True" || return 1
    r 'test ! -e /tmp/fwupdate/firmware.part && test ! -e /tmp/fwupdate/firmware.bin && test ! -e /tmp/fwupdate/rollback.pid' ||
        { echo "files or pid stayed after the cancel"; return 1; }
    ! r 'pgrep -f "cmd/fwupdate.uc rollback" >/dev/null 2>&1' ||
        { echo "the rollback download process is still running"; return 1; }
}

rb_err_module_off() {
    local out
    out="$(r 'ubus call luci.fwupdate module "{\"on\":false}"')" || return 1
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"ok"' || { echo "module off: $out"; return 1; }
    out="$(rb_call rollback_start "{\"tag\":\"$(rb_tag r17)\"}")" || return 1
    printf '%s' "$out" | grep -Eq '"error"[[:space:]]*:[[:space:]]*"off"' || { echo "rollback_start with the module off: $out"; return 1; }
    r 'test ! -e /tmp/fwupdate/download.json' || { echo "download.json appeared while the module was off"; return 1; }
    out="$(r 'ubus call luci.fwupdate module "{\"on\":true}"')" || return 1
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"ok"' || { echo "module on: $out"; return 1; }
    rb_wait_check || { echo "check after turning the module on found no rollback list"; return 1; }
}

rb_check() { # a check soon after a restart: the guest's WAN and DNS may need some seconds more
    local _
    for _ in $(seq 10); do
        r '/usr/libexec/fwupdate check' && return 0
        sleep 3
    done
    echo "fwupdate check failed 10 times: $(r 'logread -e fwupdate | tail -n 3' 2>&1)"
    return 1
}

rb_target_round() { # <r17|r16>: rollback, target restore, target page back to $FWU_TAG
    local t="$1" tag out
    tag="$(rb_tag "$t")"
    r 'apk add kmod-dummy tree >/dev/null 2>&1; apk info -e kmod-dummy >/dev/null && apk info -e tree >/dev/null' || return 1
    rb_check || return 1
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done' > "$W/rb-uci-before-$t.txt" || return 1
    out="$(rb_call rollback_start "{\"tag\":\"$tag\"}")" || return 1
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"started"' || { echo "rollback_start $t: $out"; return 1; }
    rb_download_wait > "$W/rb-download-$t.json" || { echo "rollback download $t did not finish"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready' and s.get('rollback') is True and s['tag'] == '$tag' and s['valid'] is True and s['allow_backup'] is True" || { cat "$W/rb-download-$t.json"; return 1; }
    doh_reboot_run "rb-$t" "$W/leak-rb-$t.pcap" 600 2 rb_install_call "$tag" || return 1
    grep -Eq '"result"[[:space:]]*:[[:space:]]*"ok"' "$W/rb-install.json" || { cat "$W/rb-install.json"; return 1; }
    [ "$(rb_release)" = "$tag" ] || { echo "the release after the rollback is '$(rb_release)', not $tag"; return 1; }
    [ -z "$(r 'find /etc/uci-defaults -maxdepth 1 -type f -print')" ] || { echo "the first-boot scripts did not finish on $t"; return 1; }
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done' > "$W/rb-uci-target-$t.txt" || return 1
    cmp -s "$W/rb-uci-before-$t.txt" "$W/rb-uci-target-$t.txt" ||
        { echo "the settings changed across the rollback to $t"; diff -u "$W/rb-uci-before-$t.txt" "$W/rb-uci-target-$t.txt" | head -n 20; return 1; }
    fwu_json /etc/fwupdate/restore.json "s['state'] in ('requested', 'pending', 'waiting') and s['target'] == '$tag'" ||
        { echo "restore.json on $t after the rollback: $(r 'cat /etc/fwupdate/restore.json 2>/dev/null')"; return 1; }
    rb_restore_after_flash "$t" || return 1
    r 'apk info -e tree >/dev/null && apk info -e kmod-dummy >/dev/null' ||
        { echo "tree or kmod-dummy is not installed on $t: $(r 'apk info -e tree kmod-dummy' 2>&1)"; return 1; }
    r 'modprobe dummy && grep -q "^dummy " /proc/modules' ||
        { echo "modprobe dummy failed on $t: $(r 'modprobe dummy' 2>&1)"; return 1; }
    printf 'kmod-dummy on %s: %s\n' "$t" "$(r 'apk info -v kmod-dummy 2>/dev/null | head -n 1')" > "$W/rb-kmod-$t.txt"
    # the target's own updater offers this release and takes it back with Keep my packages
    rb_check || return 1
    fwu_json /tmp/fwupdate/status.json "s['latest']['tag'] == '$FWU_TAG' and s['update'] is True and s['method'] == 'auto'" ||
        { echo "status on $t: $(r 'cat /tmp/fwupdate/status.json 2>/dev/null' | head -c 400)"; return 1; }
    r '/usr/libexec/fwupdate download' || return 1
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready' and s['tag'] == '$FWU_TAG'" || return 1
    doh_reboot_run "rbup-$t" "$W/leak-rbup-$t.pcap" 600 2 rb_upgrade_call || return 1
    [ "$(rb_release)" = "$FWU_TAG" ] || { echo "the release after the target's update is '$(rb_release)', not $FWU_TAG"; return 1; }
    fwu_json /etc/fwupdate/restore.json "s['state'] in ('pending', 'waiting') and s['target'] == '$FWU_TAG'" ||
        { echo "restore.json back on $FWU_TAG: $(r 'cat /etc/fwupdate/restore.json 2>/dev/null')"; return 1; }
    rb_restore_after_flash "back-$t" || return 1
    r 'apk info -e tree >/dev/null && apk info -e kmod-dummy >/dev/null' ||
        { echo "tree or kmod-dummy is not installed after the return from $t: $(r 'apk info -e tree kmod-dummy' 2>&1)"; return 1; }
    r 'modprobe dummy && grep -q "^dummy " /proc/modules' ||
        { echo "modprobe dummy failed after the return from $t: $(r 'modprobe dummy' 2>&1)"; return 1; }
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done' > "$W/rb-uci-back-$t.txt" || return 1
    cmp -s "$W/rb-uci-before-$t.txt" "$W/rb-uci-back-$t.txt" ||
        { echo "the settings changed across the round trip to $t"; diff -u "$W/rb-uci-before-$t.txt" "$W/rb-uci-back-$t.txt" | head -n 20; return 1; }
    # R15's https-dns-proxy backs up its own addresses, which stay in dnsmasq once DoH is turned off. The
    # address of an instance that the update group deleted is not looked at: the service leaves it behind
    out="$(r 'b=" $(uci -q get dhcp.@dnsmasq[0].doh_backup_server) "
        for p in $(uci -q show https-dns-proxy | sed -n "s/.*\.listen_port=.\([0-9]*\).*/\1/p"); do
            case "$b" in *" 127.0.0.1#$p "*) printf "%s " "$p" ;; esac
        done')" || return 1
    [ -z "$out" ] ||
        { echo "the backup of dnsmasq's servers holds the DoH proxies on the ports ${out}after the round trip to $t"; return 1; }
}

rb_release_tweak() { # <reset|restore> [release.json]: change the upgrade method of the r17 entry
    local mode="$1" f="${2:-$FWU_SRV/release.json}"
    python3 - "$f" "$mode" "$(rb_tag r17)" <<'PY' || return 1
import json, sys
p, mode, tag = sys.argv[1:4]
d = json.load(open(p))
for r in d.get('releases', []):
    if r.get('tag') == tag:
        r['upgrade'] = ('reset' if mode == 'reset' else 'auto')
json.dump(d, open(p, 'w'), ensure_ascii=False, indent=1)
PY
}

rb_expected_list() {
    local t out=()
    for t in r17 r16 r15; do
        out+=("'$(rb_tag "$t")'")
        [ "$RB_MIN_TAG" = "$(rb_tag "$t")" ] && break
    done
    local IFS=,
    echo "[${out[*]}]"
}

rb_list_reset_check() { # a release between installed and target with upgrade reset hides the older target
    local rc
    rb_release_tweak reset || return 1
    r '/usr/libexec/fwupdate check' || { rb_release_tweak restore; return 1; }
    if fwu_json /tmp/fwupdate/status.json "[r['tag'] for r in s.get('rollback', {}).get('releases', [])] == ['$(rb_tag r17)']"; then
        rc=0
    else
        echo "the list with $(rb_tag r17) upgrade reset: $(r 'cat /tmp/fwupdate/status.json' | head -c 400)"
        rc=1
    fi
    rb_release_tweak restore || return 1
    r '/usr/libexec/fwupdate check' || return 1
    fwu_json /tmp/fwupdate/status.json "[r['tag'] for r in s.get('rollback', {}).get('releases', [])] == $(rb_expected_list)" || rc=1
    return $rc
}

rb_list_no_min_check() { # the latest release is R17: older than the installed one, no rollback_min
    local rc
    cp "$FWU_SRV/release.json" "$W/rb-release-full.json" || return 1
    python3 - "$FWU_SRV/release.json" "$FWU_SRV/releases/download/$(rb_tag r17)/release.json" "$(rb_tag r14)" <<'PY' || return 1
import json, sys
p, r17, below = sys.argv[1:4]
full = json.load(open(p))
d = json.load(open(r17))
assert 'rollback_min' not in d, d
d['releases'] = [e for e in full['releases'] if e['tag'].startswith('v25.12.6-') and e['tag'] != below]
d['releases'].append({'tag': below, 'date': '2026-12-01T12:00:00Z', 'url': '', 'upgrade': 'auto', 'changes': []})
json.dump(d, open(p, 'w'), ensure_ascii=False, indent=1)
PY
    r '/usr/libexec/fwupdate check'
    if fwu_json /tmp/fwupdate/status.json "s['latest']['tag'] == '$(rb_tag r17)' and s['update'] is False and [r['tag'] for r in s.get('rollback', {}).get('releases', [])] == ['$(rb_tag r17)', '$(rb_tag r16)', '$(rb_tag r15)']"; then
        rc=0
    else
        echo "the list with $(rb_tag r17) as the latest release: $(r 'cat /tmp/fwupdate/status.json' | head -c 800)"
        rc=1
    fi
    mv "$W/rb-release-full.json" "$FWU_SRV/release.json" || return 1
    r '/usr/libexec/fwupdate check' || return 1
    return $rc
}

rb_list_min_order_check() { # no rollback_min in release.json: build.json's, else the built-in one, else no rollback
    local b=/usr/share/fwupdate/build.json m=/usr/share/ucode/fwupdate/defaults.uc rc=0 step edit want
    local r17 r16 r15
    r17="'$(rb_tag r17)'" r16="'$(rb_tag r16)'" r15="'$(rb_tag r15)'"
    cp "$FWU_SRV/release.json" "$W/rb-release-full.json" || return 1
    python3 - "$FWU_SRV/release.json" <<'PY' || return 1
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.pop('rollback_min')
json.dump(d, open(p, 'w'), ensure_ascii=False, indent=1)
PY
    r "cp $b /tmp/build.json.keep && cp $m /tmp/defaults.uc.keep" || return 1
    for step in build package none; do
        case "$step" in
            build)   want="[$r17, $r16]"; edit="sed -i 's/\"rollback_min\":\"[^\"]*\"/\"rollback_min\":\"$(rb_tag r16)\"/' $b" ;;
            package) want="[$r17, $r16, $r15]"; edit="sed -i 's/,\"rollback_min\":\"[^\"]*\"//' $b && ! grep -q rollback_min $b" ;;
            none)    want="[]"; edit="sed -i \"s/rollback_min = '.*'/rollback_min = ''/\" $m" ;;
        esac
        if ! r "$edit" || ! r '/usr/libexec/fwupdate check' ||
           ! fwu_json /tmp/fwupdate/status.json "[r['tag'] for r in s['rollback']['releases']] == $want"; then
            echo "lowest release from '$step': want $want, status: $(r 'cat /tmp/fwupdate/status.json' | head -c 500)"
            rc=1; break
        fi
    done
    r "cp /tmp/build.json.keep $b && cp /tmp/defaults.uc.keep $m" || rc=1
    mv "$W/rb-release-full.json" "$FWU_SRV/release.json" || return 1
    r '/usr/libexec/fwupdate check' || return 1
    return $rc
}

RB_PKG_DIR="$W/rb-updater"
rb_build_updater_pkg() {
    local d="$RB_PKG_DIR"
    [ -x "$SELF_USIGN" ] || { echo "missing usign at $SELF_USIGN"; return 1; }
    rm -rf "$d" || return 1
    mkdir -p "$d" || return 1
    chmod 700 "$d"
    (umask 077; "$SELF_USIGN" -G -p "$d/pub" -s "$d/sec" -c "QEMU bench rollback key") || return 1
    python3 .github/scripts/fwupdate-updater.py --src package/ax3200/luci-app-fwupdate \
        --config ax3200.config --tag "$FWU_TAG" --out "$d/fwupdate-$FWU_TAG.tar.gz" \
        --sign-key "$d/sec" --verify-keys "$(tail -n 1 "$d/pub")" \
        --usign "$SELF_USIGN" || return 1
    self_serve_pkg "$FWU_TAG" "$d/fwupdate-$FWU_TAG.tar.gz" || return 1
}

rb_install_bench_key() {
    local fp
    fp="$("$SELF_USIGN" -F -p "$RB_PKG_DIR/pub")" || return 1
    r "mkdir -p /usr/share/fwupdate/keys && cat > /usr/share/fwupdate/keys/$fp" < "$RB_PKG_DIR/pub"
}

rb_uci_dump() {
    r 'for c in network system watchcat https-dns-proxy ax3200; do uci export "$c"; done'
}

rb_rollback_install_and_boot() { # <prefix> <tag>: from the current guest, roll back and wait for the target boot
    local prefix="$1" tag="$2" out
    rb_check || return 1
    out="$(rb_call rollback_start "{\"tag\":\"$tag\"}")" || return 1
    printf '%s' "$out" | grep -Eq '"result"[[:space:]]*:[[:space:]]*"started"' || { echo "rollback_start $tag: $out"; return 1; }
    rb_download_wait > "$W/rb-download-$prefix.json" || { echo "the rollback download of $tag did not finish"; return 1; }
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready' and s.get('rollback') is True and s['tag'] == '$tag' and s['valid'] is True and s['allow_backup'] is True" || { cat "$W/rb-download-$prefix.json"; return 1; }
    doh_reboot_run "$prefix" "$W/leak-$prefix.pcap" 600 2 rb_install_call "$tag" || return 1
    grep -Eq '"result"[[:space:]]*:[[:space:]]*"ok"' "$W/rb-install.json" || { cat "$W/rb-install.json"; return 1; }
    [ "$(rb_release)" = "$tag" ] || { echo "the release after the rollback is '$(rb_release)', not $tag"; return 1; }
}

rb_r17_package_round() { # R17 twin running R18's updater package: rollback to r16, then r16's page back
    local tag17 tag16 out
    tag17="$(rb_tag r17)"
    tag16="$(rb_tag r16)"
    # boot the R17 twin with R18's rollback, packages kept
    r 'apk add kmod-dummy tree >/dev/null 2>&1; apk info -e tree >/dev/null' || return 1
    rb_uci_dump > "$W/rb-uci-r17p-before.txt" || return 1
    rb_rollback_install_and_boot rb-r17p "$tag17" || return 1
    rb_restore_after_flash r17p || return 1
    r 'apk info -e tree >/dev/null && apk info -e kmod-dummy >/dev/null' ||
        { echo "tree or kmod-dummy is not installed on the R17 twin: $(r 'apk info -e tree kmod-dummy' 2>&1)"; return 1; }
    r 'modprobe dummy && grep -q "^dummy " /proc/modules' || { echo "modprobe dummy failed on the R17 twin"; return 1; }
    # serve R18's updater package as the latest release; R17's core takes it
    rb_build_updater_pkg || return 1
    rb_install_bench_key || return 1
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" "-" "$RB_PKG_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    rb_prepare_targets || return 1
    rb_check || return 1
    r '/usr/libexec/fwupdate updater status' > "$W/rb-r17p-updater.json" || return 1
    python3 - "$W/rb-r17p-updater.json" "$FWU_TAG" <<'PY' || { echo "updater status: $(cat "$W/rb-r17p-updater.json")"; return 1; }
import json, sys
s = json.load(open(sys.argv[1]))
assert s.get('active') == sys.argv[2], s
PY
    # without rollback_min in the latest release.json the lowest target built into the code applies
    python3 - "$FWU_SRV/release.json" <<'PY' || return 1
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.pop('rollback_min', None)
json.dump(d, open(p, 'w'), ensure_ascii=False, indent=1)
PY
    rb_check || return 1
    fwu_json /tmp/fwupdate/status.json "[r['tag'] for r in s.get('rollback', {}).get('releases', [])] == ['$tag16', '$(rb_tag r15)']" ||
        { echo "status on R17 with the R18 package (no rollback_min): $(r 'cat /tmp/fwupdate/status.json' | head -c 500)"; return 1; }
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" "-" "$RB_PKG_DIR/fwupdate-$FWU_TAG.tar.gz" || return 1
    rb_prepare_targets || return 1
    rb_check || return 1
    rb_uci_dump > "$W/rb-uci-r17p16-before.txt" || return 1
    rb_rollback_install_and_boot rb-r17p16 "$tag16" || return 1
    rb_uci_dump > "$W/rb-uci-r17p16-target.txt" || return 1
    cmp -s "$W/rb-uci-r17p16-before.txt" "$W/rb-uci-r17p16-target.txt" ||
        { echo "the settings changed across the rollback on the R17 twin"; diff -u "$W/rb-uci-r17p16-before.txt" "$W/rb-uci-r17p16-target.txt" | head -n 20; return 1; }
    fwu_json /etc/fwupdate/restore.json "s['state'] in ('requested', 'pending', 'waiting') and s['target'] == '$tag16'" || return 1
    rb_restore_after_flash r17p16 || return 1
    r 'apk info -e tree >/dev/null && apk info -e kmod-dummy >/dev/null' || return 1
    r 'modprobe dummy && grep -q "^dummy " /proc/modules' || return 1
    rb_check || return 1
    fwu_json /tmp/fwupdate/status.json "s['latest']['tag'] == '$FWU_TAG' and s['update'] is True and s['method'] == 'auto'" || return 1
    r '/usr/libexec/fwupdate download' || return 1
    fwu_json /tmp/fwupdate/download.json "s['state'] == 'ready' and s['tag'] == '$FWU_TAG'" || return 1
    doh_reboot_run rbup-r17p "$W/leak-rbup-r17p.pcap" 600 2 rb_upgrade_call || return 1
    [ "$(rb_release)" = "$FWU_TAG" ] || { echo "the release after the return from the R17 twin is '$(rb_release)'"; return 1; }
    rb_restore_after_flash back-r17p || return 1
    r 'apk info -e tree >/dev/null && apk info -e kmod-dummy >/dev/null' || return 1
    r 'modprobe dummy && grep -q "^dummy " /proc/modules' || return 1
    rb_uci_dump > "$W/rb-uci-r17p16-back.txt" || return 1
    cmp -s "$W/rb-uci-r17p-before.txt" "$W/rb-uci-r17p16-back.txt" ||
        { echo "the settings changed across the R17 twin round trip"; diff -u "$W/rb-uci-r17p-before.txt" "$W/rb-uci-r17p16-back.txt" | head -n 20; return 1; }
    fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || return 1
    rb_prepare_targets || return 1
}

test_rollback_group() {
    local t out expected miss
    group_start
    section "Rollback to earlier releases"
    if [ "$FWU_UPDATE_DONE" != 1 ]; then
        skip "rollback to earlier releases" "the update group did not end with the router on $FWU_TAG and the packages restored"
        group_done Rollback
        return
    fi
    miss="$(rb_missing_fixtures)"
    if [ -n "$miss" ]; then
        skip "rollback to earlier releases" "missing fixtures: $miss"
        group_done Rollback
        return
    fi
    if [ -z "$FWU_REPO_URLS" ] && ! fwu_repos; then
        result "FAIL  the served package repositories for the rollback group"
        FAILS=$((FAILS + 1)); group_done Rollback; return
    fi
    if ! fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || ! rb_prepare_targets || ! rb_prepare_kmods || ! fwu_serve; then
        result "FAIL  the release server with the rollback targets starts"
        FAILS=$((FAILS + 1)); fwu_stop; group_done Rollback; return
    fi
    result "PASS  the release server starts with release.json (rollback_min and the older releases), the target images and the target-kernel kmod repositories"
    r '/usr/libexec/fwupdate check' || { FAILS=$((FAILS + 1)); fwu_stop; group_done Rollback; return; }
    expected="$(rb_expected_list)"
    if fwu_json /tmp/fwupdate/status.json "s.get('rollback', {}).get('releases') and [r['tag'] for r in s['rollback']['releases']] == $expected"; then
        result "PASS  the rollback list offers only the older releases from release.json (newest first, within rollback_min)"
    else
        result "FAIL  the rollback list offers only the older releases from release.json (newest first, within rollback_min)"
        FAILS=$((FAILS + 1))
        printf '      status: %s\n' "$(r 'cat /tmp/fwupdate/status.json 2>/dev/null' | head -c 500)" | tee -a "$RESULTS"
    fi
    check "a reset between the installed release and the target hides the targets behind it" rb_list_reset_check
    check "with $(rb_tag r17) as the latest release and no rollback_min the list still ends at $(rb_tag r15)" rb_list_no_min_check
    check "without rollback_min in release.json the build's value counts, then the updater code's, and with neither no release is offered" rb_list_min_order_check
    check "the target's release.json missing fails with release_missing and leaves no files" rb_err_missing_release
    check "a wrong SHA-256 of the target image fails with checksum and leaves no image" rb_err_wrong_sha
    check "a cancel during the download stops it, leaves no part or image and no process" rb_err_cancel
    check "with the module off rollback_start answers off; turning it on restores the list" rb_err_module_off
    check "the guest reads the target-kernel kmod-dummy repositories next to the current one" rb_guest_kmod_repos
    for t in $RB_TARGETS; do
        if out="$(rb_target_round "$t" 2>&1)"; then
            result "PASS  rollback to $(rb_tag "$t") with the settings and packages kept; the target restores them and its own page takes the router back to $FWU_TAG with the packages"
        else
            result "FAIL  rollback to $(rb_tag "$t") with the settings and packages kept; the target restores them and its own page takes the router back to $FWU_TAG with the packages"
            printf '%s\n' "$out" | tail -n 10 | sed 's/^/      /' | tee -a "$RESULTS"
            FAILS=$((FAILS + 1))
        fi
        [ -f "$W/rb-restore-$t.json" ] && info "restore on $(rb_tag "$t"): $(tr '\n' ' ' < "$W/rb-restore-$t.json" | head -c 300)"
        [ -f "$W/rb-kmod-$t.txt" ] && info "$(cat "$W/rb-kmod-$t.txt")"
        r 'rm -f /tmp/fwupdate/download.json /tmp/fwupdate/firmware.bin /tmp/fwupdate/firmware.part' >/dev/null 2>&1 || true
    done
    if out="$(rb_r17_package_round 2>&1)"; then
        result "PASS  the R17 twin running R18's updater package (without rollback_min) rolls back to $(rb_tag r16) with the settings and packages kept; $(rb_tag r16)'s own page returns to $FWU_TAG with the packages"
    else
        result "FAIL  the R17 twin running R18's updater package (without rollback_min) rolls back to $(rb_tag r16) with the settings and packages kept; $(rb_tag r16)'s own page returns to $FWU_TAG with the packages"
        printf '%s\n' "$out" | tail -n 10 | sed 's/^/      /' | tee -a "$RESULTS"
        FAILS=$((FAILS + 1))
    fi
    [ -f "$W/rb-r17p-updater.json" ] && info "R17 updater status: $(tr '\n' ' ' < "$W/rb-r17p-updater.json" | head -c 300)"
    [ -f "$W/rb-restore-r17p.json" ] && info "restore on the R17 twin: $(tr '\n' ' ' < "$W/rb-restore-r17p.json" | head -c 300)"
    r 'rm -f /tmp/fwupdate/download.json /tmp/fwupdate/firmware.bin /tmp/fwupdate/firmware.part' >/dev/null 2>&1 || true
    # the downgrade group starts from the guest as the update group left it: sysupgrade keeps
    # the repository list but not the extra signing key, so drop both target-kernel repos
    r "sed -i '/rollback-kmods/d' /etc/apk/repositories.d/customfeeds.list 2>/dev/null || true
       rm -f /etc/apk/keys/rollback-kmods.pem
       apk update >/dev/null 2>&1" >/dev/null 2>&1 || true
    fwu_stop
    group_done Rollback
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
    cat > "$W/ui-support.sh" <<EOF
#!/bin/sh
# Write release.json for the served tag with another support link; the bench rewrites it with
# its own fwu_release and --support-url. In the bench's container, from the checkout root:
#   sh tmp/qemu-bench/ui-support.sh <https url>|empty|none
# An https URL sets support.url, empty (or "") hides the line, none leaves the field out.
[ \$# -ge 1 ] || { echo "usage: ui-support.sh <url>|empty|none" >&2; exit 1; }
[ "\$1" = empty ] && set -- ""
printf '%s\n' "\$1" > "$W/ui-support"
EOF
    chmod 755 "$W/ui-support.sh"
    cat > "$W/ui-restore-wait.sh" <<EOF
#!/bin/sh
# Make the guest show a waiting restore of the user's packages on the update page as after a
# real update: installs tree from the served repositories, saves the package list, puts the
# guest back to the packages of its image (see AGENTS.md, "Keep my packages without
# reflashing"), then writes /etc/fwupdate/restore.json as a waiting restore.
#   sh tmp/qemu-bench/ui-restore-wait.sh
exec sh "$W/ui-guest.sh" 'sh -s' <<'EOS'
set -e
apk add tree >/dev/null 2>&1 || true
/usr/libexec/fwupdate-packages save >/dev/null
cp /rom/etc/apk/world /etc/apk/world
apk add >/dev/null
tag=\$(sed -n "s/^RELEASE=.//p" /etc/ax3200_release | tr -d "'")
now=\$(date +%s)
mkdir -p /etc/fwupdate
printf '{"state":"waiting","target":"%s","attempts":1,"tried":%s,"next":%s,"error":"no connection to the package repositories"}\n' "\$tag" "\$now" "\$((now + 300))" > /etc/fwupdate/restore.json
EOS
EOF
    chmod 755 "$W/ui-restore-wait.sh"
    cat > "$W/ui-package.sh" <<EOF
#!/bin/sh
# Write release.json for the updater package good, badpage or broken, or back to the built-in
# code (builtin); the bench writes release.json with its own fwu_release. In the bench's
# container, from the checkout root:
#   sh tmp/qemu-bench/ui-package.sh good|badpage|broken|builtin
[ \$# -ge 1 ] || { echo "usage: ui-package.sh good|badpage|broken|builtin" >&2; exit 1; }
printf '%s\n' "\$1" > "$W/ui-pkg"
EOF
    chmod 755 "$W/ui-package.sh"
    cat > "$W/ui-offline.sh" <<EOF
#!/bin/sh
# Stop (on) or start (off) the release server of the UI session, to test a reboot without a
# connection. In the bench's container, from the checkout root:
#   sh tmp/qemu-bench/ui-offline.sh on|off
case "\$1" in
    on)  : > "$W/ui-offline" ;;
    off) rm -f "$W/ui-offline" ;;
    *) echo "usage: ui-offline.sh on|off" >&2; exit 1 ;;
esac
EOF
    chmod 755 "$W/ui-offline.sh"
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
    local deadline now tag out pkg curtag server_up=1
    section "UI mode"
    if [ -z "$FWU_REPO_URLS" ] && ! fwu_repos; then
        result "FAIL  the served package repositories for the UI session"
        FAILS=$((FAILS + 1))
        fwu_stop
        return 1
    fi
    if ! self_prepare_host; then
        result "FAIL  building the updater test packages for the UI session"
        FAILS=$((FAILS + 1))
        fwu_stop
        return 1
    fi
    if ! fwu_release "$FWU_TAG" "$FWU_SRV/release.json" || ! fwu_prev_serve || ! rb_prepare_targets || ! fwu_serve; then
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
    if ! self_install_key; then
        result "FAIL  installing the bench public key for the UI session"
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
      sh tmp/qemu-bench/ui-support.sh <url>|empty|none  # release.json of the served tag with
                                                        # support.url=<url> (empty or "": no
                                                        # line; none: no support field)
      sh tmp/qemu-bench/ui-restore-wait.sh              # make the guest show a waiting restore
                                                        # of the user's packages (installs and
                                                        # saves tree, puts the image's packages
                                                        # back; needs the served repositories)
      sh tmp/qemu-bench/ui-package.sh good|badpage|broken|builtin
                                                        # release.json with the updater package
                                                        # of that case, or back to built-in
      sh tmp/qemu-bench/ui-offline.sh on|off            # stop or start the release server
      touch tmp/qemu-bench/ui.stop                      # end the session

  Release server: ${FWU_URL} serves tmp/qemu-bench/fwu-srv; the released file is
      tmp/qemu-bench/fwu-srv/release.json   (now $FWU_TAG; the router plays $FWU_PREV)
$(if [ -n "$PREV_IMAGE" ]; then printf '  Previous release twin: %s/prev/%s\n' "$FWU_URL" "$(basename "$PREV_IMAGE")"; fi)
EOF
    while :; do
        [ -e "$W/ui.stop" ] && break
        now="$(date +%s)"
        [ "$now" -ge "$deadline" ] && break
        if [ -e "$W/ui-offline" ]; then
            if [ "$server_up" = 1 ]; then
                fwu_stop
                server_up=0
                result "INFO  ui: release server stopped"
            fi
        elif [ "$server_up" = 0 ]; then
            if fwu_serve; then
                server_up=1
                result "INFO  ui: release server started"
            else
                result "INFO  ui: release server did not start"
            fi
        fi
        if [ -e "$W/ui-pkg" ]; then
            pkg="$(tr -d ' \t\r\n' < "$W/ui-pkg")"
            rm -f "$W/ui-pkg"
            case "$pkg" in
                builtin)
                    if fwu_release "$FWU_TAG" "$FWU_SRV/release.json"; then
                        result "INFO  ui: release.json offers $FWU_TAG without updater package"
                        printf '%s\n' "$FWU_TAG" > "$W/ui-cur-tag"
                    else
                        result "INFO  ui: writing release.json for 'builtin' failed"
                    fi ;;
                good)
                    if fwu_release "$FWU_TAG" "$FWU_SRV/release.json" "-" "$SELF_DIR/fwupdate-$FWU_TAG.tar.gz"; then
                        result "INFO  ui: release.json offers $FWU_TAG with the updater package good"
                        printf '%s\n' "$FWU_TAG" > "$W/ui-cur-tag"
                    else
                        result "INFO  ui: writing release.json for 'good' failed"
                    fi ;;
                badpage|broken)
                    tag="$SELF_R101"
                    [ "$pkg" = broken ] && tag="$SELF_R100"
                    if fwu_release "$tag" "$FWU_SRV/release.json" "-" "$SELF_DIR/fwupdate-$tag.tar.gz"; then
                        result "INFO  ui: release.json offers $tag with the updater package $pkg"
                        printf '%s\n' "$tag" > "$W/ui-cur-tag"
                    else
                        result "INFO  ui: writing release.json for '$pkg' failed"
                    fi ;;
                *)
                    result "INFO  ui: ignored the package request '$pkg'" ;;
            esac
        fi
        if [ -s "$W/ui-tag" ]; then
            tag="$(tr -d ' \t\r\n' < "$W/ui-tag")"
            rm -f "$W/ui-tag"
            case "$tag" in
                ''|*[!A-Za-z0-9._-]*)
                    result "INFO  ui: ignored the release request '$tag'" ;;
                *)
                    if fwu_release "$tag" "$FWU_SRV/release.json"; then
                        result "INFO  ui: release.json now offers $tag"
                        printf '%s\n' "$tag" > "$W/ui-cur-tag"
                    else
                        result "INFO  ui: writing release.json for '$tag' failed"
                    fi ;;
            esac
        fi
        if [ -e "$W/ui-support" ]; then
            sup="$(cat "$W/ui-support")"
            rm -f "$W/ui-support"
            curtag="$(cat "$W/ui-cur-tag" 2>/dev/null || true)"
            [ -n "$curtag" ] || curtag="$FWU_TAG"
            if [ "$sup" = none ]; then
                if fwu_release "$curtag" "$FWU_SRV/release.json"; then
                    result "INFO  ui: release.json for $curtag has no support field"
                else
                    result "INFO  ui: writing release.json for '$curtag' failed"
                fi
            else
                if fwu_release "$curtag" "$FWU_SRV/release.json" "$sup"; then
                    result "INFO  ui: release.json for $curtag has support.url '$sup'"
                else
                    result "INFO  ui: writing release.json for '$curtag' with support '$sup' failed"
                fi
            fi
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

t_dg_module_off() { # the module is turned off before the return to $DG_TAG
    local out
    # the check started by turning the module on a moment ago may still be finishing
    r 'for i in 1 2 3 4 5 6 7 8 9 10; do [ ! -e /tmp/fwupdate/checking ] && break; sleep 1; done; true' || true
    out="$(r "ubus call luci.fwupdate module '{\"on\":false}'")" || return 1
    printf '%s' "$out" | python3 -c 'import json, sys
d = json.load(sys.stdin)
assert d == {"result": "ok"}, d' || return 1
    [ "$(r 'uci -q get fwupdate.settings.disabled')" = 1 ] ||
        { echo "disabled is $(r 'uci -q get fwupdate.settings.disabled')"; return 1; }
    r 'test ! -e /tmp/fwupdate' || { echo "/tmp/fwupdate is still there"; return 1; }
}

no_off_triggers() {
    [ "$(r 'uci -q get fwupdate.settings.enabled')" = 0 ] ||
        { echo "enabled is $(r 'uci -q get fwupdate.settings.enabled')"; return 1; }
    r 'for f in /etc/crontabs/* /etc/hotplug.d/*/* /lib/hotplug.d/*/* /etc/rc.local; do [ -f "$f" ] && grep -q fwupdate "$f" && exit 1; done; exit 0' ||
        { echo "a cron, hotplug or rc.local script calls fwupdate"; return 1; }
    r "ubus call service list '{\"name\":\"fwupdate\"}'" | python3 -c 'import json, sys
d = json.load(sys.stdin)
inst = d.get("fwupdate", {}).get("instances", {})
assert not inst, d'
}

t_dg_module_quiet() { # $DG_TAG on the settings of the module off: no daemon, no request for 90 s
    local n
    no_off_triggers || return 1
    n="$(fwu_srv_requests)"
    sleep 90
    [ "$(fwu_srv_requests)" -eq "$n" ] ||
        { echo "requests to the release server: $n -> $(fwu_srv_requests)"; return 1; }
    no_off_triggers || return 1
    r 'test ! -e /tmp/fwupdate' || { echo "/tmp/fwupdate exists on $DG_TAG"; return 1; }
}

t_dg_module_on() { # after the return through $DG_TAG with Keep my packages the module is on
    [ -z "$(r 'uci -q get fwupdate.settings.disabled || true')" ] ||
        { echo "disabled is still $(r 'uci -q get fwupdate.settings.disabled')"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.enabled')" = 1 ] ||
        { echo "enabled is $(r 'uci -q get fwupdate.settings.enabled')"; return 1; }
    [ "$(r 'uci -q get fwupdate.settings.notify')" = 1 ] ||
        { echo "notify is $(r 'uci -q get fwupdate.settings.notify')"; return 1; }
    r 'logread | grep -q "build updates turned on again: the update was installed with Keep my packages"' ||
        { echo "the log does not say why the module turned on: $(r 'logread -e fwupdate | tail -n 5')"; return 1; }
}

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
    fwu_uci_export > "$W/dg-uci-after.txt" 2>/dev/null ||
        { echo "the uci export failed"; return 1; }
    cmp -s "$W/fwu-uci-before-base.txt" "$W/dg-uci-after.txt" ||
        { echo "the settings changed across the downgrade:"; diff -u "$W/fwu-uci-before-base.txt" "$W/dg-uci-after.txt" | head -n 20; return 1; }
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
    r "echo '# the bench uses its own repositories' > /etc/apk/repositories.d/distfeeds.list" || return 1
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
    check "the module is turned off before the return to $DG_TAG" t_dg_module_off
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
    # r16's old 77_wireless changes open networks and untouched ones on its first boot. The
    # return to this image must keep the wireless r16 left, while the other settings stay as
    # before; compare only the return against that state.
    if ! fwu_uci_export wireless > "$W/fwu-uci-before.txt"; then
        result "FAIL  the snapshot of the settings $DG_TAG left for the return"
        FAILS=$((FAILS + 1)); fwu_stop; group_done Downgrade; return
    fi
    if [ -f "$W/dg-loglines.txt" ]; then while IFS= read -r line; do info "$DG_TAG logread: $line"; done < "$W/dg-loglines.txt"; fi
    check "$DG_TAG on the settings of the module off: no daemon, no cron or hotplug trigger and no request to the release server for 90 seconds after the boot" t_dg_module_quiet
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
    check "after $DG_TAG's update with Keep my packages the module is on again: no disabled option, enabled and notify 1, the log says why" t_dg_module_on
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

if [ "$GROUP_ROLE" != 1 ]; then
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
    check "bootcount verifies the AX6S NVRAM flags and writes nothing to an unreadable environment" t_bootcount_flags
    report_armsr_defaults
    check "zram swap is active" t_zram_active
    check "dnsmasq forwards to https-dns-proxy" t_doh_forwarding
    check "the stale DoH backup cleanup touches only the dnsmasq instances the proxy manages" t_doh_backup_cleanup
    check "OpenWrt NTP server setting" t_ntp_setting
    check "the time server is announced over DHCP once, a kept configuration's own setting stays" t_ntp_dhcp_setting
    if t_packet_steering_devices; then
        check "packet steering has virtio RX queues" t_packet_steering_devices
        check "packet steering default is mode 2" t_packet_steering_default
    else
        skip "packet steering devices" "armsr exposes no eth0/eth1 RX queue to configure"
    fi
    check "operating modes: a combination of the user's own applies, and Balanced again" t_tuning_custom
    check "operating modes: SQM that stays on keeps its rates and script" t_tuning_sqm_kept
    check "operating modes: SQM takes the queue of the WAN and leaves the others" t_tuning_sqm_queue
    check "operating modes: settings changed since the page read them are not overwritten" t_tuning_state
    check "operating modes: only rules in hardware count as bridger's" t_tuning_bridger_count
else
    skip "AX3200 defaults" "--official image has no AX3200 defaults"
    skip "router Wi-Fi modules" "--official image has no AX3200 radio packages"
fi

if [ -z "$USER_ONLY" ]; then
section "LAN services"
check "DHCP lease for a named LAN client" t_lan_dhcp
check "DNS for the router name" t_dns_router_name
check "DNS for a DHCP client's name" t_dns_dhcp_client
if r 'uci -q get dhcp.lan.dhcp_option | grep -qw "42,0\.0\.0\.0"'; then
    check "a DHCP client that asks for a time server gets the router" t_lan_ntp_dhcp
else
    skip "time server over DHCP" "the image does not announce one"
fi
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

fi

if [ "$SOURCE" = local ]; then
    if group_selected pppoe; then test_pppoe_group; fi
    if group_selected wifi; then test_wifi_group; fi
    if group_selected roam; then test_roam_group; fi
    if group_selected l2tp; then test_l2tp_group; fi
    if group_selected doh; then test_doh_group; fi
    if group_selected update; then test_update_group; fi
    if group_selected self; then test_self_group; fi
    if group_selected onoff; then test_onoff_group; fi
    if group_selected rollback; then test_rollback_group; fi
    if group_selected downgrade; then test_downgrade_group; fi
else
    skip "function groups" "they test the fork's packages and defaults, which the official image lacks"
fi

if [ "$GROUP_ROLE" = 1 ]; then
    last_group=""
    for g in pppoe wifi roam l2tp doh update self onoff rollback downgrade; do
        group_selected "$g" && last_group="$g"
    done
    section "Boot log summary"
    check "no kernel Oops, BUG, panic or segfault after the network checks (guest $GUEST_ID, after ${last_group:-unknown})" t_kernel_clean
    check "no Unknown symbol after Wi-Fi module load (guest $GUEST_ID, after ${last_group:-unknown})" t_no_unknown_symbols
fi

if [ "$GROUP_ROLE" != 1 ]; then
section "Boot log summary"
check "no kernel Oops, BUG, panic or segfault after the network checks" t_kernel_clean
check "no Unknown symbol after Wi-Fi module load" t_no_unknown_symbols
if [ -z "${BENCH_WORKER:-}" ]; then
info "whole-run duration: $(( ($(date +%s) - RUN_START) / 60 )) min"
result "INFO  failed: $FAILS; skipped: $SKIPS"
fi
fi

if [ "$SHELL_AFTER" = 1 ]; then
    log "Opening the LAN namespace shell; exit it to clean up the bench."
    nsenter --net="/proc/$(cat "$W/ns-lan.pid")/ns/net" -- bash -il
fi

exit "$FAILS"
