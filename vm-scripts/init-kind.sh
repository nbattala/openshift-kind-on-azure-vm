#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="${1:-kind-dev}"
API_PORT="${2:-6444}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBE_DIR="${HOME}/.kube"
KIND_KUBECONFIG="${KUBE_DIR}/kind-config"

export KIND_EXPERIMENTAL_PROVIDER=podman

echo "=== Verifying Podman and cgroups v2 delegation ==="
if ! command -v podman >/dev/null 2>&1; then
  echo "ERROR: podman is not installed. Check /var/log/cluster-tools-install.log." >&2
  exit 1
fi

if ! command -v kind >/dev/null 2>&1; then
  echo "ERROR: kind is not installed. Check /var/log/cluster-tools-install.log." >&2
  exit 1
fi

CGROUPS_VER="$(podman info --format '{{.Host.CgroupsVersion}}')"
echo "Podman cgroups version: ${CGROUPS_VER}"

USER_CGROUP_FILE="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers"
if [ -f "${USER_CGROUP_FILE}" ]; then
  CONTROLLERS="$(cat "${USER_CGROUP_FILE}")"
  echo "Delegated cgroup controllers: ${CONTROLLERS}"
  if ! grep -qw "cpu" <<< "${CONTROLLERS}"; then
    echo "WARNING: 'cpu' controller is not delegated yet. A VM reboot may be needed for /etc/systemd/system/user@.service.d/delegate.conf to take effect." >&2
  fi
fi

mkdir -p "${KUBE_DIR}"

if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  echo "=== kind cluster '${CLUSTER_NAME}' already exists ==="
  # Ensure stopped containers (e.g. after VM stop/start) are running
  NODE_CONTAINERS="$(podman ps -a --filter "label=io.x-k8s.kind.cluster=${CLUSTER_NAME}" --format '{{.Names}}')"
  if [ -n "${NODE_CONTAINERS}" ]; then
    echo "Starting any stopped kind node containers..."
    # shellcheck disable=SC2086
    podman start ${NODE_CONTAINERS} >/dev/null || true
  fi
else
  echo "=== Creating kind cluster '${CLUSTER_NAME}' on 127.0.0.1:${API_PORT} using Podman ==="
  TMP_CFG="$(mktemp)"
  trap 'rm -f "${TMP_CFG}"' EXIT
  sed "s/apiServerPort: .*/apiServerPort: ${API_PORT}/" "${SCRIPT_DIR}/kind-config.yaml" > "${TMP_CFG}"
  kind create cluster --name "${CLUSTER_NAME}" --config "${TMP_CFG}"
fi

echo "=== Exporting kind kubeconfig to ${KIND_KUBECONFIG} ==="
kind export kubeconfig --name "${CLUSTER_NAME}" --kubeconfig "${KIND_KUBECONFIG}"
chmod 600 "${KIND_KUBECONFIG}"

echo "=== Waiting for kind nodes to become Ready ==="
kubectl --kubeconfig "${KIND_KUBECONFIG}" wait --for=condition=Ready nodes --all --timeout=180s
kubectl --kubeconfig "${KIND_KUBECONFIG}" get nodes -o wide

echo "=== kind cluster '${CLUSTER_NAME}' is ready ==="
