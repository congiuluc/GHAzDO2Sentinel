# GHAS active-alert backfill

This .NET 10 console app imports active GitHub Advanced Security alerts from one
Azure DevOps project into the project's Sentinel ingestion pipeline. It lists
the project's repositories, retrieves alerts for each repository, and publishes
initial-load events to an Azure Service Bus queue. Closed and dismissed alerts
are not imported.

Live alert events now enter through the `ReceiveGhasAlert` HTTP webhook. Backfill
continues sending directly to the same queue and uses the existing
`ProcessGhasAlert` consumer; it does not call the webhook or need a Function key.

## Prerequisites

- .NET 10 SDK
- An Azure DevOps token with permission to list project repositories and read
  Advanced Security alerts
- An Azure identity available through `DefaultAzureCredential` with the
  **Azure Service Bus Data Sender** role on the target queue
- Network access to Azure DevOps and the Service Bus namespace; for a private
  namespace, run the app from a network-connected host

## Configure and run

Set the required values in the current PowerShell session, then run the app from
the repository root:

```powershell
$env:AZDO_ORG_URL = 'https://dev.azure.com/<organization>'
$env:AZDO_PROJECT_ID = '<project-id>'
$env:AZDO_ACCESS_TOKEN = '<pat-or-oauth-token>'
$env:SERVICEBUS_FULLY_QUALIFIED_NAMESPACE = '<namespace>.servicebus.windows.net'
$env:SERVICEBUS_QUEUE_NAME = 'ghas'

dotnet run --project .\src\Ghas.Sentinel.Backfill
```

The app uses `Basic` authentication by default, which is appropriate for a
personal access token. Set `AZDO_AUTH_SCHEME` to `Bearer` when using an OAuth
token.

| Environment variable | Required | Default | Description |
| --- | --- | --- | --- |
| `AZDO_ORG_URL` | Yes | — | Azure DevOps Services organization URL, in the form `https://dev.azure.com/<organization>`. |
| `AZDO_PROJECT_ID` | Yes | — | Azure DevOps project ID or name. |
| `AZDO_ACCESS_TOKEN` | Yes | — | Token used to query Azure DevOps. |
| `SERVICEBUS_FULLY_QUALIFIED_NAMESPACE` | Yes | — | Service Bus namespace hostname, such as `example.servicebus.windows.net`. |
| `SERVICEBUS_QUEUE_NAME` | No | `GHAS` | Queue to which initial-load events are sent. |
| `AZDO_AUTH_SCHEME` | No | `Basic` | `Basic` for a PAT or `Bearer` for an OAuth token. |
| `AZDO_PROJECT_NAME` | No | Value of `AZDO_PROJECT_ID` | Project name written to the event envelope. |
| `GHAS_INCLUDE_LOCATIONS` | No | `false` | Set to `true` to include physical and logical alert locations. |

Authenticate to Azure before running, for example with `az login`, so
`DefaultAzureCredential` can obtain credentials. Avoid committing tokens or
setting them in scripts checked into source control.

## Published events

The app publishes JSON messages with content type `application/json`. Each
message uses the deterministic initial-load event ID as its Service Bus message
ID, providing a stable identifier across reruns. Alert data
is restricted to an allowlist; secret values and additional-information
messages are not included. Physical and logical locations are omitted unless
`GHAS_INCLUDE_LOCATIONS=true`.

The command prints the number of active alerts published and repositories
processed when it completes. If an Azure DevOps request or Service Bus send
fails, the process exits with an exception; messages already sent are not
rolled back.

For the complete solution setup and operations guide, see the
[repository README](../../README.md#backfill-active-alerts).
