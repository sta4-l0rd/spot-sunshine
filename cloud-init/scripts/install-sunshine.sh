#!/usr/bin/env bash
set -euo pipefail

# Phase 40-streaming: install pinned Sunshine .deb, verify SHA-256, configure uinput,
# bind strictly to WireGuard server IP (10.20.0.1), disable UPnP, and install user service.

readarray -t SUN_VARS < <(python3 - <<'PY'
import json
c = json.load(open("/etc/cloud-gaming/bootstrap.json"))
print("1" if c.get("sunshine_enabled", True) else "0")
print(c["sunshine_url"])
print(c["sunshine_sha256"])
print(c["sunshine_bind_address"])
print(c["sunshine_ports"]["web_ui"])
print(c["sunshine_ports"]["https"])
print(c["sunshine_ports"]["http"])
print(c["sunshine_ports"]["rtsp"])
PY
)

SUN_ENABLED="${SUN_VARS[0]}"
SUN_URL="${SUN_VARS[1]}"
SUN_SHA="${SUN_VARS[2]}"
BIND_IP="${SUN_VARS[3]}"

if [[ "${SUN_ENABLED}" != "1" ]]; then
  echo "Sunshine disabled in bootstrap config; skipping."
  exit 0
fi

DEB_PATH="/tmp/sunshine-pinned.deb"
curl -fsSL --retry 3 --retry-delay 3 "${SUN_URL}" -o "${DEB_PATH}"
echo "${SUN_SHA}  ${DEB_PATH}" | sha256sum -c -

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y "${DEB_PATH}"
rm -f "${DEB_PATH}"

# Configure uinput permissions for non-root virtual input emulation.
usermod -aG input,video,render,audio gaming
cat > /etc/udev/rules.d/85-sunshine-input.rules <<'EOF'
KERNEL=="uinput", SUBSYSTEM=="misc", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"
EOF
udevadm control --reload-rules
udevadm trigger --name-match=uinput || true
modprobe uinput || true

# Sunshine base port = HTTPS_PORT + 5 = 47989 when standard, or configured `port` in sunshine.conf.
# Explicitly set bind_address, upnp=disabled, and NVENC encoder.
GAMING_HOME="/home/gaming"
mkdir -p "${GAMING_HOME}/.config/sunshine" "${GAMING_HOME}/.config/systemd/user"
cat > "${GAMING_HOME}/.config/sunshine/sunshine.conf" <<EOF
bind_address = ${BIND_IP}
upnp = disabled
address_family = ipv4
encoder = nvenc
capture = nvfbc
EOF

# Wait helper ensures wg0 IP and X11 :0 exist before launching Sunshine.
cat > /usr/local/bin/cloud-gaming-wait-sunshine-deps <<EOF
#!/usr/bin/env bash
set -euo pipefail
for _ in \$(seq 1 30); do
  if ip -4 addr show dev wg0 2>/dev/null | grep -q "${BIND_IP}" && DISPLAY=:0 xdpyinfo >/dev/null 2>&1; then
    exit 0
  fi
  sleep 2
done
echo "Timed out waiting for wg0 (${BIND_IP}) and X11 :0" >&2
exit 1
EOF
chmod 0755 /usr/local/bin/cloud-gaming-wait-sunshine-deps

SUN_BIN="$(command -v sunshine || echo /usr/bin/sunshine)"
cat > "${GAMING_HOME}/.config/systemd/user/sunshine.service" <<EOF
[Unit]
Description=Sunshine GameStream Server (VPN-bound)
After=graphical-session.target
StartLimitIntervalSec=500
StartLimitBurst=5

[Service]
Environment=DISPLAY=:0
Environment=XAUTHORITY=${GAMING_HOME}/.Xauthority
ExecStartPre=/usr/local/bin/cloud-gaming-wait-sunshine-deps
ExecStart=${SUN_BIN} ${GAMING_HOME}/.config/sunshine/sunshine.conf
Restart=on-failure
RestartSec=5

[Install]
WantedBy=graphical-session.target
EOF

chown -R gaming:gaming "${GAMING_HOME}/.config"
loginctl enable-linger gaming
GAMING_UID="$(id -u gaming)"
systemctl --machine=gaming@.host --user daemon-reload || true
systemctl --machine=gaming@.host --user enable sunshine.service || true
if [[ -S "/run/user/${GAMING_UID}/bus" ]]; then
  systemctl --machine=gaming@.host --user restart sunshine.service || true
fi

