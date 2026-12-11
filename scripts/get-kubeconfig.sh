#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

TARGET="all"
MERGE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      TARGET="$2"
      shift 2
      ;;
    --merge)
      MERGE=true
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--target all|kind|crc] [--merge]"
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
build_ssh_opts
REMOTE="${ADMIN_USERNAME}@${VM_IP}"

mkdir -p "${KUBECONFIG_DIR}"
HAS_KUBECTL=false
if command -v kubectl >/dev/null 2>&1; then
  HAS_KUBECTL=true
fi

DOWNLOADED_FILES=()

# --- Download kind kubeconfig ---
if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "kind" ]; then
  echo "Exporting and downloading kind kubeconfig..."
  if ssh "${SSH_OPTS[@]}" "${REMOTE}" "export KIND_EXPERIMENTAL_PROVIDER=podman; mkdir -p ~/.kube && kind export kubeconfig --name '${KIND_CLUSTER_NAME}' --kubeconfig ~/.kube/kind-config"; then
    KIND_LOCAL="${KUBECONFIG_DIR}/${KIND_KUBECONFIG_NAME}"
    scp "${SSH_OPTS[@]}" "${REMOTE}:~/.kube/kind-config" "${KIND_LOCAL}"
    chmod 600 "${KIND_LOCAL}"

    # Normalize API endpoint to the local forwarded kind port
    sed -E "s|server:[[:space:]]*https://127\.0\.0\.1:[0-9]+|server: https://127.0.0.1:${KIND_API_PORT}|g" "${KIND_LOCAL}" > "${KIND_LOCAL}.tmp"
    mv "${KIND_LOCAL}.tmp" "${KIND_LOCAL}"
    chmod 600 "${KIND_LOCAL}"

    if [ "${HAS_KUBECTL}" = "true" ]; then
      KIND_LOCAL_NATIVE="$(to_native_path "${KIND_LOCAL}")"
      CURR_CTX="$(kubectl --kubeconfig "${KIND_LOCAL_NATIVE}" config current-context 2>/dev/null | tr -d '\r' || true)"
      if [ -n "${CURR_CTX}" ] && [ "${CURR_CTX}" != "azure-kind" ]; then
        kubectl --kubeconfig "${KIND_LOCAL_NATIVE}" config rename-context "${CURR_CTX}" "azure-kind" >/dev/null 2>&1 || true
      fi
    fi

    echo "Saved kind kubeconfig : ${KIND_LOCAL}"
    DOWNLOADED_FILES+=("${KIND_LOCAL}")
  else
    if [ "${TARGET}" = "kind" ]; then
      echo "ERROR: Failed to export kind kubeconfig for cluster '${KIND_CLUSTER_NAME}'." >&2
      exit 1
    fi
    echo "Warning: kind cluster '${KIND_CLUSTER_NAME}' not found on VM — skipping kind kubeconfig."
  fi
fi

# --- Download CRC (OpenShift Local) kubeconfig ---
if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "crc" ]; then
  echo "Downloading CRC (OpenShift Local) kubeconfig..."
  if ssh "${SSH_OPTS[@]}" "${REMOTE}" 'test -f ~/.crc/machines/crc/kubeconfig'; then
    CRC_LOCAL="${KUBECONFIG_DIR}/${CRC_KUBECONFIG_NAME}"
    scp "${SSH_OPTS[@]}" "${REMOTE}:~/.crc/machines/crc/kubeconfig" "${CRC_LOCAL}"
    chmod 600 "${CRC_LOCAL}"

    if [ "${HAS_KUBECTL}" = "true" ]; then
      CRC_LOCAL_NATIVE="$(to_native_path "${CRC_LOCAL}")"
      while IFS= read -r cluster_name; do
        cluster_name="$(printf '%s' "${cluster_name}" | tr -d '\r')"
        [ -z "${cluster_name}" ] && continue
        kubectl --kubeconfig "${CRC_LOCAL_NATIVE}" config set-cluster "${cluster_name}" \
          "--server=https://127.0.0.1:${CRC_API_PORT}" \
          "--tls-server-name=api.crc.testing" >/dev/null
      done < <(kubectl --kubeconfig "${CRC_LOCAL_NATIVE}" config get-clusters 2>/dev/null | tail -n +2)

      CURR_CTX="$(kubectl --kubeconfig "${CRC_LOCAL_NATIVE}" config current-context 2>/dev/null | tr -d '\r' || true)"
      if [ -n "${CURR_CTX}" ] && [ "${CURR_CTX}" != "azure-crc-openshift" ]; then
        kubectl --kubeconfig "${CRC_LOCAL_NATIVE}" config rename-context "${CURR_CTX}" "azure-crc-openshift" >/dev/null 2>&1 || true
      fi
    else
      awk -v port="${CRC_API_PORT}" '
        /^[[:space:]]*server:[[:space:]]*https:\/\// {
          match($0, /^[[:space:]]*/)
          indent = substr($0, RSTART, RLENGTH)
          print indent "server: https://127.0.0.1:" port
          print indent "tls-server-name: api.crc.testing"
          next
        }
        { print }
      ' "${CRC_LOCAL}" > "${CRC_LOCAL}.tmp"
      mv "${CRC_LOCAL}.tmp" "${CRC_LOCAL}"
      chmod 600 "${CRC_LOCAL}"
    fi

    echo "Saved CRC kubeconfig  : ${CRC_LOCAL}"
    DOWNLOADED_FILES+=("${CRC_LOCAL}")
  else
    if [ "${TARGET}" = "crc" ]; then
      echo "ERROR: CRC kubeconfig not found at ~/.crc/machines/crc/kubeconfig on VM." >&2
      exit 1
    fi
    echo "Warning: CRC kubeconfig not found on VM — skipping CRC kubeconfig."
  fi
fi

if [ "${#DOWNLOADED_FILES[@]}" -eq 0 ]; then
  echo "ERROR: No kubeconfig files were downloaded. Initialize clusters first with ./scripts/setup-clusters.sh" >&2
  exit 1
fi

# --- Optional merge into ~/.kube/config ---
if [ "${MERGE}" = "true" ]; then
  if [ "${HAS_KUBECTL}" != "true" ]; then
    echo "Warning: 'kubectl' is required for --merge. Use the standalone kubeconfig files above or install kubectl."
  else
    DEFAULT_CONFIG="${KUBECONFIG_DIR}/config"
    # Put newly downloaded kubeconfigs first so refreshed certs/tokens take precedence over stale entries
    MERGE_LIST=("${DOWNLOADED_FILES[@]}")
    if [ -f "${DEFAULT_CONFIG}" ]; then
      BACKUP_PATH="${DEFAULT_CONFIG}.bak.$(date +%Y%m%d-%H%M%S)"
      cp "${DEFAULT_CONFIG}" "${BACKUP_PATH}"
      echo "Backed up existing kubeconfig to ${BACKUP_PATH}"
      MERGE_LIST+=("${DEFAULT_CONFIG}")
    fi

    if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]] && command -v cygpath >/dev/null 2>&1; then
      WIN_MERGE_LIST=()
      for f in "${MERGE_LIST[@]}"; do
        WIN_MERGE_LIST+=("$(cygpath -w "$f")")
      done
      JOINED_KUBECONFIG="$(IFS=';'; echo "${WIN_MERGE_LIST[*]}")"
    else
      JOINED_KUBECONFIG="$(IFS=:; echo "${MERGE_LIST[*]}")"
    fi
    KUBECONFIG="${JOINED_KUBECONFIG}" kubectl config view --flatten > "${DEFAULT_CONFIG}.tmp"
    mv "${DEFAULT_CONFIG}.tmp" "${DEFAULT_CONFIG}"
    chmod 600 "${DEFAULT_CONFIG}"
    echo "Merged kubeconfigs into ${DEFAULT_CONFIG}"
  fi
fi

echo ""
echo "=== How to Connect ==="
echo "1. Start the SSH tunnel (in another terminal):"
echo "     ./scripts/tunnel.sh"
echo "2. Query your clusters:"
if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "kind" ]; then
  echo "     kubectl --kubeconfig \"${KUBECONFIG_DIR}/${KIND_KUBECONFIG_NAME}\" get nodes"
fi
if [ "${TARGET}" = "all" ] || [ "${TARGET}" = "crc" ]; then
  echo "     kubectl --kubeconfig \"${KUBECONFIG_DIR}/${CRC_KUBECONFIG_NAME}\" get nodes"
  echo "     oc --kubeconfig \"${KUBECONFIG_DIR}/${CRC_KUBECONFIG_NAME}\" get clusterversion"
fi
if [ "${MERGE}" = "true" ] && [ "${HAS_KUBECTL}" = "true" ]; then
  echo "   Or switch contexts in your default ~/.kube/config:"
  echo "     kubectl config use-context azure-kind"
  echo "     kubectl config use-context azure-crc-openshift"
fi
