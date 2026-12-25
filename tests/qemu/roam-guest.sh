#!/bin/sh
# Guest side of the "roam" group of bench.sh: two hwsim access points in br-lan, as the two
# radios of the router are, and a station with one MAC address in a network namespace of its own.
#
#   roam-guest.sh setup | go <ssid> <MHz> | counters | cleanup

set -eu
NS=sta
STA=sta0

in_ns() { ip netns exec "$NS" "$@"; }

cleanup() {
    for p in $(pidof hostapd); do kill "$p" 2>/dev/null || true; done
    ip netns del "$NS" 2>/dev/null || true
    for l in ap0 ap1; do iw dev "$l" del 2>/dev/null || true; done
}

ap() { # <interface> <phy> <ssid> <hw_mode> <channel>
    iw phy "$2" interface add "$1" type __ap
    ip link set "$1" master br-lan
    printf '%s\n' "interface=$1" bridge=br-lan driver=nl80211 "ssid=$3" "hw_mode=$4" "channel=$5" \
        wmm_enabled=0 auth_algs=1 > "/tmp/roam-$1.conf"
    hostapd -B "/tmp/roam-$1.conf" > /dev/null
}

setup() {
    wifi down > /dev/null 2>&1 || true
    for p in $(pidof wpa_supplicant); do kill "$p" 2>/dev/null || true; done
    cleanup
    sleep 1
    rmmod mac80211_hwsim 2>/dev/null || true
    insmod "/lib/modules/$(uname -r)/mac80211_hwsim.ko" radios=3
    # shellcheck disable=SC2046
    set -- $(ls -d /sys/class/ieee80211/phy* | sed 's/.*phy//' | sort -n | tail -n 3)
    iw reg set PA
    sleep 1
    ap ap0 "phy$1" roam2 g 1
    ap ap1 "phy$2" roam5 a 36
    ip netns add "$NS"
    iw phy "phy$3" set netns name "$NS"
    in_ns iw phy "phy$3" interface add "$STA" type managed
    in_ns ip link set "$STA" up
    in_ns ip addr add 192.168.1.200/24 dev "$STA"
    in_ns ip route add default via 192.168.1.1
    go roam2 2412
    in_ns ping -c 1 -W 3 192.168.1.1 > /dev/null
}

# Nothing is sent from the station here: after the association the access point itself tells the
# bridge where the station is, as on the router.
go() {
    in_ns iw dev "$STA" disconnect 2>/dev/null || true
    in_ns iw dev "$STA" connect "$1" "$2"
    i=0
    while [ "$i" -lt 10 ]; do
        in_ns iw dev "$STA" link | grep -q "SSID: $1" && return 0
        sleep 1
        i=$((i + 1))
    done
    echo "the station did not associate with $1" >&2
    return 1
}

case "${1:-}" in
    setup) setup ;;
    go) go "$2" "$3" ;;
    # bytes: received by the station, sent through the bridge interface
    counters) echo "$(in_ns cat /sys/class/net/$STA/statistics/rx_bytes) $(cat /sys/class/net/br-lan/statistics/tx_bytes)" ;;
    cleanup) cleanup ;;
    *) echo "usage: $0 setup | go <ssid> <MHz> | counters | cleanup" >&2; exit 2 ;;
esac
