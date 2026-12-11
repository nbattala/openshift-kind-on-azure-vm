<#
.SYNOPSIS
    Opens a secure SSH port-forwarding tunnel from your machine to the kind and CRC (OpenShift) clusters on the Azure VM.
.EXAMPLE
    .\scripts\tunnel.ps1
    .\scripts\tunnel.ps1 -SocksPort 1080
#>
[CmdletBinding()]
param(
    [int]$SocksPort = 0
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-ProjectConfig
Initialize-AzureContext -Config $cfg
Assert-CommandExists 'ssh'

$state = Get-VmPowerState -Config $cfg
if ($state -notmatch 'running') {
    throw "VM '$($cfg.VM_NAME)' is not running (current state: $state). Start it first with .\scripts\start-vm.ps1"
}

$vmIp = Get-VmPublicIp -Config $cfg
$sshArgs = Get-SshBaseArgs -Config $cfg
$remote = "$($cfg.ADMIN_USERNAME)@$vmIp"

$forwardArgs = @(
    '-N',
    '-o', 'ExitOnForwardFailure=yes',
    '-L', "127.0.0.1:$($cfg.KIND_API_PORT):127.0.0.1:$($cfg.KIND_API_PORT)",
    '-L', "127.0.0.1:$($cfg.CRC_API_PORT):127.0.0.1:6443",
    '-L', "127.0.0.1:$($cfg.CRC_HTTPS_LOCAL_PORT):127.0.0.1:443",
    '-L', "127.0.0.1:$($cfg.CRC_HTTP_LOCAL_PORT):127.0.0.1:80"
)

if ($SocksPort -gt 0) {
    $forwardArgs += @('-D', "127.0.0.1:$SocksPort")
}

Write-Host "=== Opening SSH Tunnel to $remote ===" -ForegroundColor Cyan
Write-Host "  kind Kubernetes API       : https://127.0.0.1:$($cfg.KIND_API_PORT)  -> VM 127.0.0.1:$($cfg.KIND_API_PORT)"
Write-Host "  CRC OpenShift API         : https://127.0.0.1:$($cfg.CRC_API_PORT)  -> VM 127.0.0.1:6443"
Write-Host "  CRC OpenShift HTTPS/Apps  : https://127.0.0.1:$($cfg.CRC_HTTPS_LOCAL_PORT)  -> VM 127.0.0.1:443"
Write-Host "  CRC OpenShift HTTP/Apps   : http://127.0.0.1:$($cfg.CRC_HTTP_LOCAL_PORT)   -> VM 127.0.0.1:80"
if ($SocksPort -gt 0) {
    Write-Host "  SOCKS5 Proxy (Web Console): socks5h://127.0.0.1:$SocksPort"
}
Write-Host "`nKeep this window open while using kubectl/oc. Press Ctrl+C to close the tunnel." -ForegroundColor Yellow

& ssh @sshArgs @forwardArgs $remote
