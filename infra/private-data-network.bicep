targetScope = 'resourceGroup'

@description('Region of the existing storage account and Function App.')
param location string

@description('Existing storage account resource ID.')
param storageResourceId string

@description('Existing Key Vault resource ID.')
param keyVaultResourceId string

var suffix = uniqueString(resourceGroup().id, storageResourceId)
var endpoints = [
  { key: 'blob', groupId: 'blob', zone: 'privatelink.blob.${environment().suffixes.storage}', target: storageResourceId }
  { key: 'queue', groupId: 'queue', zone: 'privatelink.queue.${environment().suffixes.storage}', target: storageResourceId }
  { key: 'table', groupId: 'table', zone: 'privatelink.table.${environment().suffixes.storage}', target: storageResourceId }
  { key: 'vault', groupId: 'vault', zone: 'privatelink.vaultcore.azure.net', target: keyVaultResourceId }
]

module vnet './modules/networking/virtual-network.bicep' = {
  name: 'ghas-manual-vnet-${suffix}'
  params: {
    name: 'vnet-ghas-${suffix}'
    location: location
  }
}

module zones './modules/networking/private-dns-zone.bicep' = [for endpoint in endpoints: {
  name: 'ghas-manual-dns-${endpoint.key}-${suffix}'
  params: {
    name: endpoint.zone
    virtualNetworkId: vnet.outputs.resourceId
    linkName: 'ghas-${suffix}'
  }
}]

module privateEndpoints './modules/networking/private-endpoint.bicep' = [for (endpoint, i) in endpoints: {
  name: 'ghas-manual-pe-${endpoint.key}-${suffix}'
  params: {
    name: 'pe-ghas-${endpoint.key}-${suffix}'
    location: location
    subnetId: vnet.outputs.privateEndpointSubnetId
    privateLinkServiceId: endpoint.target
    groupId: endpoint.groupId
    privateDnsZoneId: zones[i].outputs.resourceId
  }
}]

output integrationSubnetId string = vnet.outputs.integrationSubnetId
output virtualNetworkId string = vnet.outputs.resourceId
