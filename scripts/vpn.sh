#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

SUBCMD="${1:-status}"
shift || true

IFACE="$(cfg_val wireguard.interface)"
WG_PORT="$(cfg_val wireguard.port)"
WG_SUBNET="$(cfg_val wireguard.subnet)"
DUCK_HOST="$(cfg_val duckdns.hostname)"
CONF_PATH="${CONFIG_DIR}/${IFACE}.conf"

ST_JSON="$(python3 -m helpers.state get)"
SERVER_PUB="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["wireguard"].get("server_public_key",""))' <<< "${ST_JSON}")"

case "${SUBCMD}" in
  up)
    python3 -m helpers.config check-routes "${CONFIG_FILE}" >/dev/null || die "Route conflict with ${WG_SUBNET}"
    [[ -f "${CONF_PATH}" ]] || die "Client WireGuard config not found at ${CONF_PATH}. Run 'gaming start' first."
    chmod 0600 "${CONF_PATH}"

    RESOLVED_IP="$(python3 -m helpers.duckdns resolve "${DUCK_HOST}" -)" || die "Failed to resolve ${DUCK_HOST}"
    info "Resolved ${DUCK_HOST} -> ${RESOLVED_IP}"

    if sudo wg show "${IFACE}" >/dev/null 2>&1; then
      info "${IFACE} is already up; refreshing endpoint..."
      [[ -n "${SERVER_PUB}" ]] || die "Missing server_public_key in local state"
      sudo wg set "${IFACE}" peer "${SERVER_PUB}" endpoint "${RESOLVED_IP}:${WG_PORT}"
    else
      sudo wg-quick up "${CONF_PATH}"
      if [[ -n "${SERVER_PUB}" ]]; then
        sudo wg set "${IFACE}" peer "${SERVER_PUB}" endpoint "${RESOLVED_IP}:${WG_PORT}"
      fi
    fi

    # Wait briefly for a real WireGuard handshake
    HANDSHAKE_OK="false"
    for _ in $(seq 1 10); do
      HS="$(sudo wg show "${IFACE}" latest-handshakes 2>/dev/null | awk '{print $2}' | head -n1 || echo 0)"
      if [[ -n "${HS}" && "${HS}" != "0" ]]; then
        HANDSHAKE_OK="true"
        break
      fi
      sleep 1
    done
    if [[ "${HANDSHAKE_OK}" == "true" ]]; then
      info "WireGuard handshake observed."
    else
      warn "WireGuard interface is up, but no handshake observed yet."
    fi
    echo "Moonlight host: $(cfg_val sunshine.bind_address)"
    ;;
  down)
    if sudo wg show "${IFACE}" >/dev/null 2>&1; then
      if confirm_yn "Bring down project WireGuard interface ${IFACE}?" "false"; then
        sudo wg-quick down "${CONF_PATH}"
        info "Disconnected ${IFACE}."
      fi
    else
      info "${IFACE} is already down."
    fi
    ;;
  refresh)
    RESOLVED_IP="$(python3 -m helpers.duckdns resolve "${DUCK_HOST}" -)" || die "Failed to resolve ${DUCK_HOST}"
    [[ -n "${SERVER_PUB}" ]] || die "Missing server_public_key in local state"
    if sudo wg show "${IFACE}" >/dev/null 2>&1; then
      sudo wg set "${IFACE}" peer "${SERVER_PUB}" endpoint "${RESOLVED_IP}:${WG_PORT}"
      info "Updated live ${IFACE} peer endpoint to ${RESOLVED_IP}:${WG_PORT}."
    else
      info "${IFACE} is inactive; next 'gaming vpn up' will resolve ${DUCK_HOST} (${RESOLVED_IP})."
    fi
    ;;
  status)
    echo "Interface: ${IFACE}"
    echo "Hostname:  ${DUCK_HOST} (DNS: $(python3 -m helpers.duckdns resolve "${DUCK_HOST}" - 2>/dev/null || echo 'unresolved'))"
    if sudo wg show "${IFACE}" >/dev/null 2>&1; then
      # wg show never displays private keys by default (unlike wg showconf)
      sudo wg show "${IFACE}"
    else
      echo "State: inactive"
    fi
    ;;
  config)
    echo "Client WireGuard config path: ${CONF_PATH}"
    echo "DuckDNS hostname:             ${DUCK_HOST}"
    echo "Server VPN IP (Moonlight):    $(cfg_val sunshine.bind_address)"
    echo "Sunshine Web UI (via VPN):    https://$(cfg_val sunshine.bind_address):$(cfg_val sunshine.web_ui_port)"
    echo "Note: Private keys are never printed."
    ;;
  *)
    die "Unknown vpn subcommand: ${SUBCMD} (expected up|down|refresh|status|config)"
    ;;
esac

