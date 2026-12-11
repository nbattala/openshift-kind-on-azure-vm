# OpenShift Local (CRC) & kind on Azure VM

Provision an Azure **`Standard_D8s_v7`** Linux VM (8 vCPUs, 32 GiB RAM, Intel Xeon 6, NVMe, nested virtualization) using **Bicep**, pre-configured with **Podman**, **Red Hat OpenShift Local (CRC)**, and **kind** — plus Bash scripts (works in Git Bash on Windows, WSL, Linux, and macOS) to deploy, start, stop/deallocate, tunnel, and download kubeconfigs to connect locally.

---

## Architecture & Design Highlights

```
┌─────────────────────────────────┐             SSH Tunnel (TCP/22 only)             ┌──────────────────────────────────────────────┐
│     Your Workstation            │ ───────────────────────────────────────────────► │  Azure VM: Standard_D8s_v7 (Ubuntu 24.04)    │
│                                 │                                                  │  NVMe OS Disk (256 GiB) | Standard Security  │
│  kubectl / oc                   │  127.0.0.1:6444 ──► VM 127.0.0.1:6444            │  ├── Rootless Podman (cgroups v2 delegated)  │
│  ~/.kube/azure-kind.kubeconfig  │                                                  │  │    └── kind cluster (API :6444)           │
│  ~/.kube/azure-crc.kubeconfig   │  127.0.0.1:6443 ──► VM 127.0.0.1:6443            │  └── KVM / libvirt (/dev/kvm nested virt)    │
│                                 │  127.0.0.1:8443 ──► VM 127.0.0.1:443             │       └── CRC OpenShift (user-mode net)    │
│  Browser (optional SOCKS5)      │  127.0.0.1:8080 ──► VM 127.0.0.1:80              │            API :6443 | Ingress :80/:443    │
└─────────────────────────────────┘                                                  └──────────────────────────────────────────────┘
```

Key design choices built into this repo:
- **Nested Virtualization Ready (`Standard_D8s_v7`)**: Explicitly configures `diskControllerType: 'NVMe'` (required for Azure v7 series) and `securityProfile.securityType: 'Standard'` (Azure Trusted Launch conflicts with KVM nested virtualization). `./scripts/deploy.sh` automatically checks and registers the one-time `Microsoft.Compute/UseStandardSecurityType` subscription feature.
- **Zero Port Conflicts Between kind & CRC**: CRC runs in `network-mode user` (exposing API on `127.0.0.1:6443`, Ingress on `80`/`443` without modifying Azure Netplan/NetworkManager), while `kind` runs on rootless Podman with its API pinned to `127.0.0.1:6444` and ingress on `8081`/`8444`. Both clusters can run side-by-side.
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
./scripts/setup-clusters.sh --target crc --pull-secret ~/Downloads/pull-secret.txt
```

> **First CRC run:** `crc setup` downloads the OpenShift bundle (~4–5 GB) directly inside the Azure VM (fast Azure network) and `crc start` boots the OpenShift VM (~5–10 minutes on first boot).

### 4. Download Kubeconfigs Locally

Downloads `kind` and `crc` kubeconfigs to `~/.kube/azure-kind.kubeconfig` and `~/.kube/azure-crc.kubeconfig`, rewrites their endpoints for the local SSH tunnel, and (with `--merge`) merges them into `~/.kube/config` as contexts `azure-kind` and `azure-crc-openshift`:

```bash
./scripts/get-kubeconfig.sh --target all --merge
```

### 5. Open SSH Tunnel & Connect

In one terminal, open the SSH tunnel:

```bash
./scripts/tunnel.sh

# Or with SOCKS5 proxy on port 1080 for browsing the OpenShift Web Console:
./scripts/tunnel.sh --socks-port 1080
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

Starts the VM and waits for SSH. If your workstation IP changed (e.g. home/office/travel), pass `--update-ssh-ip` to refresh the NSG rule automatically. You can also auto-restart `kind` and/or `crc` on boot:

```bash
./scripts/start-vm.sh

# Refresh your IP in NSG and start kind + CRC right after VM boot:
./scripts/start-vm.sh --update-ssh-ip --start-kind --start-crc
```

### Check VM & Cluster Status

```bash
./scripts/status-vm.sh
```

---

## Accessing the OpenShift Web Console

With `./scripts/tunnel.sh --socks-port 1080` running:

1. Configure your browser (or a dedicated Chrome/Edge profile) to use SOCKS5 proxy `127.0.0.1:1080` with DNS proxying enabled (`--proxy-server="socks5://127.0.0.1:1080"` or Firefox **Proxy DNS when using SOCKS v5**).
2. Open: `https://console-openshift-console.apps-crc.testing`
3. Retrieve credentials anytime from the VM:
   ```bash
   ssh azureuser@<VM_IP> "crc console --credentials"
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
- **SSH connection timed out after IP change**: Run `./scripts/start-vm.sh --update-ssh-ip` to update the NSG rule with your current public IP.
- **Inspect cloud-init bootstrap logs on the VM**:
  ```bash
  ssh azureuser@<VM_IP> "sudo cat /var/log/cluster-tools-install.log"
  ```
- **CRC certificates expired after VM was deallocated for >30 days**: Simply run `crc start` on the VM (CRC automatically rotates expired certificates), then re-run `./scripts/get-kubeconfig.sh --target crc --merge`.
