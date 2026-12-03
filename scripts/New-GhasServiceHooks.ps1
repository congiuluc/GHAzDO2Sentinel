[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri] $OrganizationUrl,

    [Parameter(Mandatory)]
    [string] $ProjectId,

    [string] $NamespaceName,

    [string] $QueueName,

    # Webhook (default) posts to the Function; Sas and ServiceConnection send directly to Service Bus.
    [ValidateSet('Webhook', 'Sas', 'ServiceConnection')]
    [string] $AuthenticationMode = 'Webhook',

    [uri] $WebhookUrl,

    [string] $ResourceGroup,

    [string] $ServiceConnectionId,

    [string] $KeyVaultName,

    [string] $KeyVaultSecretName = 'ghas-service-hook-send'
)

$ErrorActionPreference = 'Stop'
$accessToken = [Environment]::GetEnvironmentVariable('AZDO_ACCESS_TOKEN')
if ([string]::IsNullOrWhiteSpace($accessToken)) {
    throw 'Set AZDO_ACCESS_TOKEN to a token with permission to manage project service hooks.'
}

if ($OrganizationUrl.Host -ne 'dev.azure.com' -and
    -not $OrganizationUrl.Host.EndsWith('.visualstudio.com', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'OrganizationUrl must be an Azure DevOps Services URL.'
}

$headers = @{
    Authorization = "Basic $([Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$accessToken")))"
    'Content-Type' = 'application/json'
    Accept = 'application/json'
}

$consumerId = 'azureServiceBus'
$consumerActionId = 'serviceBusQueueSend'

if ($AuthenticationMode -eq 'Webhook') {
    if ($null -eq $WebhookUrl -or -not $WebhookUrl.IsAbsoluteUri -or
        $WebhookUrl.Scheme -ne 'https' -or
        -not [string]::IsNullOrEmpty($WebhookUrl.Query) -or
        -not [string]::IsNullOrEmpty($WebhookUrl.Fragment) -or
        -not [string]::IsNullOrEmpty($WebhookUrl.UserInfo)) {
        throw 'WebhookUrl must be an absolute HTTPS endpoint without credentials, query string or fragment.'
    }

    $functionKey = [Environment]::GetEnvironmentVariable('GHAS_WEBHOOK_FUNCTION_KEY')
    if ([string]::IsNullOrWhiteSpace($functionKey)) {
        throw 'Set GHAS_WEBHOOK_FUNCTION_KEY to a function-scoped key for ReceiveGhasAlert.'
    }

    $consumerId = 'webHooks'
    $consumerActionId = 'httpRequest'
    $consumerInputs = @{
        url = "$($WebhookUrl.AbsoluteUri)?code=$([uri]::EscapeDataString($functionKey))"
        resourceDetailsToSend = 'all'
        messagesToSend = 'none'
        detailedMessagesToSend = 'none'
    }
}
else {
    if ([string]::IsNullOrWhiteSpace($NamespaceName) -or [string]::IsNullOrWhiteSpace($QueueName)) {
        throw 'NamespaceName and QueueName are required for direct Service Bus modes.'
    }

    $consumerInputs = @{
        queueName = $QueueName
        bypassSerializer = $true
    }
}

if ($AuthenticationMode -eq 'Sas') {
    if ([string]::IsNullOrWhiteSpace($ResourceGroup)) {
        throw 'ResourceGroup is required for SAS mode so the queue-scoped send key can be retrieved.'
    }

    $connectionString = & az servicebus queue authorization-rule keys list `
        --resource-group $ResourceGroup `
        --namespace-name $NamespaceName `
        --queue-name $QueueName `
        --name sendOnly `
        --query primaryConnectionString `
        --output tsv
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($connectionString)) {
        throw 'Could not retrieve the queue-scoped send connection string. Check Azure CLI sign-in and permissions.'
    }

    $connectionString = $connectionString -replace ';EntityPath=[^;]*', ''
    $consumerInputs['AuthenticationMechanismInputId'] = 'connectionString'
    $consumerInputs['connectionString'] = $connectionString

    if (-not [string]::IsNullOrWhiteSpace($KeyVaultName)) {
        $vaultToken = & az account get-access-token `
            --resource https://vault.azure.net `
            --query accessToken `
            --output tsv
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($vaultToken)) {
            throw 'Could not acquire an Azure Key Vault access token.'
        }

        $secretUri = "https://$KeyVaultName.vault.azure.net/secrets/$([uri]::EscapeDataString($KeyVaultSecretName))?api-version=7.4"
        $secretBody = @{ value = $connectionString } | ConvertTo-Json -Compress
        $null = Invoke-RestMethod -Method Put -Uri $secretUri -Headers @{
            Authorization = "Bearer $vaultToken"
        } -ContentType 'application/json' -Body $secretBody
        Write-Host "Stored the queue-scoped SAS credential in Key Vault secret '$KeyVaultSecretName'."
    }
}
elseif ($AuthenticationMode -eq 'ServiceConnection') {
    if ([string]::IsNullOrWhiteSpace($ServiceConnectionId)) {
        throw 'ServiceConnectionId is required for ServiceConnection mode.'
    }

    $consumerInputs['AuthenticationMechanismInputId'] = 'serviceConnection'
    $consumerInputs['ServiceConnectionInputId'] = $ServiceConnectionId
    $consumerInputs['ServiceBusHostNameInputId'] = "sb://$NamespaceName.servicebus.windows.net"
}

$organizationBase = $OrganizationUrl.AbsoluteUri.TrimEnd('/')
$subscriptionsUri = "$organizationBase/_apis/hooks/subscriptions?api-version=7.1-preview.1"
$subscriptions = (Invoke-RestMethod -Method Get -Uri $subscriptionsUri -Headers $headers).value
$eventTypes = @(
    'ms.vss-alerts.alert-created-event',
    'ms.vss-alerts.alert-state-changed-event',
    'ms.vss-alerts.alert-updated-event'
)

# Preflight every event before creating subscriptions, including legacy-route conflicts.
$missingEventTypes = @()
foreach ($eventType in $eventTypes) {
    $existing = @($subscriptions | Where-Object {
        $_.publisherId -eq 'advsec' -and
        $_.eventType -eq $eventType -and
        (($_.consumerId -eq 'azureServiceBus' -and $_.consumerActionId -eq 'serviceBusQueueSend') -or
         ($_.consumerId -eq 'webHooks' -and $_.consumerActionId -eq 'httpRequest')) -and
        $_.publisherInputs.projectId -eq $ProjectId
    })

    if ($existing.Count -gt 1) {
        throw "Multiple delivery subscriptions exist for '$eventType'. Remove conflicting subscriptions before retrying."
    }

    if ($existing.Count -eq 1) {
        $subscription = $existing[0]
        if ($subscription.consumerId -ne $consumerId -or $subscription.consumerActionId -ne $consumerActionId) {
            throw "A different delivery route exists for '$eventType' (subscription $($subscription.id)). Migrate it explicitly before retrying."
        }

        foreach ($inputName in $consumerInputs.Keys) {
            if ($inputName -eq 'bypassSerializer' -and
                [string]$subscription.consumerInputs.$inputName -ieq [string]$consumerInputs[$inputName]) {
                continue
            }

            if ([string]$subscription.consumerInputs.$inputName -cne [string]$consumerInputs[$inputName]) {
                throw "A subscription for '$eventType' has a different destination, credential or payload setting (subscription $($subscription.id)). Update it explicitly before retrying."
            }
        }

        if ($subscription.status -and $subscription.status -ne 'enabled') {
            throw "The subscription for '$eventType' is not enabled (subscription $($subscription.id)). Check its delivery history before retrying."
        }

        Write-Host "Already configured: $eventType (subscription $($subscription.id))."
        continue
    }

    $missingEventTypes += $eventType
}

foreach ($eventType in $missingEventTypes) {
    $body = @{
        publisherId = 'advsec'
        eventType = $eventType
        consumerId = $consumerId
        consumerActionId = $consumerActionId
        publisherInputs = @{
            projectId = $ProjectId
        }
        consumerInputs = $consumerInputs
    } | ConvertTo-Json -Depth 10

    $null = Invoke-RestMethod -Method Post -Uri $subscriptionsUri -Headers $headers -Body $body
    Write-Host "Created service hook: $eventType."
}
