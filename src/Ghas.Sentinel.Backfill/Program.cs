using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Azure.Identity;
using Azure.Messaging.ServiceBus;
using Ghas.Sentinel.Backfill;
using Ghas.Sentinel.Core;
using Microsoft.Extensions.Configuration;

if (args.Any(arg => arg is "--help" or "-h"))
{
    Console.WriteLine("""
        GHAS Sentinel Backfill - import active Azure DevOps Advanced Security alerts into Microsoft Sentinel.

        Usage:
          Ghas.Sentinel.Backfill.exe --help (or -h)
          Ghas.Sentinel.Backfill.exe [--SETTING VALUE ...]

        Scope:
          Neither selector set   All eligible repositories in projects visible to the token.
          AZDO_PROJECT_ID        All eligible repositories in the specified project (ID or name).
          AZDO_REPOSITORY_ID     One eligible Git repository (ID); requires AZDO_PROJECT_ID.

        Required Azure DevOps settings:
          AZDO_ORG_URL           Organization URL: https://dev.azure.com/<organization>.
          AZDO_ACCESS_TOKEN      PAT or Microsoft Entra access token.

        Ingestion settings:
          GHAS_INGESTION_MODE                  Http (default) or ServiceBus.
          GHAS_WEBHOOK_URL                     Required in Http mode; HTTPS ReceiveGhasAlert endpoint.
          GHAS_FUNCTION_KEY                    Required in Http mode; dedicated Function key.
          SERVICEBUS_FULLY_QUALIFIED_NAMESPACE Required in ServiceBus mode; namespace hostname.
          SERVICEBUS_QUEUE_NAME                Service Bus queue name (default: ghas).

        Other settings:
          AZDO_AUTH_SCHEME         Basic for a PAT (default) or Bearer for a Microsoft Entra access token.
          AZDO_PROJECT_NAME       Optional project name for a single-project run.
          GHAS_INCLUDE_LOCATIONS   Include alert locations (default: false).

        Example: Ghas.Sentinel.Backfill.exe --AZDO_PROJECT_ID <project-id>

        Configuration precedence (lowest to highest): appsettings.json,
        appsettings.<DOTNET_ENVIRONMENT>.json, .NET user secrets, environment variables, command-line settings.
        Supply credentials through user secrets or environment variables, not command-line arguments.
        """);
    return;
}

// Later sources override earlier ones: appsettings.json < appsettings.{env}.json < user secrets < env vars < --KEY value.
var environmentName = Environment.GetEnvironmentVariable("DOTNET_ENVIRONMENT") ?? "Production";
var configuration = new ConfigurationBuilder()
    .SetBasePath(AppContext.BaseDirectory)
    .AddJsonFile("appsettings.json", optional: true)
    .AddJsonFile($"appsettings.{environmentName}.json", optional: true)
    .AddUserSecrets(typeof(AzureDevOpsReader).Assembly, optional: true)
    .AddEnvironmentVariables()
    .AddCommandLine(args)
    .Build();

var organizationUrl = RequiredSetting("AZDO_ORG_URL").TrimEnd('/');
var projectId = OptionalSetting("AZDO_PROJECT_ID");
var repositoryId = OptionalSetting("AZDO_REPOSITORY_ID");
var accessToken = RequiredSetting("AZDO_ACCESS_TOKEN");
var ingestionMode = OptionalSetting("GHAS_INGESTION_MODE") ?? "Http";
var queueName = OptionalSetting("SERVICEBUS_QUEUE_NAME") ?? "ghas";
var authScheme = OptionalSetting("AZDO_AUTH_SCHEME") ?? "Basic";
var includeLocations = string.Equals(
    OptionalSetting("GHAS_INCLUDE_LOCATIONS"),
    "true",
    StringComparison.OrdinalIgnoreCase);

if (!ingestionMode.Equals("Http", StringComparison.OrdinalIgnoreCase) &&
    !ingestionMode.Equals("ServiceBus", StringComparison.OrdinalIgnoreCase))
{
    throw new InvalidOperationException("GHAS_INGESTION_MODE must be either Http or ServiceBus.");
}

if (authScheme is not ("Basic" or "Bearer"))
{
    throw new InvalidOperationException("AZDO_AUTH_SCHEME must be either Basic or Bearer.");
}

using var webhookHttpClient = ingestionMode.Equals("Http", StringComparison.OrdinalIgnoreCase)
    ? new HttpClient(
        new HttpClientHandler { AllowAutoRedirect = false })
        { Timeout = TimeSpan.FromSeconds(30) }
    : null;
BackfillWebhookPublisher? webhookPublisher = null;
if (webhookHttpClient is not null)
{
    var webhookUrl = RequiredSetting("GHAS_WEBHOOK_URL");
    if (!Uri.TryCreate(webhookUrl, UriKind.Absolute, out var webhookEndpoint))
    {
        throw new InvalidOperationException("GHAS_WEBHOOK_URL must be an absolute HTTPS ReceiveGhasAlert endpoint.");
    }

    webhookPublisher = new BackfillWebhookPublisher(
        webhookHttpClient,
        webhookEndpoint,
        RequiredSetting("GHAS_FUNCTION_KEY"));
}

await using var serviceBusClient = ingestionMode.Equals("ServiceBus", StringComparison.OrdinalIgnoreCase)
    ? new ServiceBusClient(
        RequiredSetting("SERVICEBUS_FULLY_QUALIFIED_NAMESPACE"),
        new DefaultAzureCredential())
    : null;
await using var sender = serviceBusClient?.CreateSender(queueName);

var organization = GetOrganizationName(organizationUrl);
var projectName = OptionalSetting("AZDO_PROJECT_NAME");
using var httpClient = new HttpClient();
httpClient.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue(
    authScheme,
    authScheme == "Basic"
        ? Convert.ToBase64String(Encoding.ASCII.GetBytes($":{accessToken}"))
        : accessToken);
httpClient.DefaultRequestHeaders.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));

using var cancellation = new CancellationTokenSource();
Console.CancelKeyPress += (_, eventArgs) =>
{
    eventArgs.Cancel = true;
    cancellation.Cancel();
};
var cancellationToken = cancellation.Token;

var reader = new AzureDevOpsReader(httpClient, organizationUrl, organization);
var repositoryCount = 0;
var alertCount = 0;

await foreach (var target in reader.GetTargetRepositoriesAsync(projectId, projectName, repositoryId, cancellationToken))
{
    repositoryCount++;
    await foreach (var alert in reader.GetActiveAlertsAsync(target.ProjectId, target.RepositoryId, cancellationToken))
    {
        var envelope = InitialLoadEnvelopeFactory.Create(
            alert,
            organizationUrl,
            target.ProjectId,
            target.ProjectName,
            target.RepositoryId,
            includeLocations);
        using var envelopeDocument = JsonDocument.Parse(envelope);
        var eventId = envelopeDocument.RootElement.GetProperty("id").GetString()
            ?? throw new InvalidDataException("Generated initial-load event is missing its id.");

        if (webhookPublisher is not null)
        {
            await webhookPublisher.PublishAsync(envelope, eventId, cancellationToken);
        }
        else if (sender is not null)
        {
            var message = new ServiceBusMessage(BinaryData.FromString(envelope))
            {
                MessageId = eventId,
                ContentType = "application/json"
            };
            await sender.SendMessageAsync(message, cancellationToken);
        }
        else
        {
            throw new InvalidOperationException("No GHAS event publisher was configured.");
        }

        alertCount++;
    }
}

var scope = projectId is null ? $"organization {organization}" : $"project {projectName ?? projectId}";
Console.WriteLine(
    $"Published {alertCount} active alerts from {repositoryCount} Advanced Security-enabled repositories in {scope}.");

string? OptionalSetting(string name) =>
    configuration[name] is { Length: > 0 } value ? value : null;

string RequiredSetting(string name) =>
    OptionalSetting(name)
        ?? throw new InvalidOperationException(
            $"Required setting {name} is not set. Provide it in appsettings.json, user secrets, an environment variable or --{name}.");

static string GetOrganizationName(string organizationUrl)
{
    if (!Uri.TryCreate(organizationUrl, UriKind.Absolute, out var uri) ||
        !uri.Host.Equals("dev.azure.com", StringComparison.OrdinalIgnoreCase))
    {
        throw new InvalidOperationException(
            "AZDO_ORG_URL must use the Azure DevOps Services URL format https://dev.azure.com/{organization}.");
    }

    return uri.AbsolutePath.Trim('/').Split('/', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault()
        ?? throw new InvalidOperationException("AZDO_ORG_URL must include an organization name.");
}
