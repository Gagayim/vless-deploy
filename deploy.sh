#!/usr/bin/env bash
# VLESS REALITY deployment, Ubuntu 22.04 / 24.04 LTS
# Usage: sudo bash deploy.sh [public-ipv4] [port] [node-name]
# Optional: ENABLE_BBR=0. Default node name is the public IPv4.
set -Eeuo pipefail
umask 077

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
trap 'printf "[ERROR] Installation failed at line %s\n" "$LINENO" >&2' ERR

[[ $EUID -eq 0 ]] || die 'Please run with sudo.'
source /etc/os-release
[[ ${ID:-} == ubuntu ]] || die 'Ubuntu required.'
[[ ${VERSION_ID:-} == 22.04 || ${VERSION_ID:-} == 24.04 ]] || die 'Ubuntu 22.04 or 24.04 required.'
command -v systemctl >/dev/null || die 'systemd required.'
command -v ss >/dev/null || die 'ss (iproute2) required.'

PORT="${2:-443}"
SNI=www.cloudflare.com
RUN_USER=eisa-singbox
OUTPUT=/root/eisa-node
[[ $PORT =~ ^[0-9]{1,5}$ ]] || die 'Invalid port.'
PORT=$((10#$PORT))
(( PORT >= 1 && PORT <= 65535 )) || die 'Invalid port.'

if command -v sing-box >/dev/null 2>&1 || [[ -e /etc/sing-box/config.json ]] || [[ -e /etc/systemd/system/sing-box.service.d/eisa.conf ]]; then
    die 'Existing sing-box configuration detected; no changes made.'
fi
[[ ! -e $OUTPUT ]] || die 'Existing output directory detected; no changes made.'
[[ -z $(ss -H -ltn "sport = :$PORT") ]] || die "TCP port $PORT is already in use."
if getent passwd "$RUN_USER" >/dev/null || getent group "$RUN_USER" >/dev/null; then
    die 'Service account already exists; no changes made.'
fi

export DEBIAN_FRONTEND=noninteractive
printf '[1/8] Installing dependencies...\n'
apt-get update
apt-get install -y --no-install-recommends curl ca-certificates openssl python3

printf '[2/8] Detecting public IPv4...\n'
PUBLIC_IP="${1:-}"
if [[ -z $PUBLIC_IP ]]; then
    PUBLIC_IP="$(curl -4fsS --connect-timeout 5 --max-time 10 https://api.ipify.org || true)"
    [[ -n $PUBLIC_IP ]] || die 'Public IP detection failed; supply the IPv4 as the first argument.'
fi
python3 - "$PUBLIC_IP" <<'PY'
import ipaddress
import sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
    if not ip.is_global or ip.is_multicast or ip.is_reserved:
        raise ValueError()
except ValueError:
    sys.exit('Invalid public unicast IPv4 address')
PY
NODE_NAME="${3:-$PUBLIC_IP}"
[[ $NODE_NAME =~ ^[A-Za-z0-9._-]+$ ]] || die 'Node name must use letters, digits, dots, underscores or hyphens.'
printf 'Public IP: %s\nPort: %s\nNode: %s\n' "$PUBLIC_IP" "$PORT" "$NODE_NAME"

printf '[3/8] Installing sing-box from official APT repository...\n'
install -d -m 0755 /etc/apt/keyrings
if [[ ! -e /etc/apt/keyrings/sagernet.asc ]]; then
    curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
    chmod 644 /etc/apt/keyrings/sagernet.asc
fi
if [[ ! -e /etc/apt/sources.list.d/sagernet.list && ! -e /etc/apt/sources.list.d/sagernet.sources ]]; then
    cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
    chmod 644 /etc/apt/sources.list.d/sagernet.sources
fi
apt-get update
apt-get install -y sing-box
systemctl stop sing-box
BIN="$(command -v sing-box)"
"$BIN" version

printf '[4/8] Generating credentials...\n'
UUID="$("$BIN" generate uuid)"
KEYPAIR="$("$BIN" generate reality-keypair)"
PRIVATE_KEY="$(printf '%s\n' "$KEYPAIR" | awk '/PrivateKey:/ {print $2}')"
PUBLIC_KEY="$(printf '%s\n' "$KEYPAIR" | awk '/PublicKey:/ {print $2}')"
SHORT_ID="$(openssl rand -hex 4)"
unset KEYPAIR
[[ $PRIVATE_KEY =~ ^[A-Za-z0-9_-]{43}$ ]] || die 'Private key generation failed.'
[[ $PUBLIC_KEY =~ ^[A-Za-z0-9_-]{43}$ ]] || die 'Public key generation failed.'
[[ $UUID =~ ^[0-9a-fA-F-]{36}$ ]] || die 'UUID generation failed.'

groupadd --system "$RUN_USER"
useradd --system --gid "$RUN_USER" --home-dir /var/lib/sing-box --no-create-home --shell /usr/sbin/nologin "$RUN_USER"
install -d -m 0750 -o root -g "$RUN_USER" /etc/sing-box
if [[ -f /etc/sing-box/config.json ]]; then
    install -m 0600 /etc/sing-box/config.json /root/sing-box-package-config.original
fi

printf '[5/8] Creating configuration...\n'
cat > /etc/sing-box/config.json <<EOF
{
  "log": {"level": "warn", "timestamp": true},
  "dns": {
    "servers": [{"type": "local", "tag": "local"}],
    "final": "local"
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "0.0.0.0",
      "listen_port": $PORT,
      "users": [{"name": "admin", "uuid": "$UUID", "flow": "xtls-rprx-vision"}],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": {"server": "$SNI", "server_port": 443},
          "private_key": "$PRIVATE_KEY",
          "short_id": ["$SHORT_ID"]
        }
      }
    }
  ],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {
    "default_domain_resolver": "local",
    "rules": [
      {"action": "resolve", "server": "local"},
      {"ip_is_private": true, "action": "reject"},
      {"ip_cidr": ["169.254.0.0/16", "100.64.0.0/10", "$PUBLIC_IP/32"], "action": "reject"}
    ],
    "final": "direct"
  }
}
EOF
unset PRIVATE_KEY
chown root:"$RUN_USER" /etc/sing-box/config.json
chmod 640 /etc/sing-box/config.json

install -d -m 0755 /etc/systemd/system/sing-box.service.d
cat > /etc/systemd/system/sing-box.service.d/eisa.conf <<EOF
[Service]
User=$RUN_USER
Group=$RUN_USER
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
StateDirectory=sing-box
ExecStart=
ExecStart=$BIN -D /var/lib/sing-box -c /etc/sing-box/config.json run
EOF
chmod 644 /etc/systemd/system/sing-box.service.d/eisa.conf

printf '[6/8] Validating and starting service...\n'
runuser -u "$RUN_USER" -- "$BIN" check -c /etc/sing-box/config.json
systemctl daemon-reload
systemctl start sing-box
for i in {1..10}; do
    if systemctl is-active --quiet sing-box && [[ $(ss -H -ltnp "sport = :$PORT") == *sing-box* ]]; then break; fi
    sleep 1
done
systemctl is-active --quiet sing-box || die 'Service failed to start. Check journalctl -u sing-box.'
[[ $(ss -H -ltnp "sport = :$PORT") == *sing-box* ]] || die 'Listening port not detected.'
systemctl enable sing-box

printf '[7/8] Checking BBR support...\n'
if [[ ${ENABLE_BBR:-1} == 1 ]]; then
    modprobe tcp_bbr 2>/dev/null || true
    if sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
        if [[ ! -e /etc/sysctl.d/99-eisa-bbr.conf ]]; then
            cat > /etc/sysctl.d/99-eisa-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
            chmod 644 /etc/sysctl.d/99-eisa-bbr.conf
            sysctl -p /etc/sysctl.d/99-eisa-bbr.conf || printf '[WARN] BBR configuration incomplete.\n' >&2
        fi
    else
        printf '[WARN] BBR unavailable. Skipping.\n' >&2
    fi
fi

printf '[8/8] Generating client configuration...\n'
install -d -m 0700 "$OUTPUT"
VLESS_LINK="vless://${UUID}@${PUBLIC_IP}:${PORT}?type=tcp&security=reality&encryption=none&flow=xtls-rprx-vision&pbk=${PUBLIC_KEY}&fp=chrome&sni=${SNI}&sid=${SHORT_ID}#${NODE_NAME}"
printf '%s\n' "$VLESS_LINK" > "$OUTPUT/vless.txt"
cat > "$OUTPUT/clash-verge.yaml" <<EOF
# Generated profile for Clash Verge Rev / Mihomo
ipv6: false
allow-lan: false
mode: rule
proxies:
  - name: "$NODE_NAME"
    type: vless
    server: "$PUBLIC_IP"
    port: $PORT
    uuid: "$UUID"
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: "$SNI"
    client-fingerprint: chrome
    skip-cert-verify: false
    reality-opts:
      public-key: "$PUBLIC_KEY"
      short-id: "$SHORT_ID"
proxy-groups:
  - name: "Proxy"
    type: select
    proxies:
      - "$NODE_NAME"
      - DIRECT
rules:
  - DOMAIN-SUFFIX,lan,DIRECT
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - MATCH,Proxy
EOF
chmod 600 "$OUTPUT/vless.txt" "$OUTPUT/clash-verge.yaml"
printf '\n========== LOCAL DEPLOYMENT SUCCESSFUL ==========\n'
printf 'Node: %s\nServer: %s\nPort: %s\n' "$NODE_NAME" "$PUBLIC_IP" "$PORT"
printf '\n========== Shadowrocket VLESS Link ==========\n%s\n' "$VLESS_LINK"
printf '\n========== Clash Verge YAML ==========\n'
cat "$OUTPUT/clash-verge.yaml"
printf '\nSaved: %s/vless.txt\nSaved: %s/clash-verge.yaml\n' "$OUTPUT" "$OUTPUT"
printf 'Allow TCP %s in the cloud firewall and local firewall as needed.\n' "$PORT"
printf 'External connection and performance still need testing.\n'
printf 'Keep generated credentials and client profiles private.\n'
