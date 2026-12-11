#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

TARGET="all"
PULL_SECRET_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      TARGET="$2"
      shift 2
      ;;
    --pull-secret)
      PULL_SECRET_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--target all|kind|crc] [--pull-secret /path/to/pull-secret.txt]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

case "${TARGET}" in
  all|kind|crc) ;;
  *) echo "ERROR: --target must be one of: all, kind, crc" >&2; exit 1 ;;
esac

load_project_config
ensure_azure_login
require_cmd ssh
require_cmd scp

STATE="$(get_vm_power_state)"
if [[ "${STATE,,}" != *"running"* ]]; then
  echo "ERROR: VM '${VM_NAME}' is not running (current state: ${STATE}). Start it first with ./scripts/start-vm.sh" >&2
  exit 1
fi

VM_IP="$(get_vm_public_ip)"
wait_for_ssh "${VM_IP}" 120
wait_for_cloud_init "${VM_IP}" 900

build_ssh_opts
REMOTE="${ADMIN_USERNAME}@${VM_IP}"

echo "Uploading VM helper scripts to ${REMOTE}:~/vm-scripts/ ..."
ssh "${SSH_OPTS[@]}" "${REMOTE}" 'mkdir -p ~/vm-scripts ~/.kube ~/.crc'
scp "${SSH_OPTS[@]}" \
  "${REPO_ROOT}/vm-scripts/kind-config.yaml" \
  "${REPO_ROOT}/vm-scripts/init-kind.sh" \
  "${REPO_ROOT}/vm-scripts/init-crc.sh" \
  "${REPO_ROOT}/vm-scripts/vm-status.sh" \
  "${REMOTE}:~/vm-scripts/"

ssh "${SSH_OPTS[@]}" "${REMOTE}" "sed -i 's/\r\$//' ~/vm-scripts/* && chmod +x ~/vm-scripts/*.sh"

if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "kind" ]; then
  echo ""
  echo "=== Setting up kind cluster '${KIND_CLUSTER_NAME}' (Podman provider) ==="
  ssh "${SSH_OPTS[@]}" "${REMOTE}" "~/vm-scripts/init-kind.sh '${KIND_CLUSTER_NAME}' '${KIND_API_PORT}'"
fi

if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "crc" ]; then
  SECRET_FILE="${PULL_SECRET_PATH}"
  if [ -n "${PULL_SECRET_OVERRIDE}" ]; then
    SECRET_FILE="$(expand_user_path "${PULL_SECRET_OVERRIDE}")"
  fi
  if [ ! -f "${SECRET_FILE}" ]; then
    echo "ERROR: Red Hat pull secret not found at '${SECRET_FILE}'." >&2
    echo "Download it from https://console.redhat.com/openshift/create/local and set PULL_SECRET_PATH in config.env (or pass --pull-secret)." >&2
    exit 1
  fi

  echo ""
  echo "=== Uploading Red Hat pull secret and setting up CRC (OpenShift Local) ==="
  scp "${SSH_OPTS[@]}" "${SECRET_FILE}" "${REMOTE}:~/.crc/pull-secret.txt"
  ssh "${SSH_OPTS[@]}" "${REMOTE}" "chmod 600 ~/.crc/pull-secret.txt && ~/vm-scripts/init-crc.sh ~/.crc/pull-secret.txt '${CRC_CPUS}' '${CRC_MEMORY_MIB}' '${CRC_DISK_SIZE_GB}'"
fi

echo ""
echo "=== Cluster setup complete ==="
echo "Next steps:"
echo "  1. Download kubeconfigs : ./scripts/get-kubeconfig.sh --target ${TARGET} --merge"
echo "  2. Open SSH tunnel      : ./scripts/tunnel.sh"
