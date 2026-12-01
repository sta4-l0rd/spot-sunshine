#!/usr/bin/env bash
set -euo pipefail

# Phase 10-network (part 1): WireGuard server configuration & idempotent peer helper.
WG_PORT="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["wg_port"])')"
WG_SERVER_CIDR="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["wg_server_cidr"])')"
WG_CLIENT_IP="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["wg_client_ip"])')"
WG_MTU="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["wg_mtu"])')"

export DEBIAN_FRONTEND=noninteractive
apt-get install -y --no-install-recommends wireguard wireguard-tools

mkdir -p /etc/wireguard
chmod 0700 /etc/wireguard

# Generate server private/public keypair once and preserve across short pause/resume.
if [[ ! -f /etc/wireguard/server.key ]]; then
  umask 077
  wg genkey > /etc/wireguard/server.key
  chmod 0600 /etc/wireguard/server.key
fi
wg pubkey < /etc/wireguard/server.key > /etc/wireguard/server.pub
chmod 0644 /etc/wireguard/server.pub

SERVER_PRIV="$(cat /etc/wireguard/server.key)"
EXISTING_PEER_PUB=""
if [[ -f /etc/wireguard/client.pub ]]; then
  EXISTING_PEER_PUB="$(tr -d '[:space:]' < /etc/wireguard/client.pub)"
fi

# Render wg0.conf without SaveConfig=true so managed config cannot be unexpectedly clobbered.
umask 077
cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${WG_SERVER_CIDR}
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV}
MTU = ${WG_MTU}
EOF

if [[ -n "${EXISTING_PEER_PUB}" ]]; then
  cat >> /etc/wireguard/wg0.conf <<EOF

[Peer]
PublicKey = ${EXISTING_PEER_PUB}
AllowedIPs = ${WG_CLIENT_IP}
EOF
fi
chmod 0600 /etc/wireguard/wg0.conf

# Install idempotent root-owned peer registration helper invoked via SSM.
cat > /usr/local/sbin/cloud-gaming-wg-peer <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
PUB="${1:-}"
CLIENT_IP="${2:-10.20.0.2/32}"
if [[ ! "${PUB}" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
  echo "Invalid WireGuard public key" >&2
  exit 1
fi
printf '%s\n' "${PUB}" > /etc/wireguard/client.pub
chmod 0644 /etc/wireguard/client.pub

python3 - "${PUB}" "${CLIENT_IP}" <<'PY'
import pathlib, sys
pub, client_ip = sys.argv[1], sys.argv[2]
conf_path = pathlib.Path("/etc/wireguard/wg0.conf")
text = conf_path.read_text(encoding="utf-8")
iface_block = text.split("\n[Peer]")[0].rstrip() + "\n"
new_text = f"{iface_block}\n[Peer]\nPublicKey = {pub}\nAllowedIPs = {client_ip}\n"
tmp = conf_path.with_suffix(".conf.tmp")
tmp.write_text(new_text, encoding="utf-8")
tmp.chmod(0o600)
tmp.replace(conf_path)
PY

if wg show wg0 >/dev/null 2>&1; then
  wg syncconf wg0 <(wg-quick strip wg0)
fi
EOF
chmod 0755 /usr/local/sbin/cloud-gaming-wg-peer

# Install optional best-effort Spot interruption monitor (IMDSv2 5s polling).
cat > /usr/local/sbin/cloud-gaming-spot-monitor <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
LOG="/var/log/cloud-gaming/spot-monitor.log"
while true; do
  TOKEN="$(curl -fsS -m 2 -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" || true)"
  if [[ -n "${TOKEN}" ]]; then
    ACTION="$(curl -fsS -m 2 -H "X-aws-ec2-metadata-token: ${TOKEN}" "http://169.254.169.254/latest/meta-data/spot/instance-action" 2>/dev/null || true)"
    if [[ -n "${ACTION}" ]]; then
      echo "[$(date -Is)] SPOT INTERRUPTION NOTICE: ${ACTION}" >> "${LOG}"
      sync || true
      sleep 30
    fi
  fi
  sleep 5
done
EOF
chmod 0755 /usr/local/sbin/cloud-gaming-spot-monitor

systemctl enable --now wg-quick@wg0

