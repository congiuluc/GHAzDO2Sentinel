using System.Net;
using Ghas.Sentinel.Backfill;

namespace Ghas.Sentinel.Tests;

public sealed class AzureDevOpsReaderTests
{
    private const string EnablementJson = """
        {"reposEnablementStatus":[
          {"repositoryId":"repo-code","codeSecurityFeatures":{"codeSecurityEnabled":true}},
          {"repositoryId":"repo-secret","secretProtectionFeatures":{"secretProtectionEnabled":true}},
          {"repositoryId":"repo-disabled","codeSecurityFeatures":{"codeSecurityEnabled":true}},
          {"repositoryId":"repo-off","codeSecurityFeatures":{"codeSecurityEnabled":false},"secretProtectionFeatures":{"secretProtectionEnabled":false}}
        ]}
        """;

    private const string RepositoriesJson = """
        {"value":[
          {"id":"repo-code"},
          {"id":"repo-secret","isDisabled":false},
          {"id":"repo-disabled","isDisabled":true},
          {"id":"repo-off"}
        ]}
        """;

    [Fact]
    public async Task GetTargetRepositoriesAsync_TraversesAllProjectPagesAndKeepsProjectMetadata()
    {
        using var client = new HttpClient(new StubHandler(request =>
        {
            var uri = request.RequestUri!;
            return (uri.AbsolutePath, uri.Query) switch
            {
                ("/org/_apis/projects", "?api-version=7.1") =>
                    ProjectPage("""{"value":[{"id":"first","name":"First"},{"id":"empty","name":"Empty"}]}""", "100"),
                ("/org/_apis/projects", "?api-version=7.1&continuationToken=100") =>
                    Json("""{"value":[{"id":"last","name":"Last"}]}"""),
                ("/org/first/_apis/management/enablement" or "/org/last/_apis/management/enablement", _) =>
                    Json(EnablementJson),
                ("/org/first/_apis/git/repositories", _) => Json(RepositoriesJson),
                ("/org/empty/_apis/management/enablement", _) => Json("""{"reposEnablementStatus":[]}"""),
                ("/org/empty/_apis/git/repositories", _) => Json("""{"value":[]}"""),
                ("/org/last/_apis/git/repositories", _) => Json("""{"value":[{"id":"repo-secret"}]}"""),
                _ => throw new InvalidOperationException($"Unexpected request: {uri}")
            };
        }));
        var reader = CreateReader(client);

        var targets = await reader.GetTargetRepositoriesAsync(null, "Ignored", null).ToListAsync();

        Assert.Equal(
            [("first", "First", "repo-code"), ("first", "First", "repo-secret"), ("last", "Last", "repo-secret")],
            targets);
    }

    [Theory]
    [InlineData(null, null, "repo-code,repo-secret")]
    [InlineData("REPO-SECRET", "Project One", "repo-secret")]
    public async Task GetTargetRepositoriesAsync_RestrictsScopeWhenProjectIsProvided(
        string? repositoryId, string? projectName, string expectedIds)
    {
        using var client = new HttpClient(new StubHandler(request => request.RequestUri!.AbsolutePath switch
        {
            "/org/project-1/_apis/management/enablement" => Json(EnablementJson),
            "/org/project-1/_apis/git/repositories" => Json(RepositoriesJson),
            _ => throw new InvalidOperationException($"Unexpected request: {request.RequestUri}")
        }));
        var reader = CreateReader(client);

        var targets = await reader.GetTargetRepositoriesAsync("project-1", projectName, repositoryId).ToListAsync();

        Assert.Equal(expectedIds.Split(',').Select(id => ("project-1", projectName ?? "project-1", id)), targets);
    }

    [Theory]
    [InlineData(null, "repo-code", "AZDO_PROJECT_ID")]
    [InlineData("project-1", "repo-disabled", "repo-disabled")]
    public async Task GetTargetRepositoriesAsync_RejectsInvalidRepositoryScope(
        string? projectId, string repositoryId, string expectedMessage)
    {
        using var client = new HttpClient(new StubHandler(request => request.RequestUri!.AbsolutePath switch
        {
            "/org/project-1/_apis/management/enablement" => Json(EnablementJson),
            "/org/project-1/_apis/git/repositories" => Json(RepositoriesJson),
            _ => throw new InvalidOperationException($"Unexpected request: {request.RequestUri}")
        }));
        var reader = CreateReader(client);

        var exception = await Assert.ThrowsAsync<InvalidOperationException>(async () =>
            await reader.GetTargetRepositoriesAsync(projectId, null, repositoryId).ToListAsync());

        Assert.Contains(expectedMessage, exception.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task GetTargetRepositoriesAsync_RejectsRepeatedProjectContinuationToken()
    {
        var calls = 0;
        using var client = new HttpClient(new StubHandler(_ => ++calls <= 2
            ? ProjectPage("""{"value":[]}""", "100")
            : throw new InvalidOperationException("Unexpected retry of a repeated continuation token.")));
        var reader = CreateReader(client);

        var exception = await Assert.ThrowsAsync<InvalidDataException>(async () =>
            await reader.GetTargetRepositoriesAsync(null, null, null).ToListAsync());

        Assert.Contains("project continuation token", exception.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task GetGhasRepositoriesAsync_ReturnsOnlyEnabledAdvancedSecurityRepositories()
    {
        using var client = new HttpClient(new StubHandler(request => Json(
            request.RequestUri!.Host == "advsec.dev.azure.com" ? EnablementJson : RepositoriesJson)));
        var reader = CreateReader(client);

        var repositories = await reader.GetGhasRepositoriesAsync("project-1");

        Assert.Equal(["repo-code", "repo-secret"], repositories);
    }

    [Fact]
    public async Task GetGhasRepositoriesAsync_RetriesThrottledRequestsAndHonorsRetryAfter()
    {
        var calls = 0;
        var delays = new List<TimeSpan>();
        using var client = new HttpClient(new StubHandler(request =>
        {
            if (request.RequestUri!.Host == "advsec.dev.azure.com" && calls++ == 0)
            {
                var throttled = new HttpResponseMessage(HttpStatusCode.TooManyRequests);
                throttled.Headers.RetryAfter = new System.Net.Http.Headers.RetryConditionHeaderValue(TimeSpan.FromSeconds(7));
                return throttled;
            }

            return Json(request.RequestUri!.Host == "advsec.dev.azure.com" ? EnablementJson : RepositoriesJson);
        }));
        var reader = new AzureDevOpsReader(client, "https://dev.azure.com/org", "org", (delay, _) =>
        {
            delays.Add(delay);
            return Task.CompletedTask;
        });

        var repositories = await reader.GetGhasRepositoriesAsync("project-1");

        Assert.Equal(2, repositories.Count);
        Assert.Equal([TimeSpan.FromSeconds(7)], delays);
    }

    [Fact]
    public async Task GetGhasRepositoriesAsync_DoesNotRetryPermanentFailures()
    {
        var calls = 0;
        using var client = new HttpClient(new StubHandler(_ =>
        {
            calls++;
            return new HttpResponseMessage(HttpStatusCode.Forbidden);
        }));
        var reader = CreateReader(client);

        var exception = await Assert.ThrowsAsync<HttpRequestException>(
            () => reader.GetGhasRepositoriesAsync("project-1"));

        Assert.Equal(HttpStatusCode.Forbidden, exception.StatusCode);
        Assert.Equal(1, calls);
    }

    [Fact]
    public async Task GetActiveAlertsAsync_FollowsContinuationAndFiltersInactiveAlerts()
    {
        var urls = new List<string>();
        using var client = new HttpClient(new StubHandler(request =>
        {
            urls.Add(request.RequestUri!.Query);
            if (!request.RequestUri.Query.Contains("continuationToken", StringComparison.Ordinal))
            {
                var first = Json("""{"value":[{"alertId":1,"state":"Active"},{"alertId":2,"state":"Fixed"}]}""");
                first.Headers.Add("x-ms-continuationtoken", "next");
                return first;
            }

            return Json("""{"value":[{"alertId":3,"state":"active"}]}""");
        }));
        var reader = CreateReader(client);

        var alertIds = new List<int>();
        await foreach (var alert in reader.GetActiveAlertsAsync("project-1", "repo-1"))
        {
            alertIds.Add(alert.GetProperty("alertId").GetInt32());
        }

        Assert.Equal([1, 3], alertIds);
        Assert.Equal(2, urls.Count);
        Assert.Contains("continuationToken=next", urls[1], StringComparison.Ordinal);
    }

    [Fact]
    public async Task GetActiveAlertsAsync_RejectsRepeatedContinuationToken()
    {
        using var client = new HttpClient(new StubHandler(_ =>
        {
            var page = Json("""{"value":[]}""");
            page.Headers.Add("x-ms-continuationtoken", "same");
            return page;
        }));
        var reader = CreateReader(client);

        await Assert.ThrowsAsync<InvalidDataException>(async () =>
        {
            await foreach (var _ in reader.GetActiveAlertsAsync("project-1", "repo-1"))
            {
            }
        });
    }

    private static AzureDevOpsReader CreateReader(HttpClient client) =>
        new(client, "https://dev.azure.com/org", "org", (_, _) => Task.CompletedTask);

    private static HttpResponseMessage Json(string body) =>
        new(HttpStatusCode.OK) { Content = new StringContent(body, System.Text.Encoding.UTF8, "application/json") };

    private static HttpResponseMessage ProjectPage(string body, string continuationToken)
    {
        var response = Json(body);
        response.Headers.Add("x-ms-continuationtoken", continuationToken);
        return response;
    }

    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) => Task.FromResult(respond(request));
    }
}
