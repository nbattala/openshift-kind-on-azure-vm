#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

UPDATE_SSH_IP=true
START_KIND=true
START_CRC=true
NO_WAIT=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update-ssh-ip) UPDATE_SSH_IP=true; shift ;;
    --skip-ssh-ip) UPDATE_SSH_IP=false; shift ;;
    --start-kind) START_KIND=true; shift ;;
    --start-crc) START_CRC=true; shift ;;
    --skip-kind) START_KIND=false; shift ;;
    --skip-crc) START_CRC=false; shift ;;
    --no-wait) NO_WAIT=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--skip-ssh-ip] [--skip-kind] [--skip-crc] [--no-wait]"
      echo "By default, refreshes the NSG SSH IP rule, starts the VM, and starts both kind and CRC."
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
  echo "Syncing VM helper scripts and starting kind cluster '${KIND_CLUSTER_NAME}'..."
  sync_vm_scripts "${TARGET}"
  ssh "${SSH_OPTS[@]}" "${TARGET}" "~/vm-scripts/init-kind.sh --name '${KIND_CLUSTER_NAME}' --port '${KIND_API_PORT}' --rwx-sc '${RWX_STORAGE_CLASS}'"
fi

if [ "${START_CRC}" = "true" ]; then
  echo "Starting CRC (OpenShift Local) cluster..."
  # Clean up stale docker.sock left behind if the VM shut down abruptly (e.g. Azure auto-shutdown)
  ssh "${SSH_OPTS[@]}" "${TARGET}" "
    if [ ! -d ~/.crc/machines/crc ]; then
      echo 'CRC is not initialized yet — skipping (run ./scripts/setup-clusters.sh --target crc first).'
    elif crc status 2>/dev/null | grep -qi 'CRC VM:.*Running'; then
      echo 'CRC is already running.'
    else
      rm -f ~/.crc/machines/crc/docker.sock
      systemctl --user restart crc-daemon.service 2>/dev/null || true
      crc start
    fi
  "
fi

echo ""
echo "VM '${VM_NAME}' is running at ${VM_IP}"
echo "SSH    : ssh -i ${SSH_PRIVATE_KEY_PATH} ${TARGET}"
echo "Tunnel : ./scripts/tunnel.sh"
