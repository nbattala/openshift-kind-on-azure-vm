#!/usr/bin/env bash
# Shared helper functions for Bash workstation scripts

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

expand_user_path() {
  local p="$1"
  case "$p" in
    "~") printf '%s\n' "$HOME" ;;
    "~/"*) printf '%s/%s\n' "$HOME" "${p#"~/"}" ;;
    "~\\"*) printf '%s/%s\n' "$HOME" "${p#"~\\"}" ;;
    *) printf '%s\n' "$p" ;;
  esac
}

# Convert POSIX paths (/c/Users/...) to Windows paths (C:\Users\...) for Windows-native CLIs (az, kubectl) in Git Bash
to_native_path() {
  local p="$1"
  if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]] && command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$p"
  else
    printf '%s\n' "$p"
  fi
}

load_project_config() {
  local config_file="${1:-${REPO_ROOT}/config.env}"
  if [ ! -f "${config_file}" ]; then
    echo "ERROR: Configuration file not found at '${config_file}'." >&2
    echo "Copy 'config.env.example' to 'config.env' and update your values." >&2
    exit 1
  fi

  # Defaults
  SUBSCRIPTION_ID=""
  RESOURCE_GROUP="rg-openshift-kind-dev"
  LOCATION="eastus2"
  VM_NAME="vm-openshift-kind"
  VM_SIZE="Standard_D8s_v7"
  OS_DISK_SIZE_GB="256"
  ADMIN_USERNAME="azureuser"
  AVAILABILITY_ZONE=""
  ALLOWED_SSH_SOURCE_ADDRESS=""
  ENABLE_AUTO_SHUTDOWN="true"
  AUTO_SHUTDOWN_TIME_UTC="2000"
  SSH_PUBLIC_KEY_PATH="~/.ssh/id_ed25519.pub"
  SSH_PRIVATE_KEY_PATH="~/.ssh/id_ed25519"
  PULL_SECRET_PATH="~/Downloads/pull-secret.txt"
  CRC_CPUS="4"
  CRC_MEMORY_MIB="12288"
  CRC_DISK_SIZE_GB="50"
  CRC_VERSION=""
  KIND_CLUSTER_NAME="kind-dev"
  KIND_API_PORT="6444"
  KIND_VERSION=""
  KIND_NODE_IMAGE=""
  RWX_STORAGE_CLASS="rwx-storage"
  RWX_STORAGE_SIZE="20Gi"
  CRC_API_PORT="6443"
  CRC_HTTPS_LOCAL_PORT="18443"
  CRC_HTTP_LOCAL_PORT="18080"
  KIND_HTTPS_LOCAL_PORT="8444"
  KIND_HTTP_LOCAL_PORT="8081"
  SOCKS_PROXY_PORT="1080"
  KUBECONFIG_DIR="~/.kube"
  KIND_KUBECONFIG_NAME="azure-kind.kubeconfig"
  CRC_KUBECONFIG_NAME="azure-crc.kubeconfig"

  # Strip Windows CRLF if config.env was edited on Windows
  # shellcheck disable=SC1090
  source <(tr -d '\r' < "${config_file}")

  SSH_PUBLIC_KEY_PATH="$(expand_user_path "${SSH_PUBLIC_KEY_PATH}")"
  SSH_PRIVATE_KEY_PATH="$(expand_user_path "${SSH_PRIVATE_KEY_PATH}")"
  PULL_SECRET_PATH="$(expand_user_path "${PULL_SECRET_PATH}")"
  KUBECONFIG_DIR="$(expand_user_path "${KUBECONFIG_DIR}")"
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command '$1' was not found on PATH." >&2
    exit 1
  fi
}

ensure_azure_login() {
  require_cmd az
  if ! az account show --only-show-errors >/dev/null 2>&1; then
    echo "ERROR: Not logged in to Azure CLI. Run 'az login' first." >&2
    exit 1
  fi
  if [ -n "${SUBSCRIPTION_ID}" ]; then
    az account set --subscription "${SUBSCRIPTION_ID}" --only-show-errors
  fi
}

# Standard security type (required for KVM nested virtualization / CRC) requires
# registering the Microsoft.Compute/UseStandardSecurityType subscription feature once.
ensure_standard_security_feature() {
  local state
  state="$(az feature show \
    --namespace "Microsoft.Compute" \
    --name "UseStandardSecurityType" \
    --query "properties.state" \
    --output tsv \
    --only-show-errors 2>/dev/null | tr -d '[:space:]' || true)"

  if [ "${state}" = "Registered" ]; then
    return 0
  fi

  echo "Registering subscription feature 'Microsoft.Compute/UseStandardSecurityType' (required for nested virtualization)..."
  az feature register --namespace "Microsoft.Compute" --name "UseStandardSecurityType" --only-show-errors >/dev/null

  local attempts=0
  while [ "${state}" != "Registered" ] && [ "${attempts}" -lt 36 ]; do
    sleep 10
    attempts=$((attempts + 1))
    state="$(az feature show \
      --namespace "Microsoft.Compute" \
      --name "UseStandardSecurityType" \
      --query "properties.state" \
      --output tsv \
      --only-show-errors 2>/dev/null | tr -d '[:space:]' || true)"
    echo "  Feature state: ${state:-Pending} (${attempts}/36)"
  done

  if [ "${state}" != "Registered" ]; then
    echo "ERROR: Feature 'Microsoft.Compute/UseStandardSecurityType' is still '${state}'. Wait a few minutes and re-run deploy." >&2
    exit 1
  fi

  echo "Refreshing Microsoft.Compute resource provider registration..."
  az provider register --namespace "Microsoft.Compute" --only-show-errors >/dev/null
}

get_my_public_ip_cidr() {
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me/ip"; do
    ip="$(curl -fsSL --max-time 10 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s/32\n' "${ip}"
      return 0
    fi
  done
  echo "ERROR: Could not auto-detect your public IP. Set ALLOWED_SSH_SOURCE_ADDRESS in config.env." >&2
  exit 1
}

get_vm_public_ip() {
  local ip
  ip="$(az vm show -d \
    --resource-group "${RESOURCE_GROUP}" \
    --name "${VM_NAME}" \
    --query 'publicIps' \
    --output tsv \
    --only-show-errors | tr -d '[:space:]')"
  if [ -z "${ip}" ]; then
    echo "ERROR: Could not resolve public IP for VM '${VM_NAME}' in '${RESOURCE_GROUP}'." >&2
    exit 1
  fi
  printf '%s\n' "${ip}"
}

get_vm_power_state() {
  az vm get-instance-view \
    --resource-group "${RESOURCE_GROUP}" \
    --name "${VM_NAME}" \
    --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus | [0]" \
    --output tsv \
    --only-show-errors 2>/dev/null | tr -d '\r' || echo "Unknown"
}

update_nsg_ssh_source_ip() {
  local source_cidr="${1:-}"
  if [ -z "${source_cidr}" ]; then
    source_cidr="$(get_my_public_ip_cidr)"
  fi
  local nsg_name="${VM_NAME}-nsg"
  local current_cidr
  current_cidr="$(az network nsg rule show \
    --resource-group "${RESOURCE_GROUP}" \
    --nsg-name "${nsg_name}" \
    --name "Allow-SSH-From-Admin-IP" \
    --query 'sourceAddressPrefix' \
    --output tsv \
    --only-show-errors 2>/dev/null | tr -d '[:space:]' || true)"

  if [ "${current_cidr}" = "${source_cidr}" ]; then
    echo "NSG '${nsg_name}' SSH allow rule already matches ${source_cidr}."
    return 0
  fi

  echo "Updating NSG '${nsg_name}' SSH allow rule (${current_cidr:-unset} -> ${source_cidr}) ..."
  az network nsg rule update \
    --resource-group "${RESOURCE_GROUP}" \
    --nsg-name "${nsg_name}" \
    --name "Allow-SSH-From-Admin-IP" \
    --source-address-prefixes "${source_cidr}" \
    --only-show-errors >/dev/null
}

build_ssh_opts() {
  SSH_OPTS=(
    -o StrictHostKeyChecking=accept-new
    -o ServerAliveInterval=30
    -o ServerAliveCountMax=3
    -o ConnectTimeout=10
  )
  if [ -n "${SSH_PRIVATE_KEY_PATH}" ] && [ -f "${SSH_PRIVATE_KEY_PATH}" ]; then
    SSH_OPTS+=(-i "${SSH_PRIVATE_KEY_PATH}")
  fi
}

sync_vm_scripts() {
  local remote="$1"
  require_cmd scp
  ssh "${SSH_OPTS[@]}" "${remote}" 'mkdir -p ~/vm-scripts ~/.kube ~/.crc'
  scp -q "${SSH_OPTS[@]}" \
    "${REPO_ROOT}/vm-scripts/kind-config.yaml" \
    "${REPO_ROOT}/vm-scripts/init-kind.sh" \
    "${REPO_ROOT}/vm-scripts/init-crc.sh" \
    "${REPO_ROOT}/vm-scripts/vm-status.sh" \
    "${remote}:~/vm-scripts/"
  ssh "${SSH_OPTS[@]}" "${remote}" "sed -i 's/\r\$//' ~/vm-scripts/* && chmod +x ~/vm-scripts/*.sh"
}

wait_for_ssh() {
  local host_ip="$1"
  local timeout="${2:-300}"
  require_cmd ssh
  build_ssh_opts
  local target="${ADMIN_USERNAME}@${host_ip}"
  local end_time=$(( $(date +%s) + timeout ))

  echo "Waiting for SSH on ${target} ..."
  while [ "$(date +%s)" -lt "${end_time}" ]; do
    if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${target}" 'echo ok' >/dev/null 2>&1; then
      echo "SSH is ready."
      return 0
    fi
    sleep 5
  done
  echo "ERROR: Timed out waiting for SSH on ${target}." >&2
  exit 1
}

wait_for_cloud_init() {
  local host_ip="$1"
  local timeout="${2:-900}"
  build_ssh_opts
  local target="${ADMIN_USERNAME}@${host_ip}"
  local end_time=$(( $(date +%s) + timeout ))

  echo "Waiting for cloud-init bootstrap (Podman, kind, kubectl, Helm, CRC + reboot) ..."
  while [ "$(date +%s)" -lt "${end_time}" ]; do
    local probe
    probe="$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${target}" '
      if [ -f /var/lib/cloud/cluster-tools-ready ]; then
        st="$(systemctl is-system-running 2>/dev/null || true)"
        echo "READY|${st}"
      else
        ci="$(cloud-init status 2>/dev/null | head -n 1 || true)"
        last="$(tail -n 1 /var/log/cluster-tools-install.log 2>/dev/null || true)"
        echo "PENDING|${ci}|${last}"
      fi
    ' 2>/dev/null | tr -d '\r' || echo "UNREACHABLE")"

    case "${probe}" in
      READY\|running|READY\|degraded)
        echo "VM bootstrap is complete and system is ready."
        return 0
        ;;
      READY\|*)
        echo "  Tools installed; waiting for post-install reboot to finish (${probe#READY|})..."
        ;;
      PENDING\|*error*|PENDING\|*done*)
        echo "ERROR: cloud-init finished (${probe#PENDING|}) without creating /var/lib/cloud/cluster-tools-ready." >&2
        echo "Last 30 lines of /var/log/cluster-tools-install.log:" >&2
        ssh "${SSH_OPTS[@]}" -o BatchMode=yes "${target}" 'tail -n 30 /var/log/cluster-tools-install.log 2>/dev/null || tail -n 30 /var/log/cloud-init-output.log' >&2 || true
        exit 1
        ;;
      PENDING\|*)
        local detail="${probe#PENDING|}"
        echo "  Bootstrapping... (${detail})"
        ;;
      *)
        echo "  VM unreachable (likely rebooting)... checking again in 15s"
        ;;
    esac
    sleep 15
  done
  echo "ERROR: Timed out waiting for cloud-init. Inspect /var/log/cluster-tools-install.log on ${target}." >&2
  exit 1
}
