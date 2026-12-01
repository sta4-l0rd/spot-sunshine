#!/usr/bin/env bash
set -euo pipefail

# Phase 50-steam: install Steam for gaming user on root EBS without auto-downloading games.
STEAM_ENABLED="$(python3 -c 'import json; print("1" if json.load(open("/etc/cloud-gaming/bootstrap.json")).get("steam_enabled", True) else "0")')"
if [[ "${STEAM_ENABLED}" != "1" ]]; then
  echo "Steam disabled in bootstrap config; skipping."
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
dpkg --add-architecture i386
apt-get update -y
apt-get install -y --no-install-recommends steam-installer libgl1-mesa-dri:i386

mkdir -p /home/gaming/.local/share/Steam
chown -R gaming:gaming /home/gaming/.local

