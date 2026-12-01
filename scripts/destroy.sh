#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

AUTO_YES="false"
RETAIN_BACKUPS="false"
DELETE_BACKUPS="false"

for arg in "$@"; do
  case "${arg}" in
    --yes)            AUTO_YES="true" ;;
    --retain-backups) RETAIN_BACKUPS="true" ;;
    --delete-backups) DELETE_BACKUPS="true" ;;
    *)                die "Unknown option for destroy: ${arg}" ;;
  esac
done

if [[ "${RETAIN_BACKUPS}" == "true" && "${DELETE_BACKUPS}" == "true" ]]; then
  die "--retain-backups and --delete-backups are mutually exclusive."
fi

acquire_project_lock

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
DUCK_ENABLED="$(cfg_val duckdns.enabled)"
DUCK_HOST="$(cfg_val duckdns.hostname)"
DUCK_TOKEN_FILE="$(cfg_val duckdns.token_file)"
DUCK_CONFIRMED="$(cfg_val duckdns.dedicated_hostname_confirmed)"
CLEAR_DESTROY="$(cfg_val duckdns.clear_on_destroy)"
OP_TIMEOUT="$(cfg_val cli.operation_timeout_seconds)"

ST_JSON="$(python3 -m helpers.state get)"
PROJECT_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["project_id"])' <<< "${ST_JSON}")"
STORED_INST="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("instance_id",""))' <<< "${ST_JSON}")"
STORED_REQ="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("spot_request_id",""))' <<< "${ST_JSON}")"
STORED_VOL="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("root_volume_id",""))' <<< "${ST_JSON}")"
ST_VPC="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("vpc_id",""))' <<< "${ST_JSON}")"

INST_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
REQ_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-spot-instance-requests --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
VOL_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
SNAP_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-snapshots --owner-ids self --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"

PLAN_JSON="$(python3 - "${PROJECT_ID}" "${INST_JSON}" "${REQ_JSON}" "${VOL_JSON}" "${SNAP_JSON}" "${STORED_INST}" "${STORED_REQ}" "${STORED_VOL}" <<'PY'
import json, sys
from helpers.aws_json import classify_destroy_plan
pid, inst_s, req_s, vol_s, snap_s, s_inst, s_req, s_vol = sys.argv[1:]
insts = [i for r in json.loads(inst_s).get("Reservations", []) for i in r.get("Instances", [])]
reqs = json.loads(req_s).get("SpotInstanceRequests", [])
vols = json.loads(vol_s).get("Volumes", [])
snaps = json.loads(snap_s).get("Snapshots", [])
print(json.dumps(classify_destroy_plan(
    project_id=pid,
    instances=insts,
    spot_requests=reqs,
    volumes=vols,
    snapshots=snaps,
    stored_instance_id=s_inst,
    stored_spot_request_id=s_req,
    stored_volume_id=s_vol,
)))
PY
)"

readarray -t DINFO < <(python3 - "${PLAN_JSON}" <<'PY'
import json, sys
p = json.loads(sys.argv[1])
print(p["spot_request_id"] or "none")
print(p["spot_request_state"] or "none")
print(p["instance_id"] or "none")
print(p["instance_state"] or "none")
print(p["root_volume_id"] or "none")
print(",".join(p["snapshot_ids"]) or "none")
print(" ".join(p["steps"]))
PY
)

REQ_ID="${DINFO[0]}"
REQ_STATE="${DINFO[1]}"
INST_ID="${DINFO[2]}"
INST_STATE="${DINFO[3]}"
VOL_ID="${DINFO[4]}"
SNAP_IDS="${DINFO[5]}"
STEPS="${DINFO[6]}"

echo "=== DESTROY PLAN (IRREVERSIBLE) ==="
echo "  Project ID:        ${PROJECT_ID}"
echo "  Spot Request:      ${REQ_ID} (${REQ_STATE})"
echo "  EC2 Instance:      ${INST_ID} (${INST_STATE})"
echo "  Root EBS Volume:   ${VOL_ID}"
echo "  Manual Snapshots:  ${SNAP_IDS}"
echo "  Execution Steps:   ${STEPS:-none}"
echo "  WARNING: All OS packages, WireGuard server keys, Steam games, and root-volume data will be permanently deleted!"

confirm_phrase "This will destroy all cloud-gaming AWS resources listed above." "DESTROY" "${AUTO_YES}"

if [[ "${RETAIN_BACKUPS}" == "true" && "${SNAP_IDS}" != "none" ]]; then
  confirm_yn "RETAIN manual snapshots (${SNAP_IDS})? They will continue incurring EBS snapshot storage charges after compute destroy." "${AUTO_YES}" \
    || die "Aborted destroy."
fi

for step in ${STEPS}; do
  case "${step}" in
    cancel_spot_request)
      info "Cancelling Spot request ${REQ_ID}..."
      aws_ec2 "${REGION}" "${PROFILE}" ec2 cancel-spot-instance-requests --spot-instance-request-ids "${REQ_ID}" >/dev/null
      ;;
    terminate_instance)
      info "Terminating EC2 instance ${INST_ID}..."
      aws_ec2 "${REGION}" "${PROFILE}" ec2 terminate-instances --instance-ids "${INST_ID}" >/dev/null
      ;;
    wait_terminated)
      info "Waiting for instance ${INST_ID} to terminate..."
      elapsed=0
      while (( elapsed < OP_TIMEOUT )); do
        S="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --instance-ids "${INST_ID}")"
        CUR="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Reservations"][0]["Instances"][0]["State"]["Name"])' <<< "${S}")"
        [[ "${CUR}" == "terminated" ]] && break
        sleep 5
        elapsed=$((elapsed + 5))
      done
      [[ "${CUR}" == "terminated" ]] || die "Instance ${INST_ID} failed to terminate (state=${CUR})."
      ;;
    wait_request_cancelled)
      info "Waiting for Spot request ${REQ_ID} to reach cancelled/closed..."
      aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-spot-instance-requests --spot-instance-request-ids "${REQ_ID}" >/dev/null
      ;;
    wait_volume_available)
      info "Waiting for root EBS volume ${VOL_ID} to become available..."
      elapsed=0
      while (( elapsed < 300 )); do
        V="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes --volume-ids "${VOL_ID}")"
        VS="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Volumes"][0]["State"])' <<< "${V}")"
        [[ "${VS}" == "available" ]] && break
        sleep 5
        elapsed=$((elapsed + 5))
      done
      [[ "${VS}" == "available" ]] || die "Volume ${VOL_ID} is still ${VS}; refusing delete."
      ;;
    delete_volume)
      info "Deleting root EBS volume ${VOL_ID}..."
      aws_ec2 "${REGION}" "${PROFILE}" ec2 delete-volume --volume-id "${VOL_ID}" >/dev/null
      ;;
  esac
done

# Handle manual snapshots
if [[ "${SNAP_IDS}" != "none" && "${RETAIN_BACKUPS}" != "true" ]]; then
  for sid in ${SNAP_IDS//,/ }; do
    info "Deleting project-owned manual snapshot ${sid}..."
    aws_ec2 "${REGION}" "${PROFILE}" ec2 delete-snapshot --snapshot-id "${sid}" >/dev/null
  done
fi

# Destroy OpenTofu supporting SG + IAM role/profile ONLY after EC2 is gone
if [[ -f "${TOFU_STATE_FILE}" ]]; then
  info "Destroying OpenTofu supporting security group and IAM role/profile..."
  tofu -chdir="${TOFU_DIR}" init -input=false -reconfigure -backend-config="path=${TOFU_STATE_FILE}" >/dev/null
  tofu -chdir="${TOFU_DIR}" destroy -input=false -auto-approve \
    -var="aws_region=${REGION}" \
    -var="aws_profile=${PROFILE}" \
    -var="project_id=${PROJECT_ID}" \
    -var="vpc_id=${ST_VPC:-vpc-00000000}" \
    -var="wireguard_source_ipv4=$(cfg_val network.wireguard_source_ipv4)" \
    -var="wireguard_port=$(cfg_val wireguard.port)"
fi

# Best-effort DuckDNS cleanup if dedicated
DNS_MSG="skipped"
if [[ "${DUCK_ENABLED}" == "true" && "${CLEAR_DESTROY}" == "true" && "${DUCK_CONFIRMED}" == "true" ]]; then
  if python3 -m helpers.duckdns clear "${DUCK_HOST}" "${DUCK_TOKEN_FILE}" >/dev/null 2>&1; then
    DNS_MSG="cleared"
  else
    DNS_MSG="clear failed (manual retry needed)"
    warn "AWS resources cleaned up, but clearing DuckDNS failed."
  fi
fi

# Final post-destroy inventory verification
REM_INST="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --filters "Name=tag:ProjectId,Values=${PROJECT_ID}" "Name=instance-state-name,Values=pending,running,stopping,stopped")"
REM_VOL="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
python3 - "${REM_INST}" "${REM_VOL}" <<'PY'
import json, sys
ri = [i for r in json.loads(sys.argv[1]).get("Reservations", []) for i in r.get("Instances", [])]
rv = json.loads(sys.argv[2]).get("Volumes", [])
if ri or rv:
    raise SystemExit(f"Residual AWS resources remain: instances={[i['InstanceId'] for i in ri]}, volumes={[v['VolumeId'] for v in rv]}")
PY

python3 -m helpers.state mark-destroyed >/dev/null

if [[ "${RETAIN_BACKUPS}" == "true" && "${SNAP_IDS}" != "none" ]]; then
  echo "Status: compute destroyed; backups retained"
  echo "Retained snapshots (continuing EBS snapshot storage charges): ${SNAP_IDS}"
else
  echo "Status: fully destroyed (zero project-owned AWS compute, EBS, snapshot, or SG/IAM resources remain)"
fi
echo "DuckDNS: ${DNS_MSG}"
echo "Preserved locally: config.toml, versions.lock.toml, WireGuard client key, DuckDNS token, project_id=${PROJECT_ID}"

