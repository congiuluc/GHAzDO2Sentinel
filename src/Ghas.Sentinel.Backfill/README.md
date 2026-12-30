# GHAS active-alert backfill

This .NET 10 console app imports active GitHub Advanced Security alerts from one
Azure DevOps project into the project's Sentinel ingestion pipeline. It lists
the project's enabled repositories that have Code Security or Secret Protection
turned on (repositories without Advanced Security and disabled repositories are
skipped), retrieves alerts for each repository, and posts
initial-load events to the Function webhook by default. Closed and dismissed
alerts are not imported.

The `ReceiveGhasAlert` Function validates and enqueues the same event envelope
used by live service hooks; `ProcessGhasAlert` then consumes it as usual.
Direct-to-Service-Bus publishing remains available by explicitly selecting
`GHAS_INGESTION_MODE=ServiceBus`.

## Prerequisites

- .NET 10 SDK
- An Azure DevOps token with permission to list project repositories and read
  Advanced Security enablement and alerts (`vso.code` and `vso.advsec`)
- Network access to Azure DevOps and the HTTPS Function endpoint
- A dedicated Function key for `ReceiveGhasAlert`, provided separately from the
  URL and sent in the `x-functions-key` header

Direct Service Bus mode additionally requires an Azure identity available
through `DefaultAzureCredential` with **Azure Service Bus Data Sender** on the
queue, and network access to the namespace. For a private namespace, run that
mode from a network-connected host.

## Configure and run

For a guided HTTP first load, see the [backfill notebook](../../setup/BACKFILL.ipynb) (Italian).

Settings are read from these sources; later sources override earlier ones:

1. `appsettings.json` (next to the executable; contains only non-secret defaults)
2. `appsettings.{DOTNET_ENVIRONMENT}.json` (optional, for example
   `appsettings.Development.json`; ignored by Git)
3. .NET user secrets (recommended for local secrets)
4. Environment variables
5. Command-line arguments, for example `--AZDO_PROJECT_ID <id>`

Setting names are the same in every source. Empty values are treated as
unset. Keep `AZDO_ACCESS_TOKEN` and `GHAS_FUNCTION_KEY` out of
`appsettings.json`; use user secrets or environment variables:

```powershell
dotnet user-secrets set AZDO_ACCESS_TOKEN '<pat-or-oauth-token>' --project .\src\Ghas.Sentinel.Backfill
dotnet user-secrets set GHAS_FUNCTION_KEY '<dedicated-function-key>' --project .\src\Ghas.Sentinel.Backfill
```

Alternatively, set the required values in the current PowerShell session, then
run the app from the repository root:

```powershell
$env:AZDO_ORG_URL = 'https://dev.azure.com/<organization>'
$env:AZDO_PROJECT_ID = '<project-id>'
$env:AZDO_ACCESS_TOKEN = '<pat-or-oauth-token>'
$env:GHAS_WEBHOOK_URL = 'https://<function-app>.azurewebsites.net/api/ghas/events'
$env:GHAS_FUNCTION_KEY = '<dedicated-function-key>'

dotnet run --project .\src\Ghas.Sentinel.Backfill
```

The Function key must not be added to the URL or committed to source control.
Set `GHAS_INGESTION_MODE=ServiceBus` to use the compatibility path instead:

```powershell
$env:GHAS_INGESTION_MODE = 'ServiceBus'
$env:SERVICEBUS_FULLY_QUALIFIED_NAMESPACE = '<namespace>.servicebus.windows.net'
$env:SERVICEBUS_QUEUE_NAME = 'ghas'
dotnet run --project .\src\Ghas.Sentinel.Backfill
```

The app uses `Basic` authentication by default, which is appropriate for a
personal access token. Set `AZDO_AUTH_SCHEME` to `Bearer` when using an OAuth
token.

| Setting | Required | Default | Description |
| --- | --- | --- | --- |
| `AZDO_ORG_URL` | Yes | — | Azure DevOps Services organization URL, in the form `https://dev.azure.com/<organization>`. |
| `AZDO_PROJECT_ID` | Yes | — | Azure DevOps project ID or name. |
| `AZDO_ACCESS_TOKEN` | Yes | — | Token used to query Azure DevOps. |
| `GHAS_INGESTION_MODE` | No | `Http` | `Http` posts to the Function webhook; `ServiceBus` selects direct queue publishing. |
| `GHAS_WEBHOOK_URL` | HTTP mode | — | HTTPS endpoint for `ReceiveGhasAlert`, without a key in the query string. |
| `GHAS_FUNCTION_KEY` | HTTP mode | — | Dedicated Function key sent in the `x-functions-key` header. |
| `SERVICEBUS_FULLY_QUALIFIED_NAMESPACE` | ServiceBus mode | — | Service Bus namespace hostname, such as `example.servicebus.windows.net`. |
| `SERVICEBUS_QUEUE_NAME` | No | `ghas` | Queue for direct Service Bus mode. |
| `AZDO_AUTH_SCHEME` | No | `Basic` | `Basic` for a PAT or `Bearer` for an OAuth token. |
| `AZDO_PROJECT_NAME` | No | Value of `AZDO_PROJECT_ID` | Project name written to the event envelope. |
| `GHAS_INCLUDE_LOCATIONS` | No | `false` | Set to `true` to include physical and logical alert locations. |

Authenticate to Azure before running, for example with `az login --tenant <tenant-id>`, so
`DefaultAzureCredential` can obtain credentials when using Service Bus mode.
Avoid committing tokens, Function keys, or setting them in scripts checked
into source control.

## Published events

The app publishes JSON events with content type `application/json`. Each event
uses a deterministic initial-load event ID; `ReceiveGhasAlert` uses that ID as
the Service Bus message ID, and direct Service Bus mode uses it directly.
Alert data is restricted to an allowlist; secret values and
additional-information messages are not included. Physical and logical
locations are omitted unless `GHAS_INCLUDE_LOCATIONS=true`.

The command prints the number of active alerts published and repositories
processed when it completes. HTTP mode treats `202 Accepted` as successfully
queued and retries transient failures up to three times after the first
attempt; permanent HTTP failures stop the run. Azure DevOps reads are retried
the same way on 408, 429 and 5xx (honouring `Retry-After`), and Ctrl+C cancels
the run cleanly. Service Bus mode uses the SDK's
send operation. If any request or send ultimately fails, the process exits
with an exception; already queued alerts are not rolled back. Deterministic
event IDs make reruns identifiable and support downstream deduplication.

For the complete solution setup and operations guide, see the
[repository README](../../README.md#backfill-active-alerts).
