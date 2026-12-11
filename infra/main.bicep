targetScope = 'resourceGroup'

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Name of the Azure Virtual Machine.')
param vmName string = 'vm-openshift-kind'

@description('Azure VM size. Standard_D8s_v7 provides 8 vCPUs, 32 GiB RAM, NVMe, and nested virtualization for KVM/CRC.')
param vmSize string = 'Standard_D8s_v7'

@description('OS disk size in GiB. 256 GiB is recommended to hold the CRC bundle, OpenShift VM image, and Podman/kind container layers.')
@minValue(128)
@maxValue(2048)
param osDiskSizeGB int = 256

@description('Managed disk storage SKU for the OS disk.')
@allowed([
  'Premium_LRS'
  'PremiumV2_LRS'
  'StandardSSD_LRS'
])
param osDiskStorageType string = 'Premium_LRS'

@description('Admin username for SSH access (must be non-root; CRC refuses to run as root).')
param adminUsername string = 'azureuser'

@description('SSH public key for the admin user.')
@secure()
param adminPublicKey string

@description('Source IP address or CIDR allowed to connect over SSH (TCP/22). Always restrict to your IP (e.g. 203.0.113.10/32).')
param allowedSshSourceAddress string

@description('Optional availability zone (1, 2, or 3). Leave empty for regional placement.')
@allowed([
  ''
  '1'
  '2'
  '3'
])
param availabilityZone string = ''

@description('Optional DNS name label for the public IP (must be unique within the Azure region). Leave empty to omit.')
param dnsNameLabel string = ''

@description('Enable daily Azure auto-shutdown schedule to avoid unexpected compute costs.')
param enableAutoShutdown bool = true

@description('Daily auto-shutdown time in UTC (24-hour HHmm format, e.g. 2000 for 20:00 UTC).')
param autoShutdownTimeUtc string = '2000'

@description('Resource tags applied to all deployed resources.')
param tags object = {
  workload: 'openshift-crc-and-kind'
  managedBy: 'bicep'
}

var vnetName = '${vmName}-vnet'
var subnetName = 'default'
var nsgName = '${vmName}-nsg'
var pipName = '${vmName}-pip'
var nicName = '${vmName}-nic'
var osDiskName = '${vmName}-osdisk'

// Render cloud-init script with the configured admin username
var cloudInitRaw = loadTextContent('cloud-init.yaml')
var cloudInitRendered = replace(cloudInitRaw, '__ADMIN_USERNAME__', adminUsername)

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: nsgName
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'Allow-SSH-From-Admin-IP'
        properties: {
          priority: 100
          protocol: 'Tcp'
          access: 'Allow'
          direction: 'Inbound'
          sourceAddressPrefix: allowedSshSourceAddress
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '22'
          description: 'Allow SSH only from the administrator workstation IP. Kubernetes/OpenShift APIs are accessed over SSH tunnels.'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.20.0.0/16'
      ]
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: '10.20.1.0/24'
          networkSecurityGroup: {
            id: nsg.id
          }
        }
      }
    ]
  }
}

resource publicIp 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: pipName
  location: location
  tags: tags
  sku: {
    name: 'Standard'
    tier: 'Regional'
  }
  zones: empty(availabilityZone) ? null : [availabilityZone]
  properties: {
    publicIPAllocationMethod: 'Static'
    dnsSettings: empty(dnsNameLabel)
      ? null
      : {
          domainNameLabel: dnsNameLabel
        }
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: nicName
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: {
            id: vnet.properties.subnets[0].id
          }
          publicIPAddress: {
            id: publicIp.id
          }
        }
      }
    ]
    enableAcceleratedNetworking: true
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2025-04-01' = {
  name: vmName
  location: location
  tags: tags
  zones: empty(availabilityZone) ? null : [availabilityZone]
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    // IMPORTANT: SecurityType MUST be Standard (not TrustedLaunch) so Azure
    // exposes nested virtualization (/dev/kvm) required by Red Hat OpenShift Local (CRC).
    securityProfile: {
      securityType: 'Standard'
    }
    storageProfile: {
      // Required for v6/v7 NVMe-only Azure VM series (including Standard_D8s_v7)
      diskControllerType: 'NVMe'
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        sku: 'server'
        version: 'latest'
      }
      osDisk: {
        name: osDiskName
        createOption: 'FromImage'
        caching: osDiskStorageType == 'PremiumV2_LRS' ? 'None' : 'ReadWrite'
        diskSizeGB: osDiskSizeGB
        deleteOption: 'Delete'
        managedDisk: {
          storageAccountType: osDiskStorageType
        }
      }
    }
    osProfile: {
      computerName: vmName
      adminUsername: adminUsername
      customData: base64(cloudInitRendered)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: adminPublicKey
            }
          ]
        }
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: {
            deleteOption: 'Delete'
          }
        }
      ]
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
  }
}

resource autoShutdown 'Microsoft.DevTestLab/schedules@2018-09-15' = if (enableAutoShutdown) {
  name: 'shutdown-computevm-${vmName}'
  location: location
  tags: tags
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: {
      time: autoShutdownTimeUtc
    }
    timeZoneId: 'UTC'
    targetResourceId: vm.id
    notificationSettings: {
      status: 'Disabled'
    }
  }
}

output vmId string = vm.id
output vmName string = vm.name
output resourceGroupName string = resourceGroup().name
output publicIpAddress string = publicIp.properties.ipAddress
output fqdn string = empty(dnsNameLabel) ? '' : publicIp.properties.dnsSettings.fqdn
output nsgName string = nsg.name
output adminUsername string = adminUsername
output sshCommand string = 'ssh ${adminUsername}@${publicIp.properties.ipAddress}'
