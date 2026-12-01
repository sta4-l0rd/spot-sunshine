#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

SUBCMD="${1:-show}"
shift || true
AUTO_YES="false"
for arg in "$@"; do
  case "${arg}" in
    --yes) AUTO_YES="true" ;;
    *) die "Unknown option for versions: ${arg}" ;;
  esac
done

LOCK_FILE="$(cfg_val versions.lock_file)"

case "${SUBCMD}" in
  show)
    python3 -m helpers.lockfile show "${LOCK_FILE}"
    ST_JSON="$(python3 -m helpers.state get)"
    INST_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["aws"].get("instance_id",""))' <<< "${ST_JSON}")"
    REGION="$(cfg_val aws.region)"
    PROFILE="$(cfg_val aws.profile)"
    if [[ -n "${INST_ID}" ]]; then
      info "--- Checking remote installed package drift via SSM (if online) ---"
      if ssm_run_shell "${REGION}" "${PROFILE}" "${INST_ID}" \
        "dpkg-query -W -f='\${Package}=\${Version}\n' nvidia-driver-* sunshine wireguard-tools xserver-xorg-core xfce4-session 2>/dev/null || true" 30; then
        true
      else
        warn "Remote instance not currently reachable via SSM; showing local lockfile only."
      fi
    fi
    ;;
  refresh)
    acquire_project_lock
    REGION="$(cfg_val aws.region)"
    PROFILE="$(cfg_val aws.profile)"
    OS_RELEASE="$(cfg_val instance.os_release)"
    AMI_PARAM="$(cfg_val instance.ami_parameter)"
    BUNDLE_URL="$(cfg_val provisioning.bundle_url)"
    BUNDLE_SHA="$(cfg_val provisioning.bundle_sha256)"

    info "Resolving Canonical AMI from SSM parameter ${AMI_PARAM}..."
    SSM_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ssm get-parameter --name "${AMI_PARAM}")"
    AMI_ID="$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["Parameter"]["Value"])' <<< "${SSM_JSON}")"
    IMG_JSON="$(aws_ec2 "${REGION}" "${PROFILE}" ec2 describe-images --image-ids "${AMI_ID}")"
    AMI_OWNER="$(python3 -c 'import json,sys; imgs=json.loads(sys.stdin.read())["Images"]; print(imgs[0]["OwnerId"])' <<< "${IMG_JSON}")"

    # Pin verified stable defaults or allow operator override via env for explicit refresh
    NVIDIA_PKG="${CLOUD_GAMING_NVIDIA_PKG:-nvidia-driver-550}"
    NVIDIA_VER="${CLOUD_GAMING_NVIDIA_VER:-550.120-0ubuntu0.24.04.1}"
    NVIDIA_ORIGIN="${CLOUD_GAMING_NVIDIA_ORIGIN:-Ubuntu ${OS_RELEASE} restricted}"
    SUNSHINE_VER="${CLOUD_GAMING_SUNSHINE_VER:-v2025.628.4510}"
    SUNSHINE_URL="${CLOUD_GAMING_SUNSHINE_URL:-https://github.com/LizardByte/Sunshine/releases/download/${SUNSHINE_VER}/sunshine-ubuntu-${OS_RELEASE}-amd64.deb}"
    SUNSHINE_SHA="${CLOUD_GAMING_SUNSHINE_SHA:-}"
    if [[ -z "${SUNSHINE_SHA}" ]]; then
      info "Fetching SHA-256 of pinned Sunshine asset ${SUNSHINE_URL}..."
      TMP_DEB="$(mktemp)"
      trap 'rm -f "${TMP_DEB}"' EXIT
      curl -fsSL --retry 2 "${SUNSHINE_URL}" -o "${TMP_DEB}"
      SUNSHINE_SHA="$(sha256sum "${TMP_DEB}" | awk '{print $1}')"
    fi
    GIT_COMMIT="$(git -C "${ROOT_DIR}" rev-parse HEAD 2>/dev/null || echo "untracked")"

    python3 - "${LOCK_FILE}" "${REGION}" "${OS_RELEASE}" "${AMI_PARAM}" "${AMI_ID}" "${AMI_OWNER}" \
      "${NVIDIA_PKG}" "${NVIDIA_VER}" "${NVIDIA_ORIGIN}" "${SUNSHINE_VER}" "${SUNSHINE_URL}" "${SUNSHINE_SHA}" \
      "${BUNDLE_URL}" "${BUNDLE_SHA}" "${GIT_COMMIT}" "${AUTO_YES}" <<'PY'
import pathlib, sys
from helpers.lockfile import LockfileError, build_lock_record, diff_locks, load_lockfile, write_lockfile

(lock_file, region, os_rel, ssm_param, ami_id, ami_owner,
 nv_pkg, nv_ver, nv_org, sun_ver, sun_url, sun_sha,
 b_url, b_sha, git_rev, auto_yes) = sys.argv[1:]

old = None
if pathlib.Path(lock_file).is_file() and pathlib.Path(lock_file).stat().st_size > 0:
    try:
        old = load_lockfile(lock_file)
    except LockfileError:
        old = None
new = build_lock_record(
    region=region,
    os_release=os_rel,
    ssm_parameter=ssm_param,
    ami_id=ami_id,
    ami_owner_id=ami_owner,
    nvidia_driver_name=nv_pkg,
    nvidia_driver_version=nv_ver,
    nvidia_repo_origin=nv_org,
    sunshine_version=sun_ver,
    sunshine_url=sun_url,
    sunshine_sha256=sun_sha,
    bundle_version=b_url.rsplit("/", 1)[-1],
    bundle_url=b_url,
    bundle_sha256=b_sha,
    git_commit=git_rev,
)
diffs = diff_locks(old, new)
print("Proposed version lock changes:")
for line in (diffs or ["(no changes)"]):
    print("  " + line)
if auto_yes != "true":
    ans = input("Write updated versions.lock.toml? [y/N]: ").strip().lower()
    if ans not in ("y", "yes"):
        raise SystemExit("Aborted lockfile update.")
write_lockfile(new, lock_file)
print(f"Wrote version lockfile: {lock_file}")
PY
    ;;
  *)
    die "Unknown versions subcommand: ${SUBCMD} (expected show or refresh)"
    ;;
esac

