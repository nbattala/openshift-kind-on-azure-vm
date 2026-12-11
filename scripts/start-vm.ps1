<#
.SYNOPSIS
    Starts the deallocated Azure VM, optionally updates the NSG SSH IP rule, and waits for SSH.
.EXAMPLE
    .\scripts\start-vm.ps1
    .\scripts\start-vm.ps1 -UpdateSshIp -StartKind -StartCrc
#>
[CmdletBinding()]
param(
    [switch]$UpdateSshIp,
    [switch]$StartKind,
    [switch]$StartCrc,
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-ProjectConfig
Initialize-AzureContext -Config $cfg

if ($UpdateSshIp) {
    Update-NsgSshSourceIp -Config $cfg
}

Write-Host "Starting Azure VM '$($cfg.VM_NAME)' in resource group '$($cfg.RESOURCE_GROUP)' ..." -ForegroundColor Cyan
if ($NoWait) {
    az vm start --resource-group $cfg.RESOURCE_GROUP --name $cfg.VM_NAME --no-wait --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Failed to trigger VM start." }
    Write-Host "Start requested (running asynchronously). Check progress with .\scripts\status-vm.ps1" -ForegroundColor Green
    exit 0
}

az vm start --resource-group $cfg.RESOURCE_GROUP --name $cfg.VM_NAME --only-show-errors
if ($LASTEXITCODE -ne 0) { throw "Failed to start VM." }

$vmIp = Get-VmPublicIp -Config $cfg
Wait-ForSsh -Config $cfg -HostIp $vmIp -TimeoutSeconds 300

$sshArgs = Get-SshBaseArgs -Config $cfg
$target = "$($cfg.ADMIN_USERNAME)@$vmIp"

if ($StartKind) {
    Write-Host "Ensuring kind cluster '$($cfg.KIND_CLUSTER_NAME)' containers are started..." -ForegroundColor Cyan
    & ssh @sshArgs $target "~/vm-scripts/init-kind.sh '$($cfg.KIND_CLUSTER_NAME)' '$($cfg.KIND_API_PORT)'"
}

if ($StartCrc) {
    Write-Host "Starting CRC (OpenShift Local) cluster..." -ForegroundColor Cyan
    & ssh @sshArgs $target "crc start"
}

Write-Host "`nVM '$($cfg.VM_NAME)' is running at $vmIp" -ForegroundColor Green
Write-Host "SSH    : ssh -i $($cfg.SSH_PRIVATE_KEY_PATH) $target"
Write-Host "Tunnel : .\scripts\tunnel.ps1"
