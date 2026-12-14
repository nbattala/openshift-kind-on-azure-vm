#!/usr/bin/env bash
set -euo pipefail

PULL_SECRET_FILE="${HOME}/.crc/pull-secret.txt"
CRC_CPUS="4"
CRC_MEMORY_MIB="12288"
CRC_DISK_SIZE_GB="50"
CRC_VERSION=""
RWX_STORAGE_CLASS="rwx-storage"
RWX_STORAGE_SIZE="20Gi"
RECREATE=false
PRUNE_CACHE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pull-secret) PULL_SECRET_FILE="$2"; shift 2 ;;
    --cpus) CRC_CPUS="$2"; shift 2 ;;
    --memory) CRC_MEMORY_MIB="$2"; shift 2 ;;
    --disk-size) CRC_DISK_SIZE_GB="$2"; shift 2 ;;
    --crc-version) CRC_VERSION="$2"; shift 2 ;;
    --rwx-sc) RWX_STORAGE_CLASS="$2"; shift 2 ;;
    --rwx-size) RWX_STORAGE_SIZE="$2"; shift 2 ;;
    --recreate) RECREATE=true; shift ;;
    --prune-cache) PRUNE_CACHE=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--pull-secret ~/.crc/pull-secret.txt] [--cpus 4] [--memory 12288] [--disk-size 50] [--crc-version latest|2.48.0] [--rwx-sc rwx-storage] [--rwx-size 20Gi] [--recreate] [--prune-cache]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ "$(id -u)" -eq 0 ]; then
  echo "ERROR: Do not run CRC as root. Run as your normal admin user (e.g. azureuser)." >&2
  exit 1
fi

echo "=== Verifying nested virtualization (/dev/kvm) ==="
if [ ! -e /dev/kvm ]; then
  echo "ERROR: /dev/kvm not found. Verify the Azure VM SKU supports nested virtualization and securityType is Standard (not TrustedLaunch)." >&2
  exit 1
fi

if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
  echo "ERROR: Current user '$(whoami)' cannot read/write /dev/kvm. Re-login or reboot so kvm/libvirt group memberships apply." >&2
  exit 1
fi

if [ ! -f "${PULL_SECRET_FILE}" ]; then
  echo "ERROR: Red Hat pull secret not found at '${PULL_SECRET_FILE}'." >&2
  echo "Download it from https://console.redhat.com/openshift/create/local and re-run setup-clusters." >&2
  exit 1
fi

chmod 600 "${PULL_SECRET_FILE}"

if [ "${RECREATE}" = "true" ] && command -v crc >/dev/null 2>&1; then
  echo "=== Removing existing CRC cluster (--recreate) ==="
  crc delete -f || true
  crc cleanup || true
  if [ "${PRUNE_CACHE}" = "true" ] && [ -d "${HOME}/.crc/cache" ]; then
    echo "Pruning old cached CRC bundles in ~/.crc/cache/ ..."
    rm -rf "${HOME}/.crc/cache/"*
  fi
fi

if [ -n "${CRC_VERSION}" ]; then
  echo "=== Installing CRC version '${CRC_VERSION}' from Red Hat mirror ==="
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR}"' EXIT
  curl -fsSLo "${TMP_DIR}/crc-linux-amd64.tar.xz" \
    "https://mirror.openshift.com/pub/openshift-v4/clients/crc/${CRC_VERSION}/crc-linux-amd64.tar.xz"
  tar -xf "${TMP_DIR}/crc-linux-amd64.tar.xz" -C "${TMP_DIR}"
  CRC_BIN="$(find "${TMP_DIR}" -maxdepth 2 -type f -name crc | head -n 1)"
  sudo install -m 0755 "${CRC_BIN}" /usr/local/bin/crc
fi

if ! command -v crc >/dev/null 2>&1; then
  echo "ERROR: crc is not installed. Check /var/log/cluster-tools-install.log." >&2
  exit 1
fi

echo "=== CRC & Bundled OpenShift Version ==="
crc version

echo "=== Configuring CRC (OpenShift Local) ==="
# user-mode networking avoids altering Azure VM Netplan/NetworkManager and exposes
# OpenShift API on 127.0.0.1:6443 and Ingress on 127.0.0.1:443 / 127.0.0.1:80.
crc config set preset openshift
crc config set network-mode user
crc config set cpus "${CRC_CPUS}"
crc config set memory "${CRC_MEMORY_MIB}"
crc config set disk-size "${CRC_DISK_SIZE_GB}"
crc config set consent-telemetry no
crc config set pull-secret-file "${PULL_SECRET_FILE}"

crc config view

echo "=== Running crc setup (downloads OpenShift bundle on first run — may take several minutes) ==="
crc setup

echo "=== Starting CRC OpenShift cluster ==="
# Clean up stale docker.sock left behind after an abrupt VM shutdown (e.g. Azure auto-shutdown)
if ! crc status 2>/dev/null | grep -qi 'CRC VM:.*Running'; then
  rm -f "${HOME}/.crc/machines/crc/docker.sock"
  systemctl --user restart crc-daemon.service 2>/dev/null || true
fi
crc start -p "${PULL_SECRET_FILE}"

echo "=== Verifying CRC status and kubeconfig ==="
crc status

CRC_KUBECONFIG="${HOME}/.crc/machines/crc/kubeconfig"
if [ ! -f "${CRC_KUBECONFIG}" ]; then
  echo "ERROR: Expected kubeconfig not found at ${CRC_KUBECONFIG}." >&2
  exit 1
fi
chmod 600 "${CRC_KUBECONFIG}"
echo "CRC kubeconfig available at: ${CRC_KUBECONFIG}"

# --- Configure ReadWriteMany (RWX) StorageClass via in-cluster NFS Ganesha provisioner ---
echo ""
echo "=== Configuring RWX NFS StorageClass '${RWX_STORAGE_CLASS}' (${RWX_STORAGE_SIZE} backing PVC) on CRC ==="
export KUBECONFIG="${CRC_KUBECONFIG}"

NFS_NS="nfs-provisioner"
NFS_RELEASE="nfs-server-provisioner"

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: ${NFS_NS}
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: privileged
    pod-security.kubernetes.io/warn: privileged
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: nfs-server-provisioner-privileged-scc
  namespace: ${NFS_NS}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:openshift:scc:privileged
subjects:
  - kind: ServiceAccount
    name: ${NFS_RELEASE}
    namespace: ${NFS_NS}
EOF

if helm status "${NFS_RELEASE}" -n "${NFS_NS}" >/dev/null 2>&1; then
  echo "Helm release '${NFS_RELEASE}' already installed in namespace '${NFS_NS}'."
else
  helm repo add nfs-ganesha-server-and-external-provisioner \
    https://kubernetes-sigs.github.io/nfs-ganesha-server-and-external-provisioner/ >/dev/null 2>&1 || true
  helm repo update nfs-ganesha-server-and-external-provisioner >/dev/null

  helm install "${NFS_RELEASE}" nfs-ganesha-server-and-external-provisioner/nfs-server-provisioner \
    --namespace "${NFS_NS}" \
    --set persistence.enabled=true \
    --set persistence.storageClass=crc-csi-hostpath-provisioner \
    --set persistence.size="${RWX_STORAGE_SIZE}" \
    --set storageClass.create=true \
    --set storageClass.name="${RWX_STORAGE_CLASS}" \
    --set storageClass.reclaimPolicy=Delete \
    --set storageClass.allowVolumeExpansion=true \
    --set "storageClass.mountOptions={vers=4.1}" \
    --wait \
    --timeout 5m
fi

kubectl -n "${NFS_NS}" rollout status "statefulset/${NFS_RELEASE}" --timeout=180s
kubectl get storageclass

echo ""
echo "=== OpenShift Console & Credentials ==="
echo "Console URL: $(crc console --url)"
crc console --credentials
