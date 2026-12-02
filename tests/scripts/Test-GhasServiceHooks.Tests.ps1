#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot '..\..\scripts\Test-GhasServiceHooks.ps1'
$reportPath = Join-Path ([IO.Path]::GetTempPath()) "ghas-audit-$([guid]::NewGuid()).json"
$oldToken = $env:AZDO_ACCESS_TOKEN
$env:AZDO_ACCESS_TOKEN = 'offline-test-token'
$global:GhasAuditTestFixture = @{}

function Invoke-RestMethod {
    param($Method, $Uri, $Headers, $ResponseHeadersVariable, $MaximumRedirection, $TimeoutSec)
    if ($Method -ne 'Get') { throw 'Audit must be read-only.' }
    Set-Variable -Name $ResponseHeadersVariable -Value @{} -Scope 1
    if ($Uri -match '/_apis/projects') {
        if ($Uri -notmatch 'continuationToken=') {
            Set-Variable -Name $ResponseHeadersVariable -Value @{ 'x-ms-continuationtoken' = @('page 2') } -Scope 1
            return @{ value = @([pscustomobject]@{ id = 'p1'; name = 'Project one' }) }
        }
        if ($Uri -notmatch 'continuationToken=page%202') { throw 'Invalid pagination.' }
        return @{ value = @([pscustomobject]@{ id = 'p2'; name = 'Project two' }) }
    }
    if ($Uri -match '/_apis/hooks/subscriptions') { return @{ value = $global:GhasAuditTestFixture.Hooks } }
    if ($global:GhasAuditTestFixture.Deny -and $Uri -match '/p1/') { throw 'Forbidden (sensitive response omitted)' }
    if ($Uri -match '/p2/') { return @{ reposEnablementStatus = @() } }
    if ($global:GhasAuditTestFixture.Malformed) { return @{ reposEnablementStatus = @(@{ repositoryId = 'r1' }) } }
    return @{ reposEnablementStatus = @(
        [pscustomobject]@{ repositoryId = 'r1'; codeSecurityFeatures = @{ codeSecurityEnabled = $true } }
        [pscustomobject]@{ repositoryId = 'r2'; secretProtectionFeatures = @{ secretProtectionEnabled = $true } }
    ) }
}

function New-TestHooks([switch] $Webhook) {
    foreach ($eventType in @('alert-created', 'alert-state-changed', 'alert-updated')) {
        if ($Webhook) {
            [pscustomobject]@{
                id = $eventType; publisherId = 'advsec'; eventType = "ms.vss-alerts.$eventType-event"
                consumerId = 'webHooks'; consumerActionId = 'httpRequest'; status = 'enabled'
                publisherInputs = [pscustomobject]@{ projectId = 'p1'; repository = '' }
                consumerInputs = [pscustomobject]@{
                    url = 'https://func-ghas.azurewebsites.net/api/ghas/events?code=DO_NOT_EXPORT'
                    resourceDetailsToSend = 'all'; messagesToSend = 'none'; detailedMessagesToSend = 'none'
                }
            }
            continue
        }
        [pscustomobject]@{
            id = $eventType; publisherId = 'advsec'; eventType = "ms.vss-alerts.$eventType-event"
            consumerId = 'azureServiceBus'; consumerActionId = 'serviceBusQueueSend'; status = 'enabled'
            publisherInputs = [pscustomobject]@{ projectId = 'p1'; repository = ''; hostId = 'host-id'; tfsSubscriptionId = 'internal-id' }
            consumerInputs = [pscustomobject]@{
                queueName = 'ghas'; bypassSerializer = 'true'
                AuthenticationMechanismInputId = 'connectionString'
                connectionString = 'Endpoint=sb://sentinel.servicebus.windows.net/;SharedAccessKey=DO_NOT_EXPORT'
                ServiceConnectionInputId = 'connection-id'
                ServiceBusHostNameInputId = 'sb://sentinel.servicebus.windows.net'
            }
        }
    }
}

try {
    foreach ($case in @('covered', 'missing', 'disabled', 'wrong-namespace', 'repository-filter',
        'branch-filter', 'service-connection', 'serialized', 'masked', 'wrong-queue', 'warning-only', 'access-denied', 'malformed',
        'webhook-covered', 'webhook-no-key', 'webhook-wrong-host', 'webhook-wrong-path', 'webhook-partial-details',
        'webhook-disabled', 'webhook-only-ignores-direct', 'webhook-or-direct')) {
        $webhookCase = $case -like 'webhook-*' -and $case -ne 'webhook-only-ignores-direct'
        $script:hooks = @(New-TestHooks -Webhook:$webhookCase)
        $script:deny = $case -eq 'access-denied'
        $expected = 0
        switch ($case) {
            'webhook-no-key' { $script:hooks[0].consumerInputs.url = 'https://func-ghas.azurewebsites.net/api/ghas/events'; $expected = 2 }
            'webhook-wrong-host' { $script:hooks[0].consumerInputs.url = 'https://other.azurewebsites.net/api/ghas/events?code=x'; $expected = 2 }
            'webhook-wrong-path' { $script:hooks[0].consumerInputs.url = 'https://func-ghas.azurewebsites.net/api/other?code=x'; $expected = 2 }
            'webhook-partial-details' { $script:hooks[0].consumerInputs.resourceDetailsToSend = 'minimal'; $expected = 2 }
            'webhook-disabled' { $script:hooks[0].status = 'disabledByUser'; $expected = 2 }
            'webhook-only-ignores-direct' { $expected = 6 }
            'webhook-or-direct' { $script:hooks[0] = @(New-TestHooks)[0] }
            'missing' { $script:hooks = @(); $expected = 6 }
            'disabled' { $script:hooks[0].status = 'disabledBySystem'; $expected = 2 }
            'wrong-namespace' { $script:hooks[0].consumerInputs.connectionString = 'Endpoint=sb://other.servicebus.windows.net/;SharedAccessKey=x'; $expected = 2 }
            'repository-filter' { $script:hooks[0].publisherInputs.repository = 'r1'; $expected = 1 }
            'branch-filter' { $script:hooks[0].publisherInputs | Add-Member branch 'main'; $expected = 2 }
            'service-connection' { $script:hooks | ForEach-Object { $_.consumerInputs.AuthenticationMechanismInputId = 'serviceConnection' } }
            'serialized' { $script:hooks[0].consumerInputs.bypassSerializer = 'false'; $expected = 2 }
            'masked' { $script:hooks[0].consumerInputs.connectionString = '********'; $expected = 2 }
            'wrong-queue' { $script:hooks[0].consumerInputs.queueName = 'elsewhere'; $expected = 2 }
            'warning-only' { $script:hooks = @(); $expected = 6 }
        }
        $global:GhasAuditTestFixture = @{ Hooks = $script:hooks; Deny = $script:deny; Malformed = $case -eq 'malformed' }
        $destination = @{ NamespaceName = 'sentinel'; QueueName = 'ghas' }
        if ($case -like 'webhook-*') { $destination = @{ WebhookUrl = 'https://func-ghas.azurewebsites.net/api/ghas/events' } }
        if ($case -eq 'webhook-or-direct') { $destination += @{ NamespaceName = 'sentinel' } }
        $failed = $false
        try {
            & $scriptPath -OrganizationUrl 'https://dev.azure.com/test-org' @destination `
                -ReportPath $reportPath -FailOnFindings ($case -ne 'warning-only')
        }
        catch { $failed = $true }
        $reportText = Get-Content -LiteralPath $reportPath -Raw
        $report = $reportText | ConvertFrom-Json
        $shouldFail = ($expected -gt 0 -and $case -ne 'warning-only') -or $script:deny -or $case -eq 'malformed'
        if ($failed -ne $shouldFail -or $report.Findings -ne $expected -or $report.ProjectsDiscovered -ne 2) {
            throw "Unexpected audit result for $case (failed=$failed, findings=$($report.Findings), errors=$($report.Errors -join '; '))."
        }
        if ($reportText -match 'DO_NOT_EXPORT|SharedAccessKey|offline-test-token|code=') { throw 'Report contains credentials.' }
        if ($script:deny -and $report.Errors.Count -ne 1) { throw 'Access error was not reported.' }
        if (@($report.Results | Where-Object Status -eq 'GhasDisabled').Count -ne 1) { throw 'Disabled project not reported.' }
        Write-Host "PASS: $case"
    }
}
finally {
    $env:AZDO_ACCESS_TOKEN = $oldToken
    Remove-Variable GhasAuditTestFixture -Scope Global
    Remove-Item -LiteralPath $reportPath -Force -ErrorAction SilentlyContinue
}
