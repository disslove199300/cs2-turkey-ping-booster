#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# CS2 Turkey VPS - Dedicated Server Optimizer & Route Diagnostic Tool
# Safe to re-run on an existing server (keeps all existing keys intact!)
# ==============================================================================

if [[ $EUID -ne 0 ]]; then
  echo "[!] Run as root: sudo bash optimize_server.sh"
  exit 1
fi

FEC_RATIO="${FEC_RATIO:-5:2}"
WG_MTU="${WG_MTU:-1320}"
FEC_MTU="${FEC_MTU:-1220}"
AWG_PORT="${AWG_PORT:-41820}"
FEC_PORT="${FEC_PORT:-4096}"
RAW_PORT="${RAW_PORT:-443}"

DEFAULT_IFACE="$(ip route show default | awk '/default/ {print $5; exit}')"
PUBLIC_IP="$(curl -4 -fsS --max-time 4 https://api.ipify.org || hostname -I | awk '{print $1}')"

IFACE_NAME="wg0"
CFG_FILE="/etc/wireguard/wg0.conf"
SERVICE_WG="wg-quick@wg0"
if [[ -f /etc/amnezia/amneziawg/awg0.conf ]]; then
  IFACE_NAME="awg0"
  CFG_FILE="/etc/amnezia/amneziawg/awg0.conf"
  SERVICE_WG="awg-quick@awg0"
fi

echo "============================================================"
echo " CS2 Turkey VPS Dedicated Optimizer"
echo " IP: ${PUBLIC_IP} | NIC: ${DEFAULT_IFACE} | Tunnel: ${IFACE_NAME}"
echo " Target FEC: ${FEC_RATIO} | Tunnel MTU: ${WG_MTU} | FEC MTU: ${FEC_MTU}"
echo "============================================================"

echo ""
echo "[1/5] Diagnosing Turkey VPS -> Valve EU routes (before tuning)..."
test_ping() {
  local name="$1"
  local host="$2"
  local out
  out="$(ping -n -c 10 -i 0.15 -W 1 "$host" 2>/dev/null || true)"
  local loss rtt
  loss="$(echo "$out" | sed -n 's/.* \([0-9.]*%\) packet loss.*/\1/p' | head -n1)"
  rtt="$(echo "$out" | sed -n 's/.*= \([0-9./]*\) ms.*/\1/p' | head -n1)"
  printf "  %-24s | Loss: %-6s | min/avg/max/mdev: %s ms\n" "$name" "${loss:-100%}" "${rtt:-TIMEOUT}"
}

test_ping "Valve Frankfurt (FRA)" "162.254.197.1"
test_ping "Valve Vienna (VIE)"    "146.66.155.1"
test_ping "Valve Warsaw (WAW)"    "155.133.230.1"
test_ping "Cloudflare (1.1.1.1)"  "1.1.1.1"

echo ""
echo "[2/5] Checking CPU / Memory / Current services..."
echo "  Loadavg : $(cat /proc/loadavg)"
echo "  Memory  : $(free -h | awk '/Mem:/ {print $3 " used / " $2 " total (" $7 " avail)"}')"
for svc in "$SERVICE_WG" cs2-udpspeeder.service cs2-udp2raw.service; do
  st="$(systemctl is-active "$svc" 2>/dev/null || echo "not-found")"
  echo "  Service : ${svc} -> ${st}"
done

echo ""
echo "[3/5] Applying extreme low-latency gaming sysctl & NIC tuning..."
modprobe nf_conntrack >/dev/null 2>&1 || true
modprobe tcp_bbr >/dev/null 2>&1 || true

cat <<'EOF' > /etc/sysctl.d/99-cs2-gaming.conf
# Routing & forwarding
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv4.conf.all.src_valid_mark = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0

# Congestion control & queue discipline (minimal bufferbloat)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Large UDP socket buffers for gaming bursts + FEC parity packets
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 524288
net.core.wmem_default = 524288
net.core.optmem_max = 65536
net.ipv4.udp_rmem_min = 32768
net.ipv4.udp_wmem_min = 32768
net.ipv4.udp_mem = 65536 131072 262144

# Fast NIC & socket polling
net.core.netdev_max_backlog = 32768
net.core.somaxconn = 8192
net.core.busy_read = 50
net.core.busy_poll = 50

# TCP / MTU stability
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

# Disable NIC offloading coalescing that adds micro-jitter on small UDP game packets
if command -v ethtool >/dev/null 2>&1 && [[ -n "$DEFAULT_IFACE" ]]; then
  ethtool -K "$DEFAULT_IFACE" gro off gso off tso off >/dev/null 2>&1 || true
fi

# Apply DSCP EF (46) priority QoS marking on forwarded UDP game packets
iptables -t mangle -C FORWARD -i "$IFACE_NAME" -p udp -j DSCP --set-dscp-class EF 2>/dev/null \
  || iptables -t mangle -A FORWARD -i "$IFACE_NAME" -p udp -j DSCP --set-dscp-class EF 2>/dev/null || true
iptables -t mangle -C FORWARD -o "$IFACE_NAME" -p udp -j DSCP --set-dscp-class EF 2>/dev/null \
  || iptables -t mangle -A FORWARD -o "$IFACE_NAME" -p udp -j DSCP --set-dscp-class EF 2>/dev/null || true

# Apply safe bidirectional TCPMSS clamp
iptables -t mangle -C FORWARD -i "$IFACE_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
  || iptables -t mangle -A FORWARD -i "$IFACE_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
iptables -t mangle -C FORWARD -o "$IFACE_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
  || iptables -t mangle -A FORWARD -o "$IFACE_NAME" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true

echo "  -> Congestion : $(sysctl -n net.ipv4.tcp_congestion_control) / qdisc: $(sysctl -n net.core.default_qdisc)"
echo "  -> UDP buffers: rmem_max=$(sysctl -n net.core.rmem_max) / wmem_max=$(sysctl -n net.core.wmem_max)"

echo ""
echo "[4/5] Tuning ${IFACE_NAME} MTU (${WG_MTU}), UDPspeeder (${FEC_RATIO}), and udp2raw..."
if [[ -f "$CFG_FILE" ]]; then
  if grep -q '^MTU[[:space:]]*=' "$CFG_FILE"; then
    sed -i "s|^MTU[[:space:]]*=.*|MTU = ${WG_MTU}|" "$CFG_FILE"
  else
    sed -i "/^\[Interface\]/a MTU = ${WG_MTU}" "$CFG_FILE"
  fi
  ip link set dev "$IFACE_NAME" mtu "$WG_MTU" txqueuelen 1000 2>/dev/null || true
  echo "  -> Updated ${CFG_FILE} MTU to ${WG_MTU} (keys preserved)"
fi

if [[ ! -x /usr/local/bin/speederv2 ]]; then
  echo "  -> /usr/local/bin/speederv2 not found; downloading latest UDPspeeder..."
  tmp_s="/tmp/udpspeeder_dl"
  rm -rf "$tmp_s" && mkdir -p "$tmp_s"
  s_url="$(curl -fsSL https://api.github.com/repos/wangyu-/UDPspeeder/releases/latest 2>/dev/null | jq -r '.assets[] | select(.name=="speederv2_binaries.tar.gz") | .browser_download_url' 2>/dev/null | head -n1 || true)"
  if [[ -z "$s_url" ]]; then
    s_url="https://github.com/wangyu-/UDPspeeder/releases/download/20261202.0/speederv2_amd64.tar.gz"
  fi
  if curl -fsSL "$s_url" -o "$tmp_s/speederv2.tar.gz"; then
    tar -xzf "$tmp_s/speederv2.tar.gz" -C "$tmp_s"
    s_bin="$(find "$tmp_s" -type f -name 'speederv2_amd64' | head -n1 || true)"
    if [[ -n "$s_bin" ]]; then
      install -m 755 "$s_bin" /usr/local/bin/speederv2
      echo "  -> [OK] Installed /usr/local/bin/speederv2"
    fi
  else
    echo "  -> [WARN] Failed to download UDPspeeder from GitHub."
  fi
  rm -rf "$tmp_s"
fi

if [[ ! -x /usr/local/bin/udp2raw ]]; then
  echo "  -> /usr/local/bin/udp2raw not found; downloading latest udp2raw..."
  tmp_r="/tmp/udp2raw_dl"
  rm -rf "$tmp_r" && mkdir -p "$tmp_r"
  r_url="$(curl -fsSL https://api.github.com/repos/wangyu-/udp2raw/releases/latest 2>/dev/null | jq -r '.assets[] | select(.name=="udp2raw_binaries.tar.gz") | .browser_download_url' 2>/dev/null | head -n1 || true)"
  if [[ -n "$r_url" ]]; then
    if curl -fsSL "$r_url" -o "$tmp_r/udp2raw.tar.gz"; then
      tar -xzf "$tmp_r/udp2raw.tar.gz" -C "$tmp_r"
      r_bin="$(find "$tmp_r" -type f -name 'udp2raw_amd64' | head -n1 || true)"
      if [[ -n "$r_bin" ]]; then
        install -m 755 "$r_bin" /usr/local/bin/udp2raw
        echo "  -> [OK] Installed /usr/local/bin/udp2raw"
      fi
    else
      echo "  -> [WARN] Failed to download udp2raw from GitHub."
    fi
  fi
  rm -rf "$tmp_r"
fi

if [[ -x /usr/local/bin/speederv2 ]]; then
  FEC_PASS="$(grep -oP '(?<=-k ")[^"]+' /etc/systemd/system/cs2-udpspeeder.service 2>/dev/null || grep -oP '(?<=-k )[^ ]+' /etc/systemd/system/cs2-udpspeeder.service 2>/dev/null || true)"
  if [[ -z "$FEC_PASS" && -f /root/cs2-client-config.json ]]; then
    FEC_PASS="$(jq -r '.fec_key // empty' /root/cs2-client-config.json 2>/dev/null || true)"
  fi
  if [[ -n "$FEC_PASS" ]]; then
    cat <<EOF > /etc/systemd/system/cs2-udpspeeder.service
[Unit]
Description=CS2 UDPspeeder FEC Anti-Packet-Loss Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Nice=-10
ExecStart=/usr/local/bin/speederv2 -s -l 0.0.0.0:${FEC_PORT} -r 127.0.0.1:${AWG_PORT} -f ${FEC_RATIO} --mode 0 --timeout 1 --queue-len 200 --mtu ${FEC_MTU} -k "${FEC_PASS}"
Restart=always
RestartSec=1
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now cs2-udpspeeder.service >/dev/null 2>&1 || true
    ufw allow "${FEC_PORT}/udp" >/dev/null 2>&1 || true
    echo "  -> [OK] Enabled cs2-udpspeeder.service (port ${FEC_PORT}/udp, FEC=${FEC_RATIO}, MTU=${FEC_MTU}, Nice=-10)"
  fi
fi

if [[ -x /usr/local/bin/udp2raw ]]; then
  RAW_PASS="$(grep -oP '(?<=-k ")[^"]+' /etc/systemd/system/cs2-udp2raw.service 2>/dev/null || grep -oP '(?<=-k )[^ ]+' /etc/systemd/system/cs2-udp2raw.service 2>/dev/null || true)"
  if [[ -z "$RAW_PASS" && -f /root/cs2-client-config.json ]]; then
    RAW_PASS="$(jq -r '.raw_key // empty' /root/cs2-client-config.json 2>/dev/null || true)"
  fi
  if [[ -n "$RAW_PASS" ]]; then
    cat <<EOF > /etc/systemd/system/cs2-udp2raw.service
[Unit]
Description=CS2 udp2raw FakeTCP Anti-DPI Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Nice=-10
ExecStart=/usr/local/bin/udp2raw -s -l 0.0.0.0:${RAW_PORT} -r 127.0.0.1:${AWG_PORT} -k "${RAW_PASS}" --raw-mode faketcp -a --fix-gro --cipher-mode xor --auth-mode simple
Restart=always
RestartSec=1
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now cs2-udp2raw.service >/dev/null 2>&1 || true
    ufw allow "${RAW_PORT}/tcp" >/dev/null 2>&1 || true
    echo "  -> [OK] Enabled cs2-udp2raw.service (port ${RAW_PORT}/tcp, --fix-gro, Nice=-10)"
  fi
fi

systemctl daemon-reload
systemctl restart cs2-udpspeeder.service 2>/dev/null || true
systemctl restart cs2-udp2raw.service 2>/dev/null || true

echo ""
echo "[5/5] Verifying final server status..."
for svc in "$SERVICE_WG" cs2-udpspeeder.service cs2-udp2raw.service; do
  st="$(systemctl is-active "$svc" 2>/dev/null || echo "not-found")"
  echo "  -> ${svc}: ${st}"
done
echo "  -> ${IFACE_NAME} MTU: $(cat /sys/class/net/${IFACE_NAME}/mtu 2>/dev/null || echo 'N/A')"
echo ""
echo "============================================================"
echo " DONE! Dedicated CS2 server tuning applied (keys untouched)."
echo " If Valve EU loss above is 0%, all packet loss is Iran->Turkey ISP"
echo " and FEC=${FEC_RATIO} is now active to recover dropped packets."
echo "============================================================"
