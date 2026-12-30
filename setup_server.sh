#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# CS2 Dedicated Ping Reducer - Turkey VPS Setup & Kernel Optimization Script
# Supports: Ubuntu 22.04 / 24.04 & Debian 12 (x86_64)
# Stack: Gaming Sysctl (BBR + fq + UDP Buffers) + AmneziaWG/WireGuard
#        + UDPspeeder (FEC Anti-Loss) + udp2raw (FakeTCP Anti-DPI)
# ==============================================================================

if [[ $EUID -ne 0 ]]; then
  echo "[!] Please run this script as root: sudo bash setup_server.sh"
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

OPTIMIZE_ONLY="false"
if [[ "${1:-}" == "--optimize-only" ]]; then
  OPTIMIZE_ONLY="true"
fi

AWG_PORT="${AWG_PORT:-41820}"
FEC_PORT="${FEC_PORT:-4096}"
RAW_PORT="${RAW_PORT:-443}"
WG_MTU="${WG_MTU:-1360}"
FEC_RATIO="${FEC_RATIO:-10:2}"
TUN_SUBNET="10.88.0.0/24"
SERVER_TUN_IP="10.88.0.1"
CLIENT_TUN_IP="10.88.0.2"
WORKDIR="/opt/cs2-tunnel"
OUT_JSON="/root/cs2-client-config.json"
OUT_CONF="/root/cs2-awg-client.conf"

mkdir -p "$WORKDIR"

echo "============================================================"
echo " [1/7] Detecting server network & OS..."
echo "============================================================"
DEFAULT_IFACE="$(ip route show default | awk '/default/ {print $5; exit}')"
PUBLIC_IP="$(curl -4 -fsS --max-time 5 https://api.ipify.org || curl -4 -fsS --max-time 5 https://ifconfig.me || hostname -I | awk '{print $1}')"
SSH_PORT="$(ss -tlnp 2>/dev/null | awk '/sshd/ {print $4}' | sed -n 's/.*:\([0-9]*\)$/\1/p' | head -n1)"
SSH_PORT="${SSH_PORT:-22}"

echo "  -> Interface : ${DEFAULT_IFACE}"
echo "  -> Public IP : ${PUBLIC_IP}"
echo "  -> SSH Port  : ${SSH_PORT}"

echo "============================================================"
echo " [2/7] Installing prerequisites..."
echo "============================================================"
apt-get update -y
apt-get install -y \
  curl wget git unzip tar jq iproute2 iptables nftables \
  mtr-tiny iperf3 ethtool ufw ca-certificates gnupg \
  wireguard-tools openssl net-tools htop

echo "============================================================"
echo " [3/7] Applying CS2 Low-Latency Gaming Kernel Tuning..."
echo "============================================================"
modprobe nf_conntrack >/dev/null 2>&1 || true
modprobe tcp_bbr >/dev/null 2>&1 || true

cat <<'EOF' > /etc/sysctl.d/99-cs2-gaming.conf
# Routing / Forwarding
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv4.conf.all.src_valid_mark = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0

# Low bufferbloat congestion control
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Large UDP buffers for game packets & FEC bursts
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 524288
net.core.wmem_default = 524288
net.core.optmem_max = 65536
net.ipv4.udp_rmem_min = 32768
net.ipv4.udp_wmem_min = 32768
net.ipv4.udp_mem = 65536 131072 262144

# NIC queue / low-latency polling tuning
net.core.netdev_max_backlog = 32768
net.core.somaxconn = 8192
net.core.busy_read = 50
net.core.busy_poll = 50

# Keep connections hot & avoid slow start / bufferbloat
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_local_port_range = 10240 65535

# Conntrack headroom
net.netfilter.nf_conntrack_max = 262144
EOF

sysctl --system >/dev/null 2>&1 || true

# Reduce micro-jitter on primary NIC if supported
ethtool -K "$DEFAULT_IFACE" gro off gso off tso off >/dev/null 2>&1 || true

cat <<'EOF' > /etc/security/limits.d/99-cs2-gaming.conf
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF

echo "  -> Congestion control: $(sysctl -n net.ipv4.tcp_congestion_control)"
echo "  -> Default qdisc     : $(sysctl -n net.core.default_qdisc)"

if [[ "$OPTIMIZE_ONLY" == "true" ]]; then
  echo "  -> [--optimize-only] Keeping existing keys and updating service tuning..."
  if [[ -f /etc/systemd/system/cs2-udpspeeder.service ]]; then
    sed -i 's|--timeout 1 -k|--timeout 1 --queue-len 200 --mtu 1250 -k|g' /etc/systemd/system/cs2-udpspeeder.service
    if ! grep -q '^Nice=' /etc/systemd/system/cs2-udpspeeder.service; then
      sed -i '/^\[Service\]/a Nice=-10' /etc/systemd/system/cs2-udpspeeder.service
    fi
  fi
  if [[ -f /etc/systemd/system/cs2-udp2raw.service ]]; then
    if ! grep -q -- '--fix-gro' /etc/systemd/system/cs2-udp2raw.service; then
      sed -i 's|--raw-mode faketcp -a|--raw-mode faketcp -a --fix-gro|g' /etc/systemd/system/cs2-udp2raw.service
    fi
    if ! grep -q '^Nice=' /etc/systemd/system/cs2-udp2raw.service; then
      sed -i '/^\[Service\]/a Nice=-10' /etc/systemd/system/cs2-udp2raw.service
    fi
  fi
  systemctl daemon-reload
  systemctl restart cs2-udpspeeder.service 2>/dev/null || true
  systemctl restart cs2-udp2raw.service 2>/dev/null || true
  echo "  -> [OK] Server kernel & service optimization applied without changing keys!"
  exit 0
fi

echo "============================================================"
echo " [4/7] Installing AmneziaWG (with WireGuard fallback)..."
echo "============================================================"
USE_AWG="false"
if command -v add-apt-repository >/dev/null 2>&1 || apt-get install -y software-properties-common; then
  if grep -qi "ubuntu" /etc/os-release; then
    if add-apt-repository -y ppa:amnezia/ppa >/dev/null 2>&1; then
      apt-get update -y >/dev/null 2>&1 || true
      if apt-get install -y amneziawg amneziawg-tools >/dev/null 2>&1; then
        USE_AWG="true"
      fi
    fi
  fi
fi

# Generate AmneziaWG obfuscation params (randomized per server)
JC=$(( (RANDOM % 4) + 3 ))
JMIN=40
JMAX=120
S1=$(( (RANDOM % 50) + 15 ))
S2=$(( (RANDOM % 50) + 25 ))
H1=$(( RANDOM * 32768 + RANDOM + 100000 ))
H2=$(( RANDOM * 32768 + RANDOM + 200000 ))
H3=$(( RANDOM * 32768 + RANDOM + 300000 ))
H4=$(( RANDOM * 32768 + RANDOM + 400000 ))

# Generate keypair using awg if available, else wg
KEY_BIN="wg"
IFACE_NAME="wg0"
CFG_DIR="/etc/wireguard"
if [[ "$USE_AWG" == "true" ]] && command -v awg >/dev/null 2>&1; then
  KEY_BIN="awg"
  IFACE_NAME="awg0"
  CFG_DIR="/etc/amnezia/amneziawg"
  echo "  -> AmneziaWG installed successfully!"
else
  echo "  -> Using WireGuard kernel engine (awg obfuscation params exported for client)."
fi

mkdir -p "$CFG_DIR"
umask 077
SERVER_PRIV="$($KEY_BIN genkey)"
SERVER_PUB="$(printf '%s' "$SERVER_PRIV" | $KEY_BIN pubkey)"
CLIENT_PRIV="$($KEY_BIN genkey)"
CLIENT_PUB="$(printf '%s' "$CLIENT_PRIV" | $KEY_BIN pubkey)"
PSK="$($KEY_BIN genpsk)"

TUNNEL_PASS="$(openssl rand -base64 24 | tr -d '/+=')"
FEC_PASS="$(openssl rand -base64 18 | tr -d '/+=')"

cat <<EOF > "${CFG_DIR}/${IFACE_NAME}.conf"
[Interface]
Address = ${SERVER_TUN_IP}/24
ListenPort = ${AWG_PORT}
PrivateKey = ${SERVER_PRIV}
MTU = ${WG_MTU}
$(if [[ "$USE_AWG" == "true" ]]; then cat <<AWG_PARAMS
Jc = ${JC}
Jmin = ${JMIN}
Jmax = ${JMAX}
S1 = ${S1}
S2 = ${S2}
H1 = ${H1}
H2 = ${H2}
H3 = ${H3}
H4 = ${H4}
AWG_PARAMS
fi)
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -j ACCEPT; iptables -t nat -A POSTROUTING -s ${TUN_SUBNET} -o ${DEFAULT_IFACE} -j MASQUERADE; iptables -t mangle -A FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -t mangle -A FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; iptables -t nat -D POSTROUTING -s ${TUN_SUBNET} -o ${DEFAULT_IFACE} -j MASQUERADE; iptables -t mangle -D FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -t mangle -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

[Peer]
PublicKey = ${CLIENT_PUB}
PresharedKey = ${PSK}
AllowedIPs = ${CLIENT_TUN_IP}/32
EOF

chmod 600 "${CFG_DIR}/${IFACE_NAME}.conf"

if [[ "$USE_AWG" == "true" ]]; then
  systemctl enable --now "awg-quick@${IFACE_NAME}" || true
else
  systemctl enable --now "wg-quick@${IFACE_NAME}" || true
fi

echo "============================================================"
echo " [5/7] Installing UDPspeeder (FEC Anti-Loss) & udp2raw..."
echo "============================================================"
install_udpspeeder() {
  local tmp="/tmp/udpspeeder_dl"
  rm -rf "$tmp" && mkdir -p "$tmp"
  local url
  url="$(curl -fsSL https://api.github.com/repos/wangyu-/UDPspeeder/releases/latest \
    | jq -r '.assets[] | select(.name=="speederv2_binaries.tar.gz") | .browser_download_url' | head -n1)" || true
  if [[ -n "${url:-}" ]]; then
    curl -fsSL "$url" -o "$tmp/speederv2.tar.gz"
    tar -xzf "$tmp/speederv2.tar.gz" -C "$tmp"
    install -m 755 "$tmp/speederv2_amd64" /usr/local/bin/speederv2
    echo "  -> Installed UDPspeeder: /usr/local/bin/speederv2"
  else
    echo "  -> [WARN] Could not auto-download UDPspeeder (GitHub unreachable)."
  fi
  rm -rf "$tmp"
}

install_udp2raw() {
  local tmp="/tmp/udp2raw_dl"
  rm -rf "$tmp" && mkdir -p "$tmp"
  local url
  url="$(curl -fsSL https://api.github.com/repos/wangyu-/udp2raw/releases/latest \
    | jq -r '.assets[] | select(.name=="udp2raw_binaries.tar.gz") | .browser_download_url' | head -n1)" || true
  if [[ -n "${url:-}" ]]; then
    curl -fsSL "$url" -o "$tmp/udp2raw.tar.gz"
    tar -xzf "$tmp/udp2raw.tar.gz" -C "$tmp"
    install -m 755 "$tmp/udp2raw_amd64" /usr/local/bin/udp2raw
    echo "  -> Installed udp2raw: /usr/local/bin/udp2raw"
  else
    echo "  -> [WARN] Could not auto-download udp2raw (GitHub unreachable)."
  fi
  rm -rf "$tmp"
}

install_udpspeeder
install_udp2raw

if [[ -x /usr/local/bin/speederv2 ]]; then
  cat <<EOF > /etc/systemd/system/cs2-udpspeeder.service
[Unit]
Description=CS2 UDPspeeder FEC Anti-Packet-Loss Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Nice=-10
ExecStart=/usr/local/bin/speederv2 -s -l 0.0.0.0:${FEC_PORT} -r 127.0.0.1:${AWG_PORT} -f ${FEC_RATIO} --mode 0 --timeout 1 --queue-len 200 --mtu 1250 -k "${FEC_PASS}"
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now cs2-udpspeeder.service
fi

if [[ -x /usr/local/bin/udp2raw ]]; then
  cat <<EOF > /etc/systemd/system/cs2-udp2raw.service
[Unit]
Description=CS2 udp2raw FakeTCP Anti-DPI Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Nice=-10
ExecStart=/usr/local/bin/udp2raw -s -l 0.0.0.0:${RAW_PORT} -r 127.0.0.1:${AWG_PORT} -k "${TUNNEL_PASS}" --raw-mode faketcp -a --fix-gro --cipher-mode xor --auth-mode simple
Restart=always
RestartSec=2
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now cs2-udp2raw.service
fi

echo "============================================================"
echo " [6/7] Configuring Firewall (UFW)..."
echo "============================================================"
ufw allow "${SSH_PORT}/tcp" >/dev/null
ufw allow "${AWG_PORT}/udp" >/dev/null
ufw allow "${FEC_PORT}/udp" >/dev/null
ufw allow "${RAW_PORT}/tcp" >/dev/null
ufw --force enable >/dev/null || true

echo "============================================================"
echo " [7/7] Generating Client Config for CS2 Ping Reducer App..."
echo "============================================================"
cat <<EOF > "$OUT_CONF"
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${CLIENT_TUN_IP}/32
DNS = 1.1.1.1, 8.8.8.8
MTU = 1320
$(if [[ "$USE_AWG" == "true" ]]; then cat <<AWG_C
Jc = ${JC}
Jmin = ${JMIN}
Jmax = ${JMAX}
S1 = ${S1}
S2 = ${S2}
H1 = ${H1}
H2 = ${H2}
H3 = ${H3}
H4 = ${H4}
AWG_C
fi)

[Peer]
PublicKey = ${SERVER_PUB}
PresharedKey = ${PSK}
Endpoint = ${PUBLIC_IP}:${AWG_PORT}
AllowedIPs = 155.133.224.0/19, 162.254.192.0/21, 185.25.180.0/22, 192.69.96.0/22, 205.196.6.0/24, 208.64.200.0/22, 208.78.164.0/22, 146.66.152.0/21, 103.10.124.0/23, 103.28.54.0/23
PersistentKeepalive = 15
EOF

chmod 600 "$OUT_CONF"

cat <<EOF > "$OUT_JSON"
{
  "name": "Turkey VPS (${PUBLIC_IP})",
  "engine": "$(if [[ "$USE_AWG" == "true" ]]; then echo "amneziawg"; else echo "wireguard"; fi)",
  "server_ip": "${PUBLIC_IP}",
  "awg_port": ${AWG_PORT},
  "fec_port": ${FEC_PORT},
  "raw_port": ${RAW_PORT},
  "mtu": ${WG_MTU},
  "fec_ratio": "${FEC_RATIO}",
  "tunnel_ip": "${CLIENT_TUN_IP}/32",
  "server_public_key": "${SERVER_PUB}",
  "client_private_key": "${CLIENT_PRIV}",
  "preshared_key": "${PSK}",
  "fec_key": "${FEC_PASS}",
  "raw_key": "${TUNNEL_PASS}",
  "awg_params": {
    "jc": ${JC},
    "jmin": ${JMIN},
    "jmax": ${JMAX},
    "s1": ${S1},
    "s2": ${S2},
    "h1": ${H1},
    "h2": ${H2},
    "h3": ${H3},
    "h4": ${H4}
  },
  "cs2_allowed_ips": [
    "${SERVER_TUN_IP}/32",
    "155.133.224.0/19",
    "162.254.192.0/21",
    "185.25.180.0/22",
    "192.69.96.0/22",
    "205.196.6.0/24",
    "208.64.200.0/22",
    "208.78.164.0/22",
    "146.66.152.0/21",
    "103.10.124.0/23",
    "103.28.54.0/23"
  ]
}
EOF

chmod 600 "$OUT_JSON"

echo ""
echo "============================================================"
echo " DONE! Turkey CS2 Ping Reducer Server is ready."
echo "============================================================"
echo " Client JSON (import into Desktop App): ${OUT_JSON}"
echo " Client AWG/WG Config                 : ${OUT_CONF}"
echo " Ports: AWG=${AWG_PORT}/udp | FEC=${FEC_PORT}/udp | FakeTCP=${RAW_PORT}/tcp"
echo "------------------------------------------------------------"
echo " Copy the JSON below into the Desktop App -> Settings -> Import:"
cat "$OUT_JSON"
echo "============================================================"
