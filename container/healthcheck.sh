#!/usr/bin/env bash
set -u

: "${AWG_PORT:=51820}"
: "${HYSTERIA_PORT:=443}"
: "${NAIVE_PORT:=443}"

failed=0

check_supervisor() {
    local service=$1
    if ! supervisorctl -c /etc/supervisor/supervisord.conf status "$service" 2>/dev/null | grep -q RUNNING; then
        echo "$service process is not running" >&2
        failed=1
    fi
}

check_supervisor amneziawg
check_supervisor hysteria
check_supervisor naiveproxy

if ! awg show awg0 >/dev/null 2>&1; then
    echo "AmneziaWG interface is unavailable" >&2
    failed=1
fi

if ! ss -H -lun "sport = :$AWG_PORT" 2>/dev/null | grep -q .; then
    echo "AmneziaWG UDP listener is unavailable" >&2
    failed=1
fi

if ! ss -H -lun "sport = :$HYSTERIA_PORT" 2>/dev/null | grep -q .; then
    echo "Hysteria2 UDP listener is unavailable" >&2
    failed=1
fi

if ! ss -H -lnt "sport = :$NAIVE_PORT" 2>/dev/null | grep -q .; then
    echo "NaiveProxy TCP listener is unavailable" >&2
    failed=1
fi

if ! curl --insecure --silent --show-error --output /dev/null --max-time 5 \
    "https://127.0.0.1:$NAIVE_PORT/"; then
    echo "NaiveProxy HTTPS endpoint is unavailable" >&2
    failed=1
fi

exit "$failed"
