#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

load_project_config
ensure_azure_login

STATE="$(get_vm_power_state)"
VM_IP="$(get_vm_public_ip 2>/dev/null || echo '(unavailable)')"

echo "=== Azure VM Status ==="
echo "Resource Group : ${RESOURCE_GROUP}"
echo "VM Name        : ${VM_NAME}"
echo "VM Size        : ${VM_SIZE}"
echo "Power State    : ${STATE}"
echo "Public IP      : ${VM_IP}"

if [[ "${STATE,,}" == *"running"* ]] && [ "${VM_IP}" != "(unavailable)" ]; then
  echo ""
  build_ssh_opts
  TARGET="${ADMIN_USERNAME}@${VM_IP}"
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${TARGET}" 'bash -s' < "${REPO_ROOT}/vm-scripts/vm-status.sh"
fi
