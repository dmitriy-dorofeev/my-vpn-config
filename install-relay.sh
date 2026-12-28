#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

APP_NAME=my-vpn-config-relay
APP_DIR=/opt/my-vpn-config-relay
SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
STATE_FILE="$APP_DIR/.install-state"
SYSCTL_FILE=/etc/sysctl.d/90-my-vpn-config-relay.conf
SERVICE_FILE=/etc/systemd/system/my-vpn-config-relay.service

log() { printf '\n[%s] %s\n' "$APP_NAME" "$*"; }
fail() { printf '\nОШИБКА: %s\n' "$*" >&2; exit 1; }

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'EOF'
Usage:
  sudo EXIT_SERVER_IP=203.0.113.10 bash install-relay.sh
  sudo ROUTES_SOURCE=/path/to/routes.conf bash install-relay.sh

Route selection; one is required on the first installation:
  EXIT_SERVER_IP=203.0.113.10  Create routes for one existing VPN exit server
  ROUTES_SOURCE=/path/file     Copy a custom multi-exit routes file

Optional environment variables:
  AWG_PORT=51820              AmneziaWG UDP port for the single-exit mode
  HYSTERIA_PORT=443           Hysteria2 UDP port for the single-exit mode
  RELAY_NAIVE=0               Set to 1 to relay NaiveProxy in single-exit mode
  NAIVE_PORT=443              NaiveProxy TCP port for the single-exit mode
  WAN_INTERFACE=eth0          External interface; auto-detected by default

Examples:
  sudo EXIT_SERVER_IP=203.0.113.10 RELAY_NAIVE=1 bash install-relay.sh
  sudo ROUTES_SOURCE=relay/routes.conf bash install-relay.sh
EOF
    exit 0
fi
[[ $# -eq 0 ]] || fail "Неизвестный аргумент: $1"
[[ ${EUID:-$(id -u)} -eq 0 ]] || fail "Запусти: sudo EXIT_SERVER_IP=IP bash install-relay.sh"

# shellcheck source=/dev/null
source /etc/os-release
[[ ${ID:-} == ubuntu ]] || fail "Установщик рассчитан на Ubuntu. Обнаружено: ${PRETTY_NAME:-unknown}"

for command_name in apt-get ip ss systemctl; do
    command -v "$command_name" >/dev/null || fail "Не найдена команда: $command_name"
done

export DEBIAN_FRONTEND=noninteractive
log "Устанавливаю базовые зависимости"
apt-get update -qq
apt-get install -y -qq iptables iproute2 >/dev/null

valid_ipv4() {
    local ip=$1 octet
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
}

valid_port() {
    [[ $1 =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

override_exit_server_ip=${EXIT_SERVER_IP:-}
override_routes_source=${ROUTES_SOURCE:-}
override_awg_port=${AWG_PORT:-}
override_hysteria_port=${HYSTERIA_PORT:-}
override_naive_port=${NAIVE_PORT:-}
override_relay_naive=${RELAY_NAIVE:-}
override_wan_interface=${WAN_INTERFACE:-}

if [[ -f $APP_DIR/.env ]]; then
    # shellcheck source=/dev/null
    source "$APP_DIR/.env"
fi

EXIT_SERVER_IP=${override_exit_server_ip:-${EXIT_SERVER_IP:-}}
AWG_PORT=${override_awg_port:-${AWG_PORT:-51820}}
HYSTERIA_PORT=${override_hysteria_port:-${HYSTERIA_PORT:-443}}
NAIVE_PORT=${override_naive_port:-${NAIVE_PORT:-443}}
RELAY_NAIVE=${override_relay_naive:-${RELAY_NAIVE:-0}}
WAN_INTERFACE=${override_wan_interface:-${WAN_INTERFACE:-}}

[[ -z $override_exit_server_ip || -z $override_routes_source ]] || \
    fail "Используй только один вариант: EXIT_SERVER_IP или ROUTES_SOURCE"
if [[ -z $override_routes_source && ! -f $APP_DIR/routes.conf ]]; then
    [[ -n $EXIT_SERVER_IP ]] || fail "Укажи EXIT_SERVER_IP=IP_VPS или ROUTES_SOURCE=ФАЙЛ_МАРШРУТОВ"
fi
if [[ -n $override_routes_source ]]; then
    [[ -f $override_routes_source ]] || fail "Файл маршрутов не найден: $override_routes_source"
elif [[ -n $EXIT_SERVER_IP ]]; then
    valid_ipv4 "$EXIT_SERVER_IP" || fail "Некорректный EXIT_SERVER_IP"
fi
valid_port "$AWG_PORT" || fail "Некорректный AWG_PORT"
valid_port "$HYSTERIA_PORT" || fail "Некорректный HYSTERIA_PORT"
valid_port "$NAIVE_PORT" || fail "Некорректный NAIVE_PORT"
[[ $AWG_PORT != "$HYSTERIA_PORT" ]] || fail "AmneziaWG и Hysteria2 не могут занимать один UDP-порт"
[[ $RELAY_NAIVE == 0 || $RELAY_NAIVE == 1 ]] || fail "RELAY_NAIVE должен быть 0 или 1"

if [[ -z $WAN_INTERFACE ]]; then
    WAN_INTERFACE=$(ip route show default | awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
fi
[[ -n $WAN_INTERFACE ]] || fail "Не удалось определить внешний интерфейс. Укажи WAN_INTERFACE"
ip link show dev "$WAN_INTERFACE" >/dev/null || fail "Интерфейс не существует: $WAN_INTERFACE"

log "Подготавливаю $APP_DIR"
install -d -m 700 -o root -g root "$APP_DIR"
if [[ $SOURCE_DIR != "$APP_DIR" ]]; then
    for file_name in install-relay.sh uninstall-relay.sh; do
        [[ -f $SOURCE_DIR/$file_name ]] || fail "В исходниках отсутствует $file_name"
        cp "$SOURCE_DIR/$file_name" "$APP_DIR/$file_name"
    done
    [[ -f $SOURCE_DIR/relay/apply-rules.sh ]] || fail "В исходниках отсутствует relay/apply-rules.sh"
    rm -rf "$APP_DIR/relay"
    cp -a "$SOURCE_DIR/relay" "$APP_DIR/relay"
fi
chmod 755 "$APP_DIR/install-relay.sh" "$APP_DIR/uninstall-relay.sh" "$APP_DIR/relay/apply-rules.sh"

if [[ -n $override_routes_source ]]; then
    if [[ $override_routes_source != "$APP_DIR/routes.conf" ]]; then
        cp "$override_routes_source" "$APP_DIR/routes.conf"
    fi
    EXIT_SERVER_IP=""
elif [[ -n $override_exit_server_ip || ! -f $APP_DIR/routes.conf ]]; then
    cat > "$APP_DIR/routes.conf" <<EOF
awg udp $AWG_PORT $EXIT_SERVER_IP $AWG_PORT
hysteria udp $HYSTERIA_PORT $EXIT_SERVER_IP $HYSTERIA_PORT
EOF
    if [[ $RELAY_NAIVE == 1 ]]; then
        printf 'naive tcp %s %s %s\n' "$NAIVE_PORT" "$EXIT_SERVER_IP" "$NAIVE_PORT" >> "$APP_DIR/routes.conf"
    fi
fi
chmod 600 "$APP_DIR/routes.conf"

if [[ ! -f $STATE_FILE ]]; then
    IP_FORWARD_BEFORE=$(cat /proc/sys/net/ipv4/ip_forward)
    SYSCTL_CREATED=0
else
    # shellcheck source=/dev/null
    source "$STATE_FILE"
fi

cat > "$APP_DIR/.env" <<EOF
EXIT_SERVER_IP=$EXIT_SERVER_IP
AWG_PORT=$AWG_PORT
HYSTERIA_PORT=$HYSTERIA_PORT
NAIVE_PORT=$NAIVE_PORT
RELAY_NAIVE=$RELAY_NAIVE
WAN_INTERFACE=$WAN_INTERFACE
EOF
chmod 600 "$APP_DIR/.env"

if [[ ! -f $SYSCTL_FILE ]]; then
    cat > "$SYSCTL_FILE" <<'EOF'
# Managed by my-vpn-config-relay. Removed or restored by uninstall-relay.sh.
net.ipv4.ip_forward = 1
EOF
    SYSCTL_CREATED=1
fi
sysctl -w net.ipv4.ip_forward=1 >/dev/null
cat > "$STATE_FILE" <<EOF
IP_FORWARD_BEFORE=$IP_FORWARD_BEFORE
SYSCTL_CREATED=$SYSCTL_CREATED
EOF
chmod 600 "$STATE_FILE"

cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=my-vpn-config entry relay
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$APP_DIR/relay/apply-rules.sh start
ExecStop=$APP_DIR/relay/apply-rules.sh stop

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$SERVICE_FILE"

route_summary=$("$APP_DIR/relay/apply-rules.sh" check) || fail "Проверь $APP_DIR/routes.conf"
systemctl enable my-vpn-config-relay.service >/dev/null
if [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload
    systemctl restart my-vpn-config-relay.service
else
    "$APP_DIR/relay/apply-rules.sh" start
fi

cat <<EOF

ГОТОВО. Входной relay работает и включён в автозагрузку.

Активные маршруты:
$route_summary

Открой входные UDP/TCP-порты из списка в панели хостера relay.
В клиентских конфигах замени только адрес сервера на публичный IP этого relay.
Ключи, пароли, pinSHA256 и остальные параметры оставь прежними.

Проверка правил:
  sudo iptables -t nat -S | grep MVPN_RELAY
  sudo systemctl status my-vpn-config-relay

Смена единственного выходного VPS:
  sudo EXIT_SERVER_IP=НОВЫЙ_IP bash $APP_DIR/install-relay.sh

Настройка нескольких VPS:
  sudoedit $APP_DIR/routes.conf
  sudo systemctl restart my-vpn-config-relay

Удаление relay:
  sudo bash $APP_DIR/uninstall-relay.sh --yes
EOF
