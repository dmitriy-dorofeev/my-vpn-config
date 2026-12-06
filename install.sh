#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

APP_NAME=my-vpn-config
APP_DIR=/opt/my-vpn-config
SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
STATE_FILE="$APP_DIR/.install-state"
SYSCTL_FILE=/etc/sysctl.d/90-my-vpn-config.conf

log() { printf '\n[%s] %s\n' "$APP_NAME" "$*"; }
fail() { printf '\nОШИБКА: %s\n' "$*" >&2; exit 1; }

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'EOF'
Usage: sudo bash install.sh

Optional environment variables:
  SERVER_IP=203.0.113.10   Public IPv4; auto-detected by default
  AWG_PORT=51820           AmneziaWG UDP port
  HYSTERIA_PORT=443        Hysteria2 UDP port
  NAIVE_PORT=443           NaiveProxy TCP port
  WAN_INTERFACE=eth0       External interface; auto-detected by default
  SSH_PORT=22              Port shown in the final SCP examples

Example:
  sudo SERVER_IP=203.0.113.10 bash install.sh
EOF
    exit 0
fi
[[ $# -eq 0 ]] || fail "Неизвестный аргумент: $1"
[[ ${EUID:-$(id -u)} -eq 0 ]] || fail "Запусти: sudo bash install.sh"

# shellcheck disable=SC1091
source /etc/os-release
[[ ${ID:-} == ubuntu ]] || fail "Установщик рассчитан на чистую Ubuntu. Обнаружено: ${PRETTY_NAME:-unknown}"
case $(dpkg --print-architecture) in
    amd64|arm64) ;;
    *) fail "Поддерживаются только amd64 и arm64" ;;
esac

for command_name in apt-get curl ip ss; do
    command -v "$command_name" >/dev/null || fail "Не найдена команда: $command_name"
done

export DEBIAN_FRONTEND=noninteractive
log "Устанавливаю базовые зависимости"
apt-get update -qq
apt-get install -y -qq ca-certificates curl iproute2 >/dev/null

install_docker() {
    log "Устанавливаю Docker Engine, Buildx и Compose"
    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
        curl --retry 3 --retry-delay 2 -fsSL https://download.docker.com/linux/ubuntu/gpg \
            -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
    fi
    cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable
EOF
    apt-get update -qq
    if command -v docker >/dev/null; then
        apt-get install -y -qq docker-buildx-plugin docker-compose-plugin >/dev/null
    else
        apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
    fi
}

if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
    install_docker
fi
command -v docker >/dev/null || fail "Docker не установлен"
docker compose version >/dev/null 2>&1 || fail "Docker Compose недоступен"

if command -v systemctl >/dev/null; then
    systemctl enable --now docker >/dev/null
fi
docker info >/dev/null 2>&1 || fail "Docker daemon не запущен. Проверь: systemctl status docker"

[[ -e /dev/net/tun ]] || modprobe tun 2>/dev/null || true
[[ -e /dev/net/tun ]] || fail "Недоступен /dev/net/tun. Включи TUN/TAP на стороне хостинга"

valid_ipv4() {
    local ip=$1 octet
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
}

valid_port() {
    [[ $1 =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

override_server_ip=${SERVER_IP:-}
override_awg_port=${AWG_PORT:-}
override_hysteria_port=${HYSTERIA_PORT:-}
override_naive_port=${NAIVE_PORT:-}
override_wan_interface=${WAN_INTERFACE:-}
override_clients_uid=${CLIENTS_UID:-}
override_clients_gid=${CLIENTS_GID:-}

if [[ -f $APP_DIR/.env ]]; then
    # shellcheck source=/dev/null
    source "$APP_DIR/.env"
fi

SERVER_IP=${override_server_ip:-${SERVER_IP:-}}
AWG_PORT=${override_awg_port:-${AWG_PORT:-}}
HYSTERIA_PORT=${override_hysteria_port:-${HYSTERIA_PORT:-}}
NAIVE_PORT=${override_naive_port:-${NAIVE_PORT:-}}
WAN_INTERFACE=${override_wan_interface:-${WAN_INTERFACE:-}}
CLIENTS_UID=${override_clients_uid:-${CLIENTS_UID:-}}
CLIENTS_GID=${override_clients_gid:-${CLIENTS_GID:-}}

AWG_PORT=${AWG_PORT:-51820}
HYSTERIA_PORT=${HYSTERIA_PORT:-443}
NAIVE_PORT=${NAIVE_PORT:-443}
SSH_PORT=${SSH_PORT:-22}
valid_port "$AWG_PORT" || fail "Некорректный AWG_PORT"
valid_port "$HYSTERIA_PORT" || fail "Некорректный HYSTERIA_PORT"
valid_port "$NAIVE_PORT" || fail "Некорректный NAIVE_PORT"
valid_port "$SSH_PORT" || fail "Некорректный SSH_PORT"
[[ $AWG_PORT != "$HYSTERIA_PORT" ]] || fail "AmneziaWG и Hysteria2 не могут занимать один UDP-порт"

if [[ -z ${SERVER_IP:-} ]]; then
    log "Определяю внешний IPv4"
    for endpoint in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        candidate=$(curl -4 --connect-timeout 5 --max-time 10 -fsSL "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n $candidate ]] && valid_ipv4 "$candidate"; then
            SERVER_IP=$candidate
            break
        fi
    done
fi
if [[ -z ${SERVER_IP:-} ]] || ! valid_ipv4 "$SERVER_IP"; then
    fail "Не удалось определить IPv4. Запусти: sudo SERVER_IP=ТВОЙ_IP bash install.sh"
fi

if [[ -z ${WAN_INTERFACE:-} ]]; then
    WAN_INTERFACE=$(ip route show default | awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
fi
[[ -n ${WAN_INTERFACE:-} ]] || fail "Не удалось определить внешний интерфейс. Укажи WAN_INTERFACE"
ip link show dev "$WAN_INTERFACE" >/dev/null || fail "Интерфейс не существует: $WAN_INTERFACE"

ADMIN_USER=${SUDO_USER:-root}
if ! id "$ADMIN_USER" >/dev/null 2>&1; then
    ADMIN_USER=root
fi
CLIENTS_UID=${CLIENTS_UID:-$(id -u "$ADMIN_USER")}
CLIENTS_GID=${CLIENTS_GID:-$(id -g "$ADMIN_USER")}

if ! docker ps -a --format '{{.Names}}' | grep -qx "$APP_NAME"; then
    ss -H -lun "sport = :$AWG_PORT" | grep -q . && fail "UDP-порт $AWG_PORT уже занят"
    ss -H -lun "sport = :$HYSTERIA_PORT" | grep -q . && fail "UDP-порт $HYSTERIA_PORT уже занят"
    ss -H -lnt "sport = :$NAIVE_PORT" | grep -q . && fail "TCP-порт $NAIVE_PORT уже занят"
fi

log "Подготавливаю $APP_DIR"
install -d -m 755 -o root -g root "$APP_DIR"
install -d -m 700 -o root -g root "$APP_DIR/data"
install -d -m 700 -o "$CLIENTS_UID" -g "$CLIENTS_GID" "$APP_DIR/clients"

if [[ $SOURCE_DIR != "$APP_DIR" ]]; then
    for file_name in Dockerfile docker-compose.yml install.sh uninstall.sh README.md; do
        [[ -f $SOURCE_DIR/$file_name ]] || fail "В исходниках отсутствует $file_name"
        cp "$SOURCE_DIR/$file_name" "$APP_DIR/$file_name"
    done
    rm -rf "$APP_DIR/container"
    cp -a "$SOURCE_DIR/container" "$APP_DIR/container"
fi
chmod 755 "$APP_DIR/install.sh" "$APP_DIR/uninstall.sh"
chmod 700 "$APP_DIR/data"
chown "$CLIENTS_UID:$CLIENTS_GID" "$APP_DIR/clients"
chmod 700 "$APP_DIR/clients"

if [[ ! -f $STATE_FILE ]]; then
    IP_FORWARD_BEFORE=$(cat /proc/sys/net/ipv4/ip_forward)
    SYSCTL_CREATED=0
    UFW_AWG_ADDED=0
    UFW_HYSTERIA_ADDED=0
    UFW_NAIVE_ADDED=0
else
    # shellcheck source=/dev/null
    source "$STATE_FILE"
fi

save_state() {
    cat > "$STATE_FILE" <<EOF
IP_FORWARD_BEFORE=$IP_FORWARD_BEFORE
SYSCTL_CREATED=$SYSCTL_CREATED
UFW_AWG_ADDED=$UFW_AWG_ADDED
UFW_HYSTERIA_ADDED=$UFW_HYSTERIA_ADDED
UFW_NAIVE_ADDED=$UFW_NAIVE_ADDED
EOF
    chmod 600 "$STATE_FILE"
}

if [[ ! -f $SYSCTL_FILE ]]; then
    cat > "$SYSCTL_FILE" <<'EOF'
# Managed by my-vpn-config. Removed or restored by uninstall.sh.
net.ipv4.ip_forward = 1
EOF
    SYSCTL_CREATED=1
fi
sysctl -w net.ipv4.ip_forward=1 >/dev/null
save_state

if command -v ufw >/dev/null && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    if ! ufw status | awk -v p="$AWG_PORT/udp" '$1==p {ok=1} END {exit !ok}'; then
        ufw allow "$AWG_PORT/udp" comment 'my-vpn-config' >/dev/null
        UFW_AWG_ADDED=1
    fi
    if ! ufw status | awk -v p="$HYSTERIA_PORT/udp" '$1==p {ok=1} END {exit !ok}'; then
        ufw allow "$HYSTERIA_PORT/udp" comment 'my-vpn-config' >/dev/null
        UFW_HYSTERIA_ADDED=1
    fi
    if ! ufw status | awk -v p="$NAIVE_PORT/tcp" '$1==p {ok=1} END {exit !ok}'; then
        ufw allow "$NAIVE_PORT/tcp" comment 'my-vpn-config' >/dev/null
        UFW_NAIVE_ADDED=1
    fi
    save_state
fi

cat > "$APP_DIR/.env" <<EOF
SERVER_IP=$SERVER_IP
AWG_PORT=$AWG_PORT
HYSTERIA_PORT=$HYSTERIA_PORT
NAIVE_PORT=$NAIVE_PORT
WAN_INTERFACE=$WAN_INTERFACE
CLIENTS_UID=$CLIENTS_UID
CLIENTS_GID=$CLIENTS_GID
LOG_LEVEL=info
EOF
chmod 600 "$APP_DIR/.env"

COMPOSE=(docker compose --project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml")
log "Собираю образ для $(dpkg --print-architecture). Это может занять несколько минут"
"${COMPOSE[@]}" build --pull

log "Запускаю AmneziaWG, Hysteria2 и NaiveProxy"
"${COMPOSE[@]}" up -d

log "Проверяю состояние контейнера"
healthy=0
for _ in $(seq 1 60); do
    status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$APP_NAME" 2>/dev/null || true)
    if [[ $status == healthy ]]; then
        healthy=1
        break
    fi
    if [[ $status == unhealthy || $status == exited || $status == dead ]]; then
        break
    fi
    sleep 2
done

if [[ $healthy -ne 1 ]]; then
    "${COMPOSE[@]}" ps || true
    "${COMPOSE[@]}" logs --tail=80 || true
    fail "Контейнер не перешёл в состояние healthy. Смотри логи выше"
fi

scp_port_option=()
if [[ $SSH_PORT != 22 ]]; then
    scp_port_option=(-P "$SSH_PORT")
fi

cat <<EOF

ГОТОВО. Все три сервиса работают.

Конфиги, пароли и QR-коды:
  $APP_DIR/clients

Команды для ЛОКАЛЬНОГО компьютера:

Скачать всю папку clients:
  scp -r ${scp_port_option[*]} $ADMIN_USER@$SERVER_IP:$APP_DIR/clients .

Скачать только QR AmneziaWG:
  scp ${scp_port_option[*]} $ADMIN_USER@$SERVER_IP:$APP_DIR/clients/qr/amneziawg.png .

Скачать только QR Hysteria2:
  scp ${scp_port_option[*]} $ADMIN_USER@$SERVER_IP:$APP_DIR/clients/qr/hysteria2.png .

Скачать только QR NaiveProxy:
  scp ${scp_port_option[*]} $ADMIN_USER@$SERVER_IP:$APP_DIR/clients/qr/naiveproxy.png .

Состояние и логи:
  sudo ${COMPOSE[*]} ps
  sudo ${COMPOSE[*]} logs -f

Полное удаление VPN:
  sudo bash $APP_DIR/uninstall.sh

Не публикуй содержимое clients: оно содержит ключи и пароли.
EOF
