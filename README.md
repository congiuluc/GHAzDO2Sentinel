# GitHub Advanced Security to Microsoft Sentinel

This project receives Azure DevOps Advanced Security webhooks in an HTTP-triggered Azure Function, enqueues the events in Service Bus, then normalizes them in a queue-triggered Function and ingests records into an existing Microsoft Sentinel workspace through the Logs Ingestion API. Both Functions run in the same .NET isolated Function App. It also includes an active-alert backfill tool, service-hook setup script, Azure Pipelines that create and audit hooks for every GHAS-enabled project, a Sentinel workbook, and an optional scheduled analytics rule.

The workspace is intentionally parameterized. No Azure resource or Azure DevOps project is modified until an operator runs the deployment or service-hook commands.

## Architecture

```text
Azure DevOps Advanced Security
  -> HTTPS webhook + function-scoped key
  -> ReceiveGhasAlert (HTTP Function)
  -> Service Bus: ghas
  -> ProcessGhasAlert (queue Function)
  -> Logs Ingestion API / DCR -> GHASAlerts_CL -> Microsoft Sentinel

Ghas.Sentinel.Backfill -> ReceiveGhasAlert (HTTP; default)
  -> Service Bus: ghas
  (optional compatibility mode: GHAS_INGESTION_MODE=ServiceBus)
```

![Webhook-first architecture](docs/assets/webhook-architecture.svg)

More infographics are in [`docs/assets`](docs/assets): [solution at a glance](docs/assets/solution-at-a-glance.svg), [infrastructure architecture](docs/assets/infrastructure-architecture.svg), [queue processing](docs/assets/processing-flow.svg), [delivery modes](docs/assets/delivery-modes.svg), [organization-wide hook automation](docs/assets/hook-automation.svg) and [backfill flow](docs/assets/backfill-flow.svg).

1. Three Advanced Security service-hook events POST JSON to `/api/ghas/events`, protected by a function-scoped key. `ReceiveGhasAlert` validates the event, sends its original envelope to `ghas` using managed identity, and returns `202 Accepted` only after Service Bus accepts it.
2. `ProcessGhasAlert` consumes the queue with the same user-assigned managed identity and uploads normalized records to `GHASAlerts_CL`.
3. `Ghas.Sentinel.Backfill` pages through active alerts in GHAS-enabled repositories and posts deterministic `InitialLoad` messages to the same HTTP Function by default. Direct-to-Service-Bus publishing remains available as a compatibility mode.
4. The `GitHub Advanced Security alerts` workbook shows alert triage by default; the `Show operational panels` workbook parameter enables Function and Service Bus diagnostics.
5. An optional Sentinel scheduled rule creates incidents for new or backfilled active secret alerts.

Queue messages are processed at least once. The DCR ingestion API doesn't guarantee exactly-once writes; consumers should deduplicate using `EventId`. The workbook presents the latest event by repository, alert, and branch.

The Function receives up to 100 Service Bus messages per invocation. Each message can contain one event or a non-empty JSON array of events. Invalid messages are retried independently; if any array element is invalid, none of that message's events are uploaded. An ingestion failure retries the affected message, including any array elements already accepted in another upload chunk. Unsettled messages are retried after unexpected failures, so duplicates remain possible. Service Bus does not automatically renew locks for batched triggers; keep processing within the queue's lock duration (five minutes in the supplied Bicep). A custom-producer array example is included in `tests/http/send-test-alert.http`; it is not an Azure DevOps service-hook example.

`infra/main.bicep` orchestrates single-component modules in `infra/modules/`. `infra/workspace.bicep` orchestrates the Sentinel components in the existing workspace subscription and resource group. Entry-point parameters, outputs, and resource names are preserved.

| Folder | Modules |
| --- | --- |
| `identity/` | `user-assigned-identity` |
| `storage/` | `storage-account` (with deployment container), `storage-role-assignment` |
| `messaging/` | `service-bus-namespace`, `service-bus-queue` (with send-only rule), `service-bus-queue-role-assignment`, `service-bus-diagnostics` |
| `compute/` | `flex-consumption-plan`, `function-app` (with app settings) |
| `monitoring/` | `application-insights` |
| `security/` | `key-vault` |
| `networking/` | `virtual-network`, `private-dns-zone` (with VNet link), `private-endpoint` (with DNS zone group), `monitor-private-link-scoped-resource` |
| `sentinel/` | `custom-table`, `data-collection-endpoint`, `data-collection-rule`, `data-collection-rule-role-assignment`, `analytics-rule`, `workbook` |

## Prerequisites

- .NET 10 SDK and Azure Functions Core Tools v4.
- Azure CLI and Azure Developer CLI (`azd`).
- An existing Sentinel-enabled Log Analytics workspace.
- For deployment, permissions to create resources and role assignments in the app resource group, and to create a custom table, DCR, workbook, and (optionally) analytics rule in the workspace resource group.
- For service hooks, an Azure DevOps Services PAT with project service-hook administration and Advanced Security access.

## Configure and deploy with azd

Create an azd environment and set the application deployment target and existing workspace coordinates:

```powershell
azd env new dev
azd env set AZURE_SUBSCRIPTION_ID <application-subscription-id>
azd env set AZURE_LOCATION <application-region>
azd env set SENTINEL_WORKSPACE_SUBSCRIPTION_ID <workspace-subscription-id>
azd env set SENTINEL_WORKSPACE_RESOURCE_GROUP <workspace-resource-group>
azd env set SENTINEL_WORKSPACE_NAME <workspace-name>
azd env set SENTINEL_WORKSPACE_REGION <workspace-region>
```

Optional switches:

```powershell
azd env set ENABLE_ANALYTICS_RULE true
```

Set this value explicitly to `true` or `false` before provisioning; `true` creates the scheduled secret-alert rule.

Choose the storage and Key Vault network mode before provisioning:

```powershell
azd env set PRIVATE_DATA_NETWORK_ENABLED false  # public endpoints (default; policy must allow them)
# Or:
azd env set PRIVATE_DATA_NETWORK_ENABLED true   # dedicated private data network
```

The private option creates billable networking resources and keeps Function/SCM ingress, Service Bus and Monitor public. See [dedicated private storage and Key Vault](#optional-dedicated-private-storage-and-key-vault) for prerequisites. Existing hub-spoke settings take precedence. If `azd env config get infra.parameters` contains a previously prompted `privateDataNetwork` value, update it to match the selected mode or remove that override with `azd env config unset infra.parameters.privateDataNetwork`.

Service-hook delivery mode (default `Webhook`):

```powershell
# Default: Azure DevOps posts to the ReceiveGhasAlert Function; Service Bus SAS is disabled.
azd env set SERVICE_HOOK_DELIVERY_MODE Webhook
# Alternative: Azure DevOps sends directly to the Service Bus queue.
azd env set SERVICE_HOOK_DELIVERY_MODE ServiceBus
azd env set SERVICEBUS_SAS_ENABLED false   # optional: service connection instead of SAS
```

In `Webhook` mode the namespace has local (SAS) authentication disabled and no `sendOnly` rule is created. `ServiceBus` mode enables SAS and the queue-scoped `sendOnly` rule unless `SERVICEBUS_SAS_ENABLED` is `false`. Existing deployments that use direct Service Bus SAS hooks must set `SERVICE_HOOK_DELIVERY_MODE=ServiceBus` before re-provisioning, otherwise SAS is disabled and those hooks stop delivering.

Verify the existing workspace before provisioning:

```powershell
az monitor log-analytics workspace show `
  --subscription <workspace-subscription-id> `
  --resource-group <workspace-resource-group> `
  --workspace-name <workspace-name> `
  --query "{id:id,location:location}" --output json
```

Use the returned location for `SENTINEL_WORKSPACE_REGION` and confirm Microsoft Sentinel is enabled on this workspace in the Azure portal. The template does not create the workspace or its resource group, or enable Sentinel.

`azd up` provisions the Bicep resources and deploys the Function App. Provisioning includes a Key Vault with RBAC enabled. The Function App uses managed identity for host storage, Service Bus send and receive, and DCR publishing. Its Application Insights component writes to the selected Sentinel workspace. The `webhookUrl` deployment output contains the HTTP endpoint without credentials; create a function-scoped key after publishing the code.

The Function carries the `azd-service-name: function` tag so azd can discover its deployment target. The optional analytics rule is deployed after the custom table it queries.

For manual resource-by-resource setup using Azure CLI, with portal steps as an alternative, follow [MANUAL_SETUP.md](setup/MANUAL_SETUP.md) or the guided [Jupyter notebook](setup/MANUAL_SETUP.ipynb) (Italian).

The deployment uses a cross-resource-group module for the existing workspace. The deploying identity must have the needed access in both subscriptions if the workspace is in a different subscription. Keep the Function app region and workspace/DCR region aligned where required by Azure Monitor.

### Troubleshoot provisioning and packaging

If provisioning reports `ResourceGroupNotFound`, check whether the missing group is the application group (`AZURE_RESOURCE_GROUP`) or the existing workspace group (`SENTINEL_WORKSPACE_RESOURCE_GROUP`). Creating an empty workspace resource group is not sufficient: the selected Sentinel-enabled workspace must already exist there.

Flex Consumption's runtime configuration uses `dotnet-isolated` version `10.0` (not the display version `10`).

Previously prompted Bicep parameter values can be stored separately from environment variables. Inspect them with `azd env config get infra.parameters`; correct stale `workspaceSubscriptionId`, `workspaceResourceGroup`, `workspaceName`, and `workspaceRegion` values with `azd env config set infra.parameters.<parameter> <value>`, as well as the corresponding `SENTINEL_WORKSPACE_*` variables above. Use `--environment <environment-name>` to target a specific environment.

An `InvalidTemplate` error naming `/GHASAlerts_CL` indicates that the workspace name is empty. An empty workspace region can also cause `LocationRequired`. Supply the name and actual region of an existing Sentinel-enabled workspace, not the application resource group or its region unless they are also the workspace's group and region. Check and correct both the environment variables and any previously prompted values as described above, then retry `azd up`. Resources created before the failure remain in Azure and can be reused by the same deployment.

For `BlobUploadFailedException` with HTTP 403, check the storage account's **actual** public-network setting, private endpoints, Function VNet integration and managed-identity Blob roles. Azure Policy can override a requested public setting. If public access is blocked, select the private data network and review its prerequisites instead of temporarily opening storage; the Function host also needs continuing storage connectivity. A private endpoint and role assignments alone do not prove that DNS, network access or RBAC propagation is working.

After creating private networking, allow time for configuration and permissions to propagate, then retry with `azd deploy function`. If 403 persists, use Blob diagnostic logs to distinguish network and authorization failures. Allowing the deployer's IP on storage does not necessarily allow the separate Function deployment service to upload the package.

Check a reported empty Function package independently with `azd package function --no-prompt`. If it succeeds, fix the provisioning target rather than changing the project or publish output path. If it fails, run `dotnet publish .\src\Ghas.Sentinel.Function\Ghas_Sentinel_Function.csproj --configuration Release` to expose build errors before retrying.

## Optional dedicated private storage and Key Vault

To keep storage and Key Vault private without an existing landing zone or a Service Bus Premium upgrade, enable the opt-in dedicated data network:

```powershell
azd env set PRIVATE_DATA_NETWORK_ENABLED true
azd provision --preview
# Only after reviewing and approving the preview:
azd up
```

This mode creates a `10.74.0.0/24` VNet in the application region, a `/27` subnet delegated to `Microsoft.App/environments` for Flex Consumption, a separate `/27` private-endpoint subnet, and four private endpoints with DNS zones/VNet links for Storage Blob, Queue, Table, and Key Vault. Register `Microsoft.App` in the application subscription before provisioning. Storage and Key Vault public access remain disabled; storage shared keys remain disabled. This mode does not change the existing Key Vault purge-protection setting.

**Hybrid boundary:** Service Bus stays Standard with its authenticated public endpoint and SAS support; Monitor ingestion and the Function/SCM endpoints stay public. azd pushes code to the authenticated SCM endpoint, and the deployment service is configured to write to private Blob storage through VNet integration using the managed identity. Confirm endpoint approval, DNS, routing and role propagation if publishing fails. Direct storage and Key Vault data operations require private network connectivity. Four hourly-billed private endpoints, private-link traffic, and private DNS incur additional charges.

The existing hub-spoke `privateNetwork` object takes precedence if both options are supplied; no dedicated VNet is created in that case. Omitting both options preserves the public deployment. Disabling either private mode is not a cleanup mechanism: existing private endpoints and DNS resources are not removed by incremental deployment.

## Optional private hub & spoke integration

Omit `privateNetwork` (or set it to `null`) to keep the current public deployment. Supplying this typed object enables integration with an **existing** hub & spoke landing zone; the template does not create or overwrite VNets, subnets, peerings, routes, firewalls, DNS zones, VNet links, or the shared Azure Monitor Private Link Scope (AMPLS).

| Component | Private mode |
| --- | --- |
| Flex Consumption Function | Outbound VNet integration and an inbound `sites` private endpoint; public HTTPS access remains enabled for the key-authenticated webhook. This is a hybrid ingress boundary. |
| Function storage | Blob, Queue, and Table private endpoints; public access and shared-key access disabled. Flex Consumption does not need an Azure Files endpoint. |
| Service Bus | **Premium, one messaging unit** (additional cost), with a namespace private endpoint. Public access disabled unless explicitly opted in. |
| Key Vault | Vault private endpoint and public access disabled. Private mode enables purge protection, which cannot subsequently be disabled. Public mode leaves the existing purge-protection setting unchanged. |
| Azure Monitor | Private DCE in the workspace region, attached to the DCR; the Function publishes to the DCE, not the public DCR endpoint. The DCE and Application Insights are linked to the existing AMPLS. Application Insights public ingestion and query are disabled. |

### Landing-zone prerequisites

- Two **different existing subnets** in the application region: a Function integration subnet delegated to `Microsoft.App/environments` (recommended `/27` or larger for one app), and a nondelegated private-endpoint subnet with at least six available addresses. Do not share the integration subnet with Container Apps or private endpoints. Register `Microsoft.App` in the application subscription; for cross-subscription VNet integration, register `Microsoft.Web` in the VNet subscription.
- Existing private DNS zones for `privatelink.blob.core.windows.net`, `privatelink.queue.core.windows.net`, `privatelink.table.core.windows.net`, `privatelink.servicebus.windows.net`, `privatelink.vaultcore.azure.net`, and `privatelink.azurewebsites.net`. Supply their full resource IDs, including centralized zones in another resource group/subscription. The template creates DNS zone groups on its endpoints, not the zones or VNet links. Avoid duplicate zone-group ownership if Azure Policy already deploys these groups.
- The spoke must resolve those zones through VNet links or the hub's DNS forwarding/Azure DNS Private Resolver. Peering alone does not provide DNS resolution. Verify both the Function hostname and its `scm` deployment hostname resolve to the private endpoint.
- An existing AMPLS with an approved private endpoint reachable from the spoke and the Azure Monitor private DNS zones configured (`privatelink.monitor.azure.com`, `privatelink.oms.opinsights.azure.com`, `privatelink.ods.opinsights.azure.com`, `privatelink.agentsvc.azure-automation.net`, and the applicable storage zone). The **existing Sentinel workspace must already be linked to this AMPLS**; the template only adds its new DCE and Application Insights links.
- **Shared workspace policy is intentionally not changed.** The workspace owner must disable public ingestion/query as appropriate and configure AMPLS ingestion/query access modes if the entire workspace must be private-only. Adding an AMPLS association alone does not block public ingestion, including the direct DCR endpoint retained for compatibility. Assess other workspace consumers before changing this shared policy.
- Existing NSGs/UDRs must allow DNS to the chosen resolver, HTTPS (443) to Storage, Key Vault and Monitor, and AMQP TLS (5671) to Service Bus. Flex Consumption already routes all outbound traffic through the integration subnet; configure the existing UDR to the hub firewall and allow required platform/identity/deployment endpoints. Private endpoints do not eliminate every platform egress dependency.
- The deployment identity needs subnet join and private-endpoint permissions, private DNS zone-group/zone join permissions, and permission to add scoped resources to AMPLS, including across resource groups/subscriptions. Use a network-connected workstation or self-hosted runner for Key Vault secret operations, backfill, and validation of private endpoints. Public Function/SCM ingress remains enabled, but publishing still depends on the configured deployment path and private storage connectivity.

### Configure the private deployment

Copy and edit [`infra/private-network.example.bicepparam`](infra/private-network.example.bicepparam), replacing all example subscription IDs, names, regions, subnet IDs, DNS zone IDs, and AMPLS ID. Keep the DCE, DCR and workspace in the same region. Preview the actual target before provisioning:

```powershell
az deployment group what-if `
  --resource-group <application-resource-group> `
  --parameters .\infra\private-network.example.bicepparam

# Only after reviewing the preview:
az deployment group create `
  --resource-group <application-resource-group> `
  --parameters .\infra\private-network.example.bicepparam
```

These commands provision infrastructure only. Publish the Function App separately, verifying access to its deployment endpoint and private storage. To use the existing `azd up` flow instead, add a `privateNetwork` entry to `infra/main.parameters.json` whose `value` is the object from the example (JSON syntax, with real full IDs). Do not put credentials in the parameter file. The default azd parameter file deliberately omits this object.

**Migration:** Azure Service Bus cannot change an existing namespace from Standard to Premium in place. For an existing public installation, provision a separate application resource group/environment and migrate producers/backfill to the new queue; do not simply enable private mode against the existing Standard namespace. Adding VNet integration or restricting an existing endpoint can also interrupt access. Reverting to public mode is not a cleanup mechanism: incremental deployments do not remove previously created private endpoints or AMPLS associations.

### Azure DevOps service-hook boundary

**Azure DevOps Services service hooks cannot directly deliver to a private-only Service Bus namespace.** A service connection changes authentication, not network reachability; the trusted-services bypass is not a general Azure DevOps networking bypass.

With the default private configuration (`allowPublicServiceBusAccess: false` or omitted), Azure DevOps calls the public, key-authenticated `ReceiveGhasAlert` Function. The Function sends to private Service Bus through VNet integration. No separate relay is required. This intentionally enables public Function/SCM ingress even in hub-spoke mode; review this change when upgrading a previously private-only Function App. A fully private Function endpoint cannot receive Azure DevOps Services webhooks without an external ingress relay.

For the optional `ServiceBus` delivery mode only, explicitly set `privateNetwork.allowPublicServiceBusAccess: true`. This additionally exposes authenticated Service Bus public access. Existing SAS and service-connection authentication options remain supported. Private networking never replaces authentication or RBAC.

References: [Functions networking](https://learn.microsoft.com/azure/azure-functions/functions-networking-options), [Service Bus private endpoints](https://learn.microsoft.com/azure/service-bus-messaging/private-link-service), [Azure Monitor Private Link](https://learn.microsoft.com/azure/azure-monitor/logs/private-link-configure), and [Logs Ingestion API endpoints](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#endpoint).

## Configure Azure DevOps service hooks

The script creates or recognizes project-scoped subscriptions for alert created, state changed, and updated events. `-AuthenticationMode` defaults to `Webhook` (`webHooks` / `httpRequest`), with full resource details and no formatted message text. Alternatively, `Sas` and `ServiceConnection` use Azure Service Bus service hooks that send directly to the queue using `bypassSerializer`; provision with `SERVICE_HOOK_DELIVERY_MODE=ServiceBus` for these modes.

### Webhook (default)

After deploying the updated infrastructure and code:

1. In the Function App, open **Functions > ReceiveGhasAlert > Function keys** and create a dedicated function-scoped key named `azure-devops`. Do not use a host or master key.
2. Confirm the Function identity has both **Azure Service Bus Data Sender** and **Azure Service Bus Data Receiver** on `ghas` (the Bicep assigns both).
3. Configure the subscriptions using the endpoint without its query string and the key in an environment variable:

```powershell
$env:AZDO_ACCESS_TOKEN = Read-Host 'Azure DevOps PAT' -MaskInput
$env:GHAS_WEBHOOK_FUNCTION_KEY = Read-Host 'ReceiveGhasAlert function key' -MaskInput
.\scripts\New-GhasServiceHooks.ps1 `
  -OrganizationUrl 'https://dev.azure.com/<organization>' `
  -ProjectId '<project-id>' `
  -WebhookUrl 'https://<function-app>.azurewebsites.net/api/ghas/events'
Remove-Item Env:AZDO_ACCESS_TOKEN, Env:GHAS_WEBHOOK_FUNCTION_KEY
```

The script constructs `?code=<key>` without printing the key. Treat the subscription URL as a secret: restrict service-hook administration and redact URLs in diagnostics and support exports. Rotate keys by creating a second function-scoped key, updating all three subscriptions, verifying delivery, then revoking the old key. Existing subscriptions are not updated automatically, including for key rotation.

To configure through the Azure DevOps UI, select **Web Hooks > Post via HTTP**, set the HTTPS URL including `?code=<key>`, **Resource details: All**, **Messages: None**, and **Detailed messages: None**. Repeat for all three events. Keep certificate validation enabled.

**Migration:** the script preflights all three events and stops if it finds an existing direct route, different URL/key/payload settings, disabled subscription, or duplicate subscriptions. Explicitly replace the old subscriptions during a controlled cutover; do not leave direct and webhook routes active together. Test the endpoint first using `tests/http/send-test-alert.http`, then verify real event delivery in service-hook History. Retain the old configuration securely for rollback. There is no automatic replay of events missed during a cutover; use backfill to reconcile active alerts (not historical state transitions).

### HTTP contract and delivery

`POST /api/ghas/events` requires `Content-Type: application/json` and a Function key (`?code=...` for Azure DevOps, or `x-functions-key` for manual calls). It accepts a single created, state-changed, or updated alert envelope, or a backfill `ghas.initial-load` envelope for an active alert; arrays are rejected. The envelope must pass the same validation as the queue consumer, including an event ID of at most 128 characters and valid alert/repository information.

| Response | Meaning |
| --- | --- |
| `202 Accepted` | Service Bus accepted the event; Sentinel ingestion happens asynchronously. |
| `400 Bad Request` | Malformed JSON, unsupported event, or invalid alert envelope; nothing queued. |
| `401 Unauthorized` | Missing/invalid Function key, rejected by the Functions host. |
| `413 Payload Too Large` | Payload exceeds 192 KiB (UTF-8 bytes), including requests without Content-Length. |
| `415 Unsupported Media Type` | Request does not have a JSON content type. |
| `503 Service Unavailable` | Transient Service Bus send failure; delivery can be retried. |
| `5xx` | Other infrastructure/configuration failure; no successful acknowledgement. |

Send attempts have a 10-second SDK timeout with no in-process retries so Azure DevOps can handle delivery failures. Monitor service-hook History: Azure DevOps retry/probation behavior depends on the HTTP response and is not an unlimited replay guarantee. Invalid requests must be corrected rather than blindly retried.

The original event ID is the Service Bus `MessageId`. The supplied queue suppresses duplicate sends within its 10-minute duplicate-detection window; duplicates remain possible afterward or following ingestion failures. If a send succeeds but the HTTP response is lost, a retry uses the same ID. Continue deduplicating Sentinel queries by `EventId`.

Microsoft also announces an alert validity-status event, but its event ID and service-hook payload have not been verified. This event is not configured by the script or supported as a validity update until its real payload is available.

The Function also accepts compact notifications without `repositoryUrl` or `gitRef`: it builds the Azure Repos URL from `organizationName`, `teamProjectName`, and `repositoryName`, and maps unqualified `branchName` values to `refs/heads/...`. Explicit URLs and refs take precedence. Fields not included in the notification, such as a title or tool details, remain empty; the Function does not retrieve them separately. The state-change example in `tests/http/send-test-alert.http` uses this compact format.

### Alternative: Azure Service Bus service hooks

Provision with `azd env set SERVICE_HOOK_DELIVERY_MODE ServiceBus` first. Set `AZDO_ACCESS_TOKEN` in the current PowerShell process. To use the queue-scoped SAS rule generated by Bicep:

```powershell
$env:AZDO_ACCESS_TOKEN = '<pat>'
.\scripts\New-GhasServiceHooks.ps1 `
  -OrganizationUrl 'https://dev.azure.com/<organization>' `
  -ProjectId '<project-id>' `
  -NamespaceName '<service-bus-namespace>' `
  -QueueName 'ghas' `
  -ResourceGroup '<application-resource-group>' `
  -AuthenticationMode Sas `
  -KeyVaultName '<key-vault-name>'
```

If organizational policy disables Service Bus SAS authentication, also set `azd env set SERVICEBUS_SAS_ENABLED false` before provisioning and use the service-connection mode below. The Function's managed-identity receiver is unaffected; no `sendOnly` rule is created and namespace local authentication stays disabled.

For an Azure Resource Manager service connection instead (including one configured for workload identity federation), grant its service principal the Azure Service Bus Data Sender role on the namespace or queue, then run:

```powershell
.\scripts\New-GhasServiceHooks.ps1 `
  -OrganizationUrl 'https://dev.azure.com/<organization>' `
  -ProjectId '<project-id>' `
  -NamespaceName '<service-bus-namespace>' `
  -QueueName 'ghas' `
  -AuthenticationMode ServiceConnection `
  -ServiceConnectionId '<service-connection-id>'
```

The PAT is read from the environment, and the script doesn't print SAS keys. In SAS mode, `-KeyVaultName` optionally stores the generated queue-scoped credential in Key Vault; the caller must have permission to set secrets. Existing subscriptions are never overwritten; conflicting routes, destinations, credentials or payload settings require explicit operator action.

### Organization-wide hook audit pipeline

Copy `pipelines/audit-ghas-sentinel.yml` and `scripts/Test-GhasServiceHooks.ps1` into an Azure Repos repository, preserving their paths. Create an Azure Pipeline using the existing YAML file. It runs manually (no CI/PR triggers); add a YAML schedule on your default branch if periodic checks are required.

Create a **secret** pipeline variable `GhasAuditPat`. Its identity must see **all projects** in the organization, read Advanced Security enablement (`vso.advsec`, Advanced Security: Read), and view service-hook subscriptions in every project (Service Hooks: View subscriptions). Include Project and Team: Read (`vso.project`) for project enumeration and Code: Read (`vso.code`) for the hooks API. Token scopes do not replace project permissions. Do not rely on a project-scoped build identity: Azure DevOps can silently omit projects/subscriptions the caller cannot see. A successful report covers only resources visible to this identity; verify its organization-wide access separately.

Run the pipeline manually and supply the `webhookUrl` parameter with the `ReceiveGhasAlert` endpoint (`https://<function-app>.azurewebsites.net/api/ghas/events`, **without** `?code=`). For Service Bus delivery mode installations, instead provide the Service Bus namespace (without `.servicebus.windows.net`) and queue; both destinations can be supplied to audit both routes. The webhook endpoint is optional only when a namespace is provided. By default, uncovered repositories fail the run; disable `failOnFindings` only when warning-only reporting is intended. For every project, the read-only script uses the [project enablement API](https://learn.microsoft.com/en-us/rest/api/azure/devops/advancedsecurity/project-enablement/get?view=azure-devops-rest-7.2) to find repositories with Code Security or Secret Protection enabled. It requires enabled subscriptions for all three events, using either route:

- **Webhook** (`webHooks` / `httpRequest`): HTTPS URL with the same host and path as `webhookUrl`, a nonempty `code` query parameter, and **Resource details: All**. The key itself is not validated or exported.
- **Direct Service Bus** (only when a namespace is given): the namespace/queue through SAS or a service connection, with raw JSON (`bypassSerializer=true`). Masked/unavailable SAS endpoints cannot be verified and are reported as invalid.

Project-wide or matching repository-specific subscriptions qualify; branch, severity, type, state, and other nonempty filters do not qualify as full coverage.

The `ghas-hook-audit` artifact contains a credential-free JSON report with project/repository IDs, per-event coverage, matching subscription IDs and errors. It never writes the webhook key or SAS connection string into the report. Missing, disabled, restricted or misdirected hooks fail the run by default; set `failOnFindings=false` for warning-only mode. API/access errors always fail, with a partial report when available. No hooks are created or changed by the audit; use the [creation pipeline](#organization-wide-hook-creation-pipeline) or `New-GhasServiceHooks.ps1` for remediation. This checks configuration, not actual delivery, Function key validity, Service Bus credentials/RBAC, or ingestion into Sentinel. It cannot prove organization-wide coverage for projects hidden from the PAT identity. Use `New-GhasServiceHooks.ps1` above for remediation after inspecting existing subscriptions.

For an offline check of the auditor, run `pwsh -NoProfile -File .\tests\scripts\Test-GhasServiceHooks.Tests.ps1`.

### Organization-wide hook creation pipeline

`pipelines/create-ghas-service-hooks.yml` (with `scripts/Sync-GhasServiceHooks.ps1` and `scripts/New-GhasServiceHooks.ps1`) creates the three alert service hooks for every project that has at least one repository with Code Security or Secret Protection enabled and is missing them. It runs manually, and `dryRun` defaults to `true`: the first run only reports which projects would be configured. Run it again with `dryRun=false` to create the hooks.

- **Webhook** (default `deliveryMode`): set `webhookUrl` to the `ReceiveGhasAlert` endpoint without `?code=` and define the secret variable `GhasWebhookFunctionKey`.
- **ServiceBus**: set `namespaceName`, `queueName` and `serviceConnectionId` (an Azure Service Bus service connection). SAS mode is available only by running `Sync-GhasServiceHooks.ps1 -AuthenticationMode Sas` interactively with Azure CLI.

Define the secret variable `GhasHookPat`. It needs the same organization-wide visibility as the audit PAT, plus Service Hooks: Read & write (`vso.hooks_write`). Use the optional `projects` parameter (comma-separated names or IDs) to limit the scope. Projects that are already compliant are skipped. Conflicting subscriptions (different route, destination or credential, or disabled) are reported as `Failed` and left unchanged. The run fails after processing every project if any project failed. The `ghas-hook-sync` artifact contains a credential-free JSON report. Run the audit pipeline afterwards to confirm coverage. Offline test: `pwsh -NoProfile -File .\tests\scripts\Sync-GhasServiceHooks.Tests.ps1`.

### Scheduled Service Bus sync pipeline

`pipelines/sync-ghas-servicebus-hooks.yml` runs hourly, Monday to Friday, 08:00-18:00 Europe/Rome (holidays are not excluded). For Service Bus delivery mode only. For every GHAS-enabled project it:

1. Checks for the service connection `ghas-servicebus`. A single Azure Resource Manager connection with workload identity federation is created in the pipeline's own project if missing, its federated credential is added to the managed identity, and it is shared with each project that lacks it.
2. Checks the three alert service hooks to the queue through that connection and creates the missing ones. Webhook or differently configured subscriptions are reported as `Failed` and left unchanged.

One-time setup:

- Deploy with `SERVICE_HOOK_DELIVERY_MODE=ServiceBus` and `SERVICEBUS_SAS_ENABLED=false`.
- Create a user-assigned managed identity and grant it **Azure Service Bus Data Sender** on the queue. The pipeline does not create role assignments.
- Create a bootstrap Azure Resource Manager service connection for the pipeline. In the identity's subscription (its default subscription), it needs to read the identity and manage its federated credentials (**Managed Identity Contributor** on that identity).
- Define the secret variable `GhasHookPat` with the permissions described above, plus Service Connections: Read, query & manage (`vso.serviceendpoint_manage`). Its user must be able to create service connections in the pipeline's project and in the target projects.
- Replace the `<...>` values in the YAML `variables` block. The schedule applies to the `main` branch.

Run it manually with `dryRun=true` first. Scheduled runs use `dryRun=false`. Anyone who can use the shared connection, or edit service hooks in a project that has it, can send to the queue; keep the identity limited to that role.

## Backfill active alerts

For a guided first load using the HTTP webhook, see the [backfill notebook](setup/BACKFILL.ipynb) (Italian).

The backfill utility discovers projects visible to the token across the Azure DevOps organization by default. It processes enabled repositories with Code Security or Secret Protection turned on, retrieves active alerts with continuation-token pagination, and enqueues only alerts whose returned state is `Active`. Azure DevOps reads are retried on 408, 429 and 5xx. It does not import closed or dismissed alerts.

Download `Ghas.Sentinel.Backfill.exe` for Windows x64 from [GitHub Releases](https://github.com/congiuluc/GHAzDO2Sentinel/releases). It does not require an installed .NET runtime. Run `.\Ghas.Sentinel.Backfill.exe --help` to see the available settings without supplying credentials. See [how to publish a backfill release](src/Ghas.Sentinel.Backfill/README.md#publish-a-github-release) for the tag convention.

### Create an Azure DevOps PAT for backfill

In `https://dev.azure.com/<organization>`, open **User settings > Personal access tokens > New Token**. Select the target organization, set a short expiration, and select **Custom defined** scopes: **Code > Read** (`vso.code`) and **Advanced Security > Read** (`vso.advsec`). Add **Project and Team > Read** (`vso.project`) if the run will discover projects across the organization. Select **Create** and copy the token when it appears; Azure DevOps shows it only once.

Use this read-only token as `AZDO_ACCESS_TOKEN`. Its owner must already have access to the projects, repositories, and alerts being backfilled. See the [backfill PAT guide](src/Ghas.Sentinel.Backfill/README.md#create-an-azure-devops-pat) for details.

### Run backfill

Settings come from `src/Ghas.Sentinel.Backfill/appsettings.json` (non-secret defaults), an optional `appsettings.{DOTNET_ENVIRONMENT}.json`, .NET user secrets, environment variables and `--NAME value` command-line arguments; later sources win. Store `AZDO_ACCESS_TOKEN` and `GHAS_FUNCTION_KEY` in user secrets or environment variables, never in `appsettings.json`. See the [backfill README](src/Ghas.Sentinel.Backfill/README.md#configure-and-run).

Required settings for the default HTTP mode, shown here as process environment variables (the masked prompts require PowerShell 7.2 or later):

```powershell
$env:AZDO_ORG_URL = 'https://dev.azure.com/<organization>'
$env:AZDO_ACCESS_TOKEN = Read-Host 'Azure DevOps PAT' -MaskInput
$env:GHAS_WEBHOOK_URL = 'https://<function-app>.azurewebsites.net/api/ghas/events'
$env:GHAS_FUNCTION_KEY = Read-Host 'ReceiveGhasAlert Function key' -MaskInput
```

Choose the scope before running backfill:

| Scope | Settings |
| --- | --- |
| Organization | Leave both `AZDO_PROJECT_ID` and `AZDO_REPOSITORY_ID` unset. |
| One project | Set `AZDO_PROJECT_ID` to the project ID or name. Leave `AZDO_REPOSITORY_ID` unset. |
| One repository | Set `AZDO_PROJECT_ID` and `AZDO_REPOSITORY_ID` to the project and Git repository identifiers. |

Setting `AZDO_REPOSITORY_ID` without `AZDO_PROJECT_ID` is an error.

`GHAS_INGESTION_MODE` defaults to `Http`. The key is sent in the `x-functions-key` header, not in the URL. The Function validates and enqueues each deterministic initial-load event; the console app retries transient HTTP failures up to three times after the first attempt and stops on permanent responses.

To retain direct queue publishing, set `GHAS_INGESTION_MODE` to `ServiceBus`; only this mode requires an Azure identity and Service Bus Data Sender:

```powershell
$env:GHAS_INGESTION_MODE = 'ServiceBus'
$env:SERVICEBUS_FULLY_QUALIFIED_NAMESPACE = '<service-bus-namespace>.servicebus.windows.net'
$env:SERVICEBUS_QUEUE_NAME = 'ghas'
```

Other optional values:

```powershell
$env:AZDO_AUTH_SCHEME = 'Basic' # Basic for a PAT; Bearer for an OAuth token
$env:AZDO_PROJECT_NAME = '<project-name>' # single-project runs only
$env:GHAS_INCLUDE_LOCATIONS = 'false'
```

Run `.\Ghas.Sentinel.Backfill.exe` from its download directory. To run from source instead, use the .NET 10 SDK from the repository root:

```powershell
dotnet run --project .\src\Ghas.Sentinel.Backfill
```

After the run, clear credentials set in this PowerShell session with `Remove-Item Env:AZDO_ACCESS_TOKEN, Env:GHAS_FUNCTION_KEY`. Revoke a one-time PAT when it is no longer needed.

## Privacy and operations

- `RawEvent`, physical locations, and logical locations are excluded by default. Function app settings explicitly keep both privacy switches disabled.
- These privacy switches control Sentinel records, not transport storage. The webhook preserves the original event in Service Bus, which may contain sensitive fields. Restrict queue access and retention; request bodies and Function keys must not be logged.
- The backfill uses an allowlist and omits `truncatedSecret` and `additionalInformationMessage`.
- The webhook uses a function-scoped key; Function queue send/receive uses managed identity. SAS authentication and a queue-scoped Send SAS rule exist only in the optional `ServiceBus` delivery mode.
- Failed parsing or ingestion causes the affected Service Bus message to be retried and eventually dead-lettered; unexpected failures leave unsettled messages for redelivery. Inspect queue DLQ metrics and Function traces from the workbook's optional operational panels.
- `azure.yaml` and the Bicep files do not deploy until the operator explicitly runs azd commands.

## GitHub repository security

The GitHub repository configuration includes a CodeQL advanced-setup workflow for C# and weekly Dependabot version updates for NuGet and GitHub Actions. CodeQL runs on pushes, pull requests, a weekly schedule, and manual dispatch. The repository must support code scanning and GitHub Actions; if CodeQL default setup is already enabled, switch to advanced setup before using this workflow.

Enable Dependabot alerts and security updates, secret scanning, and push protection in the repository or organization security settings as supported by your GitHub plan. These settings are not enabled by committing configuration files. This GitHub configuration does not enable Advanced Security in Azure DevOps; the integration above still requires Azure DevOps service hooks.

See [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [SECURITY.md](SECURITY.md) for contribution, conduct, and vulnerability-reporting guidance.

## Project documentation site

The `docs/` directory contains a multi-page documentation portal (shared styles in `docs/assets/`) and a browser presentation with architecture and flow diagrams. Press **F** in the presentation to present full screen; use the arrow keys or Space to navigate. An editable diagram is available in `docs/architecture.excalidraw`. To preview them locally, run `python -m http.server 8000 --directory .\docs` and open `http://localhost:8000/`. Stop the server with Ctrl+C.

To publish the site, push the repository to GitHub and select **Settings > Pages > Build and deployment > Source > GitHub Actions**. The **Deploy documentation** workflow publishes only `docs/` when it changes on the default branch. If the initial push ran before Pages was enabled, run the workflow manually from that branch. Find the site URL in the workflow deployment or Pages settings. Publish only content appropriate for the site's visibility.

## Local validation

```powershell
dotnet build .\GhasSentinel.sln
dotnet test .\GhasSentinel.sln
az bicep build --file .\infra\main.bicep
az bicep build --file .\infra\workspace.bicep
az bicep build-params --file .\infra\private-network.example.bicepparam
python -m unittest discover -s .\tests\infra -p "test_*.py"
pwsh -NoProfile -File .\tests\scripts\New-GhasServiceHooks.Tests.ps1
pwsh -NoProfile -File .\tests\scripts\Test-GhasServiceHooks.Tests.ps1
pwsh -NoProfile -File .\tests\scripts\Sync-GhasServiceHooks.Tests.ps1
```
