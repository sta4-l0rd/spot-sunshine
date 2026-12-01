#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
DUCK_HOST="$(cfg_val duckdns.hostname)"

ST_JSON="$(python3 -m helpers.state get)"
PROJECT_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["project_id"])' <<< "${ST_JSON}")"
ACCOUNT_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("account_id","unknown"))' <<< "${ST_JSON}")"

INST_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
REQ_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-spot-instance-requests --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
VOL_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"

DNS_IP="$(python3 -m helpers.duckdns resolve "${DUCK_HOST}" - 2>/dev/null || echo 'none')"

readarray -t SUMMARY < <(python3 - "${PROJECT_ID}" "${INST_JSON}" "${REQ_JSON}" "${VOL_JSON}" <<'PY'
import json, sys
from helpers.aws_json import filter_owned
pid, inst_s, req_s, vol_s = sys.argv[1:]
insts = [i for r in json.loads(inst_s).get("Reservations", []) for i in r.get("Instances", [])]
active = [i for i in filter_owned(insts, pid) if i.get("State", {}).get("Name") != "terminated"]
reqs = [r for r in filter_owned(json.loads(req_s).get("SpotInstanceRequests", []), pid) if r.get("State") not in ("cancelled", "closed")]
vols = filter_owned(json.loads(vol_s).get("Volumes", []), pid)

inst = active[0] if active else None
req = reqs[0] if reqs else None
vol = vols[0] if vols else None

print(inst["InstanceId"] if inst else "none")
print(inst["State"]["Name"] if inst else "none")
print(inst.get("InstanceType", "none") if inst else "none")
print(inst.get("Placement", {}).get("AvailabilityZone", "none") if inst else "none")
print(inst.get("PublicIpAddress", "none") if inst else "none")
print(req["SpotInstanceRequestId"] if req else "none")
print(req.get("State", "none") if req else "none")
print(req.get("Status", {}).get("Code", "none") if req else "none")
print(vol["VolumeId"] if vol else "none")
print(f"{vol.get('Size', 0)}GiB {vol.get('VolumeType','')} encrypted={vol.get('Encrypted', False)}" if vol else "none")
sgs = [g["GroupId"] for g in (inst.get("SecurityGroups", []) if inst else [])]
print(",".join(sgs) if sgs else "none")
del_on_term = "unknown"
if inst and inst.get("BlockDeviceMappings"):
    del_on_term = str(inst["BlockDeviceMappings"][0].get("Ebs", {}).get("DeleteOnTermination", "unknown"))
print(del_on_term)
PY
)

INST_ID="${SUMMARY[0]}"
INST_STATE="${SUMMARY[1]}"
INST_TYPE="${SUMMARY[2]}"
INST_AZ="${SUMMARY[3]}"
PUB_IP="${SUMMARY[4]}"
REQ_ID="${SUMMARY[5]}"
REQ_STATE="${SUMMARY[6]}"
REQ_CODE="${SUMMARY[7]}"
VOL_ID="${SUMMARY[8]}"
VOL_DESC="${SUMMARY[9]}"
SG_IDS="${SUMMARY[10]}"
DEL_ON_TERM="${SUMMARY[11]}"

echo "=== Cloud Gaming Status ==="
echo "AWS Account / Region:   ${ACCOUNT_ID} / ${REGION}"
echo "Project ID:             ${PROJECT_ID}"
echo "Spot Request:           ${REQ_ID} (state=${REQ_STATE}, status=${REQ_CODE})"
echo "EC2 Instance:           ${INST_ID} (state=${INST_STATE}, type=${INST_TYPE}, az=${INST_AZ})"
echo "Public IPv4:            ${PUB_IP}"
echo "DuckDNS:                ${DUCK_HOST} -> ${DNS_IP}"
echo "Root EBS Volume:        ${VOL_ID} (${VOL_DESC}, DeleteOnTermination=${DEL_ON_TERM})"
echo "Attached Security Grps: ${SG_IDS}"

if [[ "${SG_IDS}" != "none" ]]; then
  read -r -a SG_ARR <<< "${SG_IDS//,/ }"
  SG_DETAIL="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-security-groups --group-ids "${SG_ARR[@]}")"
  python3 - "${SG_DETAIL}" <<'PY'
import json, sys
for g in json.loads(sys.argv[1]).get("SecurityGroups", []):
    print(f"SG Rules ({g['GroupId']}): {json.dumps(g.get('IpPermissions', []))}")
PY
fi

if [[ "${INST_STATE}" != "running" ]]; then
  echo "SSM / Guest Services:   not currently queryable (instance state=${INST_STATE})"
  if [[ "${INST_STATE}" == "stopped" ]]; then
    echo "Cost State:             Stopped (root EBS storage charges continue; public IPv4 released; no EC2 compute charge)"
  else
    echo "Cost State:             No running compute"
  fi
  exit 0
fi

SSM_INFO="$(aws_ec2 "${REGION}" "${PROFILE}" ssm describe-instance-information --filters "Key=InstanceIds,Values=${INST_ID}" 2>/dev/null || echo '{"InstanceInformationList":[]}')"
PING_STATUS="$(python3 -c 'import json,sys; lst=json.loads(sys.stdin.read()).get("InstanceInformationList",[]); print(lst[0].get("PingStatus","Offline") if lst else "Offline")' <<< "${SSM_INFO}")"
echo "SSM Status:             ${PING_STATUS}"

if [[ "${PING_STATUS}" == "Online" ]]; then
  # shellcheck disable=SC2016
  ssm_run_shell "${REGION}" "${PROFILE}" "${INST_ID}" '
    echo "Cloud-init:             $(cloud-init status 2>/dev/null || echo unknown)"
    echo "Provisioner:            $(cat /var/lib/cloud-gaming/provisioning/status 2>/dev/null || echo unknown)"
    echo "WireGuard Server:       $(systemctl is-active wg-quick@wg0 2>/dev/null || echo inactive)"
    wg show wg0 2>/dev/null | grep -E "peer:|latest handshake:|transfer:" || true
    echo "NVIDIA GPU:             $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null || echo unavailable)"
    echo "Display / XFCE:         $(pgrep -u gaming -x xfce4-session >/dev/null && echo active || echo inactive)"
    echo "Sunshine Service:       $(systemctl --machine=gaming@.host --user is-active sunshine.service 2>/dev/null || echo inactive)"
  ' 45 || echo "Guest Services:         SSM query failed"
else
  echo "Guest Services:         not currently queryable (SSM=${PING_STATUS})"
fi
echo "Cost State:             Running (Spot compute + root EBS + in-use public IPv4 + data transfer)"

