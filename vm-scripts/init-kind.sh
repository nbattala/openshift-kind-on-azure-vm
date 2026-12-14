#!/usr/bin/env bash
set -euo pipefail

CLUSTER_NAME="kind-dev"
API_PORT="6444"
NODE_IMAGE=""
KIND_VERSION=""
RWX_STORAGE_CLASS="rwx-storage"
RECREATE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) CLUSTER_NAME="$2"; shift 2 ;;
    --port) API_PORT="$2"; shift 2 ;;
    --image) NODE_IMAGE="$2"; shift 2 ;;
    --kind-version) KIND_VERSION="$2"; shift 2 ;;
    --rwx-sc) RWX_STORAGE_CLASS="$2"; shift 2 ;;
    --recreate) RECREATE=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--name kind-dev] [--port 6444] [--image kindest/node:v1.32.2] [--kind-version v0.27.0|latest] [--rwx-sc rwx-storage] [--recreate]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBE_DIR="${HOME}/.kube"
KIND_KUBECONFIG="${KUBE_DIR}/kind-config"
KIND_SHARED_DIR="${HOME}/kind-shared-storage/${CLUSTER_NAME}"

export KIND_EXPERIMENTAL_PROVIDER=podman

echo "=== Verifying Podman and cgroups v2 delegation ==="
if ! command -v podman >/dev/null 2>&1; then
  echo "ERROR: podman is not installed. Check /var/log/cluster-tools-install.log." >&2
  exit 1
fi

if [ -n "${KIND_VERSION}" ]; then
  TARGET_KIND_VER="${KIND_VERSION}"
  if [ "${TARGET_KIND_VER}" = "latest" ]; then
    TARGET_KIND_VER="$(curl -fsSL https://api.github.com/repos/kubernetes-sigs/kind/releases/latest | jq -r '.tag_name')"
  fi
  echo "=== Installing kind ${TARGET_KIND_VER} ==="
  TMP_KIND="$(mktemp)"
  curl -fsSLo "${TMP_KIND}" "https://kind.sigs.k8s.io/dl/${TARGET_KIND_VER}/kind-linux-amd64"
  sudo install -m 0755 "${TMP_KIND}" /usr/local/bin/kind
  rm -f "${TMP_KIND}"
  kind version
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

mkdir -p "${KUBE_DIR}" "${KIND_SHARED_DIR}"
chmod 0777 "${KIND_SHARED_DIR}"

if kind get clusters 2>/dev/null | grep -qx -- "${CLUSTER_NAME}"; then
  if [ "${RECREATE}" = "true" ]; then
    echo "=== Deleting existing kind cluster '${CLUSTER_NAME}' (--recreate) ==="
    kind delete cluster --name "${CLUSTER_NAME}"
  else
    echo "=== kind cluster '${CLUSTER_NAME}' already exists ==="
    if [ -n "${NODE_IMAGE}" ]; then
      echo "Note: --image '${NODE_IMAGE}' is ignored for an existing cluster. Re-run with --recreate to switch Kubernetes versions."
    fi
    # Ensure stopped containers (e.g. after VM stop/start) are running
    NODE_CONTAINERS="$(podman ps -a --filter "label=io.x-k8s.kind.cluster=${CLUSTER_NAME}" --format '{{.Names}}')"
    if [ -n "${NODE_CONTAINERS}" ]; then
      echo "Starting any stopped kind node containers..."
      # shellcheck disable=SC2086
      podman start ${NODE_CONTAINERS} >/dev/null || true
    fi
  fi
fi

if ! kind get clusters 2>/dev/null | grep -qx -- "${CLUSTER_NAME}"; then
  echo "=== Creating kind cluster '${CLUSTER_NAME}' on 127.0.0.1:${API_PORT} using Podman ==="
  TMP_CFG="$(mktemp)"
  trap 'rm -f "${TMP_CFG}"' EXIT
  sed \
    -e "s/apiServerPort: .*/apiServerPort: ${API_PORT}/" \
    -e "s|__KIND_SHARED_STORAGE__|${KIND_SHARED_DIR}|g" \
    "${SCRIPT_DIR}/kind-config.yaml" > "${TMP_CFG}"

  CREATE_ARGS=(create cluster --name "${CLUSTER_NAME}" --config "${TMP_CFG}")
  if [ -n "${NODE_IMAGE}" ]; then
    echo "Using Kubernetes node image: ${NODE_IMAGE}"
    CREATE_ARGS+=(--image "${NODE_IMAGE}")
  fi
  kind "${CREATE_ARGS[@]}"
fi

echo "=== Exporting kind kubeconfig to ${KIND_KUBECONFIG} ==="
kind export kubeconfig --name "${CLUSTER_NAME}" --kubeconfig "${KIND_KUBECONFIG}"
chmod 600 "${KIND_KUBECONFIG}"

echo "=== Waiting for kind API server to come online ==="
API_READY=false
for _ in $(seq 1 60); do
  if kubectl --kubeconfig "${KIND_KUBECONFIG}" get --raw='/readyz' >/dev/null 2>&1; then
    API_READY=true
    break
  fi
  sleep 2
done
if [ "${API_READY}" != "true" ]; then
  echo "ERROR: kind API server did not become ready within 120s." >&2
  exit 1
fi

echo "=== Waiting for kind nodes to become Ready ==="
kubectl --kubeconfig "${KIND_KUBECONFIG}" wait --for=condition=Ready nodes --all --timeout=180s

# --- Configure ReadWriteMany (RWX) StorageClass via shared host mount + local-path-provisioner ---
echo "=== Configuring RWX StorageClass '${RWX_STORAGE_CLASS}' on kind ==="
WORKER_CONTAINER="${CLUSTER_NAME}-worker"
if podman inspect "${WORKER_CONTAINER}" --format '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' 2>/dev/null | grep -qx '/var/shared-rwx-storage'; then
  SHARED_PATH="/var/shared-rwx-storage"
else
  echo "WARNING: Existing cluster '${CLUSTER_NAME}' was created without the shared host mount (/var/shared-rwx-storage)."
  echo "         Run './scripts/setup-clusters.sh --target kind --recreate' once to enable multi-node shared RWX across control-plane and worker."
  SHARED_PATH="/var/local-path-provisioner"
fi

kubectl --kubeconfig "${KIND_KUBECONFIG}" -n local-path-storage patch configmap local-path-config \
  --type merge \
  -p "{\"data\":{\"config.json\":\"{\\\"sharedFileSystemPath\\\":\\\"${SHARED_PATH}\\\"}\"}}"

kubectl --kubeconfig "${KIND_KUBECONFIG}" -n local-path-storage rollout restart deployment/local-path-provisioner
kubectl --kubeconfig "${KIND_KUBECONFIG}" -n local-path-storage rollout status deployment/local-path-provisioner --timeout=120s

cat <<EOF | kubectl --kubeconfig "${KIND_KUBECONFIG}" apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${RWX_STORAGE_CLASS}
provisioner: rancher.io/local-path
volumeBindingMode: Immediate
reclaimPolicy: Delete
allowVolumeExpansion: true
EOF

kubectl --kubeconfig "${KIND_KUBECONFIG}" get nodes -o wide
kubectl --kubeconfig "${KIND_KUBECONFIG}" get storageclass

echo "=== kind cluster '${CLUSTER_NAME}' is ready (RWX StorageClass: ${RWX_STORAGE_CLASS}) ==="
