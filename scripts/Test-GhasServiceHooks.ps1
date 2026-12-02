#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri] $OrganizationUrl,
    [string] $WebhookUrl,
    [string] $NamespaceName,
    [string] $QueueName = 'ghas',
    [Parameter(Mandatory)]
    [string] $ReportPath,
    [bool] $FailOnFindings = $true
)

$ErrorActionPreference = 'Stop'
if ($OrganizationUrl.Scheme -ne 'https' -or
    $OrganizationUrl.AbsolutePath -notmatch '^/[^/]+/?$' -or
    $OrganizationUrl.Host -ne 'dev.azure.com' -or
    $OrganizationUrl.Query -or $OrganizationUrl.Fragment -or $OrganizationUrl.UserInfo) {
    throw 'OrganizationUrl must be https://dev.azure.com/<organization>.'
}
$expectedWebhook = $null
if (-not [string]::IsNullOrWhiteSpace($WebhookUrl)) {
    if (-not [uri]::TryCreate($WebhookUrl, [UriKind]::Absolute, [ref]$expectedWebhook) -or
        $expectedWebhook.Scheme -ne 'https' -or $expectedWebhook.Query -or
        $expectedWebhook.Fragment -or $expectedWebhook.UserInfo) {
        throw 'WebhookUrl must be the absolute HTTPS ReceiveGhasAlert endpoint without credentials, query string or fragment.'
    }
}
$checkServiceBus = -not [string]::IsNullOrWhiteSpace($NamespaceName)
if ($checkServiceBus -and ($NamespaceName -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]*$' -or [string]::IsNullOrWhiteSpace($QueueName))) {
    throw 'NamespaceName must be a Service Bus namespace name (without suffix) and QueueName must be set.'
}
if ($null -eq $expectedWebhook -and -not $checkServiceBus) {
    throw 'Specify WebhookUrl (recommended Webhook mode) and/or NamespaceName (legacy direct Service Bus modes).'
}
$token = $env:AZDO_ACCESS_TOKEN
if ([string]::IsNullOrWhiteSpace($token) -or $token -eq '$(GhasAuditPat)') {
    throw 'Set AZDO_ACCESS_TOKEN (pipeline secret GhasAuditPat) with organization-wide read access.'
}
$headers = @{
    Authorization = "Basic $([Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$token")))"
    Accept = 'application/json'
}
$base = $OrganizationUrl.AbsoluteUri.TrimEnd('/')
$organization = $OrganizationUrl.Segments[1].TrimEnd('/')
$advsecBase = "https://advsec.dev.azure.com/$organization"
$events = @(
    'ms.vss-alerts.alert-created-event',
    'ms.vss-alerts.alert-state-changed-event',
    'ms.vss-alerts.alert-updated-event'
)

function Get-AuditResponse([string] $Uri) {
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

function Get-AuditCollection([string] $Uri) {
    $next = $Uri
    $seen = [Collections.Generic.HashSet[string]]::new()
    do {
        $page = Get-AuditResponse $next
        if ($null -eq $page.Body.value) {
            throw 'Azure DevOps returned an unexpected collection response.'
        }
        $page.Body.value
        $continuation = $page.Continuation
        if ($continuation) {
            if (-not $seen.Add($continuation)) { throw 'Azure DevOps repeated a continuation token.' }
            $next = "$Uri&continuationToken=$([uri]::EscapeDataString($continuation))"
        }
    } while ($continuation)
}

function Test-WebhookDestination($Inputs) {
    if ($null -eq $expectedWebhook) { return $false }
    $actual = $null
    if (-not [uri]::TryCreate([string]$Inputs.url, [UriKind]::Absolute, [ref]$actual) -or
        $actual.Scheme -ne 'https' -or $actual.Host -ine $expectedWebhook.Host -or
        $actual.Port -ne $expectedWebhook.Port -or $actual.UserInfo -or $actual.Fragment -or
        $actual.AbsolutePath.TrimEnd('/') -ine $expectedWebhook.AbsolutePath.TrimEnd('/')) {
        return $false
    }
    # The Function key is only checked for presence; it is never written to the report.
    $hasKey = $actual.Query.TrimStart('?').Split('&') | Where-Object { $_ -match '^code=.+' }
    return ([bool]$hasKey -and [string]$Inputs.resourceDetailsToSend -ieq 'all')
}

function Test-HookDestination($Hook) {
    if ($Hook.consumerId -eq 'webHooks' -and $Hook.consumerActionId -eq 'httpRequest') {
        return Test-WebhookDestination $Hook.consumerInputs
    }
    if (-not $checkServiceBus -or $Hook.consumerId -ne 'azureServiceBus' -or
        $Hook.consumerActionId -ne 'serviceBusQueueSend') {
        return $false
    }
    $Inputs = $Hook.consumerInputs
    if ($Inputs.queueName -cne $QueueName) { return $false }
    if ([string]$Inputs.bypassSerializer -ine 'true') { return $false }
    $hostName = "$NamespaceName.servicebus.windows.net"
    if ($Inputs.AuthenticationMechanismInputId -eq 'serviceConnection') {
        $endpoint = $null
        return (
            -not [string]::IsNullOrWhiteSpace($Inputs.ServiceConnectionInputId) -and
            [uri]::TryCreate($Inputs.ServiceBusHostNameInputId, [UriKind]::Absolute, [ref]$endpoint) -and
            $endpoint.Scheme -in @('sb', 'https') -and $endpoint.Host -ieq $hostName
        )
    }
    if ($Inputs.AuthenticationMechanismInputId -eq 'connectionString') {
        # Extract only the non-secret endpoint, never persist the connection string.
        $endpointMatch = [regex]::Match([string]$Inputs.connectionString, '(?i)(?:^|;)\s*Endpoint=sb://([^/;]+)/?(?:;|$)')
        $entityMatch = [regex]::Match([string]$Inputs.connectionString, '(?i)(?:^|;)\s*EntityPath=([^;]+)')
        return ($endpointMatch.Success -and $endpointMatch.Groups[1].Value -ieq $hostName -and
            (-not $entityMatch.Success -or $entityMatch.Groups[1].Value -ceq $QueueName))
    }
    return $false
}

$rows = [Collections.Generic.List[object]]::new()
$errors = [Collections.Generic.List[string]]::new()
$projects = @()
try {
    $projects = @(Get-AuditCollection "$base/_apis/projects?stateFilter=wellFormed&`$top=100&api-version=7.1")
    if ($projects.Count -eq 0) { throw 'No projects visible; organization-wide coverage cannot be established.' }
    $subscriptions = @(Get-AuditCollection "$base/_apis/hooks/subscriptions?publisherId=advsec&api-version=7.1")
    foreach ($project in $projects) {
        try {
            $enablement = (Get-AuditResponse "$advsecBase/$($project.id)/_apis/management/enablement?api-version=7.2-preview.3").Body
            if ($null -eq $enablement.reposEnablementStatus) {
                throw 'Missing repository enablement statuses.'
            }
            foreach ($repoStatus in $enablement.reposEnablementStatus) {
                if ([string]::IsNullOrWhiteSpace($repoStatus.repositoryId) -or
                    ($repoStatus.codeSecurityFeatures.codeSecurityEnabled -isnot [bool] -and
                     $repoStatus.secretProtectionFeatures.secretProtectionEnabled -isnot [bool])) {
                    throw 'Unexpected repository enablement status; cannot determine GHAS coverage.'
                }
            }
            $active = @($enablement.reposEnablementStatus | Where-Object {
                $_.codeSecurityFeatures.codeSecurityEnabled -eq $true -or
                $_.secretProtectionFeatures.secretProtectionEnabled -eq $true
            })
            if ($active.Count -eq 0) {
                $rows.Add([pscustomobject]@{
                    ProjectId = $project.id; Project = $project.name
                    RepositoryId = ''; Event = ''; Status = 'GhasDisabled'; SubscriptionIds = @()
                })
            }
            foreach ($repo in $active) {
                foreach ($eventType in $events) {
                    $matching = @($subscriptions | Where-Object {
                        $hook = $_
                        $inputs = $hook.publisherInputs
                        $filters = @($inputs.PSObject.Properties | Where-Object {
                            $_.Name -notin @('projectId', 'repository', 'hostId', 'tfsSubscriptionId') -and
                            -not [string]::IsNullOrWhiteSpace([string]$_.Value)
                        })
                        $hook.publisherId -eq 'advsec' -and $hook.eventType -eq $eventType -and
                        $hook.status -eq 'enabled' -and
                        $inputs.projectId -eq $project.id -and
                        ([string]::IsNullOrWhiteSpace($inputs.repository) -or $inputs.repository -eq $repo.repositoryId) -and
                        $filters.Count -eq 0 -and (Test-HookDestination $hook)
                    })
                    $rows.Add([pscustomobject]@{
                        ProjectId = $project.id; Project = $project.name
                        RepositoryId = $repo.repositoryId; Event = $eventType
                        Status = $(if ($matching.Count) { 'Covered' } else { 'MissingOrInvalidHook' })
                        SubscriptionIds = @($matching | ForEach-Object { $_.id })
                    })
                }
            }
        }
        catch {
            $errors.Add("Could not audit project $($project.id): $($_.Exception.Message)")
        }
    }
}
catch {
    $errors.Add($_.Exception.Message)
}

$findings = @($rows | Where-Object Status -eq 'MissingOrInvalidHook').Count
$report = [ordered]@{
    GeneratedAtUtc = [DateTime]::UtcNow.ToString('o')
    OrganizationUrl = $base
    Destinations = @(
        if ($expectedWebhook) { "webhook:$($expectedWebhook.AbsoluteUri)" }
        if ($checkServiceBus) { "servicebus:$NamespaceName.servicebus.windows.net/$QueueName" }
    )
    ProjectsDiscovered = $projects.Count
    Findings = $findings
    Errors = @($errors.ToArray())
    Results = @($rows.ToArray())
}
$fullPath = [IO.Path]::GetFullPath($ReportPath)
$null = New-Item -ItemType Directory -Path (Split-Path $fullPath) -Force
$report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $fullPath -Encoding utf8
Write-Host "GHAS hook audit: $($projects.Count) projects, $findings uncovered repository/events, $($errors.Count) errors. Report: $fullPath"
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
if ($findings -and $FailOnFindings) { throw "Found $findings repository/events without a valid Sentinel service hook. See the audit report." }
if ($findings) { Write-Warning "Found $findings repository/events without a valid Sentinel service hook." }
