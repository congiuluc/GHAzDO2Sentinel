# GHAS active-alert backfill

This .NET 10 console app imports active GitHub Advanced Security alerts from an
Azure DevOps organization, project, or repository into the Sentinel ingestion
pipeline. It skips disabled repositories and repositories without Code Security
or Secret Protection, retrieves alerts for each eligible repository, and posts
initial-load events to the Function webhook by default. Closed and dismissed
alerts are not imported.

The `ReceiveGhasAlert` Function validates and enqueues the same event envelope
used by live service hooks; `ProcessGhasAlert` then consumes it as usual.
Direct-to-Service-Bus publishing remains available by explicitly selecting
`GHAS_INGESTION_MODE=ServiceBus`.

## Run the Windows release

Download `Ghas.Sentinel.Backfill.exe` from
[GitHub Releases](https://github.com/congiuluc/GHAzDO2Sentinel/releases).
The Windows x64 executable is self-contained; it does not need the .NET SDK
or a separate runtime. To view usage without credentials:

```powershell
.\Ghas.Sentinel.Backfill.exe --help
```

After configuring the settings below, run `.\Ghas.Sentinel.Backfill.exe` from
the download directory. The `dotnet run` examples are for running from source.
From the repository root, use
`dotnet run --project .\src\Ghas.Sentinel.Backfill -- --help` for the same help.

## Prerequisites

- .NET 10 SDK if running from source or configuring .NET user secrets
- An Azure DevOps credential with the permissions listed below: a personal
  access token (PAT) or a Microsoft Entra access token
- Network access to Azure DevOps and the HTTPS Function endpoint
- A dedicated Function key for `ReceiveGhasAlert`, provided separately from the
  URL and sent in the `x-functions-key` header

Direct Service Bus mode additionally requires an Azure identity available
through `DefaultAzureCredential` with **Azure Service Bus Data Sender** on the
queue, and network access to the namespace. For a private namespace, run that
mode from a network-connected host.

## Create an Azure DevOps PAT

1. Sign in at `https://dev.azure.com/<organization>` with an account that can
   read the target repositories and view their Advanced Security alerts.
2. Open **User settings > Personal access tokens**, then select **New Token**.
3. Enter a name such as `GHAS Sentinel backfill`, select only the target
   organization, and choose the shortest expiration that covers the run.
4. Under **Scopes**, select **Custom defined**. Use **Show all scopes** if
   needed, and select only the required read scopes:

   | PAT scope | Required for | Purpose |
   | --- | --- | --- |
   | **Code > Read** (`vso.code`) | All runs | List Git repositories. |
   | **Advanced Security > Read** (`vso.advsec`) | All runs | Read repository enablement and active alerts. |
   | **Project and Team > Read** (`vso.project`) | Organization-wide runs | Discover projects. |

5. Select **Create** and copy the PAT immediately. Azure DevOps shows it only
   once. Provide it as `AZDO_ACCESS_TOKEN` using one of the methods below;
   keep `AZDO_AUTH_SCHEME` at its default, `Basic`.

PAT scopes do not grant permissions the account does not already have.
Organization-wide runs can only discover projects visible to that account.
If a required scope is unavailable or PAT creation is blocked, check your
organization's policy with an administrator rather than using a full-access
token. Revoke a one-time PAT after use. See Microsoft's
[PAT documentation](https://learn.microsoft.com/en-us/azure/devops/organizations/accounts/use-personal-access-tokens-to-authenticate?view=azure-devops#create-a-pat).
For unattended automation, prefer a Microsoft Entra access token with
`AZDO_AUTH_SCHEME=Bearer` instead of a PAT.

## Configure and run

For a guided HTTP first load scoped to one project, see the [backfill notebook](../../setup/BACKFILL.ipynb) (Italian).

With both scope settings unset, the app processes all eligible repositories in
every project visible to the token. Set `AZDO_PROJECT_ID` to process all eligible
repositories in one project. Set both `AZDO_PROJECT_ID` and `AZDO_REPOSITORY_ID`
to process one repository. A repository ID without a project, or a repository
that is not eligible in the specified project, stops the run with an error.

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
run the app from the repository root. The masked prompts require PowerShell
7.2 or later:

```powershell
$env:AZDO_ORG_URL = 'https://dev.azure.com/<organization>'
$env:AZDO_ACCESS_TOKEN = Read-Host 'Azure DevOps PAT or access token' -MaskInput
$env:GHAS_WEBHOOK_URL = 'https://<function-app>.azurewebsites.net/api/ghas/events'
$env:GHAS_FUNCTION_KEY = Read-Host 'ReceiveGhasAlert Function key' -MaskInput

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
| `AZDO_PROJECT_ID` | With `AZDO_REPOSITORY_ID` | — | Azure DevOps project ID or name. Omit both scope settings for organization-wide discovery. |
| `AZDO_REPOSITORY_ID` | No | — | Azure DevOps Git repository ID. Omit to process all eligible repositories in scope. |
| `AZDO_ACCESS_TOKEN` | Yes | — | Token used to query Azure DevOps. |
| `GHAS_INGESTION_MODE` | No | `Http` | `Http` posts to the Function webhook; `ServiceBus` selects direct queue publishing. |
| `GHAS_WEBHOOK_URL` | HTTP mode | — | HTTPS endpoint for `ReceiveGhasAlert`, without a key in the query string. |
| `GHAS_FUNCTION_KEY` | HTTP mode | — | Dedicated Function key sent in the `x-functions-key` header. |
| `SERVICEBUS_FULLY_QUALIFIED_NAMESPACE` | ServiceBus mode | — | Service Bus namespace hostname, such as `example.servicebus.windows.net`. |
| `SERVICEBUS_QUEUE_NAME` | No | `ghas` | Queue for direct Service Bus mode. |
| `AZDO_AUTH_SCHEME` | No | `Basic` | `Basic` for a PAT or `Bearer` for an OAuth token. |
| `AZDO_PROJECT_NAME` | No | Value of `AZDO_PROJECT_ID` for a single project | Project name written to the event envelope for a single-project run. Organization-wide runs use each project's discovered name. |
| `GHAS_INCLUDE_LOCATIONS` | No | `false` | Set to `true` to include physical and logical alert locations. |

Authenticate to Azure before running, for example with `az login --tenant <tenant-id>`, so
`DefaultAzureCredential` can obtain credentials when using Service Bus mode.
Avoid committing tokens, Function keys, or setting them in scripts checked
into source control. When finished, clear credentials set with the prompts:
`Remove-Item Env:AZDO_ACCESS_TOKEN, Env:GHAS_FUNCTION_KEY`.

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

## Publish a GitHub release

Push a new version tag such as `v0.0.1` on a commit containing the
[release workflow](../../.github/workflows/backfill-release.yml):

```powershell
git tag v0.0.1
git push origin v0.0.1
```

The workflow builds `Ghas.Sentinel.Backfill.exe` for Windows x64, verifies
that it can show help on its own, and uploads it to a GitHub Release for
the tag. It does not deploy Azure resources or run a backfill.

For the complete solution setup and operations guide, see the
[repository README](../../README.md#backfill-active-alerts).
