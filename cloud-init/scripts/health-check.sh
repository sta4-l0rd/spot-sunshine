#!/usr/bin/env bash
set -euo pipefail

# Phase 60-validate: server-side verification of GPU, NVENC, Xorg, non-black capture,
# PipeWire audio sink, WireGuard, nftables, and Sunshine VPN-only bind.

STATE_DIR="/var/lib/cloud-gaming/provisioning"
BIND_IP="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["sunshine_bind_address"])')"

# 1. NVIDIA GPU & driver
nvidia-smi -L

# 2. Xorg display & hardware OpenGL renderer (must NOT be llvmpipe)
DISPLAY=:0 XAUTHORITY=/home/gaming/.Xauthority xdpyinfo >/dev/null
DISPLAY=:0 XAUTHORITY=/home/gaming/.Xauthority xrandr --query
RENDERER="$(DISPLAY=:0 XAUTHORITY=/home/gaming/.Xauthority glxinfo -B | awk -F: '/OpenGL renderer string/ {print $2}' | xargs)"
echo "OpenGL renderer: ${RENDERER}"
if [[ "${RENDERER,,}" == *"llvmpipe"* || "${RENDERER,,}" == *"softpipe"* || -z "${RENDERER}" ]]; then
  echo "ERROR: Software OpenGL renderer detected (${RENDERER})" >&2
  exit 1
fi

# 3. Real NVENC hardware encode smoke test (not merely nvidia-smi)
ffmpeg -hide_banner -loglevel error -y -f lavfi -i testsrc=size=1280x720:rate=30 -frames:v 10 -c:v h264_nvenc -f null -

# 4. Non-black X11 display capture smoke test (catches cursor-only black-screen failure)
python3 - <<'PY'
import os, subprocess, tempfile, time, tkinter as tk

env = os.environ.copy()
env["DISPLAY"] = ":0"
env["XAUTHORITY"] = "/home/gaming/.Xauthority"

# Launch a short-lived bright blue/green test window on :0 in a child process
proc = subprocess.Popen(
    [
        "python3", "-c",
        "import tkinter as tk; r=tk.Tk(); r.geometry('640x480+100+100'); "
        "r.configure(bg='#22aa44'); r.after(4000, r.destroy); r.mainloop()",
    ],
    env=env,
)
time.sleep(1.0)
with tempfile.NamedTemporaryFile(suffix=".rgb", delete=False) as tf:
    out_rgb = tf.name
try:
    subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "x11grab",
         "-video_size", "640x480", "-i", ":0.0+100,100", "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", out_rgb],
        env=env,
        check=True,
    )
    data = open(out_rgb, "rb").read()
    non_black = sum(1 for i in range(0, len(data), 3) if data[i] > 10 or data[i+1] > 10 or data[i+2] > 10)
    total_px = max(len(data) // 3, 1)
    ratio = non_black / total_px
    print(f"Capture smoke test non-black pixel ratio: {ratio:.3f}")
    if ratio < 0.20:
        raise SystemExit(f"ERROR: Captured desktop frame is mostly black ({ratio:.3f}); check LightDM autologin / Xorg seat!")
finally:
    proc.wait(timeout=10)
    if os.path.exists(out_rgb):
        os.unlink(out_rgb)
PY

# 5. PipeWire virtual sink present
GAMING_UID="$(id -u gaming)"
XDG_RUNTIME_DIR="/run/user/${GAMING_UID}" sudo -u gaming XDG_RUNTIME_DIR="/run/user/${GAMING_UID}" pactl list short sinks | grep -q "cloud_gaming_sink"

# 6. WireGuard and nftables active
wg show wg0 >/dev/null
nft list table inet cloud_gaming >/dev/null

# 7. Sunshine listening ONLY on BIND_IP (never 0.0.0.0 or public IP)
BAD_BIND="$(ss -tulnp | awk '/sunshine/ && $5 !~ /^'"${BIND_IP//./\\.}"':/ && $5 !~ /^127\.0\.0\.1:/ {print $0}')"
if [[ -n "${BAD_BIND}" ]]; then
  echo "ERROR: Sunshine listening on unexpected address: ${BAD_BIND}" >&2
  exit 1
fi

# 8. Record installed package manifest for drift diagnostics
dpkg-query -W -f='${Package}=${Version}\n' | sort > "${STATE_DIR}/package-manifest.txt"
cat > "${STATE_DIR}/readiness.json" <<EOF
{
  "status": "ready",
  "renderer": "${RENDERER}",
  "bind_address": "${BIND_IP}",
  "client_stream_test": "not yet performed"
}
EOF

