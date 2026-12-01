#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

for arg in "$@"; do
  case "${arg}" in
    --yes) ;; # accepted for CLI consistency
    *) die "Unknown option for pause: ${arg}" ;;
  esac
done

acquire_project_lock

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
DUCK_ENABLED="$(cfg_val duckdns.enabled)"
DUCK_HOST="$(cfg_val duckdns.hostname)"
DUCK_TOKEN_FILE="$(cfg_val duckdns.token_file)"
DUCK_CONFIRMED="$(cfg_val duckdns.dedicated_hostname_confirmed)"
CLEAR_PAUSE="$(cfg_val duckdns.clear_on_pause)"

ST_JSON="$(python3 -m helpers.state get)"
PROJECT_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["project_id"])' <<< "${ST_JSON}")"

INST_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
readarray -t FOUND < <(python3 - "${PROJECT_ID}" "${INST_JSON}" <<'PY'
import json, sys
from helpers.aws_json import filter_owned
pid = sys.argv[1]
insts = [i for r in json.loads(sys.argv[2]).get("Reservations", []) for i in r.get("Instances", [])]
active = [i for i in filter_owned(insts, pid) if i.get("State", {}).get("Name") not in ("terminated", "shutting-down")]
if len(active) != 1:
    raise SystemExit(f"Expected 1 active/stopped instance to pause, found {len(active)}")
i = active[0]
print(i["InstanceId"])
print(i["State"]["Name"])
bdms = i.get("BlockDeviceMappings", [])
print(bdms[0]["Ebs"]["VolumeId"] if bdms else "")
PY
)

INST_ID="${FOUND[0]}"
INST_STATE="${FOUND[1]}"
VOL_ID="${FOUND[2]}"

if [[ "${INST_STATE}" != "stopped" ]]; then
  # Best-effort clean Sunshine stop & disk sync if SSM is reachable
  ssm_run_shell "${REGION}" "${PROFILE}" "${INST_ID}" \
    'systemctl --machine=gaming@.host --user stop sunshine.service 2>/dev/null || true; sync' 30 >/dev/null 2>&1 || true

  info "Stopping EC2 Spot instance ${INST_ID} (keeping persistent Spot request and root EBS ${VOL_ID})..."
  aws_ec2 "${REGION}" "${PROFILE}" ec2 stop-instances --instance-ids "${INST_ID}" >/dev/null

  elapsed=0
  while (( elapsed < 300 )); do
    CUR="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --instance-ids "${INST_ID}")"
    CUR_STATE="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Reservations"][0]["Instances"][0]["State"]["Name"])' <<< "${CUR}")"
    if [[ "${CUR_STATE}" == "stopped" ]]; then
      break
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  [[ "${CUR_STATE}" == "stopped" ]] || die "Instance ${INST_ID} did not stop within 300s (state=${CUR_STATE})."
else
  info "Instance ${INST_ID} is already stopped."
fi

# Verify root EBS volume still exists and remains attached
VOL_CHECK="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes --volume-ids "${VOL_ID}")"
python3 - "${VOL_CHECK}" "${INST_ID}" <<'PY'
import json, sys
v = json.loads(sys.stdin.read())["Volumes"][0]
atts = v.get("Attachments", [])
if not any(a.get("InstanceId") == sys.argv[2] for a in atts):
    raise SystemExit("ERROR: Root EBS volume is not attached to the stopped instance!")
PY

python3 -m helpers.state update-json >/dev/null <<EOF
{"lifecycle_state": "stopped"}
EOF

DNS_STATUS="retained"
if [[ "${DUCK_ENABLED}" == "true" && "${CLEAR_PAUSE}" == "true" && "${DUCK_CONFIRMED}" == "true" ]]; then
  if python3 -m helpers.duckdns clear "${DUCK_HOST}" "${DUCK_TOKEN_FILE}" >/dev/null 2>&1; then
    DNS_STATUS="cleared"
    python3 -m helpers.state update-json >/dev/null <<'EOF'
{"duckdns": {"last_ip": "", "stale": false}}
EOF
  else
    DNS_STATUS="stale (clear failed; retry manually)"
    python3 -m helpers.state update-json >/dev/null <<'EOF'
{"duckdns": {"stale": true}}
EOF
    warn "Instance stopped, but clearing DuckDNS failed; DNS record may be stale."
  fi
fi

echo "Paused instance ${INST_ID}."
echo "  Compute:       stopped (EC2 compute charges stopped; public IPv4 released)"
echo "  Root EBS:      ${VOL_ID} retained & attached (EBS storage charges continue)"
echo "  Spot Request:  retained (disabled while stopped)"
echo "  DuckDNS:       ${DNS_STATUS}"

