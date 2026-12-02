targetScope = 'resourceGroup'

param name string
param virtualNetworkId string
param linkName string

resource zone 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: name
  location: 'global'
  resource link 'virtualNetworkLinks' = {
    name: linkName
    location: 'global'
    properties: {
      virtualNetwork: {
        id: virtualNetworkId
      }
      registrationEnabled: false
    }
  }
}

output resourceId string = zone.id
