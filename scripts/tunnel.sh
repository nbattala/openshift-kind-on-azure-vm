#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

SOCKS_PORT_OVERRIDE=""
HTTP_PORT_OVERRIDE=""
HTTPS_PORT_OVERRIDE=""
KIND_HTTP_PORT_OVERRIDE=""
KIND_HTTPS_PORT_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --socks-port)
      SOCKS_PORT_OVERRIDE="$2"
      shift 2
      ;;
    --http-port)
      HTTP_PORT_OVERRIDE="$2"
      shift 2
      ;;
    --https-port)
      HTTPS_PORT_OVERRIDE="$2"
      shift 2
      ;;
    --kind-http-port)
      KIND_HTTP_PORT_OVERRIDE="$2"
      shift 2
      ;;
    --kind-https-port)
      KIND_HTTPS_PORT_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--socks-port 1080|0] [--http-port 18080|0] [--https-port 18443|0] [--kind-http-port 8081|0] [--kind-https-port 8444|0]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

load_project_config
ensure_azure_login
require_cmd ssh

EFFECTIVE_SOCKS_PORT="${SOCKS_PORT_OVERRIDE:-${SOCKS_PROXY_PORT}}"
EFFECTIVE_HTTP_PORT="${HTTP_PORT_OVERRIDE:-${CRC_HTTP_LOCAL_PORT}}"
EFFECTIVE_HTTPS_PORT="${HTTPS_PORT_OVERRIDE:-${CRC_HTTPS_LOCAL_PORT}}"
EFFECTIVE_KIND_HTTP_PORT="${KIND_HTTP_PORT_OVERRIDE:-${KIND_HTTP_LOCAL_PORT}}"
EFFECTIVE_KIND_HTTPS_PORT="${KIND_HTTPS_PORT_OVERRIDE:-${KIND_HTTPS_LOCAL_PORT}}"

STATE="$(get_vm_power_state)"
if [[ "${STATE,,}" != *"running"* ]]; then
  echo "ERROR: VM '${VM_NAME}' is not running (current state: ${STATE}). Start it first with ./scripts/start-vm.sh" >&2
  exit 1
fi

VM_IP="$(get_vm_public_ip)"
build_ssh_opts
REMOTE="${ADMIN_USERNAME}@${VM_IP}"

FORWARD_ARGS=(
  -N
  -o ExitOnForwardFailure=yes
  -L "127.0.0.1:${KIND_API_PORT}:127.0.0.1:${KIND_API_PORT}"
  -L "127.0.0.1:${CRC_API_PORT}:127.0.0.1:6443"
)

if [ -n "${EFFECTIVE_KIND_HTTPS_PORT}" ] && [ "${EFFECTIVE_KIND_HTTPS_PORT}" != "0" ]; then
  FORWARD_ARGS+=(-L "127.0.0.1:${EFFECTIVE_KIND_HTTPS_PORT}:127.0.0.1:8444")
fi

if [ -n "${EFFECTIVE_KIND_HTTP_PORT}" ] && [ "${EFFECTIVE_KIND_HTTP_PORT}" != "0" ]; then
  FORWARD_ARGS+=(-L "127.0.0.1:${EFFECTIVE_KIND_HTTP_PORT}:127.0.0.1:8081")
fi

if [ -n "${EFFECTIVE_HTTPS_PORT}" ] && [ "${EFFECTIVE_HTTPS_PORT}" != "0" ]; then
  FORWARD_ARGS+=(-L "127.0.0.1:${EFFECTIVE_HTTPS_PORT}:127.0.0.1:443")
fi

if [ -n "${EFFECTIVE_HTTP_PORT}" ] && [ "${EFFECTIVE_HTTP_PORT}" != "0" ]; then
  FORWARD_ARGS+=(-L "127.0.0.1:${EFFECTIVE_HTTP_PORT}:127.0.0.1:80")
fi

if [ -n "${EFFECTIVE_SOCKS_PORT}" ] && [ "${EFFECTIVE_SOCKS_PORT}" != "0" ]; then
  FORWARD_ARGS+=(-D "127.0.0.1:${EFFECTIVE_SOCKS_PORT}")
fi

echo "=== Opening SSH Tunnel to ${REMOTE} ==="
echo "  kind Kubernetes API       : https://127.0.0.1:${KIND_API_PORT}  -> VM 127.0.0.1:${KIND_API_PORT}"
if [ -n "${EFFECTIVE_KIND_HTTPS_PORT}" ] && [ "${EFFECTIVE_KIND_HTTPS_PORT}" != "0" ]; then
  echo "  kind Ingress HTTPS/Apps   : https://127.0.0.1:${EFFECTIVE_KIND_HTTPS_PORT}  -> VM 127.0.0.1:8444 (kind :443)"
fi
if [ -n "${EFFECTIVE_KIND_HTTP_PORT}" ] && [ "${EFFECTIVE_KIND_HTTP_PORT}" != "0" ]; then
  echo "  kind Ingress HTTP/Apps    : http://127.0.0.1:${EFFECTIVE_KIND_HTTP_PORT}   -> VM 127.0.0.1:8081 (kind :80)"
fi
echo "  CRC OpenShift API         : https://127.0.0.1:${CRC_API_PORT}  -> VM 127.0.0.1:6443"
if [ -n "${EFFECTIVE_HTTPS_PORT}" ] && [ "${EFFECTIVE_HTTPS_PORT}" != "0" ]; then
  echo "  CRC OpenShift HTTPS/Apps  : https://127.0.0.1:${EFFECTIVE_HTTPS_PORT} -> VM 127.0.0.1:443"
fi
if [ -n "${EFFECTIVE_HTTP_PORT}" ] && [ "${EFFECTIVE_HTTP_PORT}" != "0" ]; then
  echo "  CRC OpenShift HTTP/Apps   : http://127.0.0.1:${EFFECTIVE_HTTP_PORT}  -> VM 127.0.0.1:80"
fi
if [ -n "${EFFECTIVE_SOCKS_PORT}" ] && [ "${EFFECTIVE_SOCKS_PORT}" != "0" ]; then
  echo "  SOCKS5 Proxy (Web Console): socks5h://127.0.0.1:${EFFECTIVE_SOCKS_PORT}"
fi
echo ""
echo "Keep this terminal open while using kubectl/oc. Press Ctrl+C to close the tunnel."

exec ssh "${SSH_OPTS[@]}" "${FORWARD_ARGS[@]}" "${REMOTE}"
