<#
.SYNOPSIS
    Gracefully stops CRC (if running) and deallocates the Azure VM to stop compute billing.
.EXAMPLE
    .\scripts\stop-vm.ps1
    .\scripts\stop-vm.ps1 -SkipCrcStop -NoWait
#>
[CmdletBinding()]
param(
    [switch]$SkipCrcStop,
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-ProjectConfig
Initialize-AzureContext -Config $cfg

$state = Get-VmPowerState -Config $cfg
Write-Host "Current VM power state: $state" -ForegroundColor Cyan

if ($state -match 'deallocated') {
    Write-Host "VM '$($cfg.VM_NAME)' is already deallocated." -ForegroundColor Green
    exit 0
}

if (-not $SkipCrcStop -and ($state -match 'running')) {
    try {
        $vmIp = Get-VmPublicIp -Config $cfg
        $sshArgs = Get-SshBaseArgs -Config $cfg
        $target = "$($cfg.ADMIN_USERNAME)@$vmIp"
        Write-Host "Gracefully stopping CRC on $target (if running)..." -ForegroundColor Cyan
        & ssh @sshArgs -o BatchMode=yes $target "if command -v crc >/dev/null 2>&1 && crc status 2>/dev/null | grep -qi 'Running'; then crc stop; else echo 'CRC is not running.'; fi"
    } catch {
        Write-Host "Warning: Could not gracefully stop CRC over SSH ($($_.Exception.Message)). Proceeding with VM deallocation." -ForegroundColor Yellow
    }
}

Write-Host "Deallocating Azure VM '$($cfg.VM_NAME)' (stops compute billing) ..." -ForegroundColor Cyan
if ($NoWait) {
    az vm deallocate --resource-group $cfg.RESOURCE_GROUP --name $cfg.VM_NAME --no-wait --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Failed to trigger VM deallocation." }
    Write-Host "Deallocation requested (running asynchronously). Check status with .\scripts\status-vm.ps1" -ForegroundColor Green
} else {
    az vm deallocate --resource-group $cfg.RESOURCE_GROUP --name $cfg.VM_NAME --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Failed to deallocate VM." }
    Write-Host "VM '$($cfg.VM_NAME)' is now stopped and deallocated." -ForegroundColor Green
}
