$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot '..\..\scripts\New-GhasServiceHooks.ps1'
$originalToken = $env:AZDO_ACCESS_TOKEN
$originalKey = $env:GHAS_WEBHOOK_FUNCTION_KEY
$testState = @{
    Posted = [Collections.Generic.List[object]]::new()
    Existing = @()
    AzCalls = 0
}

function Invoke-RestMethod {
    param($Method, $Uri, $Headers, $Body)
    if ($Method -eq 'Get') {
        return @{ value = $testState.Existing }
    }

    $testState.Posted.Add(($Body | ConvertFrom-Json))
}

function az {
    $testState.AzCalls++
    $global:LASTEXITCODE = 0
    return 'Endpoint=sb://example.servicebus.windows.net/;SharedAccessKeyName=sendOnly;SharedAccessKey=fake;EntityPath=ghas'
}

function Assert-True($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-Rejected($Parameters, $MessagePattern) {
    $testState.Posted.Clear()
    try {
        & $scriptPath @Parameters
    }
    catch {
        Assert-True ($_.Exception.Message -like $MessagePattern) "Unexpected error: $($_.Exception.Message)"
        Assert-True ($testState.Posted.Count -eq 0) 'Preflight must not create partial subscriptions.'
        return
    }
    throw 'Expected the script to reject this configuration.'
}

try {
    $env:AZDO_ACCESS_TOKEN = 'fake-token'
    $env:GHAS_WEBHOOK_FUNCTION_KEY = 'fake+key/with=encoding'
    $parameters = @{
        OrganizationUrl = 'https://dev.azure.com/contoso'
        ProjectId = 'project-1'
        AuthenticationMode = 'Webhook'
        WebhookUrl = 'https://example.azurewebsites.net/api/ghas/events'
    }

    & $scriptPath @parameters
    Assert-True ($testState.Posted.Count -eq 3) 'Expected three webhook subscriptions.'
    foreach ($subscription in $testState.Posted) {
        Assert-True ($subscription.consumerId -ceq 'webHooks') 'Wrong consumer.'
        Assert-True ($subscription.consumerActionId -ceq 'httpRequest') 'Wrong action.'
        Assert-True ($subscription.publisherInputs.projectId -eq 'project-1') 'Wrong project.'
        Assert-True ($subscription.consumerInputs.url -ceq
            'https://example.azurewebsites.net/api/ghas/events?code=fake%2Bkey%2Fwith%3Dencoding') 'Key must be URL encoded.'
        Assert-True ($subscription.consumerInputs.resourceDetailsToSend -eq 'all') 'Full resource required.'
        Assert-True ($subscription.consumerInputs.messagesToSend -eq 'none') 'Message text should be omitted.'
    }
    Assert-True ($testState.AzCalls -eq 0) 'Webhook mode must not retrieve SAS credentials.'

    $defaultMode = $parameters.Clone()
    $defaultMode.Remove('AuthenticationMode')
    $testState.Posted.Clear()
    & $scriptPath @defaultMode
    Assert-True ($testState.Posted.Count -eq 3) 'Omitting AuthenticationMode must default to Webhook.'
    Assert-True (@($testState.Posted | Where-Object consumerId -ceq 'webHooks').Count -eq 3) 'Default must be webhook.'

    $testState.Existing = @($testState.Posted.ToArray())
    $testState.Posted.Clear()
    & $scriptPath @parameters
    Assert-True ($testState.Posted.Count -eq 0) 'Rerunning must not create duplicates.'

    $testState.Existing[2] | Add-Member -NotePropertyName status -NotePropertyValue 'disabledByUser'
    Assert-Rejected $parameters '*not enabled*'
    $testState.Existing[2].status = 'enabled'
    $testState.Existing[2].consumerInputs.resourceDetailsToSend = 'minimal'
    Assert-Rejected $parameters '*different destination*'
    $testState.Existing[2].consumerInputs.resourceDetailsToSend = 'all'
    $testState.Existing[2].consumerInputs.url =
        'https://example.azurewebsites.net/api/ghas/events?code=old-key'
    Assert-Rejected $parameters '*different destination*'

    $testState.Existing[2].consumerInputs.url = 'https://other.azurewebsites.net/api/ghas/events?code=other'
    Assert-Rejected $parameters '*different destination*'
    $testState.Existing = @($testState.Existing[2])
    Assert-Rejected $parameters '*different destination*'

    $testState.Existing[0].consumerId = 'azureServiceBus'
    $testState.Existing[0].consumerActionId = 'serviceBusQueueSend'
    Assert-Rejected $parameters '*different delivery route*'
    $testState.Existing += $testState.Existing[0]
    Assert-Rejected $parameters '*Multiple delivery subscriptions*'

    $testState.Existing = @()
    $env:GHAS_WEBHOOK_FUNCTION_KEY = ''
    Assert-Rejected $parameters '*GHAS_WEBHOOK_FUNCTION_KEY*'
    $env:GHAS_WEBHOOK_FUNCTION_KEY = 'fake-key'
    foreach ($url in @('http://example.test/api/ghas/events', 'https://example.test/api/ghas/events?code=secret')) {
        $invalid = $parameters.Clone()
        $invalid.WebhookUrl = $url
        Assert-Rejected $invalid '*absolute HTTPS endpoint*'
    }

    $legacy = @{
        OrganizationUrl = 'https://dev.azure.com/contoso'
        ProjectId = 'project-1'
        AuthenticationMode = 'Sas'
        NamespaceName = 'example'
        QueueName = 'ghas'
        ResourceGroup = 'rg-example'
    }
    & $scriptPath @legacy
    Assert-True ($testState.Posted.Count -eq 3) 'SAS mode must remain available.'
    Assert-True ($testState.Posted[0].consumerInputs.connectionString -notmatch 'EntityPath') 'Strip EntityPath.'
    $testState.Existing = @($testState.Posted.ToArray())
    $testState.Existing[0].consumerInputs.bypassSerializer = 'true'
    $testState.Posted.Clear()
    & $scriptPath @legacy
    Assert-True ($testState.Posted.Count -eq 0) 'Legacy subscriptions must remain idempotent.'

    $testState.Existing = @()
    $legacy.AuthenticationMode = 'ServiceConnection'
    $legacy.ServiceConnectionId = 'connection-1'
    & $scriptPath @legacy
    Assert-True ($testState.Posted.Count -eq 3) 'Service connection mode must remain available.'
    Assert-True ($testState.Posted[0].consumerInputs.ServiceConnectionInputId -eq 'connection-1') 'Wrong connection.'
    Write-Host 'Service-hook script tests passed (mocked HTTP and Azure CLI; no resources modified).'
}
finally {
    $env:AZDO_ACCESS_TOKEN = $originalToken
    $env:GHAS_WEBHOOK_FUNCTION_KEY = $originalKey
}
