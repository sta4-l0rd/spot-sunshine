#!/usr/bin/env bash
set -euo pipefail

# Reboot-safe staged provisioner invoked by cloud-gaming-provisioner.service.
# Resumes from the first incomplete phase and never re-runs completed phases.

STATE_DIR="/var/lib/cloud-gaming/provisioning"
PHASES_DIR="${STATE_DIR}/phases"
ATTEMPTS_DIR="${STATE_DIR}/attempts"
SCRIPTS_DIR="/opt/cloud-gaming/cloud-init/scripts"
STATUS_FILE="${STATE_DIR}/status"

mkdir -p "${PHASES_DIR}" "${ATTEMPTS_DIR}"

if [[ -f "${STATE_DIR}/failed" ]]; then
  echo "[$(date -Is)] Provisioner is in FAILED state; manual investigation required."
  exit 1
fi

MAX_RETRIES="$(python3 -c 'import json; print(json.load(open("/etc/cloud-gaming/bootstrap.json"))["max_phase_retries"])')"

mark_done() {
  local phase="$1"
  local tmp
  tmp="$(mktemp "${PHASES_DIR}/.${phase}.done.XXXXXX")"
  date -Is > "${tmp}"
  mv -f "${tmp}" "${PHASES_DIR}/${phase}.done"
}

write_status() {
  local msg="$1"
  local tmp
  tmp="$(mktemp "${STATE_DIR}/.status.XXXXXX")"
  printf '%s\n' "${msg}" > "${tmp}"
  mv -f "${tmp}" "${STATUS_FILE}"
}

run_phase() {
  local phase="$1"
  shift
  local marker="${PHASES_DIR}/${phase}.done"
  if [[ -f "${marker}" ]]; then
    echo "[$(date -Is)] Phase ${phase} already complete; skipping."
    return 0
  fi

  local attempt_file="${ATTEMPTS_DIR}/${phase}.count"
  local attempts=0
  if [[ -f "${attempt_file}" ]]; then
    attempts="$(cat "${attempt_file}")"
  fi
  attempts=$((attempts + 1))
  printf '%s\n' "${attempts}" > "${attempt_file}"

  if (( attempts > MAX_RETRIES )); then
    write_status "failed:${phase}:max_retries_exceeded"
    date -Is > "${STATE_DIR}/failed"
    echo "[$(date -Is)] ERROR: Phase ${phase} exceeded max retries (${MAX_RETRIES})."
    exit 1
  fi

  write_status "running:${phase}:attempt_${attempts}"
  echo "[$(date -Is)] Running phase ${phase} (attempt ${attempts}/${MAX_RETRIES})..."
  "$@"
  mark_done "${phase}"
  echo "[$(date -Is)] Completed phase ${phase}."
}

run_phase "00-bootstrap" "${SCRIPTS_DIR}/bootstrap-base.sh"
run_phase "10-network" bash -c "'${SCRIPTS_DIR}/configure-wireguard.sh' && '${SCRIPTS_DIR}/configure-firewall.sh'"
run_phase "20-nvidia" "${SCRIPTS_DIR}/install-nvidia.sh"
run_phase "30-desktop" bash -c "'${SCRIPTS_DIR}/install-desktop.sh' && '${SCRIPTS_DIR}/configure-headless-display.sh'"
run_phase "40-streaming" "${SCRIPTS_DIR}/install-sunshine.sh"
run_phase "50-steam" "${SCRIPTS_DIR}/install-steam.sh"
run_phase "60-validate" "${SCRIPTS_DIR}/health-check.sh"

write_status "ready"
systemctl disable cloud-gaming-provisioner.service >/dev/null 2>&1 || true
echo "[$(date -Is)] All provisioning phases complete; machine is ready."

