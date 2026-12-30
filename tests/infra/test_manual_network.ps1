#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$template = az bicep build --file (Join-Path $root 'infra\private-data-network.bicep') --stdout | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'Private network Bicep build failed.' }
if (Compare-Object @('blob', 'queue', 'table', 'vault') @($template.variables.endpoints.groupId)) {
    throw 'Private endpoint groups do not match the required services.'
}
foreach ($endpoint in $template.variables.endpoints) {
    $target = if ($endpoint.groupId -eq 'vault') { 'keyVaultResourceId' } else { 'storageResourceId' }
    if ($endpoint.target -notmatch $target) { throw "Incorrect target for $($endpoint.groupId)." }
}
if (-not $template.outputs.integrationSubnetId -or -not $template.outputs.virtualNetworkId) {
    throw 'Private network outputs are missing.'
}
$notebook = Get-Content -LiteralPath (Join-Path $root 'setup\MANUAL_SETUP.ipynb') -Raw | ConvertFrom-Json

foreach ($cell in $notebook.cells | Where-Object cell_type -eq 'code') {
    $tokens = $null
    $errors = $null
    $source = ($cell.source -join '') -replace '(?m)^#!pwsh\s*', ''
    [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors.Count -gt 0) { throw "Notebook PowerShell syntax error: $($errors[0].Message)" }
}

$networkCell = @($notebook.cells | Where-Object { ($_.source -join '') -match 'private-data-network\.bicep' })
if ($networkCell.Count -ne 1) { throw 'Expected one private-network setup cell.' }
$networkSource = ($networkCell[0].source -join '') -replace '(?m)^#!pwsh\s*', ''
$networkBlock = [scriptblock]::Create($networkSource)
$storageCell = @($notebook.cells | Where-Object { ($_.source -join '') -match 'az storage account create' })
if ($storageCell.Count -ne 1) { throw 'Expected one storage setup cell.' }
$storageSource = ($storageCell[0].source -join '') -replace '(?m)^#!pwsh\s*', ''
$storageBlock = [scriptblock]::Create($storageSource)
$manual = Get-Content -LiteralPath (Join-Path $root 'setup\MANUAL_SETUP.md') -Raw
if (-not $manual.Contains($networkSource.Trim())) { throw 'Manual CLI network commands differ from the notebook.' }
if (-not $manual.Contains($storageSource.Trim())) { throw 'Manual CLI storage commands differ from the notebook.' }

$script:providerState = 'Registered'
$script:calls = @()
$script:storageAccess = 'Enabled'
$script:networkResult = '{"virtualNetworkId":{"value":"/vnet"},"integrationSubnetId":{"value":"/vnet/subnets/functions"}}'
function az {
    $script:calls += ,@($args)
    if ($args[0] -eq 'storage' -and $args[1] -eq 'account' -and $args[2] -eq 'show') {
        if ($args -contains 'publicNetworkAccess') { return $script:storageAccess }
        return '/storage'
    }
    if ($args[0] -eq 'storage' -or $args[0] -eq 'role') { return }
    if ($args[0] -eq 'provider') { return $script:providerState }
    if ($args[0] -eq 'deployment') {
        return $script:networkResult
    }
    throw "Unexpected az command: $($args -join ' ')"
}

function Invoke-NetworkCell([string] $mode) {
    $networkMode = $mode
    $rg = 'test-rg'
    $location = 'test-region'
    $stId = '/storage'
    $kvId = '/vault'
    . $networkBlock
    return ,@($functionNetworkArgs)
}

function Invoke-StorageCell([string] $access, [string] $defaultAction) {
    $rg = 'test-rg'
    $st = 'teststorage'
    $location = 'test-region'
    $idPrincipalId = 'test-principal'
    $dataNetworkAccess = $access
    $dataNetworkDefault = $defaultAction
    . $storageBlock
}

foreach ($case in @(@('Enabled', 'Allow'), @('Disabled', 'Deny'))) {
    $script:calls = @()
    $script:storageAccess = $case[0]
    Invoke-StorageCell $case[0] $case[1]
    $create = $script:calls[0]
    if ($create[[array]::IndexOf($create, '--public-network-access') + 1] -ne $case[0] -or
        $create[[array]::IndexOf($create, '--default-action') + 1] -ne $case[1] -or
        $create[[array]::IndexOf($create, '--allow-shared-key-access') + 1] -ne 'false') {
        throw 'Storage network or shared-key settings do not match the selected mode.'
    }
}
$script:storageAccess = 'Disabled'
$script:calls = @()
$failed = $false
try { Invoke-StorageCell 'Enabled' 'Allow' } catch { $failed = $_.Exception.Message -match 'Check Azure Policy' }
if (-not $failed -or $script:calls.Count -ne 3) { throw 'A policy-altered storage mode must stop setup.' }

$script:calls = @()
$publicArgs = Invoke-NetworkCell 'Public'
if ($publicArgs.Count -ne 0 -or $script:calls.Count -ne 0) { throw 'Public mode must not deploy a private network.' }

$privateArgs = Invoke-NetworkCell 'Private'
if (($privateArgs -join ' ') -ne '--vnet /vnet --subnet /vnet/subnets/functions') {
    throw 'Private mode did not pass the integration network to the Function.'
}
if ($script:calls.Count -ne 2 -or $script:calls[1] -notcontains 'infra\private-data-network.bicep') {
    throw 'Private mode did not deploy the expected network template.'
}

$script:providerState = 'NotRegistered'
$script:calls = @()
$failed = $false
try { Invoke-NetworkCell 'Private' | Out-Null } catch { $failed = $_.Exception.Message -match 'Register Microsoft.App' }
if (-not $failed -or $script:calls.Count -ne 1) { throw 'An unregistered provider must stop before network deployment.' }

$script:providerState = 'Registered'
$script:networkResult = '{}'
$failed = $false
try { Invoke-NetworkCell 'Private' | Out-Null } catch { $failed = $_.Exception.Message -match 'did not return' }
if (-not $failed) { throw 'Missing network outputs must stop Function creation.' }

Write-Output 'Notebook network selection and PowerShell syntax checks passed.'
