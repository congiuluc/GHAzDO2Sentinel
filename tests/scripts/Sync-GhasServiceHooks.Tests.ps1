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
    param($Method, $Uri, $Headers, $Body, $ResponseHeadersVariable, $MaximumRedirection, $TimeoutSec)
    if ($ResponseHeadersVariable) { Set-Variable -Name $ResponseHeadersVariable -Value @{} -Scope 1 }
    if ($Method -ne 'Get') {
        $global:GhasSyncTest.Posted.Add(($Body | ConvertFrom-Json))
        return
    }
    if ($Uri -match '/_apis/projects') {
        return @{ value = @('p1', 'p2', 'p3', 'p4' | ForEach-Object { [pscustomobject]@{ id = $_; name = "Project $_" } }) }
    }
    if ($Uri -match '/_apis/hooks/subscriptions') { return @{ value = $global:GhasSyncTest.Hooks } }
    if ($Uri -match '/p3/') {
        return @{ reposEnablementStatus = @([pscustomobject]@{ repositoryId = 'r3'; codeSecurityFeatures = @{ codeSecurityEnabled = $false } }) }
    }
    return @{ reposEnablementStatus = @([pscustomobject]@{ repositoryId = 'r1'; secretProtectionFeatures = @{ secretProtectionEnabled = $true } }) }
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

    Write-Host 'Sync-GhasServiceHooks tests passed.'
}
finally {
    $env:AZDO_ACCESS_TOKEN = $originalToken
    $env:GHAS_WEBHOOK_FUNCTION_KEY = $originalKey
    Remove-Item $reportPath -ErrorAction SilentlyContinue
    Remove-Variable -Name GhasSyncTest -Scope Global -ErrorAction SilentlyContinue
}
