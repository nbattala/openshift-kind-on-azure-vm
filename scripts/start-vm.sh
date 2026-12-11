#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

UPDATE_SSH_IP=false
START_KIND=false
START_CRC=false
NO_WAIT=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update-ssh-ip) UPDATE_SSH_IP=true; shift ;;
    --start-kind) START_KIND=true; shift ;;
    --start-crc) START_CRC=true; shift ;;
    --no-wait) NO_WAIT=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--update-ssh-ip] [--start-kind] [--start-crc] [--no-wait]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

load_project_config
ensure_azure_login

if [ "${UPDATE_SSH_IP}" = "true" ]; then
  update_nsg_ssh_source_ip
fi

echo "Starting Azure VM '${VM_NAME}' in resource group '${RESOURCE_GROUP}' ..."
if [ "${NO_WAIT}" = "true" ]; then
  az vm start --resource-group "${RESOURCE_GROUP}" --name "${VM_NAME}" --no-wait --only-show-errors
  echo "Start requested (running asynchronously). Check progress with ./scripts/status-vm.sh"
  exit 0
fi

az vm start --resource-group "${RESOURCE_GROUP}" --name "${VM_NAME}" --only-show-errors
VM_IP="$(get_vm_public_ip)"
wait_for_ssh "${VM_IP}" 300

build_ssh_opts
TARGET="${ADMIN_USERNAME}@${VM_IP}"

if [ "${START_KIND}" = "true" ]; then
  echo "Ensuring kind cluster '${KIND_CLUSTER_NAME}' containers are started..."
  ssh "${SSH_OPTS[@]}" "${TARGET}" "~/vm-scripts/init-kind.sh '${KIND_CLUSTER_NAME}' '${KIND_API_PORT}'"
fi

if [ "${START_CRC}" = "true" ]; then
  echo "Starting CRC (OpenShift Local) cluster..."
  ssh "${SSH_OPTS[@]}" "${TARGET}" "crc start"
fi

echo ""
echo "VM '${VM_NAME}' is running at ${VM_IP}"
echo "SSH    : ssh -i ${SSH_PRIVATE_KEY_PATH} ${TARGET}"
echo "Tunnel : ./scripts/tunnel.sh"
