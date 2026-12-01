#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="${CLOUD_GAMING_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export PYTHONPATH="${ROOT_DIR}${PYTHONPATH:+:${PYTHONPATH}}"

CONFIG_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/gaming"
STATE_DIR="${CLOUD_GAMING_STATE_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/cloud-gaming}"
LOG_DIR="${STATE_DIR}/logs"
LOG_FILE="${LOG_DIR}/gaming.log"
LOCK_FILE="${STATE_DIR}/gaming.lock"
CONFIG_FILE="${CLOUD_GAMING_CONFIG:-${CONFIG_DIR}/config.toml}"
TOFU_DIR="${ROOT_DIR}/infrastructure"
TOFU_STATE_FILE="${STATE_DIR}/tofu.tfstate"

export ROOT_DIR CONFIG_DIR STATE_DIR LOG_DIR LOG_FILE LOCK_FILE CONFIG_FILE TOFU_DIR TOFU_STATE_FILE
mkdir -p "${CONFIG_DIR}" "${STATE_DIR}" "${LOG_DIR}"
chmod 0700 "${CONFIG_DIR}" "${STATE_DIR}" "${LOG_DIR}"

log_msg() {
  local level="$1"
  shift
  local msg="$*"
  printf '[%s] [%s] %s\n' "$(date -Is)" "${level}" "${msg}" >> "${LOG_FILE}"
  chmod 0600 "${LOG_FILE}" 2>/dev/null || true
}

info() {
  log_msg "INFO" "$*"
  printf '%s\n' "$*"
}

warn() {
  log_msg "WARN" "$*"
  printf 'WARNING: %s\n' "$*" >&2
}

die() {
  log_msg "ERROR" "$*"
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

acquire_project_lock() {
  exec 9>"${LOCK_FILE}"
  if ! flock -n 9; then
    die "Another gaming operation holds ${LOCK_FILE}. Wait for it to finish."
  fi
}

require_cmd() {
  local cmd="$1"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    die "Required command not found: ${cmd}"
  fi
}

load_cfg_json() {
  if [[ ! -f "${CONFIG_FILE}" ]]; then
    die "Config file not found at ${CONFIG_FILE}. Copy config.toml.example there and edit it first."
  fi
  python3 -m helpers.config dump "${CONFIG_FILE}"
}

cfg_val() {
  local expr="$1"
  python3 -c '
import json, sys
from helpers.config import load_config
cfg = load_config(sys.argv[1], strict_placeholders=True)
cur = cfg
for part in sys.argv[2].split("."):
    cur = cur[part]
if isinstance(cur, bool):
    print("true" if cur else "false")
else:
    print(cur)
' "${CONFIG_FILE}" "${expr}"
}

aws_ec2() {
  local region="$1"
  local profile="$2"
  shift 2
  local args=(--region "${region}" --output json)
  if [[ -n "${profile}" ]]; then
    args+=(--profile "${profile}")
  fi
  aws "${args[@]}" "$@"
}

confirm_phrase() {
  local prompt="$1"
  local expected="$2"
  local auto_yes="${3:-false}"
  if [[ "${auto_yes}" == "true" ]]; then
    return 0
  fi
  printf '%s Type %s to continue: ' "${prompt}" "${expected}"
  local reply
  read -r reply
  if [[ "${reply}" != "${expected}" ]]; then
    die "Confirmation failed (expected ${expected}). Aborted without changes."
  fi
}

confirm_yn() {
  local prompt="$1"
  local auto_yes="${2:-false}"
  if [[ "${auto_yes}" == "true" ]]; then
    return 0
  fi
  printf '%s [y/N]: ' "${prompt}"
  local reply
  read -r reply
  [[ "${reply}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

ssm_run_shell() {
  local region="$1"
  local profile="$2"
  local instance_id="$3"
  local shell_cmd="$4"
  local timeout_s="${5:-120}"

  local params_json
  params_json="$(python3 -c 'import json,sys; print(json.dumps({"commands":[sys.argv[1]]}))' "${shell_cmd}")"

  local send_out cmd_id
  send_out="$(aws_ec2 "${region}" "${profile}" ssm send-command \
    --instance-ids "${instance_id}" \
    --document-name "AWS-RunShellScript" \
    --parameters "${params_json}")"
  cmd_id="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Command"]["CommandId"])' <<< "${send_out}")"

  local elapsed=0
  while (( elapsed < timeout_s )); do
    local inv status
    inv="$(aws_ec2 "${region}" "${profile}" ssm get-command-invocation \
      --command-id "${cmd_id}" --instance-id "${instance_id}" 2>/dev/null || true)"
    if [[ -n "${inv}" ]]; then
      status="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("Status",""))' <<< "${inv}")"
      case "${status}" in
        Success)
          python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("StandardOutputContent",""), end="")' <<< "${inv}"
          return 0
          ;;
        Failed|Cancelled|TimedOut|Undeliverable|Terminated)
          local err_out
          err_out="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("StandardErrorContent",""))' <<< "${inv}")"
          printf 'SSM command %s failed (%s): %s\n' "${cmd_id}" "${status}" "${err_out}" >&2
          return 1
          ;;
      esac
    fi
    sleep 3
    elapsed=$((elapsed + 3))
  done
  printf 'SSM command %s timed out after %ss\n' "${cmd_id}" "${timeout_s}" >&2
  return 1
}

render_client_wg_conf() {
  local server_pub="$1"
  local client_priv_file="${CONFIG_DIR}/wg-client.key"
  local iface wg_port client_addr allowed_ips keepalive mtu duck_host
  iface="$(cfg_val wireguard.interface)"
  wg_port="$(cfg_val wireguard.port)"
  client_addr="$(cfg_val wireguard.client_address)"
  allowed_ips="$(cfg_val wireguard.client_allowed_ips)"
  keepalive="$(cfg_val wireguard.persistent_keepalive)"
  mtu="$(cfg_val wireguard.mtu)"
  duck_host="$(cfg_val duckdns.hostname)"

  [[ -f "${client_priv_file}" ]] || die "Local WireGuard client private key missing: ${client_priv_file}"
  local out_conf="${CONFIG_DIR}/${iface}.conf"
  python3 - "${client_priv_file}" "${out_conf}" "${client_addr}" "${mtu}" "${server_pub}" "${duck_host}" "${wg_port}" "${allowed_ips}" "${keepalive}" <<'PY'
import os, pathlib, sys, tempfile
priv_file, out_conf, c_addr, mtu, s_pub, host, port, allowed, keepalive = sys.argv[1:]
priv = pathlib.Path(priv_file).read_text(encoding="utf-8").strip()
content = (
    "[Interface]\n"
    f"PrivateKey = {priv}\n"
    f"Address = {c_addr}\n"
    f"MTU = {mtu}\n\n"
    "[Peer]\n"
    f"PublicKey = {s_pub}\n"
    f"Endpoint = {host}:{port}\n"
    f"AllowedIPs = {allowed}\n"
    f"PersistentKeepalive = {keepalive}\n"
)
out_path = pathlib.Path(out_conf)
fd, tmp = tempfile.mkstemp(prefix=".wg.", dir=str(out_path.parent))
os.fchmod(fd, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    fh.write(content)
os.replace(tmp, out_path)
PY
  printf '%s\n' "${out_conf}"
}

