<#
.SYNOPSIS
    Downloads kubeconfig files for kind and/or CRC (OpenShift Local) from the Azure VM
    and configures them to connect securely through the local SSH tunnel.
.EXAMPLE
    .\scripts\get-kubeconfig.ps1
    .\scripts\get-kubeconfig.ps1 -Target all -Merge
    .\scripts\get-kubeconfig.ps1 -Target crc
#>
[CmdletBinding()]
param(
    [ValidateSet('all', 'kind', 'crc')]
    [string]$Target = 'all',

    [switch]$Merge
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-ProjectConfig
Initialize-AzureContext -Config $cfg
Assert-CommandExists 'ssh'
Assert-CommandExists 'scp'

$state = Get-VmPowerState -Config $cfg
if ($state -notmatch 'running') {
    throw "VM '$($cfg.VM_NAME)' is not running (current state: $state). Start it first with .\scripts\start-vm.ps1"
}

$vmIp = Get-VmPublicIp -Config $cfg
$sshArgs = Get-SshBaseArgs -Config $cfg
$remote = "$($cfg.ADMIN_USERNAME)@$vmIp"

$kubeDir = $cfg.KUBECONFIG_DIR
if (-not (Test-Path $kubeDir)) {
    New-Item -ItemType Directory -Path $kubeDir -Force | Out-Null
}

$hasKubectl = [bool](Get-Command 'kubectl' -ErrorAction SilentlyContinue)
$downloadedFiles = @()

# --- Download kind kubeconfig ---
if ($Target -in @('all', 'kind')) {
    Write-Host "Exporting and downloading kind kubeconfig..." -ForegroundColor Cyan
    $kindExportCmd = "export KIND_EXPERIMENTAL_PROVIDER=podman; mkdir -p ~/.kube && kind export kubeconfig --name '$($cfg.KIND_CLUSTER_NAME)' --kubeconfig ~/.kube/kind-config"
    & ssh @sshArgs $remote $kindExportCmd
    if ($LASTEXITCODE -ne 0) {
        if ($Target -eq 'kind') {
            throw "Failed to export kind kubeconfig for cluster '$($cfg.KIND_CLUSTER_NAME)'. Has kind been initialized?"
        }
        Write-Host "Warning: kind cluster '$($cfg.KIND_CLUSTER_NAME)' not found on VM — skipping kind kubeconfig." -ForegroundColor Yellow
    } else {
        $kindLocalPath = Join-Path $kubeDir $cfg.KIND_KUBECONFIG_NAME
        & scp @sshArgs "${remote}:~/.kube/kind-config" $kindLocalPath
        if ($LASTEXITCODE -ne 0) { throw "Failed to download kind kubeconfig." }

        # Normalize API endpoint to the local forwarded kind port
        $kindContent = Get-Content -Raw -Path $kindLocalPath
        $kindContent = $kindContent -replace 'server:\s*https://127\.0\.0\.1:\d+', "server: https://127.0.0.1:$($cfg.KIND_API_PORT)"
        [System.IO.File]::WriteAllText($kindLocalPath, $kindContent, (New-Object System.Text.UTF8Encoding($false)))

        if ($hasKubectl) {
            $currCtx = (& kubectl --kubeconfig $kindLocalPath config current-context 2>$null | Out-String).Trim()
            if (-not [string]::IsNullOrWhiteSpace($currCtx) -and $currCtx -ne 'azure-kind') {
                & kubectl --kubeconfig $kindLocalPath config rename-context $currCtx 'azure-kind' 1>$null 2>$null
            }
        }

        Write-Host "Saved kind kubeconfig : $kindLocalPath" -ForegroundColor Green
        $downloadedFiles += $kindLocalPath
    }
}

# --- Download CRC (OpenShift Local) kubeconfig ---
if ($Target -in @('all', 'crc')) {
    Write-Host "Downloading CRC (OpenShift Local) kubeconfig..." -ForegroundColor Cyan
    & ssh @sshArgs $remote 'test -f ~/.crc/machines/crc/kubeconfig'
    if ($LASTEXITCODE -ne 0) {
        if ($Target -eq 'crc') {
            throw "CRC kubeconfig not found at ~/.crc/machines/crc/kubeconfig on VM. Run .\scripts\setup-clusters.ps1 -Target crc first."
        }
        Write-Host "Warning: CRC kubeconfig not found on VM — skipping CRC kubeconfig." -ForegroundColor Yellow
    } else {
        $crcLocalPath = Join-Path $kubeDir $cfg.CRC_KUBECONFIG_NAME
        & scp @sshArgs "${remote}:~/.crc/machines/crc/kubeconfig" $crcLocalPath
        if ($LASTEXITCODE -ne 0) { throw "Failed to download CRC kubeconfig." }

        if ($hasKubectl) {
            # Point API server to the local SSH tunnel and preserve SNI TLS verification for api.crc.testing
            $clusters = (& kubectl --kubeconfig $crcLocalPath config get-clusters 2>$null | Select-Object -Skip 1)
            foreach ($cluster in $clusters) {
                $cName = $cluster.Trim()
                if (-not [string]::IsNullOrWhiteSpace($cName)) {
                    & kubectl --kubeconfig $crcLocalPath config set-cluster $cName `
                        "--server=https://127.0.0.1:$($cfg.CRC_API_PORT)" `
                        "--tls-server-name=api.crc.testing" 1>$null
                }
            }
            $currCtx = (& kubectl --kubeconfig $crcLocalPath config current-context 2>$null | Out-String).Trim()
            if (-not [string]::IsNullOrWhiteSpace($currCtx) -and $currCtx -ne 'azure-crc-openshift') {
                & kubectl --kubeconfig $crcLocalPath config rename-context $currCtx 'azure-crc-openshift' 1>$null 2>$null
            }
        } else {
            # Fallback rewrite when kubectl is not installed locally
            $crcContent = Get-Content -Raw -Path $crcLocalPath
            $crcContent = $crcContent -replace 'server:\s*https://[^\r\n]+', "server: https://127.0.0.1:$($cfg.CRC_API_PORT)`n    tls-server-name: api.crc.testing"
            [System.IO.File]::WriteAllText($crcLocalPath, $crcContent, (New-Object System.Text.UTF8Encoding($false)))
        }

        Write-Host "Saved CRC kubeconfig  : $crcLocalPath" -ForegroundColor Green
        $downloadedFiles += $crcLocalPath
    }
}

if ($downloadedFiles.Count -eq 0) {
    throw "No kubeconfig files were downloaded. Initialize clusters first with .\scripts\setup-clusters.ps1"
}

# --- Optional merge into ~/.kube/config ---
if ($Merge) {
    if (-not $hasKubectl) {
        Write-Host "Warning: 'kubectl' is required for -Merge. Use the standalone kubeconfig files above or install kubectl." -ForegroundColor Yellow
    } else {
        $defaultConfig = Join-Path $kubeDir 'config'
        # Put newly downloaded kubeconfigs first so refreshed certs/tokens take precedence over stale entries
        $pathsToMerge = @($downloadedFiles)
        if (Test-Path $defaultConfig) {
            $backupPath = "$defaultConfig.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
            Copy-Item -Path $defaultConfig -Destination $backupPath -Force
            Write-Host "Backed up existing kubeconfig to $backupPath" -ForegroundColor DarkGray
            $pathsToMerge += $defaultConfig
        }

        $prevKubeconfig = $env:KUBECONFIG
        try {
            $env:KUBECONFIG = ($pathsToMerge -join [System.IO.Path]::PathSeparator)
            $mergedYaml = (& kubectl config view --flatten) -join "`n"
            if ($LASTEXITCODE -ne 0) { throw "kubectl config view --flatten failed." }
            [System.IO.File]::WriteAllText($defaultConfig, ($mergedYaml + "`n"), (New-Object System.Text.UTF8Encoding($false)))
            Write-Host "Merged kubeconfigs into $defaultConfig" -ForegroundColor Green
        } finally {
            $env:KUBECONFIG = $prevKubeconfig
        }
    }
}

Write-Host "`n=== How to Connect ===" -ForegroundColor Cyan
Write-Host "1. Start the SSH tunnel (in another terminal):"
Write-Host "     .\scripts\tunnel.ps1"
Write-Host "2. Query your clusters:"
if ($Target -in @('all', 'kind')) {
    $kindFile = Join-Path $kubeDir $cfg.KIND_KUBECONFIG_NAME
    Write-Host "     kubectl --kubeconfig `"$kindFile`" get nodes"
}
if ($Target -in @('all', 'crc')) {
    $crcFile = Join-Path $kubeDir $cfg.CRC_KUBECONFIG_NAME
    Write-Host "     kubectl --kubeconfig `"$crcFile`" get nodes"
    Write-Host "     oc --kubeconfig `"$crcFile`" get clusterversion"
}
if ($Merge -and $hasKubectl) {
    Write-Host "   Or switch contexts in your default ~/.kube/config:"
    Write-Host "     kubectl config use-context azure-kind"
    Write-Host "     kubectl config use-context azure-crc-openshift"
}
