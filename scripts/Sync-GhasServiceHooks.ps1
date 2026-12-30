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

With -ServiceConnectionName, one Azure Resource Manager service connection (workload identity
federation, user-assigned managed identity) is created in -ServiceConnectionProject if missing and
shared with every GHAS project that lacks it. This requires a signed-in Azure CLI.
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

    [string] $ServiceConnectionName,

    [string] $ServiceConnectionProject,

    [string] $ManagedIdentityName,

    [string] $ManagedIdentityResourceGroup,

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

$manageConnection = -not [string]::IsNullOrWhiteSpace($ServiceConnectionName)
if ($manageConnection -and ($AuthenticationMode -ne 'ServiceConnection' -or
    [string]::IsNullOrWhiteSpace($ServiceConnectionProject) -or
    [string]::IsNullOrWhiteSpace($ManagedIdentityName) -or
    [string]::IsNullOrWhiteSpace($ManagedIdentityResourceGroup))) {
    throw 'ServiceConnectionName requires AuthenticationMode ServiceConnection, ServiceConnectionProject, ManagedIdentityName and ManagedIdentityResourceGroup.'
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

function Invoke-AzJson([string[]] $Arguments) {
    $output = & az @Arguments --output json
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI '$($Arguments[0..1] -join ' ')' failed. Check the sign-in, identity name, resource group and permissions."
    }
    if ($output) { $output | Out-String | ConvertFrom-Json }
}

function Find-ServiceConnection($Project) {
    $name = [uri]::EscapeDataString($ServiceConnectionName)
    $found = @(Get-SyncCollection "$base/$($Project.id)/_apis/serviceendpoint/endpoints?endpointNames=$name&api-version=7.1")
    if ($found.Count -eq 0) { return }
    $endpoint = $found[0]
    if ($endpoint.type -ne 'azurerm' -or $endpoint.isReady -eq $false -or
        $endpoint.authorization.parameters.serviceprincipalid -ne $identity.clientId) {
        throw "Service connection '$ServiceConnectionName' in project '$($Project.name)' is not a ready Azure Resource Manager connection for managed identity '$ManagedIdentityName'. Rename or remove it before retrying."
    }
    $endpoint
}

function Confirm-FederatedCredential($Endpoint) {
    $issuer = $Endpoint.authorization.parameters.workloadIdentityFederationIssuer
    $subject = $Endpoint.authorization.parameters.workloadIdentityFederationSubject
    if (-not $issuer -or -not $subject) {
        throw "Service connection '$ServiceConnectionName' does not use workload identity federation."
    }
    $scope = @('--identity-name', $ManagedIdentityName, '--resource-group', $ManagedIdentityResourceGroup)
    $credentials = @(Invoke-AzJson (@('identity', 'federated-credential', 'list') + $scope))
    if ($credentials | Where-Object { $_.issuer -ceq $issuer -and $_.subject -ceq $subject }) { return }
    $null = Invoke-AzJson (@('identity', 'federated-credential', 'create') + $scope + @(
        '--name', "azdo-ghas-$($Endpoint.id)", '--issuer', $issuer, '--subject', $subject,
        '--audiences', 'api://AzureADTokenExchange'))
}

$script:sourceConnection = $null
$script:sourceConfirmed = $false
function Initialize-SourceConnection {
    if ($script:sourceConfirmed) { return }
    $endpoint = Find-ServiceConnection $homeProject
    $status = 'Exists'
    if (-not $endpoint) {
        if ($DryRun) {
            $script:sourceConfirmed = $true
            return
        }
        $body = @{
            name = $ServiceConnectionName
            type = 'azurerm'
            url = 'https://management.azure.com/'
            data = @{
                environment = 'AzureCloud'; scopeLevel = 'Subscription'; creationMode = 'Manual'
                subscriptionId = $account.id; subscriptionName = $account.name
            }
            authorization = @{
                scheme = 'WorkloadIdentityFederation'
                parameters = @{ tenantid = $account.tenantId; serviceprincipalid = $identity.clientId }
            }
            isShared = $false
            isReady = $true
            serviceEndpointProjectReferences = @(@{
                projectReference = @{ id = $homeProject.id; name = $homeProject.name }
                name = $ServiceConnectionName
            })
        } | ConvertTo-Json -Depth 10
        $endpoint = Invoke-RestMethod -Method Post -Uri "$base/_apis/serviceendpoint/endpoints?api-version=7.1" `
            -Headers $headers -ContentType 'application/json' -Body $body
        $status = 'Created'
    }
    # Also repairs a connection left without its credential by an earlier failed run.
    if (-not $DryRun) { Confirm-FederatedCredential $endpoint }
    $script:sourceConnection = $endpoint
    $script:sourceStatus = $status
    $script:sourceConfirmed = $true
}

function Confirm-ProjectConnection($Project) {
    Initialize-SourceConnection
    if ($Project.id -eq $homeProject.id) {
        $status = if ($script:sourceConnection) { $script:sourceStatus } else { 'WouldCreate' }
        return @{ Id = $script:sourceConnection.id; Status = $status }
    }
    $existing = Find-ServiceConnection $Project
    if ($existing) { return @{ Id = $existing.id; Status = 'Exists' } }
    if ($DryRun) { return @{ Id = $script:sourceConnection.id; Status = 'WouldShare' } }

    $body = ConvertTo-Json -Depth 5 -InputObject @(@{
        projectReference = @{ id = $Project.id; name = $Project.name }
        name = $ServiceConnectionName
    })
    $null = Invoke-RestMethod -Method Patch -Headers $headers -ContentType 'application/json' -Body $body `
        -Uri "$base/_apis/serviceendpoint/endpoints/$($script:sourceConnection.id)?api-version=7.1"
    @{ Id = $script:sourceConnection.id; Status = 'Shared' }
}

if ($manageConnection) {
    $account = Invoke-AzJson @('account', 'show')
    $identity = Invoke-AzJson @('identity', 'show', '--name', $ManagedIdentityName, '--resource-group', $ManagedIdentityResourceGroup)
    $homeProject = (Get-SyncResponse "$base/_apis/projects/$([uri]::EscapeDataString($ServiceConnectionProject))?api-version=7.1").Body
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
        GhasRepositories = 0; ServiceConnection = ''; MissingEvents = @(); Status = ''; Message = ''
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

        $connectionId = $ServiceConnectionId
        if ($manageConnection) {
            $connection = Confirm-ProjectConnection $project
            $connectionId = $connection.Id
            $row.ServiceConnection = $connection.Status
        }

        $row.MissingEvents = @($events | Where-Object {
            $eventType = $_
            -not ($subscriptions | Where-Object {
                $_.eventType -eq $eventType -and $_.publisherInputs.projectId -eq $project.id -and
                $(if ($manageConnection) {
                    # Only a hook to this queue through this connection counts; others are reported as conflicts.
                    $_.consumerId -eq 'azureServiceBus' -and $_.consumerActionId -eq 'serviceBusQueueSend' -and
                    $_.consumerInputs.ServiceConnectionInputId -eq $connectionId -and
                    $_.consumerInputs.ServiceBusHostNameInputId -eq "sb://$NamespaceName.servicebus.windows.net" -and
                    $_.consumerInputs.queueName -ceq $QueueName -and
                    (-not $_.status -or $_.status -eq 'enabled')
                }
                else {
                    ($_.consumerId -eq 'webHooks' -and $_.consumerActionId -eq 'httpRequest') -or
                    ($_.consumerId -eq 'azureServiceBus' -and $_.consumerActionId -eq 'serviceBusQueueSend')
                })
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
            if ($AuthenticationMode -eq 'ServiceConnection') { $arguments.ServiceConnectionId = $connectionId }
        }
        & $createScript @arguments | Out-Host
        $row.Status = 'Created'
    }
    catch {
        $row.Status = 'Failed'
        # Only surface messages raised by our scripts; REST error bodies can contain credentials.
        $row.Message = if ($_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException]) {
            'Azure DevOps request failed. Check token permissions, service connection and service hook state.'
        }
        else {
            $_.Exception.Message
        }
    }
}

foreach ($row in $rows) {
    $missing = if ($row.MissingEvents.Count) { " missing: $($row.MissingEvents -join ', ')" } else { '' }
    $detail = if ($row.Message) { " - $($row.Message)" } else { '' }
    $link = if ($row.ServiceConnection) { " connection: $($row.ServiceConnection);" } else { '' }
    Write-Host "[$($row.Status)] $($row.Project) ($($row.GhasRepositories) GHAS repos)$link$missing$detail"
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
