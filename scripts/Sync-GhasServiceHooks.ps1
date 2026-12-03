#Requires -Version 7.0
<#
.SYNOPSIS
Creates GHAS service hooks for every Azure DevOps project that has Advanced Security enabled.

.DESCRIPTION
Lists the organization's projects, keeps those with at least one repository that has Code Security
or Secret Protection enabled, and runs New-GhasServiceHooks.ps1 for each project that is missing
one of the three alert subscriptions. Webhook delivery is the default; ServiceBus delivery uses an
Azure Service Bus service connection (or SAS when run interactively with Azure CLI).
Existing compliant subscriptions are left untouched and conflicting ones are reported, never changed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri] $OrganizationUrl,

    [ValidateSet('Webhook', 'Sas', 'ServiceConnection')]
    [string] $AuthenticationMode = 'Webhook',

    [uri] $WebhookUrl,

    [string] $NamespaceName,

    [string] $QueueName = 'ghas',

    [string] $ResourceGroup,

    [string] $ServiceConnectionId,

    [string[]] $ProjectFilter = @(),

    [string] $ReportPath,

    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'
if ($OrganizationUrl.Scheme -ne 'https' -or
    $OrganizationUrl.AbsolutePath -notmatch '^/[^/]+/?$' -or
    $OrganizationUrl.Host -ne 'dev.azure.com' -or
    $OrganizationUrl.Query -or $OrganizationUrl.Fragment -or $OrganizationUrl.UserInfo) {
    throw 'OrganizationUrl must be https://dev.azure.com/<organization>.'
}

$token = $env:AZDO_ACCESS_TOKEN
if ([string]::IsNullOrWhiteSpace($token) -or $token -eq '$(GhasHookPat)') {
    throw 'Set AZDO_ACCESS_TOKEN (pipeline secret GhasHookPat) with permission to read projects, Advanced Security and manage service hooks.'
}

if ($AuthenticationMode -eq 'Webhook') {
    if ($null -eq $WebhookUrl -or -not $WebhookUrl.IsAbsoluteUri -or $WebhookUrl.Scheme -ne 'https' -or
        $WebhookUrl.Query -or $WebhookUrl.Fragment -or $WebhookUrl.UserInfo) {
        throw 'WebhookUrl must be the absolute HTTPS ReceiveGhasAlert endpoint without credentials, query string or fragment.'
    }
    if ($env:GHAS_WEBHOOK_FUNCTION_KEY -eq '$(GhasWebhookFunctionKey)') { $env:GHAS_WEBHOOK_FUNCTION_KEY = $null }
    if (-not $DryRun -and [string]::IsNullOrWhiteSpace($env:GHAS_WEBHOOK_FUNCTION_KEY)) {
        throw 'Set GHAS_WEBHOOK_FUNCTION_KEY to a function-scoped key for ReceiveGhasAlert.'
    }
}
elseif ($NamespaceName -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*$' -or [string]::IsNullOrWhiteSpace($QueueName)) {
    throw 'NamespaceName (without suffix) and QueueName are required for Service Bus delivery.'
}

$headers = @{
    Authorization = "Basic $([Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$token")))"
    Accept = 'application/json'
}
$base = $OrganizationUrl.AbsoluteUri.TrimEnd('/')
$organization = $OrganizationUrl.Segments[1].TrimEnd('/')
$advsecBase = "https://advsec.dev.azure.com/$organization"
$createScript = Join-Path $PSScriptRoot 'New-GhasServiceHooks.ps1'
$events = @(
    'ms.vss-alerts.alert-created-event',
    'ms.vss-alerts.alert-state-changed-event',
    'ms.vss-alerts.alert-updated-event'
)

function Get-SyncResponse([string] $Uri) {
    try {
        $responseHeaders = $null
        $body = Invoke-RestMethod -Method Get -Uri $Uri -Headers $headers `
            -ResponseHeadersVariable responseHeaders -MaximumRedirection 0 -TimeoutSec 120
        @{ Body = $body; Continuation = [string]($responseHeaders['x-ms-continuationtoken'] | Select-Object -First 1) }
    }
    catch {
        # REST error bodies can include consumer credentials; never echo them.
        throw "Azure DevOps read failed for $($Uri.Split('?')[0]). Check access and API availability."
    }
}

function Get-SyncCollection([string] $Uri) {
    $next = $Uri
    $seen = [Collections.Generic.HashSet[string]]::new()
    do {
        $page = Get-SyncResponse $next
        if ($null -eq $page.Body.value) { throw 'Azure DevOps returned an unexpected collection response.' }
        $page.Body.value
        $continuation = $page.Continuation
        if ($continuation) {
            if (-not $seen.Add($continuation)) { throw 'Azure DevOps repeated a continuation token.' }
            $next = "$Uri&continuationToken=$([uri]::EscapeDataString($continuation))"
        }
    } while ($continuation)
}

$rows = [Collections.Generic.List[object]]::new()
$projects = @(Get-SyncCollection "$base/_apis/projects?stateFilter=wellFormed&`$top=100&api-version=7.1")
if ($ProjectFilter.Count -gt 0) {
    $projects = @($projects | Where-Object { $_.id -in $ProjectFilter -or $_.name -in $ProjectFilter })
}
$subscriptions = @(Get-SyncCollection "$base/_apis/hooks/subscriptions?publisherId=advsec&api-version=7.1")

foreach ($project in $projects) {
    $row = [pscustomobject]@{
        ProjectId = $project.id; Project = $project.name
        GhasRepositories = 0; MissingEvents = @(); Status = ''; Message = ''
    }
    $rows.Add($row)
    try {
        $enablement = (Get-SyncResponse "$advsecBase/$($project.id)/_apis/management/enablement?api-version=7.2-preview.3").Body
        if ($null -eq $enablement.reposEnablementStatus) { throw 'Missing repository enablement statuses.' }
        $row.GhasRepositories = @($enablement.reposEnablementStatus | Where-Object {
            $_.codeSecurityFeatures.codeSecurityEnabled -eq $true -or
            $_.secretProtectionFeatures.secretProtectionEnabled -eq $true
        }).Count
        if ($row.GhasRepositories -eq 0) {
            $row.Status = 'GhasDisabled'
            continue
        }

        $row.MissingEvents = @($events | Where-Object {
            $eventType = $_
            -not ($subscriptions | Where-Object {
                $_.eventType -eq $eventType -and $_.publisherInputs.projectId -eq $project.id -and
                (($_.consumerId -eq 'webHooks' -and $_.consumerActionId -eq 'httpRequest') -or
                 ($_.consumerId -eq 'azureServiceBus' -and $_.consumerActionId -eq 'serviceBusQueueSend'))
            })
        })
        if ($row.MissingEvents.Count -eq 0) {
            $row.Status = 'AlreadyConfigured'
            continue
        }
        if ($DryRun) {
            $row.Status = 'WouldCreate'
            continue
        }

        $arguments = @{
            OrganizationUrl = $OrganizationUrl
            ProjectId = $project.id
            AuthenticationMode = $AuthenticationMode
        }
        if ($AuthenticationMode -eq 'Webhook') {
            $arguments.WebhookUrl = $WebhookUrl
        }
        else {
            $arguments.NamespaceName = $NamespaceName
            $arguments.QueueName = $QueueName
            if ($AuthenticationMode -eq 'Sas') { $arguments.ResourceGroup = $ResourceGroup }
            if ($AuthenticationMode -eq 'ServiceConnection') { $arguments.ServiceConnectionId = $ServiceConnectionId }
        }
        & $createScript @arguments | Out-Host
        $row.Status = 'Created'
    }
    catch {
        $row.Status = 'Failed'
        # Only surface messages raised by our scripts; REST error bodies can contain credentials.
        $row.Message = if ($_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException]) {
            'Azure DevOps request failed. Check token permissions and service hook state.'
        }
        else {
            $_.Exception.Message
        }
    }
}

foreach ($row in $rows) {
    $missing = if ($row.MissingEvents.Count) { " missing: $($row.MissingEvents -join ', ')" } else { '' }
    $detail = if ($row.Message) { " - $($row.Message)" } else { '' }
    Write-Host "[$($row.Status)] $($row.Project) ($($row.GhasRepositories) GHAS repos)$missing$detail"
}

if ($ReportPath) {
    $directory = Split-Path -Parent ([IO.Path]::GetFullPath($ReportPath))
    $null = New-Item -ItemType Directory -Force -Path $directory
    [pscustomobject]@{
        GeneratedAtUtc = [DateTime]::UtcNow.ToString('o')
        Organization = $organization
        AuthenticationMode = $AuthenticationMode
        DryRun = [bool]$DryRun
        Projects = $rows
    } | ConvertTo-Json -Depth 5 | Set-Content -Path $ReportPath -Encoding utf8
}

$failed = @($rows | Where-Object Status -eq 'Failed').Count
Write-Host ("GHAS hook sync: {0} projects, {1} created, {2} would create, {3} already configured, {4} GHAS disabled, {5} failed." -f
    $rows.Count,
    @($rows | Where-Object Status -eq 'Created').Count,
    @($rows | Where-Object Status -eq 'WouldCreate').Count,
    @($rows | Where-Object Status -eq 'AlreadyConfigured').Count,
    @($rows | Where-Object Status -eq 'GhasDisabled').Count,
    $failed)
if ($failed -gt 0) {
    throw "$failed project(s) could not be configured. See the report for details."
}
