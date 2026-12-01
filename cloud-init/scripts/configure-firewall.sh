#!/usr/bin/env bash
set -euo pipefail

# Phase 10-network (part 2): persistent nftables host firewall + optional VPN-only SSH.

readarray -t FW_VARS < <(python3 - <<'PY'
import json
c = json.load(open("/etc/cloud-gaming/bootstrap.json"))
p = c["sunshine_ports"]
print(c["wg_port"])
print(c["wg_client_ip"].split("/")[0] + "/32")
print(p["web_ui"])
print(p["https"])
print(p["http"])
print(p["rtsp"])
print(p["video_udp"])
print(p["control_udp"])
print(p["audio_udp"])
print("1" if p.get("microphone_enabled") else "0")
print("1" if c.get("ssh_enabled") else "0")
print(c.get("ssh_listen_address", "10.20.0.1"))
PY
)

WG_PORT="${FW_VARS[0]}"
CLIENT_VPN_CIDR="${FW_VARS[1]}"
WEB_UI_PORT="${FW_VARS[2]}"
HTTPS_PORT="${FW_VARS[3]}"
HTTP_PORT="${FW_VARS[4]}"
RTSP_PORT="${FW_VARS[5]}"
VIDEO_PORT="${FW_VARS[6]}"
CTRL_PORT="${FW_VARS[7]}"
AUDIO_PORT="${FW_VARS[8]}"
MIC_ENABLED="${FW_VARS[9]}"
SSH_ENABLED="${FW_VARS[10]}"
SSH_LISTEN="${FW_VARS[11]}"

export DEBIAN_FRONTEND=noninteractive
apt-get install -y --no-install-recommends nftables

MIC_RULE=""
if [[ "${MIC_ENABLED}" == "1" ]]; then
  MIC_RULE="    iifname \"wg0\" ip saddr ${CLIENT_VPN_CIDR} udp dport 48002 accept"
fi

cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
flush ruleset

table inet cloud_gaming {
  chain input {
    type filter hook input priority 0; policy drop;

    iifname "lo" accept
    ct state established,related accept
    ct state invalid drop

    # Allow ICMP / ICMPv6 neighbor & path MTU diagnostics
    ip protocol icmp accept
    ip6 nexthdr icmpv6 accept

    # Public interface: ONLY WireGuard UDP ${WG_PORT}
    udp dport ${WG_PORT} accept

    # Inside WireGuard tunnel from configured client peer only:
    iifname "wg0" ip saddr ${CLIENT_VPN_CIDR} tcp dport { 22, ${HTTPS_PORT}, ${HTTP_PORT}, ${WEB_UI_PORT}, ${RTSP_PORT} } accept
    iifname "wg0" ip saddr ${CLIENT_VPN_CIDR} udp dport { ${VIDEO_PORT}, ${CTRL_PORT}, ${AUDIO_PORT}, ${RTSP_PORT} } accept
${MIC_RULE}
  }

  chain forward {
    type filter hook forward priority 0; policy drop;
  }

  chain output {
    type filter hook output priority 0; policy accept;
  }
}
EOF
chmod 0644 /etc/nftables.conf
nft -f /etc/nftables.conf
systemctl enable --now nftables.service

# Configure optional VPN-only SSH bound strictly to 10.20.0.1 after wg0 exists.
if [[ "${SSH_ENABLED}" == "1" ]] && command -v sshd >/dev/null 2>&1; then
  mkdir -p /etc/ssh/sshd_config.d /etc/systemd/system/ssh.service.d
  cat > /etc/ssh/sshd_config.d/90-cloud-gaming.conf <<EOF
ListenAddress ${SSH_LISTEN}
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
AllowUsers gaming
EOF
  cat > /etc/systemd/system/ssh.service.d/10-wait-wireguard.conf <<EOF
[Unit]
After=wg-quick@wg0.service nftables.service
Requires=wg-quick@wg0.service
EOF
  systemctl daemon-reload
  systemctl enable --now ssh.service
fi

