# Shared helper functions for PowerShell workstation scripts
Set-StrictMode -Version Latest

function Get-RepoRoot {
    return (Split-Path -Parent $PSScriptRoot)
}

function Expand-UserPath {
    param([string]$PathValue)
    if ([string]::IsNullOrWhiteSpace($PathValue)) { return $PathValue }
    if ($PathValue -eq '~') { return $HOME }
    if ($PathValue.StartsWith('~/') -or $PathValue.StartsWith('~\')) {
        return Join-Path $HOME $PathValue.Substring(2)
    }
    return $PathValue
}

function Get-ProjectConfig {
    param([string]$ConfigPath = (Join-Path (Get-RepoRoot) 'config.env'))

    if (-not (Test-Path $ConfigPath)) {
        throw "Configuration file not found at '$ConfigPath'. Copy 'config.env.example' to 'config.env' and update your values."
    }

    $cfg = @{
        SUBSCRIPTION_ID            = ''
        RESOURCE_GROUP             = 'rg-openshift-kind-dev'
        LOCATION                   = 'eastus2'
        VM_NAME                    = 'vm-openshift-kind'
        VM_SIZE                    = 'Standard_D8s_v7'
        OS_DISK_SIZE_GB            = '256'
        ADMIN_USERNAME             = 'azureuser'
        AVAILABILITY_ZONE          = ''
        ALLOWED_SSH_SOURCE_ADDRESS = ''
        ENABLE_AUTO_SHUTDOWN       = 'true'
        AUTO_SHUTDOWN_TIME_UTC     = '2000'
        SSH_PUBLIC_KEY_PATH        = '~/.ssh/id_ed25519.pub'
        SSH_PRIVATE_KEY_PATH       = '~/.ssh/id_ed25519'
        PULL_SECRET_PATH           = '~/Downloads/pull-secret.txt'
        CRC_CPUS                   = '4'
        CRC_MEMORY_MIB             = '12288'
        CRC_DISK_SIZE_GB           = '50'
        KIND_CLUSTER_NAME          = 'kind-dev'
        KIND_API_PORT              = '6444'
        CRC_API_PORT               = '6443'
        CRC_HTTPS_LOCAL_PORT       = '8443'
        CRC_HTTP_LOCAL_PORT        = '8080'
        KUBECONFIG_DIR             = '~/.kube'
        KIND_KUBECONFIG_NAME       = 'azure-kind.kubeconfig'
        CRC_KUBECONFIG_NAME        = 'azure-crc.kubeconfig'
    }

    foreach ($line in Get-Content -Path $ConfigPath) {
        $trimmed = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith('#')) {
            continue
        }
        $idx = $trimmed.IndexOf('=')
        if ($idx -lt 1) { continue }
        $key = $trimmed.Substring(0, $idx).Trim()
        $val = $trimmed.Substring($idx + 1).Trim()
        if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
            $val = $val.Substring(1, $val.Length - 2)
        }
        $cfg[$key] = $val
    }

    $cfg.SSH_PUBLIC_KEY_PATH  = Expand-UserPath $cfg.SSH_PUBLIC_KEY_PATH
    $cfg.SSH_PRIVATE_KEY_PATH = Expand-UserPath $cfg.SSH_PRIVATE_KEY_PATH
    $cfg.PULL_SECRET_PATH     = Expand-UserPath $cfg.PULL_SECRET_PATH
    $cfg.KUBECONFIG_DIR       = Expand-UserPath $cfg.KUBECONFIG_DIR

    return $cfg
}

function Assert-CommandExists {
    param([string]$CommandName)
    if (-not (Get-Command $CommandName -ErrorAction SilentlyContinue)) {
        throw "Required command '$CommandName' was not found on PATH. Please install it before continuing."
    }
}

function Initialize-AzureContext {
    param([hashtable]$Config)
    Assert-CommandExists 'az'

    az account show --only-show-errors 1>$null 2>$null
    if ($LASTEXITCODE -ne 0) {
        throw "You are not logged in to Azure CLI. Run 'az login' first."
    }

    if (-not [string]::IsNullOrWhiteSpace($Config.SUBSCRIPTION_ID)) {
        az account set --subscription $Config.SUBSCRIPTION_ID --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to select Azure subscription '$($Config.SUBSCRIPTION_ID)'."
        }
    }
}

function Get-MyPublicIpCidr {
    foreach ($url in @('https://api.ipify.org', 'https://ifconfig.me/ip')) {
        try {
            $ip = (Invoke-RestMethod -Uri $url -TimeoutSec 10).ToString().Trim()
            if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') {
                return "$ip/32"
            }
        } catch {
            continue
        }
    }
    throw "Could not auto-detect your public IP address. Set ALLOWED_SSH_SOURCE_ADDRESS in config.env (e.g. 203.0.113.10/32)."
}

function Get-VmPublicIp {
    param([hashtable]$Config)
    $ip = az vm show -d `
        --resource-group $Config.RESOURCE_GROUP `
        --name $Config.VM_NAME `
        --query 'publicIps' `
        --output tsv `
        --only-show-errors

    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ip)) {
        throw "Could not resolve public IP for VM '$($Config.VM_NAME)' in resource group '$($Config.RESOURCE_GROUP)'."
    }
    return $ip.Trim()
}

function Get-VmPowerState {
    param([hashtable]$Config)
    $state = az vm get-instance-view `
        --resource-group $Config.RESOURCE_GROUP `
        --name $Config.VM_NAME `
        --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus | [0]" `
        --output tsv `
        --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        return 'Unknown'
    }
    return ($state | Out-String).Trim()
}

function Update-NsgSshSourceIp {
    param(
        [hashtable]$Config,
        [string]$SourceCidr = ''
    )
    if ([string]::IsNullOrWhiteSpace($SourceCidr)) {
        $SourceCidr = Get-MyPublicIpCidr
    }
    $nsgName = "$($Config.VM_NAME)-nsg"
    Write-Host "Updating NSG '$nsgName' SSH allow rule to $SourceCidr ..." -ForegroundColor Cyan
    az network nsg rule update `
        --resource-group $Config.RESOURCE_GROUP `
        --nsg-name $nsgName `
        --name 'Allow-SSH-From-Admin-IP' `
        --source-address-prefixes $SourceCidr `
        --only-show-errors 1>$null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to update NSG rule on '$nsgName'."
    }
}

function Get-SshBaseArgs {
    param([hashtable]$Config)
    $argsList = @(
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=3',
        '-o', 'ConnectTimeout=10'
    )
    if (-not [string]::IsNullOrWhiteSpace($Config.SSH_PRIVATE_KEY_PATH) -and (Test-Path $Config.SSH_PRIVATE_KEY_PATH)) {
        $argsList += @('-i', $Config.SSH_PRIVATE_KEY_PATH)
    }
    return $argsList
}

function Wait-ForSsh {
    param(
        [hashtable]$Config,
        [string]$HostIp,
        [int]$TimeoutSeconds = 300
    )
    Assert-CommandExists 'ssh'
    $sshArgs = Get-SshBaseArgs -Config $Config
    $target = "$($Config.ADMIN_USERNAME)@$HostIp"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    Write-Host "Waiting for SSH on $target ..." -ForegroundColor Cyan
    while ((Get-Date) -lt $deadline) {
        & ssh @sshArgs -o BatchMode=yes $target 'echo ok' 1>$null 2>$null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "SSH is ready." -ForegroundColor Green
            return
        }
        Start-Sleep -Seconds 5
    }
    throw "Timed out after ${TimeoutSeconds}s waiting for SSH on $target. Check NSG allowlist (try -UpdateSshIp) and VM status."
}

function Wait-ForCloudInit {
    param(
        [hashtable]$Config,
        [string]$HostIp,
        [int]$TimeoutSeconds = 900
    )
    $sshArgs = Get-SshBaseArgs -Config $Config
    $target = "$($Config.ADMIN_USERNAME)@$HostIp"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    Write-Host "Waiting for cloud-init bootstrap (Podman, kind, kubectl, Helm, CRC + reboot) ..." -ForegroundColor Cyan
    while ((Get-Date) -lt $deadline) {
        $ready = & ssh @sshArgs -o BatchMode=yes $target 'test -f /var/lib/cloud/cluster-tools-ready && echo READY || echo PENDING' 2>$null
        if ($LASTEXITCODE -eq 0 -and (($ready | Out-String).Trim() -eq 'READY')) {
            # Ensure post-install reboot has finished and systemd is running
            $sysState = & ssh @sshArgs -o BatchMode=yes $target 'systemctl is-system-running 2>/dev/null || true' 2>$null
            $stateText = ($sysState | Out-String).Trim()
            if ($stateText -eq 'running' -or $stateText -eq 'degraded') {
                Write-Host "VM bootstrap is complete and system is ready." -ForegroundColor Green
                return
            }
        }
        Write-Host "  Still bootstrapping (or rebooting)... checking again in 15s" -ForegroundColor DarkGray
        Start-Sleep -Seconds 15
    }
    throw "Timed out waiting for cloud-init completion. SSH into $target and inspect /var/log/cluster-tools-install.log and /var/log/cloud-init-output.log."
}
