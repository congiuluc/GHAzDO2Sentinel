targetScope = 'resourceGroup'

param namespaceName string
param queueName string
param sendAuthorizationRuleName string = 'sendOnly'
@description('Create the queue-scoped Send-only SAS rule used by Service Bus service hooks in SAS mode.')
param createSendAuthorizationRule bool = false

resource serviceBus 'Microsoft.ServiceBus/namespaces@2022-10-01-preview' existing = {
  name: namespaceName
}

resource queue 'Microsoft.ServiceBus/namespaces/queues@2022-10-01-preview' = {
  parent: serviceBus
  name: queueName
  properties: {
    lockDuration: 'PT5M'
    maxDeliveryCount: 10
    defaultMessageTimeToLive: 'P14D'
    deadLetteringOnMessageExpiration: true
    requiresDuplicateDetection: true
    duplicateDetectionHistoryTimeWindow: 'PT10M'
  }
}

resource sendOnly 'Microsoft.ServiceBus/namespaces/queues/authorizationRules@2022-10-01-preview' = if (createSendAuthorizationRule) {
  parent: queue
  name: sendAuthorizationRuleName
  properties: {
    rights: [
      'Send'
    ]
  }
}

output queueName string = queue.name
output sendAuthorizationRule string = createSendAuthorizationRule ? sendOnly.name : ''
output resourceId string = queue.id
