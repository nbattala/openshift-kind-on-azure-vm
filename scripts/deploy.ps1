<#
.SYNOPSIS
    Deploys the Azure Standard_D8s_v7 VM using Bicep and waits for cloud-init bootstrap.
.EXAMPLE
    .\scripts\deploy.ps1
    .\scripts\deploy.ps1 -SkipWhatIf -Yes
#>
[CmdletBinding()]
param(
    [switch]$SkipWhatIf,
    [switch]$Yes,
    [switch]$NoWait
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$cfg = Get-ProjectConfig
Initialize-AzureContext -Config $cfg

if (-not (Test-Path $cfg.SSH_PUBLIC_KEY_PATH)) {
    throw "SSH public key not found at '$($cfg.SSH_PUBLIC_KEY_PATH)'. Generate one with 'ssh-keygen -t ed25519' or update SSH_PUBLIC_KEY_PATH in config.env."
}
$pubKey = (Get-Content -Raw -Path $cfg.SSH_PUBLIC_KEY_PATH).Trim()

$sshSource = $cfg.ALLOWED_SSH_SOURCE_ADDRESS
if ([string]::IsNullOrWhiteSpace($sshSource)) {
    $sshSource = Get-MyPublicIpCidr
    Write-Host "Auto-detected public IP for NSG SSH allowlist: $sshSource" -ForegroundColor Cyan
}

$templateFile = Join-Path (Get-RepoRoot) 'infra\main.bicep'
$enableAutoShutdown = if ($cfg.ENABLE_AUTO_SHUTDOWN -ieq 'true') { 'true' } else { 'false' }

Write-Host "Ensuring resource group '$($cfg.RESOURCE_GROUP)' exists in '$($cfg.LOCATION)' ..." -ForegroundColor Cyan
az group create `
    --name $cfg.RESOURCE_GROUP `
    --location $cfg.LOCATION `
    --only-show-errors 1>$null
if ($LASTEXITCODE -ne 0) { throw "Failed to create resource group." }

$deployParams = @(
    "vmName=$($cfg.VM_NAME)",
    "vmSize=$($cfg.VM_SIZE)",
    "osDiskSizeGB=$($cfg.OS_DISK_SIZE_GB)",
    "adminUsername=$($cfg.ADMIN_USERNAME)",
    "adminPublicKey=$pubKey",
    "allowedSshSourceAddress=$sshSource",
    "availabilityZone=$($cfg.AVAILABILITY_ZONE)",
    "enableAutoShutdown=$enableAutoShutdown",
    "autoShutdownTimeUtc=$($cfg.AUTO_SHUTDOWN_TIME_UTC)"
)

if (-not $SkipWhatIf) {
    Write-Host "`nRunning Bicep what-if preview..." -ForegroundColor Cyan
    az deployment group what-if `
        --resource-group $cfg.RESOURCE_GROUP `
        --template-file $templateFile `
        --parameters @deployParams `
        --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Bicep what-if failed." }
}

if (-not $Yes) {
    $confirm = Read-Host "`nProceed with deploying VM '$($cfg.VM_NAME)' ($($cfg.VM_SIZE))? [y/N]"
    if ($confirm -notin @('y', 'Y', 'yes', 'YES')) {
        Write-Host "Deployment cancelled." -ForegroundColor Yellow
        exit 0
    }
}

Write-Host "`nDeploying Bicep template..." -ForegroundColor Cyan
$outputJson = az deployment group create `
    --name "deploy-$($cfg.VM_NAME)-$(Get-Date -Format 'yyyyMMdd-HHmmss')" `
    --resource-group $cfg.RESOURCE_GROUP `
    --template-file $templateFile `
    --parameters @deployParams `
    --query 'properties.outputs' `
    --output json `
    --only-show-errors
if ($LASTEXITCODE -ne 0) { throw "Bicep deployment failed." }

$outputs = $outputJson | ConvertFrom-Json
$vmIp = $outputs.publicIpAddress.value

Write-Host "`n=== VM Deployed Successfully ===" -ForegroundColor Green
Write-Host "Resource Group : $($cfg.RESOURCE_GROUP)"
Write-Host "VM Name        : $($cfg.VM_NAME)"
Write-Host "VM Size        : $($cfg.VM_SIZE)"
Write-Host "Public IP      : $vmIp"
Write-Host "SSH Command    : ssh -i $($cfg.SSH_PRIVATE_KEY_PATH) $($cfg.ADMIN_USERNAME)@$vmIp"

if (-not $NoWait) {
    Wait-ForSsh -Config $cfg -HostIp $vmIp -TimeoutSeconds 300
    Wait-ForCloudInit -Config $cfg -HostIp $vmIp -TimeoutSeconds 900
}

Write-Host "`nNext steps:" -ForegroundColor Cyan
Write-Host "  1. Initialize kind and/or CRC OpenShift:  .\scripts\setup-clusters.ps1 -Target all"
Write-Host "  2. Download kubeconfigs locally:          .\scripts\get-kubeconfig.ps1 -Merge"
Write-Host "  3. Start SSH tunnel to reach clusters:    .\scripts\tunnel.ps1"
Write-Host "  4. Stop (deallocate) VM when finished:    .\scripts\stop-vm.ps1"
