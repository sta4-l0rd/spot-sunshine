#!/usr/bin/env bash
set -euo pipefail

# Build an immutable tarball containing cloud-init/ and wireguard/ scripts/templates
# suitable for uploading as a versioned GitHub Release asset.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-0.1.0}"
OUT_DIR="${ROOT_DIR}/dist"
mkdir -p "${OUT_DIR}"

ARCHIVE="${OUT_DIR}/cloud-gaming-bundle-${VERSION}.tar.gz"

tar -czf "${ARCHIVE}" \
  -C "${ROOT_DIR}" \
  --owner=0 --group=0 --numeric-owner \
  cloud-init/provisioner.service \
  cloud-init/scripts \
  wireguard/server-config-template.conf

SHA256="$(sha256sum "${ARCHIVE}" | awk '{print $1}')"
echo "Built immutable provisioning bundle:"
echo "  Path:   ${ARCHIVE}"
echo "  SHA256: ${SHA256}"

