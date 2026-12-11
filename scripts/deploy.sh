#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

SKIP_WHAT_IF=false
AUTO_YES=false
NO_WAIT=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-what-if) SKIP_WHAT_IF=true; shift ;;
    -y|--yes) AUTO_YES=true; shift ;;
    --no-wait) NO_WAIT=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--skip-what-if] [-y|--yes] [--no-wait]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

load_project_config
ensure_azure_login
ensure_standard_security_feature
require_cmd ssh
require_cmd scp

if [ ! -f "${SSH_PUBLIC_KEY_PATH}" ]; then
  echo "ERROR: SSH public key not found at '${SSH_PUBLIC_KEY_PATH}'." >&2
  echo "Generate one with 'ssh-keygen -t ed25519' or update SSH_PUBLIC_KEY_PATH in config.env." >&2
  exit 1
fi
PUB_KEY="$(tr -d '\r\n' < "${SSH_PUBLIC_KEY_PATH}")"

SSH_SOURCE="${ALLOWED_SSH_SOURCE_ADDRESS}"
if [ -z "${SSH_SOURCE}" ]; then
  SSH_SOURCE="$(get_my_public_ip_cidr)"
  echo "Auto-detected public IP for NSG SSH allowlist: ${SSH_SOURCE}"
fi

TEMPLATE_FILE="$(to_native_path "${REPO_ROOT}/infra/main.bicep")"
ENABLE_SHUTDOWN_BOOL="false"
if [ "${ENABLE_AUTO_SHUTDOWN,,}" = "true" ]; then
  ENABLE_SHUTDOWN_BOOL="true"
fi

echo "Ensuring resource group '${RESOURCE_GROUP}' exists in '${LOCATION}' ..."
az group create \
  --name "${RESOURCE_GROUP}" \
  --location "${LOCATION}" \
  --only-show-errors >/dev/null

DEPLOY_PARAMS=(
  "vmName=${VM_NAME}"
  "vmSize=${VM_SIZE}"
  "osDiskSizeGB=${OS_DISK_SIZE_GB}"
  "adminUsername=${ADMIN_USERNAME}"
  "adminPublicKey=${PUB_KEY}"
  "allowedSshSourceAddress=${SSH_SOURCE}"
  "availabilityZone=${AVAILABILITY_ZONE}"
  "enableAutoShutdown=${ENABLE_SHUTDOWN_BOOL}"
  "autoShutdownTimeUtc=${AUTO_SHUTDOWN_TIME_UTC}"
)

if [ "${SKIP_WHAT_IF}" = "false" ]; then
  echo ""
  echo "Running Bicep what-if preview..."
  az deployment group what-if \
    --resource-group "${RESOURCE_GROUP}" \
    --template-file "${TEMPLATE_FILE}" \
    --parameters "${DEPLOY_PARAMS[@]}" \
    --only-show-errors
fi

if [ "${AUTO_YES}" = "false" ]; then
  read -r -p "Proceed with deploying VM '${VM_NAME}' (${VM_SIZE})? [y/N] " confirm
  if [[ ! "${confirm}" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    echo "Deployment cancelled."
    exit 0
  fi
fi

echo ""
echo "Deploying Bicep template..."
VM_IP="$(az deployment group create \
  --name "deploy-${VM_NAME}-$(date +%Y%m%d-%H%M%S)" \
  --resource-group "${RESOURCE_GROUP}" \
  --template-file "${TEMPLATE_FILE}" \
  --parameters "${DEPLOY_PARAMS[@]}" \
  --query 'properties.outputs.publicIpAddress.value' \
  --output tsv \
  --only-show-errors | tr -d '[:space:]')"

echo ""
echo "=== VM Deployed Successfully ==="
echo "Resource Group : ${RESOURCE_GROUP}"
echo "VM Name        : ${VM_NAME}"
echo "VM Size        : ${VM_SIZE}"
echo "Public IP      : ${VM_IP}"
echo "SSH Command    : ssh -i ${SSH_PRIVATE_KEY_PATH} ${ADMIN_USERNAME}@${VM_IP}"

if [ "${NO_WAIT}" = "false" ]; then
  wait_for_ssh "${VM_IP}" 300
  wait_for_cloud_init "${VM_IP}" 900
fi

echo ""
echo "Next steps:"
echo "  1. Initialize kind and/or CRC OpenShift:  ./scripts/setup-clusters.sh --target all"
echo "  2. Download kubeconfigs locally:          ./scripts/get-kubeconfig.sh --merge"
echo "  3. Start SSH tunnel to reach clusters:    ./scripts/tunnel.sh"
echo "  4. Stop (deallocate) VM when finished:    ./scripts/stop-vm.sh"
