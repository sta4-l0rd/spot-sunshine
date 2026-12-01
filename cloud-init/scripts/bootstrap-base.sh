#!/usr/bin/env bash
set -euo pipefail

# Phase 00-bootstrap: verify base prereqs, SSM Agent, and install systemd staged provisioner.
STATE_DIR="/var/lib/cloud-gaming/provisioning"
PHASES_DIR="${STATE_DIR}/phases"
mkdir -p "${PHASES_DIR}" "${STATE_DIR}/attempts" /var/log/cloud-gaming

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends ca-certificates curl python3 pciutils gnupg lsb-release

# Verify SSM Agent is installed and running (never install snap+deb side by side).
if dpkg -s amazon-ssm-agent >/dev/null 2>&1; then
  systemctl is-active --quiet amazon-ssm-agent || systemctl start amazon-ssm-agent
elif snap list amazon-ssm-agent >/dev/null 2>&1; then
  snap start --enable amazon-ssm-agent || true
else
  snap install amazon-ssm-agent --classic
  snap start --enable amazon-ssm-agent
fi

install -m 0644 /opt/cloud-gaming/cloud-init/provisioner.service /etc/systemd/system/cloud-gaming-provisioner.service
systemctl daemon-reload
systemctl enable cloud-gaming-provisioner.service

# Atomic phase completion marker for 00-bootstrap
tmp_marker="$(mktemp "${PHASES_DIR}/.00-bootstrap.done.XXXXXX")"
date -Is > "${tmp_marker}"
mv -f "${tmp_marker}" "${PHASES_DIR}/00-bootstrap.done"

