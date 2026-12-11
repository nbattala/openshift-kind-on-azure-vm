#!/usr/bin/env bash
set -euo pipefail

PULL_SECRET_FILE="${1:-${HOME}/.crc/pull-secret.txt}"
CRC_CPUS="${2:-4}"
CRC_MEMORY_MIB="${3:-12288}"
CRC_DISK_SIZE_GB="${4:-50}"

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

if ! command -v crc >/dev/null 2>&1; then
  echo "ERROR: crc is not installed. Check /var/log/cluster-tools-install.log." >&2
  exit 1
fi

if [ ! -f "${PULL_SECRET_FILE}" ]; then
  echo "ERROR: Red Hat pull secret not found at '${PULL_SECRET_FILE}'." >&2
  echo "Download it from https://console.redhat.com/openshift/create/local and re-run setup-clusters." >&2
  exit 1
fi

chmod 600 "${PULL_SECRET_FILE}"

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
crc start -p "${PULL_SECRET_FILE}"

echo "=== Verifying CRC status and kubeconfig ==="
crc status

CRC_KUBECONFIG="${HOME}/.crc/machines/crc/kubeconfig"
if [ ! -f "${CRC_KUBECONFIG}" ]; then
  echo "WARNING: Expected kubeconfig not found at ${CRC_KUBECONFIG}." >&2
else
  chmod 600 "${CRC_KUBECONFIG}"
  echo "CRC kubeconfig available at: ${CRC_KUBECONFIG}"
fi

echo ""
echo "=== OpenShift Console & Credentials ==="
echo "Console URL: $(crc console --url)"
crc console --credentials
