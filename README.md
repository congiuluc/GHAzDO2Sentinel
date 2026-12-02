# GitHub Advanced Security to Microsoft Sentinel

This project forwards Azure DevOps Advanced Security alert events to a Service Bus queue, normalizes them in a .NET isolated Azure Function, and ingests records into an existing Microsoft Sentinel workspace through the Logs Ingestion API. It also includes an active-alert backfill tool, service-hook setup script, a Sentinel workbook, and an optional scheduled analytics rule.

The workspace is intentionally parameterized. No Azure resource or Azure DevOps project is modified until an operator runs the deployment or service-hook commands.

## Architecture

![Infrastructure architecture: Azure DevOps Advanced Security publishes to Service Bus, an Azure Function ingests through the Logs Ingestion API into GHASAlerts_CL in Microsoft Sentinel, with an optional private hub & spoke integration](docs/assets/architecture-infographic.png)

1. Three Advanced Security service-hook events publish JSON to the `ghas` queue.
2. The Function consumes the queue with a user-assigned managed identity and uploads normalized records to `GHASAlerts_CL`.
3. `Ghas.Sentinel.Backfill` can page through active repository alerts and enqueue deterministic `InitialLoad` messages.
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

Verify the existing workspace before provisioning:

```powershell
az monitor log-analytics workspace show `
  --subscription <workspace-subscription-id> `
  --resource-group <workspace-resource-group> `
  --workspace-name <workspace-name> `
  --query "{id:id,location:location}" --output json
```

Use the returned location for `SENTINEL_WORKSPACE_REGION` and confirm Microsoft Sentinel is enabled on this workspace in the Azure portal. The template does not create the workspace or its resource group, or enable Sentinel.

`azd up` provisions the Bicep resources and deploys the Function. Provisioning includes a queue-scoped `sendOnly` SAS rule for service-hook SAS mode and a Key Vault with RBAC enabled. The Function uses managed identity for host storage, Service Bus receive, and DCR publishing. Its Application Insights component writes to the selected Sentinel workspace.

The Function carries the `azd-service-name: function` tag so azd can discover its deployment target. The optional analytics rule is deployed after the custom table it queries.

To create and configure every resource manually through the Azure portal, Microsoft Sentinel, and Azure DevOps UI instead, follow [MANUAL_SETUP.md](MANUAL_SETUP.md) (Italian).

The deployment uses a cross-resource-group module for the existing workspace. The deploying identity must have the needed access in both subscriptions if the workspace is in a different subscription. Keep the Function app region and workspace/DCR region aligned where required by Azure Monitor.

### Troubleshoot provisioning and packaging

If provisioning reports `ResourceGroupNotFound`, check whether the missing group is the application group (`AZURE_RESOURCE_GROUP`) or the existing workspace group (`SENTINEL_WORKSPACE_RESOURCE_GROUP`). Creating an empty workspace resource group is not sufficient: the selected Sentinel-enabled workspace must already exist there.

Flex Consumption's runtime configuration uses `dotnet-isolated` version `10.0` (not the display version `10`).

Previously prompted Bicep parameter values can be stored separately from environment variables. Inspect them with `azd env config get infra.parameters`; correct stale `workspaceSubscriptionId`, `workspaceResourceGroup`, `workspaceName`, and `workspaceRegion` values with `azd env config set infra.parameters.<parameter> <value>`, as well as the corresponding `SENTINEL_WORKSPACE_*` variables above. Use `--environment <environment-name>` to target a specific environment.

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

**Hybrid boundary:** Service Bus stays Standard with its authenticated public endpoint and SAS support; Monitor ingestion and the Function/SCM endpoints stay public. azd pushes code to the authenticated SCM endpoint, and the deployment service writes to private Blob storage through VNet integration using the managed identity. A VPN or deployment VM is not needed for this mode. Direct storage and Key Vault data operations still require private network connectivity. Four hourly-billed private endpoints, private-link traffic, and private DNS incur additional charges.

The existing hub-spoke `privateNetwork` object takes precedence if both options are supplied; no dedicated VNet is created in that case. Omitting both options preserves the public deployment. Disabling either private mode is not a cleanup mechanism: existing private endpoints and DNS resources are not removed by incremental deployment.

## Optional private hub & spoke integration

Omit `privateNetwork` (or set it to `null`) to keep the current public deployment. Supplying this typed object enables integration with an **existing** hub & spoke landing zone; the template does not create or overwrite VNets, subnets, peerings, routes, firewalls, DNS zones, VNet links, or the shared Azure Monitor Private Link Scope (AMPLS).

| Component | Private mode |
| --- | --- |
| Flex Consumption Function | Outbound VNet integration and an inbound `sites` private endpoint; public access disabled. |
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
- The deployment identity needs subnet join and private-endpoint permissions, private DNS zone-group/zone join permissions, and permission to add scoped resources to AMPLS, including across resource groups/subscriptions. Run deployment, Function publishing, Key Vault secret operations, and backfill from a network-connected workstation or self-hosted runner with private DNS resolution; a public hosted runner cannot reach the private data/deployment endpoints.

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

These commands provision infrastructure only. Publish the Function separately from a private-network-connected host. To use the existing `azd up` flow instead, add a `privateNetwork` entry to `infra/main.parameters.json` whose `value` is the object from the example (JSON syntax, with real full IDs), and run azd from the connected host. Do not put credentials in the parameter file. The default azd parameter file deliberately omits this object.

**Migration:** Azure Service Bus cannot change an existing namespace from Standard to Premium in place. For an existing public installation, provision a separate application resource group/environment and migrate producers/backfill to the new queue; do not simply enable private mode against the existing Standard namespace. Adding VNet integration or restricting an existing endpoint can also interrupt access. Reverting to public mode is not a cleanup mechanism: incremental deployments do not remove previously created private endpoints or AMPLS associations.

### Azure DevOps service-hook boundary

**Azure DevOps Services service hooks cannot directly deliver to a private-only Service Bus namespace.** A service connection changes authentication, not network reachability; the trusted-services bypass is not a general Azure DevOps networking bypass.

With the default private configuration (`allowPublicServiceBusAccess: false` or omitted), use a separately designed ingress relay with private backend connectivity, or run the supplied backfill utility from a connected host. The relay and continuous polling are **not implemented** by this template; backfill is a point-in-time active-alert import, not a replacement for continuous events.

If direct service hooks must remain available, explicitly set `privateNetwork.allowPublicServiceBusAccess: true`. Only Service Bus then retains an authenticated public endpoint, while the Function and other new data endpoints remain private; this is a **hybrid exception, not an end-to-end private-only deployment**. Existing SAS and service-connection authentication options remain supported. Private networking never replaces authentication or RBAC.

References: [Functions networking](https://learn.microsoft.com/azure/azure-functions/functions-networking-options), [Service Bus private endpoints](https://learn.microsoft.com/azure/service-bus-messaging/private-link-service), [Azure Monitor Private Link](https://learn.microsoft.com/azure/azure-monitor/logs/private-link-configure), and [Logs Ingestion API endpoints](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#endpoint).

## Configure Azure DevOps service hooks

The script creates or recognizes project-scoped subscriptions for alert created, state changed, and updated events. It uses `bypassSerializer` so the Function receives raw JSON.

Microsoft also announces an alert validity-status event, but its event ID and service-hook payload have not been verified. This event is not configured by the script or supported as a validity update until its real payload is available.

The Function also accepts compact notifications without `repositoryUrl` or `gitRef`: it builds the Azure Repos URL from `organizationName`, `teamProjectName`, and `repositoryName`, and maps unqualified `branchName` values to `refs/heads/...`. Explicit URLs and refs take precedence. Fields not included in the notification, such as a title or tool details, remain empty; the Function does not retrieve them separately. The state-change example in `tests/http/send-test-alert.http` uses this compact format.

Set `AZDO_ACCESS_TOKEN` in the current PowerShell process. To use the queue-scoped SAS rule generated by Bicep:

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

If organizational policy disables Service Bus SAS authentication, also set `azd env set SERVICEBUS_SAS_ENABLED false` before provisioning and use this service-connection mode. The Function's managed-identity receiver is unaffected. A generated `sendOnly` rule does not make SAS usable while namespace local authentication is disabled.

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

The PAT is read from the environment, and the script doesn't print SAS keys. In SAS mode, `-KeyVaultName` optionally stores the generated queue-scoped credential in Key Vault; the caller must have permission to set secrets. Existing event subscriptions are not overwritten. If a matching event subscription already targets another queue, the script stops rather than creating duplicate or misrouted subscriptions.

## Backfill active alerts

The backfill utility lists repositories for one Azure DevOps project, retrieves active alerts with continuation-token pagination, and enqueues only alerts whose returned state is `Active`. It does not import closed or dismissed alerts.

Required process environment variables:

```powershell
$env:AZDO_ORG_URL = 'https://dev.azure.com/<organization>'
$env:AZDO_PROJECT_ID = '<project-id>'
$env:AZDO_ACCESS_TOKEN = '<pat>'
$env:SERVICEBUS_FULLY_QUALIFIED_NAMESPACE = '<service-bus-namespace>.servicebus.windows.net'
```

Optional values:

```powershell
$env:SERVICEBUS_QUEUE_NAME = 'ghas'
$env:AZDO_AUTH_SCHEME = 'Basic' # Basic for a PAT; Bearer for an OAuth token
$env:AZDO_PROJECT_NAME = '<project-name>'
$env:GHAS_INCLUDE_LOCATIONS = 'false'
dotnet run --project .\src\Ghas.Sentinel.Backfill
```

Authenticate to Azure CLI or another supported `DefaultAzureCredential` source first. The identity running the backfill needs Azure Service Bus Data Sender on the queue. The Azure DevOps token needs access to list repositories and Advanced Security alerts.

## Privacy and operations

- `RawEvent`, physical locations, and logical locations are excluded by default. Function app settings explicitly keep both privacy switches disabled.
- The backfill uses an allowlist and omits `truncatedSecret` and `additionalInformationMessage`.
- A queue-scoped Send SAS rule is used for the SAS service-hook option; the Function receives through managed identity.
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
```
