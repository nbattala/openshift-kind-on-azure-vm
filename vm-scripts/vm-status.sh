#!/usr/bin/env bash
set -euo pipefail

export KIND_EXPERIMENTAL_PROVIDER=podman

echo "================ VM & Virtualization ================"
echo "Hostname : $(hostname)"
echo "Kernel   : $(uname -r)"
echo "CPU/RAM  : $(nproc) vCPUs / $(free -h | awk '/^Mem:/ {print $2}') RAM"
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  echo "KVM      : OK (/dev/kvm accessible)"
else
  echo "KVM      : NOT ACCESSIBLE"
fi

if [ -f /var/lib/cloud/cluster-tools-ready ]; then
  echo "Bootstrap: READY"
else
  echo "Bootstrap: IN PROGRESS (check /var/log/cluster-tools-install.log)"
fi

echo ""
echo "================ Podman ================"
if command -v podman >/dev/null 2>&1; then
  podman --version
  podman ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
else
  echo "podman: not installed"
fi

echo ""
echo "================ kind ================"
if command -v kind >/dev/null 2>&1; then
  kind version
  CLUSTERS="$(kind get clusters 2>/dev/null || true)"
  if [ -n "${CLUSTERS}" ]; then
    echo "Clusters: ${CLUSTERS}"
    if [ -f "${HOME}/.kube/kind-config" ]; then
      kubectl --kubeconfig "${HOME}/.kube/kind-config" get nodes 2>/dev/null || echo "kind API not currently reachable (start containers with init-kind.sh)"
    fi
  else
    echo "No kind clusters created yet."
  fi
else
  echo "kind: not installed"
fi

echo ""
echo "================ OpenShift Local (CRC) ================"
if command -v crc >/dev/null 2>&1; then
  crc version
  crc status 2>/dev/null || echo "CRC not initialized yet (run setup-clusters)."
else
  echo "crc: not installed"
fi
