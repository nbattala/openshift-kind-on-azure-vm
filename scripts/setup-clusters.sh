#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

TARGET="all"
PULL_SECRET_OVERRIDE=""
KIND_IMAGE_OVERRIDE=""
KIND_VERSION_OVERRIDE=""
CRC_VERSION_OVERRIDE=""
RECREATE=false
PRUNE_CACHE=false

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
    --kind-image)
      KIND_IMAGE_OVERRIDE="$2"
      shift 2
      ;;
    --kind-version)
      KIND_VERSION_OVERRIDE="$2"
      shift 2
      ;;
    --crc-version)
      CRC_VERSION_OVERRIDE="$2"
      shift 2
      ;;
    --recreate)
      RECREATE=true
      shift
      ;;
    --prune-cache)
      PRUNE_CACHE=true
      shift
      ;;
    -h|--help)
      cat <<EOF
Usage: $0 [options]

Options:
  --target all|kind|crc            Which cluster(s) to set up (default: all)
  --pull-secret <path>             Override PULL_SECRET_PATH from config.env
  --kind-image <image>             Kubernetes node image for kind (e.g. kindest/node:v1.32.2)
  --kind-version <ver|latest>      Install/upgrade kind CLI binary (e.g. v0.27.0 or latest)
  --crc-version <ver|latest>       Install/upgrade CRC binary (e.g. 2.48.0 or latest)
  --recreate                       Delete and recreate target cluster(s) (required for version changes)
  --prune-cache                    With --recreate on CRC, delete old cached bundles in ~/.crc/cache/
EOF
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

EFFECTIVE_KIND_IMAGE="${KIND_IMAGE_OVERRIDE:-${KIND_NODE_IMAGE}}"
EFFECTIVE_KIND_VERSION="${KIND_VERSION_OVERRIDE:-${KIND_VERSION}}"
EFFECTIVE_CRC_VERSION="${CRC_VERSION_OVERRIDE:-${CRC_VERSION}}"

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
sync_vm_scripts "${REMOTE}"

if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "kind" ]; then
  echo ""
  echo "=== Setting up kind cluster '${KIND_CLUSTER_NAME}' (Podman provider) ==="
  KIND_CMD="~/vm-scripts/init-kind.sh --name '${KIND_CLUSTER_NAME}' --port '${KIND_API_PORT}' --rwx-sc '${RWX_STORAGE_CLASS}'"
  if [ -n "${EFFECTIVE_KIND_IMAGE}" ]; then
    KIND_CMD+=" --image '${EFFECTIVE_KIND_IMAGE}'"
  fi
  if [ -n "${EFFECTIVE_KIND_VERSION}" ]; then
    KIND_CMD+=" --kind-version '${EFFECTIVE_KIND_VERSION}'"
  fi
  if [ "${RECREATE}" = "true" ]; then
    KIND_CMD+=" --recreate"
  fi
  ssh "${SSH_OPTS[@]}" "${REMOTE}" "${KIND_CMD}"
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

  CRC_CMD="chmod 600 ~/.crc/pull-secret.txt && ~/vm-scripts/init-crc.sh --pull-secret ~/.crc/pull-secret.txt --cpus '${CRC_CPUS}' --memory '${CRC_MEMORY_MIB}' --disk-size '${CRC_DISK_SIZE_GB}' --rwx-sc '${RWX_STORAGE_CLASS}' --rwx-size '${RWX_STORAGE_SIZE}'"
  if [ -n "${EFFECTIVE_CRC_VERSION}" ]; then
    CRC_CMD+=" --crc-version '${EFFECTIVE_CRC_VERSION}'"
  fi
  if [ "${RECREATE}" = "true" ]; then
    CRC_CMD+=" --recreate"
  fi
  if [ "${PRUNE_CACHE}" = "true" ]; then
    CRC_CMD+=" --prune-cache"
  fi
  ssh "${SSH_OPTS[@]}" "${REMOTE}" "${CRC_CMD}"
fi

echo ""
echo "=== Cluster setup complete ==="
echo "Next steps:"
echo "  1. Download/refresh kubeconfigs : ./scripts/get-kubeconfig.sh --target ${TARGET} --merge"
echo "  2. Open SSH tunnel              : ./scripts/tunnel.sh"
