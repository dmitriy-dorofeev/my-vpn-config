#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

INTERFACE=awg0
SUBNET=10.66.66.0/24
ADDRESS=10.66.66.1/24
AWG_PID=""

: "${AWG_PORT:=51820}"
: "${WAN_INTERFACE:?WAN_INTERFACE is required}"

add_iptables_rule() {
    local table=$1 chain=$2
    shift 2
    if [[ $table == nat ]]; then
        iptables -t nat -C "$chain" "$@" 2>/dev/null || iptables -t nat -I "$chain" 1 "$@"
    else
        iptables -C "$chain" "$@" 2>/dev/null || iptables -I "$chain" 1 "$@"
    fi
}

delete_iptables_rule() {
    local table=$1 chain=$2
    shift 2
    if [[ $table == nat ]]; then
        while iptables -t nat -D "$chain" "$@" 2>/dev/null; do :; done
    else
        while iptables -D "$chain" "$@" 2>/dev/null; do :; done
    fi
}

cleanup() {
    trap - EXIT TERM INT
    delete_iptables_rule filter FORWARD -i "$INTERFACE" -o "$WAN_INTERFACE" -m comment --comment my-vpn-config -j ACCEPT
    delete_iptables_rule filter FORWARD -i "$WAN_INTERFACE" -o "$INTERFACE" -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment my-vpn-config -j ACCEPT
    delete_iptables_rule nat POSTROUTING -s "$SUBNET" -o "$WAN_INTERFACE" -m comment --comment my-vpn-config -j MASQUERADE
    if [[ -n $AWG_PID ]]; then
        kill "$AWG_PID" 2>/dev/null || true
        wait "$AWG_PID" 2>/dev/null || true
    fi
    ip link del dev "$INTERFACE" 2>/dev/null || true
}
trap cleanup EXIT TERM INT

ip link show dev "$WAN_INTERFACE" >/dev/null
rm -f "/var/run/amneziawg/${INTERFACE}.sock"
ip link del dev "$INTERFACE" 2>/dev/null || true

amneziawg-go -f "$INTERFACE" &
AWG_PID=$!

for _ in $(seq 1 50); do
    if ip link show dev "$INTERFACE" >/dev/null 2>&1; then
        break
    fi
    if ! kill -0 "$AWG_PID" 2>/dev/null; then
        echo "amneziawg-go exited before creating $INTERFACE" >&2
        exit 1
    fi
    sleep 0.1
done

ip link show dev "$INTERFACE" >/dev/null
awg setconf "$INTERFACE" /data/server/awg0.conf
ip address replace "$ADDRESS" dev "$INTERFACE"
ip link set mtu 1420 dev "$INTERFACE"
ip link set up dev "$INTERFACE"

add_iptables_rule filter FORWARD -i "$INTERFACE" -o "$WAN_INTERFACE" -m comment --comment my-vpn-config -j ACCEPT
add_iptables_rule filter FORWARD -i "$WAN_INTERFACE" -o "$INTERFACE" -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment my-vpn-config -j ACCEPT
add_iptables_rule nat POSTROUTING -s "$SUBNET" -o "$WAN_INTERFACE" -m comment --comment my-vpn-config -j MASQUERADE

echo "AmneziaWG is listening on UDP port $AWG_PORT"
wait "$AWG_PID"
