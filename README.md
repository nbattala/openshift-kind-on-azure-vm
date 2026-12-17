# OpenShift Local (CRC) & kind on Azure VM

Provision an Azure **`Standard_D8s_v7`** Linux VM (8 vCPUs, 32 GiB RAM, Intel Xeon 6, NVMe, nested virtualization) using **Bicep**, pre-configured with **Podman**, **Red Hat OpenShift Local (CRC)**, and **kind** — plus Bash scripts (works in Git Bash on Windows, WSL, Linux, and macOS) to deploy, start, stop/deallocate, tunnel, and download kubeconfigs to connect locally.

---

## Architecture & Design Highlights

```
┌─────────────────────────────────┐             SSH Tunnel (TCP/22 only)             ┌──────────────────────────────────────────────┐
│     Your Workstation            │ ───────────────────────────────────────────────► │  Azure VM: Standard_D8s_v7 (Ubuntu 24.04)    │
│                                 │                                                  │  NVMe OS Disk (256 GiB) | Standard Security  │
│  kubectl / oc                   │  127.0.0.1:6444  ──► VM 127.0.0.1:6444           │  ├── Rootless Podman (cgroups v2 delegated)  │
│  ~/.kube/azure-kind.kubeconfig  │  127.0.0.1:8081/8444 ──► kind Ingress :80/:443   │  │    └── kind cluster (API :6444)           │
│  ~/.kube/azure-crc.kubeconfig   │  127.0.0.1:6443  ──► VM 127.0.0.1:6443           │  └── KVM / libvirt (/dev/kvm nested virt)    │
│                                 │  127.0.0.1:18443 ──► VM 127.0.0.1:443            │       └── CRC OpenShift (user-mode net)    │
│  Browser (SOCKS5 :1080)         │  127.0.0.1:18080 ──► VM 127.0.0.1:80             │            API :6443 | Ingress :80/:443    │
└─────────────────────────────────┘                                                  └──────────────────────────────────────────────┘
```

Key design choices built into this repo:
- **Nested Virtualization Ready (`Standard_D8s_v7`)**: Explicitly configures `diskControllerType: 'NVMe'` (required for Azure v7 series) and `securityProfile.securityType: 'Standard'` (Azure Trusted Launch conflicts with KVM nested virtualization). `./scripts/deploy.sh` automatically checks and registers the one-time `Microsoft.Compute/UseStandardSecurityType` subscription feature.
- **Zero Port Conflicts Between kind & CRC**: CRC runs in `network-mode user` (exposing API on `127.0.0.1:6443`, Ingress on `80`/`443` without modifying Azure Netplan/NetworkManager), while `kind` runs on rootless Podman with its API pinned to `127.0.0.1:6444` and ingress on `8081`/`8444`. Both clusters can run side-by-side.
- **Built-in `ReadWriteMany` (RWX) Storage on Both Clusters**: Both `kind` and CRC automatically provision a **`rwx-storage`** `StorageClass` during `./scripts/setup-clusters.sh` — shared host mount + `local-path-provisioner` (`sharedFileSystemPath`) on `kind` (works cleanly under rootless Podman across both nodes), and an in-cluster NFS Ganesha provisioner (NFSv4.1) on CRC.
- **Secure by Default**: Only TCP/22 (SSH) is allowed inbound in the NSG, restricted strictly to your workstation's public IP (`/32`). Neither cluster API is exposed to the public internet.
- **Clean Remote `kubectl` / `oc` TLS Verification**: Downloaded CRC kubeconfigs are rewritten to `https://127.0.0.1:6443` with `tls-server-name: api.crc.testing`, so TLS verification succeeds natively without editing your `hosts` file.
- **Cost Control**: Includes `./scripts/stop-vm.sh` to gracefully stop CRC and **deallocate** the VM (stopping compute charges) plus an optional Azure daily auto-shutdown schedule in Bicep.

---

## Repository Structure

```text
.
├── config.env.example              # Copy to config.env and customize
├── infra/
│   ├── main.bicep                  # Azure Bicep template (VNet, NSG, Static PIP, D8s_v7 VM, Auto-Shutdown)
│   ├── cloud-init.yaml             # First-boot installer for Podman, KVM/libvirt, kind, kubectl, Helm, CRC
│   └── main.bicepparam.example     # Optional standalone Bicep parameter file
├── vm-scripts/
│   ├── kind-config.yaml            # kind cluster config (127.0.0.1:6444, control-plane + worker)
│   ├── init-kind.sh                # Creates/starts kind cluster via rootless Podman
│   ├── init-crc.sh                 # Configures & starts CRC (OpenShift Local)
│   └── vm-status.sh                # Inspects KVM, Podman, kind, and CRC health on the VM
└── scripts/                        # Workstation Bash scripts (Git Bash / WSL / Linux / macOS)
    ├── common.sh                   # Shared config loader, Azure/SSH helpers, Windows path conversion
    ├── deploy.sh                   # Deploy Bicep template + wait for cloud-init bootstrap
    ├── start-vm.sh                 # Start VM (optional NSG IP refresh & cluster auto-start)
    ├── stop-vm.sh                  # Gracefully stop CRC + deallocate VM
    ├── status-vm.sh                # Check Azure VM power state and cluster health
    ├── setup-clusters.sh           # Initialize kind and/or CRC OpenShift on the VM
    ├── get-kubeconfig.sh           # Download & rewrite kubeconfigs for kind and CRC
    └── tunnel.sh                   # Open SSH port-forwarding tunnel (optional SOCKS5 proxy)
```

---

## Prerequisites

On your local workstation:
1. **Bash** (Git Bash on Windows, WSL, Linux, or macOS).
2. **Azure CLI** (`az`) logged in (`az login`) with permissions to create resource groups/VMs and sufficient vCPU quota for `Standard_D8s_v7` (8 vCPUs) in your target region.
3. **OpenSSH client** (`ssh` & `scp`) and an SSH key pair (`ssh-keygen -t ed25519` if you don't have one).
4. **`kubectl`** (and optionally **`oc`**) installed locally to connect to the clusters.
5. **Red Hat Pull Secret** (required for CRC / OpenShift Local): download `pull-secret.txt` from [Red Hat Hybrid Cloud Console](https://console.redhat.com/openshift/create/local) (free Red Hat Developer account).

---

## Quick Start

### 1. Configure Environment

Copy `config.env.example` to `config.env` (gitignored) and update your subscription, region, SSH key path, and pull-secret path:

```bash
cp config.env.example config.env
```

> **Region Note:** `Standard_D8s_v7` availability varies by region. Check availability in your region with:
> `az vm list-skus --location westus3 --size Standard_D8s_v7 --output table`

### 2. Deploy the Azure VM (Bicep)

This registers `Microsoft.Compute/UseStandardSecurityType` if needed, creates the Resource Group, previews changes with `what-if`, deploys the `Standard_D8s_v7` VM (auto-detecting your public IP for SSH NSG allowlisting), and waits for `cloud-init` to install Podman, KVM, `kind`, `kubectl`, `helm`, and `crc` (including one automatic reboot to activate cgroups v2 delegation):

```bash
./scripts/deploy.sh
```

### 3. Initialize `kind` and `crc` (OpenShift Local)

Run both clusters (or target one at a time):

```bash
./scripts/setup-clusters.sh --target all

# Or individually:
./scripts/setup-clusters.sh --target kind
./scripts/setup-clusters.sh --target crc --pull-secret ./pull-secret.txt
```

> **First CRC run:** `crc setup` downloads the OpenShift bundle (~4–5 GB) directly inside the Azure VM (fast Azure network) and `crc start` boots the OpenShift VM (~5–10 minutes on first boot).

### 4. Download Kubeconfigs Locally

Downloads `kind` and `crc` kubeconfigs to `~/.kube/azure-kind.kubeconfig` and `~/.kube/azure-crc.kubeconfig`, rewrites their endpoints for the local SSH tunnel, and (with `--merge`) merges them into `~/.kube/config` as contexts `azure-kind` and `azure-crc-openshift`:

```bash
./scripts/get-kubeconfig.sh --target all
```

### 5. Open SSH Tunnel & Connect

In one terminal, open the SSH tunnel (forwards `kind`, CRC API, routes, and the SOCKS5 proxy on port `1080` for the OpenShift Web Console):

```bash
./scripts/tunnel.sh
```

In another terminal, use `kubectl` or `oc` directly from your machine:

```bash
# Connect to kind
kubectl --kubeconfig ~/.kube/azure-kind.kubeconfig get nodes
# Or if merged:
kubectl --context azure-kind get nodes

# Connect to OpenShift (CRC)
kubectl --kubeconfig ~/.kube/azure-crc.kubeconfig get nodes
oc --kubeconfig ~/.kube/azure-crc.kubeconfig get clusterversion
# Or if merged:
kubectl --context azure-crc-openshift get co
```

---

## Day-to-Day VM Lifecycle (Start / Stop / Status)

### Stop (Deallocate) the VM to Save Costs

Gracefully stops CRC (if running) and runs `az vm deallocate` so Azure stops billing for compute:

```bash
./scripts/stop-vm.sh
```

> **Note:** Because the VM uses a Standard Static Public IP and a Managed OS Disk, your IP address and cluster state persist across deallocations. Storage and static IP charges still apply while deallocated, while VM compute billing drops to \$0.

### Start the VM

Refreshes the NSG SSH rule with your current public IP (only updates Azure if your IP changed), starts the VM, waits for SSH, and automatically starts both **`kind`** and **CRC (OpenShift Local)**:

```bash
# Refresh SSH IP (if changed) + start VM + start kind + start CRC
./scripts/start-vm.sh

# Optional: skip individual steps
./scripts/start-vm.sh --skip-crc
./scripts/start-vm.sh --skip-kind --skip-ssh-ip
```

### Check VM & Cluster Status

```bash
./scripts/status-vm.sh
```

---

## ReadWriteMany (RWX) Storage

Both `kind` and CRC automatically configure a dynamic **`rwx-storage`** `StorageClass` (customizable via `RWX_STORAGE_CLASS` and `RWX_STORAGE_SIZE` in `config.env`):
- **On CRC (OpenShift Local):** Deploys the in-cluster `nfs-ganesha-server-and-external-provisioner` Helm chart in namespace `nfs-provisioner` (backed by a `crc-csi-hostpath-provisioner` RWO PVC, using NFSv4.1).
- **On `kind`:** Mounts a shared VM host directory (`~/kind-shared-storage/<cluster>`) into both the `control-plane` and `worker` nodes at `/var/shared-rwx-storage` and enables `sharedFileSystemPath` on `local-path-provisioner` (avoiding Linux user-namespace kernel NFS mount restrictions in rootless Podman).

Example RWX PVC (works identically on both `kind` and CRC):

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: shared-data
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: rwx-storage
  resources:
    requests:
      storage: 1Gi
```

---

## Upgrading or Pinning Kubernetes & OpenShift Versions

Neither `kind` nor CRC performs in-place cluster upgrades — pass `--recreate` to replace the cluster with your target version, then refresh your local kubeconfig.

### Switch Kubernetes Version (`kind`)

Find available `kindest/node` image tags on the [kind Releases page](https://github.com/kubernetes-sigs/kind/releases), then run:

```bash
# Recreate kind with a specific Kubernetes version (and optionally upgrade kind CLI)
./scripts/setup-clusters.sh --target kind --kind-image kindest/node:v1.32.2 --kind-version latest --recreate

# Refresh local kubeconfig with new cluster certs
./scripts/get-kubeconfig.sh --target kind --merge
```

*(You can also set `KIND_NODE_IMAGE` and `KIND_VERSION` permanently in `config.env`.)*

### Switch OpenShift Version (`crc` / OpenShift Local)

Each CRC release bundles a specific OpenShift version (browse versions at `https://mirror.openshift.com/pub/openshift-v4/clients/crc/`):

```bash
# Upgrade to the latest CRC + OpenShift release (use --prune-cache to delete old ~5 GB bundles)
./scripts/setup-clusters.sh --target crc --crc-version latest --recreate --prune-cache

# Or pin a specific CRC release
./scripts/setup-clusters.sh --target crc --crc-version 2.48.0 --recreate

# Refresh local kubeconfig with new cluster certs
./scripts/get-kubeconfig.sh --target crc --merge
```

*(You can also set `CRC_VERSION` in `config.env`.)*

---

## Accessing the OpenShift Web Console

With `./scripts/tunnel.sh` running (SOCKS5 proxy is enabled by default on `127.0.0.1:1080`):

1. **Launch an isolated browser window** (won't affect your normal browser tabs or proxy settings):

   **Microsoft Edge (Git Bash on Windows):**
   ```bash
   "/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" \
     --proxy-server="socks5://127.0.0.1:1080" \
     --user-data-dir="$(cygpath -w "$TEMP/crc-edge")" \
     "https://console-openshift-console.apps-crc.testing"
   ```

   **Google Chrome (Git Bash on Windows):**
   ```bash
   "/c/Program Files/Google/Chrome/Application/chrome.exe" \
     --proxy-server="socks5://127.0.0.1:1080" \
     --user-data-dir="$(cygpath -w "$TEMP/crc-chrome")" \
     "https://console-openshift-console.apps-crc.testing"
   ```

   *(Alternatively, configure Firefox with SOCKS v5 `127.0.0.1:1080` + **Proxy DNS when using SOCKS v5**, or use a proxy extension like FoxyProxy/ZeroOmega routing `*.crc.testing` and `*.apps-crc.testing` to `127.0.0.1:1080`.)*

2. Accept the self-signed certificate warning (for both the console and OAuth login redirect) and log in.
3. Retrieve credentials anytime from the VM:
   ```bash
   ssh azureuser@<VM_IP> "crc console --credentials"
   ```

---

## Accessing Apps with `curl` (CRC & kind)

With `./scripts/tunnel.sh` running in another terminal, you can call apps running on either cluster directly from your workstation:

### Apps on OpenShift (CRC)

**Option 1 — Via the SOCKS5 proxy (easiest; resolves `*.apps-crc.testing` automatically):**
```bash
# HTTPS OpenShift Route (-k skips CRC's self-signed certificate)
curl -k --socks5-hostname 127.0.0.1:1080 \
  https://<route-host>.apps-crc.testing/path

# HTTP OpenShift Route (non-TLS route)
curl --socks5-hostname 127.0.0.1:1080 \
  http://<route-host>.apps-crc.testing/path

# POST JSON to an HTTPS Route
curl -k --socks5-hostname 127.0.0.1:1080 \
  -X POST -H "Content-Type: application/json" \
  -d '{"key":"value"}' \
  https://<route-host>.apps-crc.testing/api/endpoint
```

**Option 2 — Via forwarded local ports (`18443` / `18080`, no SOCKS5 needed):**
```bash
# HTTPS Route (--resolve preserves TLS SNI required by the OpenShift Router)
curl -k --resolve <route-host>.apps-crc.testing:18443:127.0.0.1 \
  https://<route-host>.apps-crc.testing:18443/path

# HTTP Route
curl -H "Host: <route-host>.apps-crc.testing" \
  http://127.0.0.1:18080/path
```

### Apps on `kind`

`tunnel.sh` forwards `kind` Ingress ports directly to `127.0.0.1:8081` (HTTP `:80`) and `127.0.0.1:8444` (HTTPS `:443`) — no proxy needed:

```bash
# HTTP Ingress (by Host header or nip.io wildcard DNS)
curl -H "Host: myapp.local" http://127.0.0.1:8081/path
curl http://myapp.127.0.0.1.nip.io:8081/path

# HTTPS Ingress (--resolve preserves TLS SNI)
curl -k --resolve myapp.local:8444:127.0.0.1 \
  https://myapp.local:8444/path
curl -k https://myapp.127.0.0.1.nip.io:8444/path
```

### Any Service on `kind` or CRC (No Ingress/Route Needed)

Use `kubectl port-forward` in one terminal and `curl` localhost in another:

```bash
# Forward service port 80 -> local 9000 (swap kubeconfig for azure-crc.kubeconfig on CRC)
kubectl --kubeconfig ~/.kube/azure-kind.kubeconfig -n <namespace> port-forward svc/<service-name> 9000:80

# Call the forwarded service
curl http://127.0.0.1:9000/path
```

---

## Cleanup (Delete All Azure Resources)

To permanently remove the VM, disk, VNet, NSG, and Public IP:

```bash
az group delete --name <your-resource-group> --yes --no-wait
```

---

## Troubleshooting

- **`UseStandardSecurityType` feature error**: `./scripts/deploy.sh` registers `Microsoft.Compute/UseStandardSecurityType` automatically. If you lack subscription-level permissions, ask an admin to run:
  ```bash
  az feature register --namespace Microsoft.Compute --name UseStandardSecurityType
  az provider register --namespace Microsoft.Compute
  ```
- **`Standard_D8s_v7` not available or quota exceeded**: Verify regional availability (`az vm list-skus --location <region> --size Standard_D8s_v7 -o table`) and quota (`az vm list-usage --location <region> -o table`). You can also override `VM_SIZE` in `config.env` (for example `Standard_D8s_v6` or `Standard_D8s_v5`).
- **SSH connection timed out after IP change**: Run `./scripts/start-vm.sh` — it automatically checks and updates the NSG SSH rule to your current public IP.
- **Inspect cloud-init bootstrap logs on the VM**:
  ```bash
  ssh azureuser@<VM_IP> "sudo cat /var/log/cluster-tools-install.log"
  ```
- **CRC certificates expired after VM was deallocated for >30 days**: Simply run `crc start` on the VM (CRC automatically rotates expired certificates), then re-run `./scripts/get-kubeconfig.sh --target crc --merge`.
