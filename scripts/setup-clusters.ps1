<#
.SYNOPSIS
    Uploads VM helper scripts (and Red Hat pull secret for CRC) and initializes kind and/or CRC on the Azure VM.
.EXAMPLE
    .\scripts\setup-clusters.ps1 -Target all
    .\scripts\setup-clusters.ps1 -Target kind
    .\scripts\setup-clusters.ps1 -Target crc -PullSecretPath C:\Users\me\Downloads\pull-secret.txt
#>
[CmdletBinding()]
param(
    [ValidateSet('all', 'kind', 'crc')]
    [string]$Target = 'all',

    [string]$PullSecretPath = ''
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
Wait-ForSsh -Config $cfg -HostIp $vmIp -TimeoutSeconds 120
Wait-ForCloudInit -Config $cfg -HostIp $vmIp -TimeoutSeconds 900

$sshArgs = Get-SshBaseArgs -Config $cfg
$remote = "$($cfg.ADMIN_USERNAME)@$vmIp"
$vmScriptsLocal = Join-Path (Get-RepoRoot) 'vm-scripts'

Write-Host "Uploading VM helper scripts to ${remote}:~/vm-scripts/ ..." -ForegroundColor Cyan
& ssh @sshArgs $remote 'mkdir -p ~/vm-scripts ~/.kube ~/.crc'
if ($LASTEXITCODE -ne 0) { throw "Failed to create remote directories." }

& scp @sshArgs `
    (Join-Path $vmScriptsLocal 'kind-config.yaml') `
    (Join-Path $vmScriptsLocal 'init-kind.sh') `
    (Join-Path $vmScriptsLocal 'init-crc.sh') `
    (Join-Path $vmScriptsLocal 'vm-status.sh') `
    "${remote}:~/vm-scripts/"
if ($LASTEXITCODE -ne 0) { throw "Failed to upload vm-scripts." }

# Ensure LF line endings and executable bits on Linux VM
& ssh @sshArgs $remote "sed -i 's/\r$//' ~/vm-scripts/* && chmod +x ~/vm-scripts/*.sh"
if ($LASTEXITCODE -ne 0) { throw "Failed to prepare remote scripts." }

if ($Target -in @('all', 'kind')) {
    Write-Host "`n=== Setting up kind cluster '$($cfg.KIND_CLUSTER_NAME)' (Podman provider) ===" -ForegroundColor Cyan
    & ssh @sshArgs $remote "~/vm-scripts/init-kind.sh '$($cfg.KIND_CLUSTER_NAME)' '$($cfg.KIND_API_PORT)'"
    if ($LASTEXITCODE -ne 0) { throw "kind setup failed." }
}

if ($Target -in @('all', 'crc')) {
    $secretFile = if (-not [string]::IsNullOrWhiteSpace($PullSecretPath)) {
        Expand-UserPath $PullSecretPath
    } else {
        $cfg.PULL_SECRET_PATH
    }

    if (-not (Test-Path $secretFile)) {
        throw "Red Hat pull secret not found at '$secretFile'. Download it from https://console.redhat.com/openshift/create/local and set PULL_SECRET_PATH in config.env (or pass -PullSecretPath)."
    }

    Write-Host "`n=== Uploading Red Hat pull secret and setting up CRC (OpenShift Local) ===" -ForegroundColor Cyan
    & scp @sshArgs $secretFile "${remote}:~/.crc/pull-secret.txt"
    if ($LASTEXITCODE -ne 0) { throw "Failed to upload pull-secret.txt." }

    & ssh @sshArgs $remote "chmod 600 ~/.crc/pull-secret.txt && ~/vm-scripts/init-crc.sh ~/.crc/pull-secret.txt '$($cfg.CRC_CPUS)' '$($cfg.CRC_MEMORY_MIB)' '$($cfg.CRC_DISK_SIZE_GB)'"
    if ($LASTEXITCODE -ne 0) { throw "CRC setup failed." }
}

Write-Host "`n=== Cluster setup complete ===" -ForegroundColor Green
Write-Host "Next steps:"
Write-Host "  1. Download kubeconfigs : .\scripts\get-kubeconfig.ps1 -Target $Target -Merge"
Write-Host "  2. Open SSH tunnel      : .\scripts\tunnel.ps1"
