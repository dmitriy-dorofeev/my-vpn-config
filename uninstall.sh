#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

APP_NAME=my-vpn-config
APP_DIR=/opt/my-vpn-config
SYSCTL_FILE=/etc/sysctl.d/90-my-vpn-config.conf
ASSUME_YES=0

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'EOF'
Usage: sudo bash uninstall.sh [--yes]

Stops and removes only my-vpn-config resources, client credentials, QR codes,
and network changes recorded by install.sh. Docker and apt packages remain.
EOF
    exit 0
fi
if [[ ${1:-} == --yes ]]; then
    ASSUME_YES=1
    shift
fi
[[ $# -eq 0 ]] || { echo "Неизвестный аргумент: $1" >&2; exit 1; }
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo "Запусти: sudo bash uninstall.sh" >&2; exit 1; }

if [[ ! -d $APP_DIR ]] && ! command -v docker >/dev/null; then
    echo "my-vpn-config уже удалён."
    exit 0
fi

AWG_PORT=51820
HYSTERIA_PORT=443
NAIVE_PORT=443
WAN_INTERFACE=""
IP_FORWARD_BEFORE=""
SYSCTL_CREATED=0
UFW_AWG_ADDED=0
UFW_HYSTERIA_ADDED=0
UFW_NAIVE_ADDED=0

if [[ -f $APP_DIR/.env ]]; then
    # shellcheck source=/dev/null
    source "$APP_DIR/.env"
fi
if [[ -f $APP_DIR/.install-state ]]; then
    # shellcheck source=/dev/null
    source "$APP_DIR/.install-state"
fi

cat <<EOF
Будет удалён my-vpn-config:
- контейнер и образ my-vpn-config;
- $APP_DIR, включая ключи, пароли, конфиги и QR-коды;
- только добавленные установщиком правила UFW;
- изменение IP forwarding с восстановлением исходного значения.

Docker, системные пакеты и другие проекты не затрагиваются.
EOF

if [[ $ASSUME_YES -ne 1 ]]; then
    read -r -p "Введи yes для полного удаления: " answer
    [[ $answer == yes ]] || { echo "Отменено."; exit 0; }
fi

if command -v docker >/dev/null; then
    if [[ -f $APP_DIR/docker-compose.yml ]] && docker compose version >/dev/null 2>&1; then
        docker compose --project-directory "$APP_DIR" -f "$APP_DIR/docker-compose.yml" \
            down --remove-orphans || true
    elif docker ps -a --format '{{.Names}}' | grep -qx "$APP_NAME"; then
        docker rm -f "$APP_NAME" >/dev/null || true
    fi
    if docker image inspect my-vpn-config:local >/dev/null 2>&1; then
        docker image rm my-vpn-config:local >/dev/null || \
            echo "Предупреждение: образ занят другим контейнером и не удалён." >&2
    fi
fi

delete_rule() {
    local table=$1 chain=$2
    shift 2
    command -v iptables >/dev/null || return 0
    if [[ $table == nat ]]; then
        while iptables -t nat -D "$chain" "$@" 2>/dev/null; do :; done
    else
        while iptables -D "$chain" "$@" 2>/dev/null; do :; done
    fi
}

if [[ -n $WAN_INTERFACE ]]; then
    delete_rule filter FORWARD -i awg0 -o "$WAN_INTERFACE" -m comment --comment my-vpn-config -j ACCEPT
    delete_rule filter FORWARD -i "$WAN_INTERFACE" -o awg0 -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment my-vpn-config -j ACCEPT
    delete_rule nat POSTROUTING -s 10.66.66.0/24 -o "$WAN_INTERFACE" -m comment --comment my-vpn-config -j MASQUERADE
fi

if command -v ufw >/dev/null; then
    if [[ $UFW_AWG_ADDED == 1 ]]; then
        ufw --force delete allow "$AWG_PORT/udp" >/dev/null 2>&1 || true
    fi
    if [[ $UFW_HYSTERIA_ADDED == 1 ]]; then
        ufw --force delete allow "$HYSTERIA_PORT/udp" >/dev/null 2>&1 || true
    fi
    if [[ $UFW_NAIVE_ADDED == 1 ]]; then
        ufw --force delete allow "$NAIVE_PORT/tcp" >/dev/null 2>&1 || true
    fi
fi

if [[ $SYSCTL_CREATED == 1 && -f $SYSCTL_FILE ]]; then
    rm -f "$SYSCTL_FILE"
fi
if [[ $IP_FORWARD_BEFORE == 0 || $IP_FORWARD_BEFORE == 1 ]]; then
    sysctl -w "net.ipv4.ip_forward=$IP_FORWARD_BEFORE" >/dev/null || true
fi

if [[ -d $APP_DIR ]]; then
    [[ $APP_DIR == /opt/my-vpn-config ]] || { echo "Небезопасный путь: $APP_DIR" >&2; exit 1; }
    rm -rf -- "$APP_DIR"
fi

if command -v docker >/dev/null; then
    if docker ps -a --format '{{.Names}}' | grep -qx "$APP_NAME"; then
        echo "Предупреждение: контейнер всё ещё существует." >&2
    fi
fi

cat <<'EOF'

my-vpn-config полностью удалён с сервера.
Docker и установленные системные пакеты оставлены.

Важно: копии clients и QR-кодов, уже скачанные на компьютеры или импортированные
в приложения, нужно удалить отдельно.
EOF
