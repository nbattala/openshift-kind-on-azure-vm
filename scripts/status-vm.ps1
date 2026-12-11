<#
.SYNOPSIS
    Shows Azure VM power state, public IP, and (if running) Podman, kind, and CRC status.
.EXAMPLE
    .\scripts\status-vm.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-ProjectConfig
Initialize-AzureContext -Config $cfg

$state = Get-VmPowerState -Config $cfg
$vmIp = ''
try { $vmIp = Get-VmPublicIp -Config $cfg } catch { $vmIp = '(unavailable)' }

Write-Host "=== Azure VM Status ===" -ForegroundColor Cyan
Write-Host "Resource Group : $($cfg.RESOURCE_GROUP)"
Write-Host "VM Name        : $($cfg.VM_NAME)"
Write-Host "VM Size        : $($cfg.VM_SIZE)"
Write-Host "Power State    : $state"
Write-Host "Public IP      : $vmIp"

if ($state -match 'running' -and $vmIp -ne '(unavailable)') {
    Write-Host ""
    $sshArgs = Get-SshBaseArgs -Config $cfg
    $target = "$($cfg.ADMIN_USERNAME)@$vmIp"
    $localStatusScript = Join-Path (Get-RepoRoot) 'vm-scripts\vm-status.sh'
    $scriptContent = (Get-Content -Raw -Path $localStatusScript) -replace "`r`n", "`n"
    $scriptContent | & ssh @sshArgs -o BatchMode=yes $target 'bash -s'
}
