#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

DRY_RUN="false"
AUTO_YES="false"
for arg in "$@"; do
  case "${arg}" in
    --dry-run) DRY_RUN="true" ;;
    --yes)     AUTO_YES="true" ;;
    *)         die "Unknown option for start: ${arg}" ;;
  esac
done

acquire_project_lock

for cmd in aws tofu python3 flock wg curl; do
  require_cmd "${cmd}"
done

info "Validating configuration and version lock..."
load_cfg_json >/dev/null
LOCK_FILE="$(cfg_val versions.lock_file)"
python3 -m helpers.lockfile validate "${LOCK_FILE}" >/dev/null

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
CFG_AZ="$(cfg_val aws.availability_zone)"
CFG_VPC="$(cfg_val aws.vpc_id)"
CFG_SUBNET="$(cfg_val aws.subnet_id)"
WG_PORT="$(cfg_val wireguard.port)"
WG_SRC_CIDR="$(cfg_val network.wireguard_source_ipv4)"
WG_CLIENT_IP="$(cfg_val wireguard.client_address)"
WG_IFACE="$(cfg_val wireguard.interface)"
DUCK_ENABLED="$(cfg_val duckdns.enabled)"
DUCK_HOST="$(cfg_val duckdns.hostname)"
DUCK_TOKEN_FILE="$(cfg_val duckdns.token_file)"
DUCK_WAIT="$(cfg_val duckdns.dns_wait_seconds)"
SSH_ENABLED="$(cfg_val ssh.enabled)"
AUTO_VPN="$(cfg_val cli.auto_connect_vpn)"
OP_TIMEOUT="$(cfg_val cli.operation_timeout_seconds)"
PHASE_TIMEOUT="$(cfg_val provisioning.phase_timeout_seconds)"

if [[ "${DUCK_ENABLED}" == "true" ]]; then
  python3 -c 'from helpers.duckdns import read_token_file; import sys; read_token_file(sys.argv[1])' "${DUCK_TOKEN_FILE}"
fi

CLIENT_PRIV="${CONFIG_DIR}/wg-client.key"
CLIENT_PUB_FILE="${CONFIG_DIR}/wg-client.pub"
[[ -f "${CLIENT_PRIV}" && -f "${CLIENT_PUB_FILE}" ]] || die "Local WireGuard keys missing; run 'gaming setup' first."
CLIENT_PUB="$(tr -d '[:space:]' < "${CLIENT_PUB_FILE}")"

SSH_PUB_LINE=""
if [[ "${SSH_ENABLED}" == "true" ]]; then
  SSH_PUB_LINE="$(python3 -m helpers.config check-ssh-pub "${CONFIG_FILE}")"
fi

PROJECT_ID="$(python3 -m helpers.state init)"
ST_JSON="$(python3 -m helpers.state get)"

# Determine VPC, Subnet, and AZ (never silently move an existing AZ)
ST_AZ="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("availability_zone",""))' <<< "${ST_JSON}")"
ST_VPC="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("vpc_id",""))' <<< "${ST_JSON}")"
ST_SUBNET="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("subnet_id",""))' <<< "${ST_JSON}")"

TARGET_AZ="${ST_AZ:-${CFG_AZ}}"
TARGET_VPC="${ST_VPC:-${CFG_VPC}}"
TARGET_SUBNET="${ST_SUBNET:-${CFG_SUBNET}}"

if [[ -n "${ST_AZ}" && -n "${CFG_AZ}" && "${ST_AZ}" != "${CFG_AZ}" ]]; then
  die "AZ mismatch: state records ${ST_AZ}, config specifies ${CFG_AZ}. Refusing to move AZ."
fi

if [[ -z "${TARGET_VPC}" || -z "${TARGET_SUBNET}" || -z "${TARGET_AZ}" ]]; then
  info "Discovering suitable default VPC public subnet and g4dn.xlarge AZ..."
  VPCS_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-vpcs --filters "Name=isDefault,Values=true")"
  if [[ -z "${TARGET_VPC}" ]]; then
    TARGET_VPC="$(python3 -c 'import json,sys; v=json.loads(sys.stdin.read()).get("Vpcs",[]); print(v[0]["VpcId"] if v else "")' <<< "${VPCS_JSON}")"
    [[ -n "${TARGET_VPC}" ]] || die "No default VPC found in ${REGION}; set aws.vpc_id and aws.subnet_id in config.toml."
  fi
  SUBNETS_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-subnets --filters "Name=vpc-id,Values=${TARGET_VPC}")"
  RTS_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-route-tables --filters "Name=vpc-id,Values=${TARGET_VPC}")"
  OFFER_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instance-type-offerings --location-type availability-zone --filters "Name=instance-type,Values=g4dn.xlarge")"

  readarray -t NET_CANDIDATES < <(python3 - "${TARGET_AZ}" "${TARGET_SUBNET}" "${SUBNETS_JSON}" "${RTS_JSON}" "${OFFER_JSON}" <<'PY'
import json, sys
req_az, req_sub, subs_s, rts_s, off_s = sys.argv[1:]
subs = json.loads(subs_s).get("Subnets", [])
rts = json.loads(rts_s).get("RouteTables", [])
offered_azs = {o["Location"] for o in json.loads(off_s).get("InstanceTypeOfferings", [])}

# Identify subnets with an IGW default route
sub_to_igw = {}
main_igw = False
for rt in rts:
    has_igw = any(r.get("DestinationCidrBlock") == "0.0.0.0/0" and str(r.get("GatewayId", "")).startswith("igw-") for r in rt.get("Routes", []))
    for assoc in rt.get("Associations", []):
        if assoc.get("Main"):
            main_igw = has_igw
        if assoc.get("SubnetId"):
            sub_to_igw[assoc["SubnetId"]] = has_igw

found = []
for s in sorted(subs, key=lambda x: x["AvailabilityZone"]):
    sid = s["SubnetId"]
    az = s["AvailabilityZone"]
    if req_sub and sid != req_sub:
        continue
    if req_az and az != req_az:
        continue
    if az not in offered_azs:
        continue
    has_igw = sub_to_igw.get(sid, main_igw)
    if has_igw and s.get("MapPublicIpOnLaunch", False):
        found.append(f"{sid} {az}")
if not found:
    raise SystemExit("No public subnet with IGW route, MapPublicIpOnLaunch=true, and g4dn.xlarge offering found.")
for item in found:
    print(item)
PY
)
  TARGET_SUBNET="${NET_CANDIDATES[0]%% *}"
  TARGET_AZ="${NET_CANDIDATES[0]##* }"
else
  NET_CANDIDATES=("${TARGET_SUBNET} ${TARGET_AZ}")
fi

info "Target network: vpc=${TARGET_VPC} subnet=${TARGET_SUBNET} az=${TARGET_AZ}"

# Check user-data size strictly (< 16384 raw bytes) before touching AWS
RAW_UD_BYTES="$(python3 -m helpers.userdata size "${CONFIG_FILE}")"
info "Rendered minimal cloud-init user-data size: ${RAW_UD_BYTES} bytes (limit: 16384 bytes)"

# OpenTofu plan/apply ONLY for supporting SG + IAM role/profile
info "Preparing OpenTofu plan for supporting SG & IAM resources..."
tofu -chdir="${TOFU_DIR}" init -input=false -reconfigure -backend-config="path=${TOFU_STATE_FILE}" >/dev/null
TF_ARGS=(
  -input=false
  -var="aws_region=${REGION}"
  -var="aws_profile=${PROFILE}"
  -var="project_id=${PROJECT_ID}"
  -var="vpc_id=${TARGET_VPC}"
  -var="wireguard_source_ipv4=${WG_SRC_CIDR}"
  -var="wireguard_port=${WG_PORT}"
)
PLAN_FILE="$(mktemp)"
trap 'rm -f "${PLAN_FILE}"' EXIT
tofu -chdir="${TOFU_DIR}" plan "${TF_ARGS[@]}" -out="${PLAN_FILE}"

if [[ "${DRY_RUN}" == "true" ]]; then
  info "Dry run requested (--dry-run): stopping after validation and OpenTofu plan without modifying AWS."
  exit 0
fi

confirm_phrase "OpenTofu will reconcile ONLY the dedicated security group and SSM IAM role/profile." "PROVISION" "${AUTO_YES}"
tofu -chdir="${TOFU_DIR}" apply -input=false "${PLAN_FILE}"

TF_OUT="$(tofu -chdir="${TOFU_DIR}" output -json)"
SG_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["security_group_id"]["value"])' <<< "${TF_OUT}")"
ROLE_NAME="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["iam_role_name"]["value"])' <<< "${TF_OUT}")"
ROLE_ARN="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["iam_role_arn"]["value"])' <<< "${TF_OUT}")"
PROF_NAME="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["instance_profile_name"]["value"])' <<< "${TF_OUT}")"
PROF_ARN="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["instance_profile_arn"]["value"])' <<< "${TF_OUT}")"

SG_DESC="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-security-groups --group-ids "${SG_ID}")"
python3 - "${SG_DESC}" "${SG_ID}" "${WG_PORT}" "${WG_SRC_CIDR}" <<'PY'
import json, sys
from helpers.aws_json import validate_security_group_exposure
groups = json.loads(sys.argv[1]).get("SecurityGroups", [])
validate_security_group_exposure(
    attached_groups=groups,
    expected_sg_id=sys.argv[2],
    expected_port=int(sys.argv[3]),
    expected_cidr=sys.argv[4],
)
PY
info "Verified dedicated security group ${SG_ID} has exactly 1 IPv4 ingress rule (UDP ${WG_PORT})."

# Discover project-owned instances, Spot requests, and volumes
INST_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
REQ_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-spot-instance-requests --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
VOL_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"

STORED_INST_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("instance_id",""))' <<< "${ST_JSON}")"
STORED_VOL_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("root_volume_id",""))' <<< "${ST_JSON}")"

DECISION_JSON="$(python3 - "${PROJECT_ID}" "${INST_JSON}" "${REQ_JSON}" "${VOL_JSON}" "${TARGET_AZ}" "${STORED_INST_ID}" "${STORED_VOL_ID}" <<'PY'
import json, sys
from helpers.aws_json import classify_start_action
pid, inst_s, req_s, vol_s, az, s_inst, s_vol = sys.argv[1:]
insts = [i for r in json.loads(inst_s).get("Reservations", []) for i in r.get("Instances", [])]
reqs = json.loads(req_s).get("SpotInstanceRequests", [])
vols = json.loads(vol_s).get("Volumes", [])
print(json.dumps(classify_start_action(
    project_id=pid,
    instances=insts,
    spot_requests=reqs,
    volumes=vols,
    expected_az=az,
    stored_instance_id=s_inst,
    stored_volume_id=s_vol,
)))
PY
)"

ACTION="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["action"])' <<< "${DECISION_JSON}")"
info "Lifecycle decision: ${ACTION}"

INSTANCE_ID=""
SPOT_REQ_ID=""

case "${ACTION}" in
  reuse)
    INSTANCE_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["instance_id"])' <<< "${DECISION_JSON}")"
    SPOT_REQ_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("spot_request_id",""))' <<< "${DECISION_JSON}")"
    info "Reusing existing instance ${INSTANCE_ID}."
    ;;
  start_stopped)
    INSTANCE_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["instance_id"])' <<< "${DECISION_JSON}")"
    SPOT_REQ_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("spot_request_id",""))' <<< "${DECISION_JSON}")"
    info "Resuming manually stopped Spot instance ${INSTANCE_ID}..."
    aws_ec2 "${REGION}" "${PROFILE}" ec2 start-instances --instance-ids "${INSTANCE_ID}" >/dev/null
    ;;
  wait_spot_capacity)
    INSTANCE_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["instance_id"])' <<< "${DECISION_JSON}")"
    SPOT_REQ_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("spot_request_id",""))' <<< "${DECISION_JSON}")"
    info "Instance ${INSTANCE_ID} was stopped due to Spot capacity interruption; waiting for AWS EC2 to restart it (not calling StartInstances)..."
    ;;
  wait_spot_fulfilment)
    SPOT_REQ_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["spot_request_id"])' <<< "${DECISION_JSON}")"
    info "Waiting for existing Spot request ${SPOT_REQ_ID} to fulfil..."
    elapsed=0
    while (( elapsed < OP_TIMEOUT )); do
      R_DESC="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-spot-instance-requests --spot-instance-request-ids "${SPOT_REQ_ID}")"
      INSTANCE_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["SpotInstanceRequests"][0].get("InstanceId",""))' <<< "${R_DESC}")"
      if [[ -n "${INSTANCE_ID}" ]]; then
        break
      fi
      sleep 5
      elapsed=$((elapsed + 5))
    done
    [[ -n "${INSTANCE_ID}" ]] || die "Timed out waiting for Spot request ${SPOT_REQ_ID} fulfilment."
    ;;
  launch_new)
    AMI_ID="$(python3 -c 'import json,sys; from helpers.lockfile import load_lockfile; print(load_lockfile(sys.argv[1])["aws"]["ami_id"])' "${LOCK_FILE}")"
    IMG_DESC="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-images --image-ids "${AMI_ID}")" \
      || die "Locked AMI ${AMI_ID} is unavailable in ${REGION}; run 'gaming versions refresh'."
    ROOT_DEV="$(python3 -c 'import json,sys; imgs=json.loads(sys.stdin.read()).get("Images",[]); assert imgs; print(imgs[0].get("RootDeviceName","/dev/sda1"))' <<< "${IMG_DESC}")"
    UD_B64="$(python3 -m helpers.userdata render "${CONFIG_FILE}" | base64 -w0)"

    RUN_OUT=""
    for candidate in "${NET_CANDIDATES[@]}"; do
      CAND_SUB="${candidate%% *}"
      CAND_AZ="${candidate##* }"

      OFFER_CHECK="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instance-type-offerings \
        --location-type availability-zone \
        --filters "Name=instance-type,Values=g4dn.xlarge" "Name=location,Values=${CAND_AZ}")"
      if ! python3 -c 'import json,sys; o=json.loads(sys.stdin.read()).get("InstanceTypeOfferings",[]); sys.exit(0 if o else 1)' <<< "${OFFER_CHECK}"; then
        warn "g4dn.xlarge not offered in ${CAND_AZ}; skipping."
        continue
      fi

      PENDING_JSON="$(python3 -m helpers.state set-pending run_instances)"
      OP_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["operation_id"])' <<< "${PENDING_JSON}")"
      CLIENT_TOKEN="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["client_token"])' <<< "${PENDING_JSON}")"

      RUN_PAYLOAD_FILE="$(mktemp)"
      python3 - "${CONFIG_FILE}" "${AMI_ID}" "${CAND_SUB}" "${SG_ID}" "${PROF_ARN}" "${UD_B64}" "${PROJECT_ID}" "${OP_ID}" "${CLIENT_TOKEN}" "${ROOT_DEV}" > "${RUN_PAYLOAD_FILE}" <<'PY'
import json, sys
from helpers.aws_json import build_run_instances_payload
from helpers.config import load_config
cfg_p, ami, sub, sg, prof, ud, pid, op, ctok, rdev = sys.argv[1:]
cfg = load_config(cfg_p, strict_placeholders=True)
print(json.dumps(build_run_instances_payload(
    cfg=cfg, ami_id=ami, subnet_id=sub, security_group_id=sg,
    instance_profile_arn=prof, user_data_b64=ud,
    project_id=pid, operation_id=op, client_token=ctok, root_device_name=rdev
)))
PY

      info "Launching persistent Spot g4dn.xlarge instance (AMI=${AMI_ID}, AZ=${CAND_AZ}, ClientToken=${CLIENT_TOKEN})..."
      ERR_FILE="$(mktemp)"
      if RUN_OUT="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 run-instances --cli-input-json "file://${RUN_PAYLOAD_FILE}" 2>"${ERR_FILE}")"; then
        rm -f "${RUN_PAYLOAD_FILE}" "${ERR_FILE}"
        TARGET_SUBNET="${CAND_SUB}"
        TARGET_AZ="${CAND_AZ}"
        break
      fi
      ERR_MSG="$(cat "${ERR_FILE}")"
      rm -f "${RUN_PAYLOAD_FILE}" "${ERR_FILE}"
      if [[ "${ERR_MSG}" == *"InsufficientInstanceCapacity"* ]]; then
        warn "Insufficient g4dn.xlarge Spot capacity in ${CAND_AZ}; trying next AZ if available..."
        RUN_OUT=""
        continue
      fi
      die "RunInstances failed in ${CAND_AZ}: ${ERR_MSG}"
    done

    [[ -n "${RUN_OUT}" ]] || die "No Spot g4dn.xlarge capacity available in any candidate AZ (${NET_CANDIDATES[*]})."
    INSTANCE_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Instances"][0]["InstanceId"])' <<< "${RUN_OUT}")"
    SPOT_REQ_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Instances"][0].get("SpotInstanceRequestId",""))' <<< "${RUN_OUT}")"
    [[ -n "${SPOT_REQ_ID}" ]] || die "RunInstances did not return SpotInstanceRequestId."
    aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-spot-instance-requests --spot-instance-request-ids "${SPOT_REQ_ID}" >/dev/null
    ;;
esac

# Wait for instance running
info "Waiting for EC2 instance ${INSTANCE_ID} to reach running state..."
elapsed=0
while (( elapsed < OP_TIMEOUT )); do
  DESC_INST="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances --instance-ids "${INSTANCE_ID}")"
  ISTATE="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Reservations"][0]["Instances"][0]["State"]["Name"])' <<< "${DESC_INST}")"
  if [[ "${ISTATE}" == "running" ]]; then
    break
  fi
  sleep 5
  elapsed=$((elapsed + 5))
done
[[ "${ISTATE}" == "running" ]] || die "Instance ${INSTANCE_ID} did not reach running state within ${OP_TIMEOUT}s (current=${ISTATE})."

# Verify instance metadata, security group list, public IPv4, root volume ID
readarray -t INST_META < <(python3 - "${DESC_INST}" <<'PY'
import json, sys
inst = json.loads(sys.argv[1])["Reservations"][0]["Instances"][0]
print(inst.get("PublicIpAddress", ""))
print(inst.get("SpotInstanceRequestId", ""))
bdms = inst.get("BlockDeviceMappings", [])
print(bdms[0]["Ebs"]["VolumeId"] if bdms else "")
print(json.dumps([g["GroupId"] for g in inst.get("SecurityGroups", [])]))
PY
)
PUBLIC_IP="${INST_META[0]}"
SPOT_REQ_ID="${SPOT_REQ_ID:-${INST_META[1]}}"
ROOT_VOL_ID="${INST_META[2]}"
ATTACHED_SG_IDS="${INST_META[3]}"

[[ -n "${PUBLIC_IP}" ]] || die "Instance ${INSTANCE_ID} has no public IPv4 address."
[[ -n "${ROOT_VOL_ID}" ]] || die "Could not determine root EBS volume ID for ${INSTANCE_ID}."

# Confirm full attached security group list on the instance has zero extra inbound exposure
readarray -t ATTACHED_SGS_ARR < <(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])))' "${ATTACHED_SG_IDS}")
INSTANCE_SGS="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-security-groups --group-ids "${ATTACHED_SGS_ARR[@]}")"
python3 - "${INSTANCE_SGS}" "${SG_ID}" "${WG_PORT}" "${WG_SRC_CIDR}" <<'PY'
import json, sys
from helpers.aws_json import validate_security_group_exposure
groups = json.loads(sys.argv[1]).get("SecurityGroups", [])
validate_security_group_exposure(
    attached_groups=groups,
    expected_sg_id=sys.argv[2],
    expected_port=int(sys.argv[3]),
    expected_cidr=sys.argv[4],
)
PY

python3 -m helpers.state update-json >/dev/null <<EOF
{
  "lifecycle_state": "running",
  "aws": {
    "vpc_id": "${TARGET_VPC}",
    "subnet_id": "${TARGET_SUBNET}",
    "availability_zone": "${TARGET_AZ}",
    "security_group_id": "${SG_ID}",
    "iam_role_name": "${ROLE_NAME}",
    "iam_role_arn": "${ROLE_ARN}",
    "instance_profile_name": "${PROF_NAME}",
    "instance_profile_arn": "${PROF_ARN}",
    "spot_request_id": "${SPOT_REQ_ID}",
    "instance_id": "${INSTANCE_ID}",
    "root_volume_id": "${ROOT_VOL_ID}"
  }
}
EOF
python3 -m helpers.state clear-pending >/dev/null

# Wait for EC2 status checks and SSM Online
info "Waiting for SSM Agent Online on ${INSTANCE_ID}..."
elapsed=0
SSM_ONLINE="false"
while (( elapsed < OP_TIMEOUT )); do
  SSM_INFO="$(aws_ec2 "${REGION}" "${PROFILE}" ssm describe-instance-information --filters "Key=InstanceIds,Values=${INSTANCE_ID}" 2>/dev/null || echo '{"InstanceInformationList":[]}')"
  PING="$(python3 -c 'import json,sys; lst=json.loads(sys.stdin.read()).get("InstanceInformationList",[]); print(lst[0].get("PingStatus","") if lst else "")' <<< "${SSM_INFO}")"
  if [[ "${PING}" == "Online" ]]; then
    SSM_ONLINE="true"
    break
  fi
  sleep 10
  elapsed=$((elapsed + 10))
done

if [[ "${SSM_ONLINE}" != "true" ]]; then
  warn "SSM Agent did not come Online within ${OP_TIMEOUT}s. Collecting read-only EC2 console diagnostics..."
  aws_ec2 "${REGION}" "${PROFILE}" ec2 get-console-output --instance-id "${INSTANCE_ID}" --latest || true
  die "SSM is offline for ${INSTANCE_ID}. Public SSH fallback is disabled by policy. Inspect console output or run 'gaming logs'."
fi
info "SSM Online."

# Wait for staged provisioner to finish (including any controlled NVIDIA reboot)
info "Waiting for staged systemd provisioner readiness..."
elapsed=0
PROV_STATUS=""
while (( elapsed < PHASE_TIMEOUT )); do
  PROV_STATUS="$(ssm_run_shell "${REGION}" "${PROFILE}" "${INSTANCE_ID}" \
    'cat /var/lib/cloud-gaming/provisioning/status 2>/dev/null || echo "pending"' 60 2>/dev/null | tr -d '[:space:]' || echo "ssm_restarting")"
  if [[ "${PROV_STATUS}" == "ready" ]]; then
    break
  fi
  if [[ "${PROV_STATUS}" == failed:* ]]; then
    die "Remote provisioning failed (${PROV_STATUS}). Run 'gaming logs' for details."
  fi
  sleep 15
  elapsed=$((elapsed + 15))
done
[[ "${PROV_STATUS}" == "ready" ]] || die "Timed out waiting for staged provisioning readiness (last=${PROV_STATUS})."
info "Staged provisioning complete (ready)."

# Update DuckDNS explicitly with EC2 public IPv4
if [[ "${DUCK_ENABLED}" == "true" ]]; then
  info "Updating DuckDNS ${DUCK_HOST} -> ${PUBLIC_IP}..."
  python3 -m helpers.duckdns update "${DUCK_HOST}" "${DUCK_TOKEN_FILE}" "${PUBLIC_IP}" "${DUCK_WAIT}" >/dev/null
  python3 -m helpers.state update-json >/dev/null <<EOF
{"duckdns": {"hostname": "${DUCK_HOST}", "last_ip": "${PUBLIC_IP}", "stale": false}}
EOF
  info "DuckDNS updated and verified."
fi

# Retrieve WireGuard server public key & register client public key over SSM
SERVER_PUB="$(ssm_run_shell "${REGION}" "${PROFILE}" "${INSTANCE_ID}" 'cat /etc/wireguard/server.pub' 30 | tr -d '[:space:]')"
python3 -c 'from helpers.config import validate_wireguard_public_key; import sys; validate_wireguard_public_key(sys.argv[1])' "${SERVER_PUB}" >/dev/null

ssm_run_shell "${REGION}" "${PROFILE}" "${INSTANCE_ID}" \
  "/usr/local/sbin/cloud-gaming-wg-peer '${CLIENT_PUB}' '${WG_CLIENT_IP}'" 30 >/dev/null

# Optionally install validated SSH public key (never reads or transfers private key)
if [[ "${SSH_ENABLED}" == "true" && -n "${SSH_PUB_LINE}" ]]; then
  SSH_PUB_B64="$(printf '%s\n' "${SSH_PUB_LINE}" | base64 -w0)"
  ssm_run_shell "${REGION}" "${PROFILE}" "${INSTANCE_ID}" \
    "install -d -m 0700 -o gaming -g gaming /home/gaming/.ssh && echo '${SSH_PUB_B64}' | base64 -d > /home/gaming/.ssh/authorized_keys && chown gaming:gaming /home/gaming/.ssh/authorized_keys && chmod 0600 /home/gaming/.ssh/authorized_keys" 30 >/dev/null
  info "Delivered validated SSH public key to /home/gaming/.ssh/authorized_keys."
fi

CONF_PATH="$(render_client_wg_conf "${SERVER_PUB}")"
python3 -m helpers.state update-json >/dev/null <<EOF
{"wireguard": {"server_public_key": "${SERVER_PUB}", "client_config_path": "${CONF_PATH}"}}
EOF

if sudo wg show "${WG_IFACE}" >/dev/null 2>&1; then
  # shellcheck disable=SC2153
  "${ROOT_DIR}/scripts/vpn.sh" refresh
elif [[ "${AUTO_VPN}" == "true" ]]; then
  # shellcheck disable=SC2153
  "${ROOT_DIR}/scripts/vpn.sh" up
fi

# Final server-side validation summary via SSM
HEALTH_OUT="$(ssm_run_shell "${REGION}" "${PROFILE}" "${INSTANCE_ID}" 'cat /var/lib/cloud-gaming/provisioning/readiness.json && wg show wg0 | grep -c peer' 30)"
info "Server readiness probe output: ${HEALTH_OUT}"

echo ""
echo "=== Cloud Gaming Ready ==="
echo "  Instance ID:          ${INSTANCE_ID} (${REGION} / ${TARGET_AZ})"
echo "  Spot Request ID:      ${SPOT_REQ_ID}"
echo "  Root EBS Volume:      ${ROOT_VOL_ID}"
echo "  Public IPv4:          ${PUBLIC_IP}"
echo "  DuckDNS Hostname:     ${DUCK_HOST} -> ${PUBLIC_IP}"
echo "  WireGuard ClientCfg:  ${CONF_PATH}"
echo "  Moonlight Host IP:    $(cfg_val sunshine.bind_address)"
echo "  Server Readiness:     infrastructure running; SSM online; WireGuard ready; GPU/NVENC/Xorg/Sunshine ready"
echo "  Client Stream Test:   not yet performed (manual Moonlight desktop/audio confirmation required)"
echo "  Next Command:         gaming vpn up"

