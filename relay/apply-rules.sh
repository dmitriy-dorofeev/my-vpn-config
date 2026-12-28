#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

APP_DIR=/opt/my-vpn-config-relay
ROUTES_FILE=$APP_DIR/routes.conf
PREROUTING_CHAIN=MVPN_RELAY_PREROUTING
POSTROUTING_CHAIN=MVPN_RELAY_POSTROUTING
FORWARD_CHAIN=MVPN_RELAY_FORWARD
IPTABLES=(iptables -w)

: "${1:?Usage: apply-rules.sh start|stop|check}"
[[ $1 == start || $1 == stop || $1 == check ]] || { echo "Usage: apply-rules.sh start|stop|check" >&2; exit 1; }

delete_jump() {
    local table=$1 chain=$2 jump=$3
    while "${IPTABLES[@]}" -t "$table" -D "$chain" -j "$jump" 2>/dev/null; do :; done
}

delete_chain() {
    local table=$1 chain=$2
    if "${IPTABLES[@]}" -t "$table" -L "$chain" >/dev/null 2>&1; then
        "${IPTABLES[@]}" -t "$table" -F "$chain"
        "${IPTABLES[@]}" -t "$table" -X "$chain"
    fi
}

cleanup() {
    delete_jump nat PREROUTING "$PREROUTING_CHAIN"
    delete_jump nat POSTROUTING "$POSTROUTING_CHAIN"
    delete_jump filter FORWARD "$FORWARD_CHAIN"
    delete_chain nat "$PREROUTING_CHAIN"
    delete_chain nat "$POSTROUTING_CHAIN"
    delete_chain filter "$FORWARD_CHAIN"
}

if [[ $1 == stop ]]; then
    cleanup
    exit 0
fi

[[ -f $APP_DIR/.env ]] || { echo "Missing $APP_DIR/.env" >&2; exit 1; }
[[ -f $ROUTES_FILE ]] || { echo "Missing $ROUTES_FILE" >&2; exit 1; }
# shellcheck source=/dev/null
source "$APP_DIR/.env"
: "${WAN_INTERFACE:?WAN_INTERFACE is required}"

valid_ipv4() {
    local ip=$1 octet
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
}

valid_port() {
    [[ $1 =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

validate_routes() {
    local line_number=0 route_count=0
    local name protocol listen_port exit_ip exit_port extra route_key exit_interface
    declare -A route_keys=()
    declare -A route_names=()

    while read -r name protocol listen_port exit_ip exit_port extra || [[ -n ${name:-} ]]; do
        line_number=$((line_number + 1))
        [[ -z ${name:-} || $name == \#* ]] && continue
        [[ -z ${extra:-} ]] || { echo "Line $line_number: expected five fields" >&2; return 1; }
        [[ $name =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Line $line_number: invalid route name" >&2; return 1; }
        [[ $protocol == udp || $protocol == tcp ]] || { echo "Line $line_number: protocol must be udp or tcp" >&2; return 1; }
        valid_port "$listen_port" || { echo "Line $line_number: invalid listen port" >&2; return 1; }
        valid_ipv4 "$exit_ip" || { echo "Line $line_number: invalid exit IPv4" >&2; return 1; }
        valid_port "$exit_port" || { echo "Line $line_number: invalid exit port" >&2; return 1; }

        route_key="$protocol/$listen_port"
        [[ -z ${route_keys[$route_key]:-} ]] || { echo "Line $line_number: duplicate listen endpoint $route_key" >&2; return 1; }
        [[ -z ${route_names[$name]:-} ]] || { echo "Line $line_number: duplicate route name $name" >&2; return 1; }
        route_keys[$route_key]=1
        route_names[$name]=1

        if ip -4 -o addr show | awk -v ip="$exit_ip" '{split($4, a, "/"); if (a[1] == ip) found=1} END {exit !found}'; then
            echo "Line $line_number: exit IP belongs to this relay" >&2
            return 1
        fi
        exit_interface=$(ip route get "$exit_ip" 2>/dev/null | awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}') || {
            echo "Line $line_number: no route to exit IP" >&2
            return 1
        }
        [[ $exit_interface == "$WAN_INTERFACE" ]] || {
            echo "Line $line_number: exit IP uses ${exit_interface:-unknown}, expected $WAN_INTERFACE" >&2
            return 1
        }
        if [[ $protocol == udp && -n $(ss -H -lun "sport = :$listen_port") ]]; then
            echo "Line $line_number: UDP/$listen_port is occupied by a local service" >&2
            return 1
        fi
        if [[ $protocol == tcp && -n $(ss -H -lnt "sport = :$listen_port") ]]; then
            echo "Line $line_number: TCP/$listen_port is occupied by a local service" >&2
            return 1
        fi
        route_count=$((route_count + 1))
    done < "$ROUTES_FILE"

    ((route_count > 0)) || { echo "No routes in $ROUTES_FILE" >&2; return 1; }
}

print_routes() {
    local name protocol listen_port exit_ip exit_port extra
    while read -r name protocol listen_port exit_ip exit_port extra; do
        [[ -z ${name:-} || $name == \#* ]] && continue
        printf '%s: %s/%s -> %s:%s\n' "$name" "$protocol" "$listen_port" "$exit_ip" "$exit_port"
    done < "$ROUTES_FILE"
}

validate_routes
if [[ $1 == check ]]; then
    print_routes
    exit 0
fi

trap cleanup ERR
cleanup

"${IPTABLES[@]}" -t nat -N "$PREROUTING_CHAIN"
"${IPTABLES[@]}" -t nat -N "$POSTROUTING_CHAIN"
"${IPTABLES[@]}" -t filter -N "$FORWARD_CHAIN"

add_protocol_rules() {
    local protocol=$1 listen_port=$2 exit_ip=$3 exit_port=$4

    "${IPTABLES[@]}" -t nat -A "$PREROUTING_CHAIN" \
        -i "$WAN_INTERFACE" -m addrtype --dst-type LOCAL \
        -p "$protocol" --dport "$listen_port" \
        -j DNAT --to-destination "$exit_ip:$exit_port"
    "${IPTABLES[@]}" -t nat -A "$POSTROUTING_CHAIN" \
        -o "$WAN_INTERFACE" -p "$protocol" -d "$exit_ip" --dport "$exit_port" \
        -j MASQUERADE
    "${IPTABLES[@]}" -t filter -A "$FORWARD_CHAIN" \
        -i "$WAN_INTERFACE" -o "$WAN_INTERFACE" \
        -p "$protocol" -d "$exit_ip" --dport "$exit_port" \
        -m conntrack --ctstate NEW,ESTABLISHED,RELATED -j ACCEPT
    "${IPTABLES[@]}" -t filter -A "$FORWARD_CHAIN" \
        -i "$WAN_INTERFACE" -o "$WAN_INTERFACE" \
        -p "$protocol" -s "$exit_ip" --sport "$exit_port" \
        -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
}

while read -r name protocol listen_port exit_ip exit_port extra; do
    [[ -z ${name:-} || $name == \#* ]] && continue
    add_protocol_rules "$protocol" "$listen_port" "$exit_ip" "$exit_port"
done < "$ROUTES_FILE"

"${IPTABLES[@]}" -t nat -I PREROUTING 1 -j "$PREROUTING_CHAIN"
"${IPTABLES[@]}" -t nat -I POSTROUTING 1 -j "$POSTROUTING_CHAIN"
"${IPTABLES[@]}" -t filter -I FORWARD 1 -j "$FORWARD_CHAIN"

trap - ERR
echo "Relay rules are active:"
print_routes
