#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

APP_DIR=/opt/my-vpn-config-relay
SYSCTL_FILE=/etc/sysctl.d/90-my-vpn-config-relay.conf
SERVICE_FILE=/etc/systemd/system/my-vpn-config-relay.service
ASSUME_YES=0

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'EOF'
Usage: sudo bash uninstall-relay.sh [--yes]

Removes only my-vpn-config-relay rules, its systemd service and network state.
Docker, apt packages and the remote VPN server are not affected.
EOF
    exit 0
fi
if [[ ${1:-} == --yes ]]; then
    ASSUME_YES=1
    shift
fi
[[ $# -eq 0 ]] || { echo "Неизвестный аргумент: $1" >&2; exit 1; }
[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo "Запусти: sudo bash uninstall-relay.sh" >&2; exit 1; }

if [[ ! -d $APP_DIR && ! -f $SERVICE_FILE ]]; then
    echo "my-vpn-config-relay уже удалён."
    exit 0
fi

IP_FORWARD_BEFORE=""
SYSCTL_CREATED=0
if [[ -f $APP_DIR/.install-state ]]; then
    # shellcheck source=/dev/null
    source "$APP_DIR/.install-state"
fi

cat <<EOF
Будет удалён my-vpn-config-relay:
- DNAT/SNAT и forwarding-правила входного relay;
- systemd-сервис my-vpn-config-relay;
- $APP_DIR;
- изменение IP forwarding с восстановлением исходного значения.

Зарубежный VPN-сервер и системные пакеты не затрагиваются.
EOF

if [[ $ASSUME_YES -ne 1 ]]; then
    read -r -p "Введи yes для полного удаления: " answer
    [[ $answer == yes ]] || { echo "Отменено."; exit 0; }
fi

if [[ -d /run/systemd/system ]]; then
    systemctl stop my-vpn-config-relay.service 2>/dev/null || true
elif [[ -x $APP_DIR/relay/apply-rules.sh ]]; then
    "$APP_DIR/relay/apply-rules.sh" stop
fi
systemctl disable my-vpn-config-relay.service >/dev/null 2>&1 || true
rm -f "$SERVICE_FILE"
if [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload || true
fi

if [[ $SYSCTL_CREATED == 1 && -f $SYSCTL_FILE ]]; then
    rm -f "$SYSCTL_FILE"
fi
if [[ $IP_FORWARD_BEFORE == 0 || $IP_FORWARD_BEFORE == 1 ]]; then
    sysctl -w "net.ipv4.ip_forward=$IP_FORWARD_BEFORE" >/dev/null || true
fi

if [[ -d $APP_DIR ]]; then
    [[ $APP_DIR == /opt/my-vpn-config-relay ]] || { echo "Небезопасный путь: $APP_DIR" >&2; exit 1; }
    rm -rf -- "$APP_DIR"
fi

cat <<'EOF'

my-vpn-config-relay полностью удалён.
На зарубежном VPN-сервере ничего не изменено.
Не забудь удалить входной IP из клиентских конфигов или заменить его на новый endpoint.
EOF
