#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
ST_JSON="$(python3 -m helpers.state get)"
INST_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("instance_id",""))' <<< "${ST_JSON}")"

echo "=== Local CLI Log (last 60 lines, redacted) ==="
if [[ -f "${LOG_FILE}" ]]; then
  tail -n 60 "${LOG_FILE}" | sed -E 's/(token=)[^& ]+/\1[REDACTED]/g'
else
  echo "(no local log yet)"
fi

if [[ -z "${INST_ID}" ]]; then
  echo "No instance ID recorded in local state."
  exit 0
fi

SSM_INFO="$(aws_ec2 "${REGION}" "${PROFILE}" ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=${INST_ID}" 2>/dev/null || echo '{"InstanceInformationList":[]}')"
PING_STATUS="$(python3 -c 'import json,sys; lst=json.loads(sys.stdin.read()).get("InstanceInformationList",[]); print(lst[0].get("PingStatus","") if lst else "")' <<< "${SSM_INFO}")"

if [[ "${PING_STATUS}" == "Online" ]]; then
  echo "=== Remote Diagnostics via SSM (${INST_ID}) ==="
  ssm_run_shell "${REGION}" "${PROFILE}" "${INST_ID}" '
    echo "-- cloud-init-bootstrap.log --"
    tail -n 40 /var/log/cloud-gaming/cloud-init-bootstrap.log 2>/dev/null || true
    echo "-- provisioner.log --"
    tail -n 60 /var/log/cloud-gaming/provisioner.log 2>/dev/null || true
    echo "-- wg0 --"
    wg show wg0 2>/dev/null | grep -v -i "private key" || true
    echo "-- nvidia-smi --"
    nvidia-smi -L 2>/dev/null || true
    echo "-- sunshine journal --"
    journalctl --machine=gaming@.host --user -u sunshine.service -n 40 --no-pager 2>/dev/null || true
  ' 60 || warn "Failed to fetch SSM logs."
else
  echo "=== SSM Offline (status=${PING_STATUS:-Unavailable}); Read-Only EC2 Console Diagnostics ==="
  aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instance-status --instance-ids "${INST_ID}" --include-all-instances || true
  CONSOLE_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 get-console-output --instance-id "${INST_ID}" --latest 2>/dev/null || true)"
  if [[ -n "${CONSOLE_JSON}" ]]; then
    python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("Output","(console output empty)"))' <<< "${CONSOLE_JSON}" | tail -n 80
  fi
fi

