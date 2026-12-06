#!/usr/bin/env bash
# shellcheck disable=SC2153
set -Eeuo pipefail
umask 077

DATA_DIR=${DATA_DIR:-/data}
CLIENTS_DIR=${CLIENTS_DIR:-/clients}
SECRETS_FILE="$DATA_DIR/secrets.env"
TLS_DIR="$DATA_DIR/tls"
SERVER_DIR="$DATA_DIR/server"

: "${SERVER_IP:?SERVER_IP is required}"
: "${AWG_PORT:=51820}"
: "${HYSTERIA_PORT:=443}"
: "${NAIVE_PORT:=443}"
: "${CLIENTS_UID:=0}"
: "${CLIENTS_GID:=0}"

valid_ipv4() {
    local ip=$1 octet
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || return 1
    done
}

valid_port() {
    [[ $1 =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

random_uint16() {
    od -An -N2 -tu2 /dev/urandom | tr -d ' '
}

random_uint32() {
    local value
    while :; do
        value=$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')
        ((value > 4)) && { printf '%s\n' "$value"; return; }
    done
}

valid_ipv4 "$SERVER_IP" || { echo "SERVER_IP must be a public IPv4 address" >&2; exit 1; }
valid_port "$AWG_PORT" || { echo "Invalid AWG_PORT" >&2; exit 1; }
valid_port "$HYSTERIA_PORT" || { echo "Invalid HYSTERIA_PORT" >&2; exit 1; }
valid_port "$NAIVE_PORT" || { echo "Invalid NAIVE_PORT" >&2; exit 1; }
[[ $AWG_PORT != "$HYSTERIA_PORT" ]] || { echo "AWG_PORT and HYSTERIA_PORT cannot share the same UDP port" >&2; exit 1; }
[[ $CLIENTS_UID =~ ^[0-9]+$ && $CLIENTS_GID =~ ^[0-9]+$ ]] || { echo "Invalid client file ownership" >&2; exit 1; }

mkdir -p "$TLS_DIR" "$SERVER_DIR" "$CLIENTS_DIR/qr"
chmod 700 "$DATA_DIR" "$TLS_DIR" "$SERVER_DIR"

if [[ ! -f $SECRETS_FILE ]]; then
    secrets_tmp=$(mktemp "$DATA_DIR/.secrets.XXXXXX")
    trap 'rm -f "${secrets_tmp:-}"' EXIT

    awg_server_private=$(awg genkey)
    awg_server_public=$(printf '%s' "$awg_server_private" | awg pubkey)
    awg_client_private=$(awg genkey)
    awg_client_public=$(printf '%s' "$awg_client_private" | awg pubkey)
    awg_preshared=$(awg genpsk)
    hysteria_password=$(openssl rand -hex 24)
    hysteria_obfs_password=$(openssl rand -hex 24)
    naive_username="vpn_$(openssl rand -hex 4)"
    naive_password=$(openssl rand -hex 24)

    awg_jc=$((4 + $(random_uint16) % 9))
    awg_jmin=$((20 + $(random_uint16) % 31))
    awg_jmax=$((80 + $(random_uint16) % 41))
    awg_h1=$(random_uint32)
    while :; do awg_h2=$(random_uint32); [[ $awg_h2 != "$awg_h1" ]] && break; done
    while :; do awg_h3=$(random_uint32); [[ $awg_h3 != "$awg_h1" && $awg_h3 != "$awg_h2" ]] && break; done
    while :; do awg_h4=$(random_uint32); [[ $awg_h4 != "$awg_h1" && $awg_h4 != "$awg_h2" && $awg_h4 != "$awg_h3" ]] && break; done

    cat > "$secrets_tmp" <<EOF
AWG_SERVER_PRIVATE=$awg_server_private
AWG_SERVER_PUBLIC=$awg_server_public
AWG_CLIENT_PRIVATE=$awg_client_private
AWG_CLIENT_PUBLIC=$awg_client_public
AWG_PRESHARED=$awg_preshared
AWG_JC=$awg_jc
AWG_JMIN=$awg_jmin
AWG_JMAX=$awg_jmax
AWG_H1=$awg_h1
AWG_H2=$awg_h2
AWG_H3=$awg_h3
AWG_H4=$awg_h4
HYSTERIA_PASSWORD=$hysteria_password
HYSTERIA_OBFS_PASSWORD=$hysteria_obfs_password
NAIVE_USERNAME=$naive_username
NAIVE_PASSWORD=$naive_password
EOF
    chmod 600 "$secrets_tmp"
    mv "$secrets_tmp" "$SECRETS_FILE"
    trap - EXIT
fi

# shellcheck source=/dev/null
source "$SECRETS_FILE"

required_secrets=(
    AWG_SERVER_PRIVATE AWG_SERVER_PUBLIC AWG_CLIENT_PRIVATE AWG_CLIENT_PUBLIC
    AWG_PRESHARED AWG_JC AWG_JMIN AWG_JMAX AWG_H1 AWG_H2 AWG_H3 AWG_H4
    HYSTERIA_PASSWORD HYSTERIA_OBFS_PASSWORD NAIVE_USERNAME NAIVE_PASSWORD
)
for name in "${required_secrets[@]}"; do
    [[ -n ${!name:-} ]] || { echo "Missing value $name in $SECRETS_FILE" >&2; exit 1; }
done

if [[ ! -f $TLS_DIR/ca.crt || ! -f $TLS_DIR/ca.key ]]; then
    openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
        -keyout "$TLS_DIR/ca.key" -out "$TLS_DIR/ca.crt" \
        -subj "/CN=my-vpn-config local CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1
fi

if [[ ! -f $TLS_DIR/server.crt || ! -f $TLS_DIR/server.key || ! -f $TLS_DIR/server.ip ]] \
    || [[ $(cat "$TLS_DIR/server.ip" 2>/dev/null || true) != "$SERVER_IP" ]]; then
    openssl req -newkey rsa:2048 -nodes -sha256 \
        -keyout "$TLS_DIR/server.key" -out "$TLS_DIR/server.csr" \
        -subj "/CN=$SERVER_IP" >/dev/null 2>&1
    cat > "$TLS_DIR/server.ext" <<EOF
subjectAltName=IP:$SERVER_IP
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
    openssl x509 -req -sha256 -days 825 \
        -in "$TLS_DIR/server.csr" -CA "$TLS_DIR/ca.crt" -CAkey "$TLS_DIR/ca.key" \
        -set_serial "0x$(openssl rand -hex 16)" \
        -out "$TLS_DIR/server.crt" -extfile "$TLS_DIR/server.ext" >/dev/null 2>&1
    printf '%s\n' "$SERVER_IP" > "$TLS_DIR/server.ip"
    rm -f "$TLS_DIR/server.csr"
fi

TLS_FINGERPRINT=$(openssl x509 -in "$TLS_DIR/server.crt" -noout -fingerprint -sha256 | cut -d= -f2)
[[ -n $TLS_FINGERPRINT ]] || { echo "Could not calculate TLS fingerprint" >&2; exit 1; }

cat > "$SERVER_DIR/awg0.conf" <<EOF
[Interface]
PrivateKey = $AWG_SERVER_PRIVATE
ListenPort = $AWG_PORT
Jc = $AWG_JC
Jmin = $AWG_JMIN
Jmax = $AWG_JMAX
S1 = 0
S2 = 0
S3 = 0
S4 = 0
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4

[Peer]
PublicKey = $AWG_CLIENT_PUBLIC
PresharedKey = $AWG_PRESHARED
AllowedIPs = 10.66.66.2/32
EOF

cat > "$CLIENTS_DIR/amneziawg-client.conf" <<EOF
[Interface]
PrivateKey = $AWG_CLIENT_PRIVATE
Address = 10.66.66.2/24
DNS = 1.1.1.1, 1.0.0.1
MTU = 1420
Jc = $AWG_JC
Jmin = $AWG_JMIN
Jmax = $AWG_JMAX
S1 = 0
S2 = 0
S3 = 0
S4 = 0
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4

[Peer]
PublicKey = $AWG_SERVER_PUBLIC
PresharedKey = $AWG_PRESHARED
AllowedIPs = 0.0.0.0/0
Endpoint = $SERVER_IP:$AWG_PORT
PersistentKeepalive = 25
EOF

cat > "$SERVER_DIR/hysteria.yaml" <<EOF
listen: 0.0.0.0:$HYSTERIA_PORT
tls:
  cert: $DATA_DIR/tls/server.crt
  key: $DATA_DIR/tls/server.key
  sniGuard: disable
auth:
  type: password
  password: $HYSTERIA_PASSWORD
obfs:
  type: salamander
  salamander:
    password: $HYSTERIA_OBFS_PASSWORD
masquerade:
  type: proxy
  proxy:
    url: https://news.ycombinator.com/
    rewriteHost: true
EOF

cat > "$CLIENTS_DIR/hysteria2-client.yaml" <<EOF
server: $SERVER_IP:$HYSTERIA_PORT
auth: $HYSTERIA_PASSWORD
tls:
  insecure: true
  pinSHA256: $TLS_FINGERPRINT
obfs:
  type: salamander
  salamander:
    password: $HYSTERIA_OBFS_PASSWORD
socks5:
  listen: 127.0.0.1:10808
http:
  listen: 127.0.0.1:18080
EOF

HYSTERIA_URI="hysteria2://${HYSTERIA_PASSWORD}@${SERVER_IP}:${HYSTERIA_PORT}/?insecure=1&pinSHA256=${TLS_FINGERPRINT}&obfs=salamander&obfs-password=${HYSTERIA_OBFS_PASSWORD}#my-vpn-config"
printf '%s\n' "$HYSTERIA_URI" > "$CLIENTS_DIR/hysteria2-uri.txt"

cat > "$SERVER_DIR/Caddyfile" <<EOF
{
	order forward_proxy before file_server
	admin off
	auto_https disable_redirects
	log {
		exclude http.log.error
	}
	servers {
		protocols h1 h2
	}
}

:$NAIVE_PORT {
	tls $DATA_DIR/tls/server.crt $DATA_DIR/tls/server.key
	encode
	forward_proxy {
		basic_auth $NAIVE_USERNAME $NAIVE_PASSWORD
		hide_ip
		hide_via
		probe_resistance
	}
	file_server {
		root /usr/share/my-vpn-config/html
	}
}
EOF

NAIVE_URL="https://${NAIVE_USERNAME}:${NAIVE_PASSWORD}@${SERVER_IP}:${NAIVE_PORT}"
NAIVE_URI="naive+https://${NAIVE_USERNAME}:${NAIVE_PASSWORD}@${SERVER_IP}:${NAIVE_PORT}?padding=1&insecure=1#my-vpn-config"
printf '%s\n' "$NAIVE_URI" > "$CLIENTS_DIR/naiveproxy-uri.txt"
cp "$TLS_DIR/ca.crt" "$CLIENTS_DIR/naive-ca.crt"

cat > "$CLIENTS_DIR/naiveproxy-client.json" <<EOF
{
  "listen": "socks://127.0.0.1:1080",
  "proxy": "$NAIVE_URL"
}
EOF

cat > "$CLIENTS_DIR/naiveproxy-client.txt" <<EOF
NaiveProxy server: $SERVER_IP:$NAIVE_PORT
Username: $NAIVE_USERNAME
Password: $NAIVE_PASSWORD
Mobile URI: $NAIVE_URI

Official desktop client:
1. Download the current NaiveProxy client from https://github.com/klzgrad/naiveproxy/releases
2. Keep naiveproxy-client.json and naive-ca.crt in the same directory.
3. Linux/macOS: SSL_CERT_FILE="\$PWD/naive-ca.crt" ./naive ./naiveproxy-client.json
4. The local SOCKS5 proxy will listen on 127.0.0.1:1080.

The mobile URI uses insecure=1 because client QR formats do not have a common CA-pinning field.
Prefer importing naive-ca.crt as a trusted CA when your client supports it.
EOF

cat > "$CLIENTS_DIR/credentials.txt" <<EOF
Server IPv4: $SERVER_IP

AmneziaWG UDP port: $AWG_PORT
Client config: amneziawg-client.conf

Hysteria2 UDP port: $HYSTERIA_PORT
Password: $HYSTERIA_PASSWORD
Obfuscation password: $HYSTERIA_OBFS_PASSWORD
TLS pin SHA256: $TLS_FINGERPRINT
URI: $HYSTERIA_URI

NaiveProxy TCP port: $NAIVE_PORT
Username: $NAIVE_USERNAME
Password: $NAIVE_PASSWORD
URI: $NAIVE_URI
EOF

cat > "$CLIENTS_DIR/README.txt" <<EOF
These files contain private connection credentials. Do not publish them.

qr/amneziawg.png  - full AmneziaWG client profile
qr/hysteria2.png  - Hysteria2 share URI with certificate pinning
qr/naiveproxy.png - NaiveProxy mobile share URI

The Hysteria2 URI disables CA verification but pins the exact server certificate.
The NaiveProxy mobile URI uses insecure=1 for client compatibility; see naiveproxy-client.txt.
EOF

qrencode -o "$CLIENTS_DIR/qr/amneziawg.png" -l M -s 6 -m 2 < "$CLIENTS_DIR/amneziawg-client.conf"
qrencode -o "$CLIENTS_DIR/qr/hysteria2.png" -l M -s 6 -m 2 < "$CLIENTS_DIR/hysteria2-uri.txt"
qrencode -o "$CLIENTS_DIR/qr/naiveproxy.png" -l M -s 6 -m 2 < "$CLIENTS_DIR/naiveproxy-uri.txt"

chmod 600 "$DATA_DIR/secrets.env" "$TLS_DIR"/*.key "$TLS_DIR"/*.crt "$SERVER_DIR"/*
find "$CLIENTS_DIR" -type d -exec chmod 700 {} +
find "$CLIENTS_DIR" -type f -exec chmod 600 {} +
chown -R "$CLIENTS_UID:$CLIENTS_GID" "$CLIENTS_DIR"

caddy validate --config "$SERVER_DIR/Caddyfile" --adapter caddyfile >/dev/null

echo "Configuration and client QR codes are ready."
