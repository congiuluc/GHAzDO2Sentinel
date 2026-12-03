using System.Net;
using System.Runtime.CompilerServices;
using System.Text.Json;

namespace Ghas.Sentinel.Backfill;

public sealed class AzureDevOpsReader
{
    private const int MaxAttempts = 4;
    private readonly HttpClient _httpClient;
    private readonly string _organizationUrl;
    private readonly string _organization;
    private readonly Func<TimeSpan, CancellationToken, Task> _delayAsync;

    public AzureDevOpsReader(
        HttpClient httpClient,
        string organizationUrl,
        string organization,
        Func<TimeSpan, CancellationToken, Task>? delayAsync = null)
    {
        _httpClient = httpClient;
        _organizationUrl = organizationUrl.TrimEnd('/');
        _organization = organization;
        _delayAsync = delayAsync ?? Task.Delay;
    }

    /// <summary>
    /// Returns enabled repositories that have Code Security or Secret Protection turned on.
    /// Repositories without Advanced Security have no alerts and would fail the alerts API.
    /// </summary>
    public async Task<IReadOnlyList<string>> GetGhasRepositoriesAsync(
        string projectId,
        CancellationToken cancellationToken = default)
    {
        var enabled = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        using (var enablement = await GetJsonAsync(
                   $"https://advsec.dev.azure.com/{Uri.EscapeDataString(_organization)}/{Uri.EscapeDataString(projectId)}/_apis/management/enablement?api-version=7.2-preview.3",
                   "reading Advanced Security enablement",
                   cancellationToken).ConfigureAwait(false))
        {
            if (!enablement.Document.RootElement.TryGetProperty("reposEnablementStatus", out var statuses) ||
                statuses.ValueKind != JsonValueKind.Array)
            {
                throw new InvalidDataException("Azure DevOps returned no repository enablement statuses.");
            }

            foreach (var status in statuses.EnumerateArray())
            {
                if (status.TryGetProperty("repositoryId", out var id) && id.GetString() is { Length: > 0 } repositoryId &&
                    (IsEnabled(status, "codeSecurityFeatures", "codeSecurityEnabled") ||
                     IsEnabled(status, "secretProtectionFeatures", "secretProtectionEnabled")))
                {
                    enabled.Add(repositoryId);
                }
            }
        }

        using var repositories = await GetJsonAsync(
            $"{_organizationUrl}/{Uri.EscapeDataString(projectId)}/_apis/git/repositories?api-version=7.1",
            "listing project repositories",
            cancellationToken).ConfigureAwait(false);
        var result = new List<string>();
        foreach (var repository in repositories.Document.RootElement.GetProperty("value").EnumerateArray())
        {
            var isDisabled = repository.TryGetProperty("isDisabled", out var disabled) &&
                             disabled.ValueKind == JsonValueKind.True;
            if (!isDisabled &&
                repository.TryGetProperty("id", out var id) && id.GetString() is { Length: > 0 } repositoryId &&
                enabled.Contains(repositoryId))
            {
                result.Add(repositoryId);
            }
        }

        return result;
    }

    public async IAsyncEnumerable<JsonElement> GetActiveAlertsAsync(
        string projectId,
        string repositoryId,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        string? continuationToken = null;
        do
        {
            var query = "criteria.states=Active&criteria.onlyDefaultBranch=false&top=1000&api-version=7.2-preview.1";
            if (!string.IsNullOrEmpty(continuationToken))
            {
                query += $"&continuationToken={Uri.EscapeDataString(continuationToken)}";
            }

            using var page = await GetJsonAsync(
                $"https://advsec.dev.azure.com/{Uri.EscapeDataString(_organization)}/{Uri.EscapeDataString(projectId)}/_apis/alert/repositories/{Uri.EscapeDataString(repositoryId)}/alerts?{query}",
                $"listing alerts for repository {repositoryId}",
                cancellationToken).ConfigureAwait(false);
            var alerts = page.Document.RootElement.GetProperty("value")
                .EnumerateArray()
                .Select(alert => alert.Clone())
                .ToArray();

            foreach (var alert in alerts)
            {
                if (alert.TryGetProperty("state", out var state) &&
                    string.Equals(state.GetString(), "Active", StringComparison.OrdinalIgnoreCase))
                {
                    yield return alert;
                }
            }

            continuationToken = page.ContinuationToken;
            if (continuationToken is not null && !seen.Add(continuationToken))
            {
                throw new InvalidDataException("Azure DevOps repeated an alert continuation token.");
            }
        } while (!string.IsNullOrWhiteSpace(continuationToken));
    }

    private async Task<JsonPage> GetJsonAsync(string url, string operation, CancellationToken cancellationToken)
    {
        for (var attempt = 1; ; attempt++)
        {
            using var response = await _httpClient.GetAsync(url, cancellationToken).ConfigureAwait(false);
            if (response.IsSuccessStatusCode)
            {
                var continuation = response.Headers.TryGetValues("x-ms-continuationtoken", out var values)
                    ? values.FirstOrDefault()
                    : null;
                await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
                var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken)
                    .ConfigureAwait(false);
                return new JsonPage(document, continuation);
            }

            if (!IsTransient(response.StatusCode) || attempt == MaxAttempts)
            {
                throw new HttpRequestException(
                    $"Azure DevOps returned HTTP {(int)response.StatusCode} while {operation}.",
                    null,
                    response.StatusCode);
            }

            var retryAfter = response.Headers.RetryAfter?.Delta;
            var delay = retryAfter is { } requested
                ? TimeSpan.FromSeconds(Math.Clamp(requested.TotalSeconds, 0, 60))
                : TimeSpan.FromSeconds(Math.Pow(2, attempt - 1));
            await _delayAsync(delay, cancellationToken).ConfigureAwait(false);
        }
    }

    private static bool IsTransient(HttpStatusCode statusCode) =>
        statusCode is HttpStatusCode.RequestTimeout or HttpStatusCode.TooManyRequests ||
        (int)statusCode >= 500;

    private static bool IsEnabled(JsonElement status, string group, string flag) =>
        status.TryGetProperty(group, out var features) &&
        features.ValueKind == JsonValueKind.Object &&
        features.TryGetProperty(flag, out var value) &&
        value.ValueKind == JsonValueKind.True;

    private sealed record JsonPage(JsonDocument Document, string? ContinuationToken) : IDisposable
    {
        public void Dispose() => Document.Dispose();
    }
}
