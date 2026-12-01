#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

AUTO_YES="false"
for arg in "$@"; do
  case "${arg}" in
    --yes) AUTO_YES="true" ;;
    *) die "Unknown option for setup: ${arg}" ;;
  esac
done

acquire_project_lock

for cmd in aws tofu python3 flock wg wg-quick curl; do
  require_cmd "${cmd}"
done

info "Validating configuration: ${CONFIG_FILE}"
load_cfg_json >/dev/null
python3 -m helpers.config validate "${CONFIG_FILE}" >/dev/null
python3 -m helpers.config check-routes "${CONFIG_FILE}" >/dev/null || die "Local route conflict with WireGuard subnet"

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
DUCK_ENABLED="$(cfg_val duckdns.enabled)"
DUCK_HOST="$(cfg_val duckdns.hostname)"
DUCK_TOKEN_FILE="$(cfg_val duckdns.token_file)"
DUCK_CONFIRMED="$(cfg_val duckdns.dedicated_hostname_confirmed)"
CLEAR_PAUSE="$(cfg_val duckdns.clear_on_pause)"
CLEAR_DESTROY="$(cfg_val duckdns.clear_on_destroy)"
BUNDLE_URL="$(cfg_val provisioning.bundle_url)"
BUNDLE_SHA="$(cfg_val provisioning.bundle_sha256)"
LOCK_FILE="$(cfg_val versions.lock_file)"

if [[ "${DUCK_ENABLED}" == "true" ]]; then
  if [[ ! -f "${DUCK_TOKEN_FILE}" ]]; then
    die "DuckDNS token file missing: ${DUCK_TOKEN_FILE} (create with mode 0600 inside 0700 dir)"
  fi
  python3 -c 'from helpers.duckdns import read_token_file; import sys; read_token_file(sys.argv[1])' "${DUCK_TOKEN_FILE}"
  if [[ "${CLEAR_PAUSE}" == "true" || "${CLEAR_DESTROY}" == "true" ]] && [[ "${DUCK_CONFIRMED}" != "true" ]]; then
    if ! confirm_yn "Confirm ${DUCK_HOST} is dedicated exclusively to cloud-gaming (records will be cleared on pause/destroy)?" "${AUTO_YES}"; then
      die "Set duckdns.dedicated_hostname_confirmed = true or disable clear_on_pause/clear_on_destroy in config.toml"
    fi
  fi
fi

# Validate immutable provisioning bundle URL & digest locally (HEAD or checksum check)
info "Verifying immutable bundle availability: ${BUNDLE_URL}"
TMP_BUNDLE="$(mktemp)"
trap 'rm -f "${TMP_BUNDLE}"' EXIT
curl -fsSL --retry 2 "${BUNDLE_URL}" -o "${TMP_BUNDLE}"
ACTUAL_SHA="$(sha256sum "${TMP_BUNDLE}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA}" != "${BUNDLE_SHA}" ]]; then
  die "Bundle SHA-256 mismatch: expected ${BUNDLE_SHA}, got ${ACTUAL_SHA}"
fi
info "Bundle digest verified (${ACTUAL_SHA})."

# Verify AWS STS identity (read-only)
CALLER_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" sts get-caller-identity)"
ACCOUNT_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Account"])' <<< "${CALLER_JSON}")"
info "AWS identity verified: account=${ACCOUNT_ID}, region=${REGION}"

PROJECT_ID="$(python3 -m helpers.state init)"
info "Project ID: ${PROJECT_ID}"
python3 -m helpers.state update-json >/dev/null <<EOF
{"aws": {"account_id": "${ACCOUNT_ID}", "region": "${REGION}"}}
EOF

# Generate local WireGuard client keypair once after confirmation
CLIENT_PRIV="${CONFIG_DIR}/wg-client.key"
CLIENT_PUB="${CONFIG_DIR}/wg-client.pub"
if [[ ! -f "${CLIENT_PRIV}" ]]; then
  if confirm_yn "Generate local WireGuard client keypair at ${CLIENT_PRIV} (mode 0600)?" "${AUTO_YES}"; then
    umask 077
    wg genkey > "${CLIENT_PRIV}"
    chmod 0600 "${CLIENT_PRIV}"
    wg pubkey < "${CLIENT_PRIV}" > "${CLIENT_PUB}"
    chmod 0644 "${CLIENT_PUB}"
  else
    die "WireGuard client keypair is required."
  fi
fi
PUB_VAL="$(tr -d '[:space:]' < "${CLIENT_PUB}")"
python3 -m helpers.state update-json >/dev/null <<EOF
{"wireguard": {"client_public_key": "${PUB_VAL}"}}
EOF

# Initialize version lockfile if absent (no AWS resources created)
if [[ ! -f "${LOCK_FILE}" ]]; then
  info "Initializing version lockfile at ${LOCK_FILE}..."
  "${ROOT_DIR}/scripts/versions.sh" refresh ${AUTO_YES:+--yes}
else
  python3 -m helpers.lockfile validate "${LOCK_FILE}" >/dev/null
  info "Existing version lockfile validated: ${LOCK_FILE}"
fi

info "Setup complete. No AWS resources were created. Next: gaming start"

