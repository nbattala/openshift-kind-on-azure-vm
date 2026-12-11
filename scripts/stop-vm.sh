#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

SKIP_CRC_STOP=false
NO_WAIT=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-crc-stop) SKIP_CRC_STOP=true; shift ;;
    --no-wait) NO_WAIT=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--skip-crc-stop] [--no-wait]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

load_project_config
ensure_azure_login

STATE="$(get_vm_power_state)"
echo "Current VM power state: ${STATE}"

if [[ "${STATE,,}" == *"deallocated"* ]]; then
  echo "VM '${VM_NAME}' is already deallocated."
  exit 0
fi

if [ "${SKIP_CRC_STOP}" = "false" ] && [[ "${STATE,,}" == *"running"* ]]; then
  VM_IP="$(get_vm_public_ip 2>/dev/null || true)"
  if [ -n "${VM_IP}" ]; then
    build_ssh_opts
    TARGET="${ADMIN_USERNAME}@${VM_IP}"
    echo "Gracefully stopping CRC on ${TARGET} (if running)..."
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${TARGET}" \
      "if command -v crc >/dev/null 2>&1 && crc status 2>/dev/null | grep -qi 'Running'; then crc stop; else echo 'CRC is not running.'; fi" \
      || echo "Warning: Could not gracefully stop CRC over SSH. Proceeding with VM deallocation."
  fi
fi

echo "Deallocating Azure VM '${VM_NAME}' (stops compute billing) ..."
if [ "${NO_WAIT}" = "true" ]; then
  az vm deallocate --resource-group "${RESOURCE_GROUP}" --name "${VM_NAME}" --no-wait --only-show-errors
  echo "Deallocation requested (running asynchronously). Check status with ./scripts/status-vm.sh"
else
  az vm deallocate --resource-group "${RESOURCE_GROUP}" --name "${VM_NAME}" --only-show-errors
  echo "VM '${VM_NAME}' is now stopped and deallocated."
fi
