#!/usr/bin/env bash
set -Eeuo pipefail

SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CLIENT_NS=my-vpn-relay-client
RELAY_IP=10.200.0.1
CLIENT_IP=10.200.0.2
EXIT_IP=10.200.0.3
EXIT_IP_2=10.200.0.4
SERVER_PIDS=()

cleanup() {
    set +e
    if [[ -x /opt/my-vpn-config-relay/relay/apply-rules.sh ]]; then
        /opt/my-vpn-config-relay/relay/apply-rules.sh stop >/dev/null 2>&1
    fi
    if ((${#SERVER_PIDS[@]})); then
        kill "${SERVER_PIDS[@]}" >/dev/null 2>&1
    fi
    ip netns del "$CLIENT_NS" >/dev/null 2>&1
    ip link del relay-client >/dev/null 2>&1
}
trap cleanup EXIT

[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo "Run as root in a privileged Ubuntu container" >&2; exit 1; }
[[ -d /run/systemd/system ]] && { echo "Run this test in an isolated container, not on the host" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq iproute2 iptables netcat-openbsd socat systemd >/dev/null

cleanup
set -e
trap - EXIT
trap cleanup EXIT

ip netns add "$CLIENT_NS"
ip link add relay-client type veth peer name client-eth0
ip addr add "$RELAY_IP/24" dev relay-client
ip link set relay-client up
ip link set client-eth0 netns "$CLIENT_NS"
ip netns exec "$CLIENT_NS" ip addr add "$CLIENT_IP/24" dev client-eth0
ip netns exec "$CLIENT_NS" ip addr add "$EXIT_IP/24" dev client-eth0
ip netns exec "$CLIENT_NS" ip addr add "$EXIT_IP_2/24" dev client-eth0
ip netns exec "$CLIENT_NS" ip link set client-eth0 up
ip netns exec "$CLIENT_NS" ip link set lo up

ip_forward_before=$(cat /proc/sys/net/ipv4/ip_forward)
EXIT_SERVER_IP=$EXIT_IP WAN_INTERFACE=relay-client RELAY_NAIVE=1 \
    bash "$SOURCE_DIR/install-relay.sh"

start_echo_servers() {
    local ip=$1 suffix=$2
    ip netns exec "$CLIENT_NS" socat UDP4-RECVFROM:51820,bind="$ip",fork,reuseaddr SYSTEM:'cat' >"/tmp/my-vpn-relay-awg-$suffix.log" 2>&1 &
    SERVER_PIDS+=("$!")
    ip netns exec "$CLIENT_NS" socat UDP4-RECVFROM:443,bind="$ip",fork,reuseaddr SYSTEM:'cat' >"/tmp/my-vpn-relay-hysteria-$suffix.log" 2>&1 &
    SERVER_PIDS+=("$!")
    ip netns exec "$CLIENT_NS" socat TCP4-LISTEN:443,bind="$ip",fork,reuseaddr SYSTEM:'cat' >"/tmp/my-vpn-relay-naive-$suffix.log" 2>&1 &
    SERVER_PIDS+=("$!")
}

start_echo_servers "$EXIT_IP" de
start_echo_servers "$EXIT_IP_2" nl
sleep 1

check_udp() {
    local port=$1 payload=$2 reply
    reply=$(printf '%s' "$payload" | timeout 6 ip netns exec "$CLIENT_NS" nc -u -w 2 -s "$CLIENT_IP" "$RELAY_IP" "$port")
    [[ $reply == "$payload" ]] || { echo "UDP/$port relay failed: $reply" >&2; exit 1; }
    printf 'UDP/%s relay: OK\n' "$port"
}

check_tcp() {
    local port=$1 payload=$2 reply
    reply=$(printf '%s' "$payload" | timeout 6 ip netns exec "$CLIENT_NS" nc -w 2 -s "$CLIENT_IP" "$RELAY_IP" "$port") || true
    [[ $reply == "$payload" ]] || { echo "TCP/$port relay failed: $reply" >&2; exit 1; }
    printf 'TCP/%s relay: OK\n' "$port"
}

reply=$(printf 'tcp-direct-test' | timeout 6 ip netns exec "$CLIENT_NS" nc -w 2 -s "$CLIENT_IP" "$EXIT_IP" 443)
[[ $reply == tcp-direct-test ]] || { echo "Direct TCP echo failed: $reply" >&2; exit 1; }
echo "Direct TCP echo: OK"

reply=$(printf 'tcp-relay-test' | timeout 6 ip netns exec "$CLIENT_NS" nc -w 2 -s "$CLIENT_IP" "$RELAY_IP" 443) || true
if [[ $reply != tcp-relay-test ]]; then
    echo "TCP/443 relay failed: $reply" >&2
    iptables -t nat -L -n -v >&2
    iptables -L FORWARD -n -v >&2
    ip -s link show relay-client >&2
    ip netns exec "$CLIENT_NS" ip route get "$RELAY_IP" >&2
    ip netns exec "$CLIENT_NS" ip neigh show >&2
    exit 1
fi
echo "TCP/443 relay: OK"
check_udp 51820 awg-relay-test
check_udp 443 hysteria-relay-test

EXIT_SERVER_IP=$EXIT_IP WAN_INTERFACE=relay-client RELAY_NAIVE=1 \
    bash "$SOURCE_DIR/install-relay.sh" >/dev/null
[[ $(iptables -t nat -S PREROUTING | awk '/-j MVPN_RELAY_PREROUTING/ {count++} END {print count+0}') == 1 ]]
[[ $(iptables -t nat -S POSTROUTING | awk '/-j MVPN_RELAY_POSTROUTING/ {count++} END {print count+0}') == 1 ]]
[[ $(iptables -S FORWARD | awk '/-j MVPN_RELAY_FORWARD/ {count++} END {print count+0}') == 1 ]]
[[ -L /etc/systemd/system/multi-user.target.wants/my-vpn-config-relay.service ]]
systemd-analyze verify /etc/systemd/system/my-vpn-config-relay.service
echo "Idempotent installation and boot service: OK"

check_udp 51820 awg-after-reinstall
EXIT_SERVER_IP=$EXIT_IP WAN_INTERFACE=relay-client RELAY_NAIVE=0 \
    bash "$SOURCE_DIR/install-relay.sh" >/dev/null
[[ $(iptables -t nat -S MVPN_RELAY_PREROUTING | awk '/tcp/ {count++} END {print count+0}') == 0 ]]
check_udp 443 hysteria-without-naive
echo "Optional NaiveProxy relay can be disabled: OK"

cat > /tmp/my-vpn-relay-routes.conf <<EOF
de-awg udp 51820 $EXIT_IP 51820
de-hysteria udp 443 $EXIT_IP 443
nl-awg udp 52820 $EXIT_IP_2 51820
nl-hysteria udp 1443 $EXIT_IP_2 443
nl-naive tcp 4443 $EXIT_IP_2 443
EOF
ROUTES_SOURCE=/tmp/my-vpn-relay-routes.conf WAN_INTERFACE=relay-client \
    bash "$SOURCE_DIR/install-relay.sh" >/dev/null
check_udp 51820 de-awg-multi-exit
check_udp 52820 nl-awg-multi-exit
check_udp 1443 nl-hysteria-multi-exit
check_tcp 4443 nl-naive-multi-exit
[[ $(/opt/my-vpn-config-relay/relay/apply-rules.sh check | awk 'END {print NR}') == 5 ]]
routes_before=$(cat /opt/my-vpn-config-relay/routes.conf)
bash "$SOURCE_DIR/install-relay.sh" >/dev/null
[[ $(cat /opt/my-vpn-config-relay/routes.conf) == "$routes_before" ]]
check_udp 52820 nl-awg-after-update
echo "Multiple exit VPS with independent ports and preserved update: OK"

bash /opt/my-vpn-config-relay/uninstall-relay.sh --yes >/dev/null

[[ ! -d /opt/my-vpn-config-relay ]]
[[ ! -e /etc/systemd/system/my-vpn-config-relay.service ]]
[[ ! -L /etc/systemd/system/multi-user.target.wants/my-vpn-config-relay.service ]]
[[ $(cat /proc/sys/net/ipv4/ip_forward) == "$ip_forward_before" ]]
if iptables -t nat -L MVPN_RELAY_PREROUTING >/dev/null 2>&1; then
    echo "PREROUTING chain still exists" >&2
    exit 1
fi
if iptables -t nat -L MVPN_RELAY_POSTROUTING >/dev/null 2>&1; then
    echo "POSTROUTING chain still exists" >&2
    exit 1
fi
if iptables -L MVPN_RELAY_FORWARD >/dev/null 2>&1; then
    echo "FORWARD chain still exists" >&2
    exit 1
fi
echo "Complete relay removal: OK"
echo "All relay integration tests passed."
