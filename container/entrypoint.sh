#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

/usr/local/bin/generate-configs.sh

if [[ ${GENERATE_ONLY:-0} == 1 ]]; then
    exit 0
fi

if [[ $# -eq 0 ]]; then
    set -- /usr/bin/supervisord -n -c /etc/supervisor/supervisord.conf
fi

exec "$@"
