#!/usr/bin/env bash
set -euo pipefail

# Phase 30-desktop (part 2): configure headless Xorg for Tesla T4, LightDM autologin,
# disable XFCE compositing, and configure PipeWire null audio sink.

RESOLUTION="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["desktop_resolution"])')"
AUTO_LOGIN="$(python3 -c 'import json; print("true" if json.load(open("/etc/cloud-gaming/bootstrap.json"))["auto_login"] else "false")')"
WIDTH="${RESOLUTION%x*}"
HEIGHT="${RESOLUTION#*x}"

# Detect NVIDIA GPU PCI BusID in Xorg format (PCI:bus:dev:func)
BUS_HEX="$(lspci -D -d 10de: | awk '/3D controller|VGA compatible controller/ {print $1; exit}')"
if [[ -z "${BUS_HEX}" ]]; then
  echo "ERROR: Could not find NVIDIA GPU PCI device" >&2
  exit 1
fi
# Convert 0000:00:1e.0 -> PCI:0:30:0
BUS_DEC="$(printf '%d' "0x${BUS_HEX:5:2}")"
DEV_DEC="$(printf '%d' "0x${BUS_HEX:8:2}")"
FUNC_DEC="${BUS_HEX:11:1}"
XORG_BUSID="PCI:${BUS_DEC}:${DEV_DEC}:${FUNC_DEC}"

mkdir -p /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/10-headless-nvidia.conf <<EOF
Section "ServerLayout"
    Identifier     "Layout0"
    Screen      0  "Screen0" 0 0
EndSection

Section "Device"
    Identifier     "Device0"
    Driver         "nvidia"
    VendorName     "NVIDIA Corporation"
    BusID          "${XORG_BUSID}"
    Option         "AllowEmptyInitialConfiguration" "True"
    Option         "UseDisplayDevice" "None"
EndSection

Section "Monitor"
    Identifier     "Monitor0"
    VendorName     "Unknown"
    ModelName      "Virtual-Headless"
    HorizSync       28.0 - 160.0
    VertRefresh     30.0 - 144.0
EndSection

Section "Screen"
    Identifier     "Screen0"
    Device         "Device0"
    Monitor        "Monitor0"
    DefaultDepth    24
    Option         "MetaModes" "${WIDTH}x${HEIGHT}_60 +0+0"
    SubSection     "Display"
        Virtual     ${WIDTH} ${HEIGHT}
        Depth       24
    EndSubSection
EndSection
EOF

# Configure LightDM so :0 logs directly into gaming's XFCE session rather than sitting on greeter.
mkdir -p /etc/lightdm/lightdm.conf.d
if [[ "${AUTO_LOGIN}" == "true" ]]; then
  cat > /etc/lightdm/lightdm.conf.d/50-cloud-gaming.conf <<'EOF'
[Seat:*]
autologin-user=gaming
autologin-user-timeout=0
autologin-session=xfce
user-session=xfce
xserver-command=X -core
EOF
else
  cat > /etc/lightdm/lightdm.conf.d/50-cloud-gaming.conf <<'EOF'
[Seat:*]
user-session=xfce
xserver-command=X -core
EOF
fi

# Disable XFCE window-manager compositing by default for headless X11 capture reliability.
GAMING_HOME="/home/gaming"
mkdir -p "${GAMING_HOME}/.config/xfce4/xfconf/xfce-perchannel-xml"
cat > "${GAMING_HOME}/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="use_compositing" type="bool" value="false"/>
  </property>
</channel>
EOF

# Configure PipeWire persistent virtual null audio sink for headless Sunshine audio capture.
mkdir -p "${GAMING_HOME}/.config/pipewire/pipewire.conf.d"
cat > "${GAMING_HOME}/.config/pipewire/pipewire.conf.d/10-virtual-sink.conf" <<'EOF'
context.objects = [
  { factory = adapter
    args = {
      factory.name     = support.null-audio-sink
      node.name        = "cloud_gaming_sink"
      node.description = "Cloud Gaming Virtual Sink"
      media.class      = Audio/Sink
      audio.position   = [ FL FR ]
      adapter.auto-port-config = {
        mode = dsp
        monitor = true
        position = preserve
      }
    }
  }
]
EOF

chown -R gaming:gaming "${GAMING_HOME}/.config"
loginctl enable-linger gaming
systemctl set-default graphical.target
systemctl enable lightdm
systemctl restart lightdm

