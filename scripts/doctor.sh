#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

MODE="all"
for arg in "$@"; do
  case "${arg}" in
    --local)  MODE="local" ;;
    --aws)    MODE="aws" ;;
    --remote) MODE="remote" ;;
    --client) MODE="client" ;;
    *) die "Unknown option for doctor: ${arg}" ;;
  esac
done

FAILS=0
pass() { printf '[PASS] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }

check_local() {
  for cmd in aws tofu python3 flock wg wg-quick curl; do
    if command -v "${cmd}" >/dev/null 2>&1; then pass "Tool present: ${cmd}"; else fail "Missing tool: ${cmd}"; fi
  done
  if python3 -m helpers.config validate "${CONFIG_FILE}" >/dev/null 2>&1; then
    pass "Config valid: ${CONFIG_FILE}"
  else
    fail "Config invalid: ${CONFIG_FILE}"
    return
  fi
  local lock_file token_file wg_key
  lock_file="$(cfg_val versions.lock_file)"
  token_file="$(cfg_val duckdns.token_file)"
  wg_key="${CONFIG_DIR}/wg-client.key"
  if python3 -m helpers.lockfile validate "${lock_file}" >/dev/null 2>&1; then pass "Version lockfile valid"; else fail "Version lockfile missing/invalid"; fi
  if python3 -c 'from helpers.duckdns import read_token_file; import sys; read_token_file(sys.argv[1])' "${token_file}" 2>/dev/null; then
    pass "DuckDNS token permissions valid (0600 inside 0700 dir)"
  else
    fail "DuckDNS token missing or permissions too open"
  fi
  if [[ -f "${wg_key}" ]] && [[ "$(stat -c '%a' "${wg_key}")" == "600" ]]; then
    pass "WireGuard client private key mode 0600"
  else
    fail "WireGuard client private key missing or permissions != 0600"
  fi
  if python3 -m helpers.config check-routes "${CONFIG_FILE}" >/dev/null 2>&1; then
    pass "No local route overlap with WireGuard subnet"
  else
    fail "Local route overlap with WireGuard subnet"
  fi
}

check_aws() {
  local region profile project_id
  region="$(cfg_val aws.region)"
  profile="$(cfg_val aws.profile)"
  project_id="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["project_id"])' <<< "$(python3 -m helpers.state get)")"
  if aws_ec2 "${region}" "${profile}" sts get-caller-identity >/dev/null 2>&1; then
    pass "AWS STS identity valid"
  else
    fail "AWS STS identity failed"
    return
  fi
  local inst_json sg_id wg_port wg_cidr
  inst_json="$(aws_ec2 "${region}" "${profile}" ec2 describe-instances --filters "Name=tag:ProjectId,Values=${project_id}" "Name=instance-state-name,Values=pending,running,stopping,stopped")"
  if python3 - "${inst_json}" <<'PY' 2>/dev/null
import json, sys
insts = [i for r in json.loads(sys.argv[1]).get("Reservations", []) for i in r.get("Instances", [])]
if len(insts) > 1:
    raise SystemExit(1)
if insts and insts[0].get("BlockDeviceMappings"):
    if insts[0]["BlockDeviceMappings"][0].get("Ebs", {}).get("DeleteOnTermination", True):
        raise SystemExit(1)
PY
  then
    pass "EC2 instance count and DeleteOnTermination=false verified"
  else
    fail "Unexpected EC2 instance count or DeleteOnTermination!=false"
  fi
  sg_id="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("security_group_id",""))' <<< "$(python3 -m helpers.state get)")"
  wg_port="$(cfg_val wireguard.port)"
  wg_cidr="$(cfg_val network.wireguard_source_ipv4)"
  if [[ -n "${sg_id}" ]]; then
    local sg_desc
    sg_desc="$(aws_ec2 "${region}" "${PROFILE:-${profile}}" ec2 describe-security-groups --group-ids "${sg_id}" 2>/dev/null || echo '{"SecurityGroups":[]}')"
    if python3 - "${sg_desc}" "${sg_id}" "${wg_port}" "${wg_cidr}" <<'PY' 2>/dev/null
import json, sys
from helpers.aws_json import validate_security_group_exposure
validate_security_group_exposure(
    attached_groups=json.loads(sys.argv[1]).get("SecurityGroups", []),
    expected_sg_id=sys.argv[2], expected_port=int(sys.argv[3]), expected_cidr=sys.argv[4]
)
PY
    then
      pass "Security group ${sg_id} enforces exactly 1 IPv4 ingress rule (UDP ${wg_port})"
    else
      fail "Security group ${sg_id} failed single-rule exposure validation"
    fi
  fi
}

check_remote() {
  local region profile inst_id
  region="$(cfg_val aws.region)"
  profile="$(cfg_val aws.profile)"
  inst_id="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("instance_id",""))' <<< "$(python3 -m helpers.state get)")"
  if [[ -z "${inst_id}" ]]; then
    fail "No active instance_id recorded for remote check"
    return
  fi
  # shellcheck disable=SC2016
  if ssm_run_shell "${region}" "${profile}" "${inst_id}" \
    'wg show wg0 >/dev/null && nft list table inet cloud_gaming >/dev/null && nvidia-smi -L >/dev/null && test "$(cat /var/lib/cloud-gaming/provisioning/status)" = "ready"' 45 >/dev/null; then
    pass "Remote SSM health checks passed (WireGuard, nftables, NVIDIA, provisioner=ready)"
  else
    fail "Remote SSM health checks failed"
  fi
}

check_client() {
  local iface duck_host sun_ip web_port
  iface="$(cfg_val wireguard.interface)"
  duck_host="$(cfg_val duckdns.hostname)"
  sun_ip="$(cfg_val sunshine.bind_address)"
  web_port="$(cfg_val sunshine.web_ui_port)"
  if python3 -m helpers.duckdns resolve "${duck_host}" - >/dev/null 2>&1; then
    pass "DuckDNS A record resolves (${duck_host})"
  else
    fail "DuckDNS A record did not resolve (${duck_host})"
  fi
  if sudo wg show "${iface}" >/dev/null 2>&1; then
    pass "Client WireGuard interface ${iface} is active"
    if curl -kfsS --max-time 5 "https://${sun_ip}:${web_port}" >/dev/null 2>&1; then
      pass "VPN-only Sunshine Web UI reachable at https://${sun_ip}:${web_port} (does NOT prove Moonlight video/audio rendering)"
    else
      fail "Sunshine Web UI unreachable over VPN at https://${sun_ip}:${web_port}"
    fi
  else
    fail "Client WireGuard interface ${iface} is down"
  fi
}

case "${MODE}" in
  local)  check_local ;;
  aws)    check_aws ;;
  remote) check_remote ;;
  client) check_client ;;
  all)    check_local; check_aws; check_remote; check_client ;;
esac

if (( FAILS > 0 )); then
  die "Doctor reported ${FAILS} failure(s)."
fi
echo "Doctor passed (${MODE}). Note: manual Moonlight video/audio client test must be verified separately."

