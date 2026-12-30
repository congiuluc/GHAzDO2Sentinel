#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot '..\..\scripts\Sync-GhasServiceHooks.ps1'
$reportPath = Join-Path ([IO.Path]::GetTempPath()) "ghas-sync-$([guid]::NewGuid()).json"
$originalToken = $env:AZDO_ACCESS_TOKEN
$originalKey = $env:GHAS_WEBHOOK_FUNCTION_KEY
$global:GhasSyncTest = @{ Posted = [Collections.Generic.List[object]]::new() }

function New-Hook([string] $ProjectId, [string] $EventName, [switch] $ServiceBus) {
    [pscustomobject]@{
        id = "$ProjectId-$EventName"; publisherId = 'advsec'; eventType = "ms.vss-alerts.$EventName-event"
        consumerId = if ($ServiceBus) { 'azureServiceBus' } else { 'webHooks' }
        consumerActionId = if ($ServiceBus) { 'serviceBusQueueSend' } else { 'httpRequest' }
        status = 'enabled'
        publisherInputs = [pscustomobject]@{ projectId = $ProjectId }
        consumerInputs = [pscustomobject]@{
            url = 'https://func-ghas.azurewebsites.net/api/ghas/events?code=test-key'
            resourceDetailsToSend = 'all'; messagesToSend = 'none'; detailedMessagesToSend = 'none'
        }
    }
}

$global:GhasSyncTest.Hooks = @(
    'alert-created', 'alert-state-changed', 'alert-updated' | ForEach-Object { New-Hook 'p2' $_ }
    New-Hook 'p4' 'alert-created' -ServiceBus
)

function Invoke-RestMethod {
    param($Method, $Uri, $Headers, $Body, $ContentType, $ResponseHeadersVariable, $MaximumRedirection, $TimeoutSec)
    if ($ResponseHeadersVariable) { Set-Variable -Name $ResponseHeadersVariable -Value @{} -Scope 1 }
    if ($Method -eq 'Patch') {
        foreach ($reference in ($Body | ConvertFrom-Json)) {
            $global:GhasSyncTest.Endpoints[$reference.projectReference.id] = $global:GhasSyncTest.Endpoints['home']
        }
        return
    }
    if ($Method -ne 'Get') {
        $payload = $Body | ConvertFrom-Json
        $global:GhasSyncTest.Posted.Add($payload)
        if ($payload.type -eq 'azurerm') {
            $payload | Add-Member id 'sc1'
            $payload.authorization.parameters | Add-Member workloadIdentityFederationIssuer 'https://issuer.test'
            $payload.authorization.parameters | Add-Member workloadIdentityFederationSubject 'subject-1'
            $global:GhasSyncTest.Endpoints['home'] = $payload
            return $payload
        }
        return
    }
    if ($Uri -match '/([^/]+)/_apis/serviceendpoint/') {
        return @{ value = @($global:GhasSyncTest.Endpoints[$Matches[1]] | Where-Object { $_ }) }
    }
    if ($Uri -match '/_apis/projects/home') { return [pscustomobject]@{ id = 'home'; name = 'Home' } }
    if ($Uri -match '/_apis/projects') {
        return @{ value = @('p1', 'p2', 'p3', 'p4' | ForEach-Object { [pscustomobject]@{ id = $_; name = "Project $_" } }) }
    }
    if ($Uri -match '/_apis/hooks/subscriptions') { return @{ value = $global:GhasSyncTest.Hooks } }
    if ($Uri -match '/p3/') {
        return @{ reposEnablementStatus = @([pscustomobject]@{ repositoryId = 'r3'; codeSecurityFeatures = @{ codeSecurityEnabled = $false } }) }
    }
    return @{ reposEnablementStatus = @([pscustomobject]@{ repositoryId = 'r1'; secretProtectionFeatures = @{ secretProtectionEnabled = $true } }) }
}

function az {
    $global:LASTEXITCODE = 0
    switch ($args[0..2] -join ' ') {
        'account show --output' { '{"id":"sub","name":"Sub","tenantId":"tenant"}' }
        'identity show --name' { '{"clientId":"client"}' }
        'identity federated-credential list' { ConvertTo-Json -InputObject @($global:GhasSyncTest.Credentials) }
        'identity federated-credential create' {
            $global:GhasSyncTest.Credentials.Add(@{
                issuer = $args[$args.IndexOf('--issuer') + 1]; subject = $args[$args.IndexOf('--subject') + 1]
            })
        }
        default { throw "Unexpected az call: $args" }
    }
}

function Assert-True($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

function Get-Status($Report, [string] $ProjectId) {
    ($Report.Projects | Where-Object ProjectId -eq $ProjectId).Status
}

$common = @{
    OrganizationUrl = 'https://dev.azure.com/contoso'
    WebhookUrl = 'https://func-ghas.azurewebsites.net/api/ghas/events'
    ReportPath = $reportPath
}

try {
    $env:AZDO_ACCESS_TOKEN = 'offline-test-token'
    $env:GHAS_WEBHOOK_FUNCTION_KEY = 'test-key'

    & $scriptPath @common -DryRun | Out-Null
    $report = Get-Content $reportPath -Raw | ConvertFrom-Json
    Assert-True ($global:GhasSyncTest.Posted.Count -eq 0) 'Dry run must not create subscriptions.'
    Assert-True ((Get-Status $report 'p1') -eq 'WouldCreate') 'Project without hooks should be planned.'
    Assert-True ((Get-Status $report 'p2') -eq 'AlreadyConfigured') 'Covered project should be skipped.'
    Assert-True ((Get-Status $report 'p3') -eq 'GhasDisabled') 'Project without GHAS should be skipped.'

    $failed = $false
    try {
        & $scriptPath @common | Out-Null
    }
    catch {
        $failed = $_.Exception.Message -like '*1 project(s) could not be configured*'
    }
    Assert-True $failed 'Conflicting project should make the run fail after processing all projects.'
    $report = Get-Content $reportPath -Raw | ConvertFrom-Json
    Assert-True ((Get-Status $report 'p1') -eq 'Created') 'Project without hooks should be configured.'
    Assert-True ((Get-Status $report 'p4') -eq 'Failed') 'Conflicting delivery route must not be overwritten.'
    Assert-True ($global:GhasSyncTest.Posted.Count -eq 3) "Expected 3 created subscriptions, got $($global:GhasSyncTest.Posted.Count)."
    Assert-True (@($global:GhasSyncTest.Posted | Where-Object { $_.publisherInputs.projectId -ne 'p1' -or $_.consumerId -ne 'webHooks' }).Count -eq 0) 'Only p1 webhooks should be created.'
    Assert-True ((Get-Content $reportPath -Raw) -notmatch 'test-key') 'The report must not contain the Function key.'

    # Managed service connection: created once in the home project, then shared.
    $global:GhasSyncTest.Hooks = @()
    $global:GhasSyncTest.Posted.Clear()
    $global:GhasSyncTest.Endpoints = @{}
    $global:GhasSyncTest.Credentials = [Collections.Generic.List[object]]::new()
    $managed = @{
        OrganizationUrl = 'https://dev.azure.com/contoso'; ReportPath = $reportPath
        AuthenticationMode = 'ServiceConnection'; NamespaceName = 'sb-ghas'
        ServiceConnectionName = 'ghas-servicebus'; ServiceConnectionProject = 'home'
        ManagedIdentityName = 'id-ghas'; ManagedIdentityResourceGroup = 'rg-ghas'
    }

    & $scriptPath @managed -DryRun | Out-Null
    $report = Get-Content $reportPath -Raw | ConvertFrom-Json
    Assert-True ($global:GhasSyncTest.Posted.Count -eq 0 -and $global:GhasSyncTest.Credentials.Count -eq 0) 'Managed dry run must not write.'
    Assert-True ($report.Projects[0].ServiceConnection -eq 'WouldShare') 'Dry run should plan the connection share.'

    & $scriptPath @managed | Out-Null
    $report = Get-Content $reportPath -Raw | ConvertFrom-Json
    $endpointPosts = @($global:GhasSyncTest.Posted | Where-Object type -eq 'azurerm')
    Assert-True ($endpointPosts.Count -eq 1) 'The connection must be created only once.'
    Assert-True ($global:GhasSyncTest.Credentials.Count -eq 1) 'One federated credential is expected.'
    Assert-True (@($report.Projects | Where-Object ServiceConnection -eq 'Shared').Count -eq 3) 'Every GHAS project should receive the connection.'
    $hookPosts = @($global:GhasSyncTest.Posted | Where-Object publisherId -eq 'advsec')
    Assert-True ($hookPosts.Count -eq 9) "Expected 9 Service Bus hooks, got $($hookPosts.Count)."
    Assert-True (@($hookPosts | Where-Object { $_.consumerInputs.ServiceConnectionInputId -ne 'sc1' }).Count -eq 0) 'Hooks must use the shared connection.'

    $global:GhasSyncTest.Hooks = $hookPosts
    $global:GhasSyncTest.Posted.Clear()
    & $scriptPath @managed | Out-Null
    $report = Get-Content $reportPath -Raw | ConvertFrom-Json
    Assert-True ($global:GhasSyncTest.Posted.Count -eq 0) 'A second run must be idempotent.'
    Assert-True ((Get-Status $report 'p1') -eq 'AlreadyConfigured') 'Configured project should be skipped.'

    Write-Host 'Sync-GhasServiceHooks tests passed.'
}
finally {
    $env:AZDO_ACCESS_TOKEN = $originalToken
    $env:GHAS_WEBHOOK_FUNCTION_KEY = $originalKey
    Remove-Item $reportPath -ErrorAction SilentlyContinue
    Remove-Variable -Name GhasSyncTest -Scope Global -ErrorAction SilentlyContinue
}
