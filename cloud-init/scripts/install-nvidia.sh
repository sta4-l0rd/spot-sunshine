#!/usr/bin/env bash
set -euo pipefail

# Phase 20-nvidia: install exact locked NVIDIA proprietary driver package,
# handle controlled reboot via systemd provisioner (never from cloud-init).

STATE_DIR="/var/lib/cloud-gaming/provisioning"
REBOOT_FILE="${STATE_DIR}/nvidia-reboot.count"

DRV_PKG="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["nvidia_driver_name"])')"
DRV_VER="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["nvidia_driver_version"])')"

export DEBIAN_FRONTEND=noninteractive
apt-get update -y

# Install exact locked package version; fail explicitly if unavailable rather than silently upgrading.
apt-get install -y --allow-downgrades "${DRV_PKG}=${DRV_VER}" "linux-headers-$(uname -r)"

if ! nvidia-smi >/dev/null 2>&1; then
  reboots=0
  if [[ -f "${REBOOT_FILE}" ]]; then
    reboots="$(cat "${REBOOT_FILE}")"
  fi
  if (( reboots >= 2 )); then
    echo "ERROR: nvidia-smi still failing after ${reboots} reboot(s)" >&2
    exit 1
  fi
  echo $((reboots + 1)) > "${REBOOT_FILE}"
  echo "[$(date -Is)] NVIDIA driver installed; requesting controlled systemd reboot to load kernel module."
  sync
  systemctl reboot
  # Exit cleanly while reboot initiates; phase marker is NOT written yet so next boot re-verifies nvidia-smi.
  sleep 30
  exit 1
fi

nvidia-smi -L

