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

    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) => Task.FromResult(respond(request));
    }
}
