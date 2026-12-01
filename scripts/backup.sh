#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

SUBCMD="${1:-list}"
shift || true
AUTO_YES="false"
for arg in "$@"; do
  case "${arg}" in
    --yes) AUTO_YES="true" ;;
    *) die "Unknown option for backup: ${arg}" ;;
  esac
done

REGION="$(cfg_val aws.region)"
PROFILE="$(cfg_val aws.profile)"
BACKUPS_ENABLED="$(cfg_val backup.manual_snapshots_enabled)"
ST_JSON="$(python3 -m helpers.state get)"
PROJECT_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["project_id"])' <<< "${ST_JSON}")"

case "${SUBCMD}" in
  list)
    SNAPS_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-snapshots \
      --owner-ids self \
      --filters "Name=tag:ProjectId,Values=${PROJECT_ID}" "Name=tag:Role,Values=manual-backup")"
    python3 - "${PROJECT_ID}" "${SNAPS_JSON}" <<'PY'
import json, sys
data = json.loads(sys.argv[2]).get("Snapshots", [])
if not data:
    print(f"No manual backup snapshots found for ProjectId={sys.argv[1]}.")
else:
    for s in data:
        print(f"{s['SnapshotId']}  state={s['State']}  size={s['VolumeSize']}GiB  started={s['StartTime']}")
PY
    ;;
  create)
    [[ "${BACKUPS_ENABLED}" == "true" ]] || die "Manual snapshots are disabled in config.toml (backup.manual_snapshots_enabled=false)"
    acquire_project_lock

    INST_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-instances \
      --filters "Name=tag:ProjectId,Values=${PROJECT_ID}")"
    VOL_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-volumes \
      --filters "Name=tag:ProjectId,Values=${PROJECT_ID}" "Name=tag:Role,Values=gaming-root")"

    readarray -t INFO_LINES < <(python3 - "${PROJECT_ID}" "${INST_JSON}" "${VOL_JSON}" <<'PY'
import json, sys
pid = sys.argv[1]
inst_res = json.loads(sys.argv[2]).get("Reservations", [])
insts = [i for r in inst_res for i in r.get("Instances", []) if i.get("State", {}).get("Name") != "terminated"]
vols = json.loads(sys.argv[3]).get("Volumes", [])
if len(insts) != 1:
    raise SystemExit(f"Expected 1 active/stopped instance for backup, found {len(insts)}")
inst = insts[0]
state = inst["State"]["Name"]
if state != "stopped":
    raise SystemExit(f"Instance {inst['InstanceId']} is {state!r}; stop it with 'gaming pause' first for filesystem consistency.")
if len(vols) != 1:
    raise SystemExit(f"Expected 1 tagged root volume, found {len(vols)}")
v = vols[0]
print(inst["InstanceId"])
print(v["VolumeId"])
print(v["Size"])
PY
)
    INST_ID="${INFO_LINES[0]}"
    VOL_ID="${INFO_LINES[1]}"
    VOL_SIZE="${INFO_LINES[2]}"

    echo "Manual EBS snapshot plan:"
    echo "  ProjectId: ${PROJECT_ID}"
    echo "  Instance:  ${INST_ID} (stopped)"
    echo "  Volume:    ${VOL_ID} (${VOL_SIZE} GiB)"
    echo "  Note:      EBS snapshots incur ongoing AWS storage charges until deleted."
    confirm_yn "Create tagged manual snapshot of ${VOL_ID}?" "${AUTO_YES}" || die "Backup cancelled."

    TS="$(date -u +%Y%m%dT%H%M%SZ)"
    SNAP_OUT="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 create-snapshot \
      --volume-id "${VOL_ID}" \
      --description "cloud-gaming manual backup ${TS}" \
      --tag-specifications "ResourceType=snapshot,Tags=[{Key=Name,Value=cloud-gaming-backup-${TS}},{Key=Project,Value=cloud-gaming},{Key=ProjectId,Value=${PROJECT_ID}},{Key=ManagedBy,Value=gaming-cli},{Key=Role,Value=manual-backup},{Key=CreatedAt,Value=${TS}}]")"
    SNAP_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["SnapshotId"])' <<< "${SNAP_OUT}")"
    info "Created snapshot ${SNAP_ID}; waiting for completion (bounded timeout)..."
    aws_ec2 "${REGION}" "${PROFILE}" ec2 wait snapshot-completed --snapshot-ids "${SNAP_ID}"
    info "Snapshot ${SNAP_ID} completed."
    ;;
  *)
    die "Unknown backup subcommand: ${SUBCMD} (expected create or list)"
    ;;
esac

