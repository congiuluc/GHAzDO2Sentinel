using System.Net;
using System.Net.Http.Headers;
using Ghas.Sentinel.Backfill;

namespace Ghas.Sentinel.Tests;

public sealed class BackfillWebhookPublisherTests
{
    [Fact]
    public async Task PublishAsync_PostsJsonWithFunctionKeyHeader()
    {
        string? requestUrl = null;
        HttpMethod? requestMethod = null;
        string? functionKey = null;
        string? requestBody = null;
        string? contentType = null;
        using var client = new HttpClient(new RecordingHandler(async (request, cancellationToken) =>
        {
            requestUrl = request.RequestUri!.ToString();
            requestMethod = request.Method;
            functionKey = request.Headers.GetValues("x-functions-key").Single();
            requestBody = await request.Content!.ReadAsStringAsync(cancellationToken);
            contentType = request.Content.Headers.ContentType!.MediaType;
            return new HttpResponseMessage(HttpStatusCode.Accepted);
        }));
        var publisher = CreatePublisher(client);

        await publisher.PublishAsync("""{"id":"initialload-1"}""", "initialload-1");

        Assert.Equal(HttpMethod.Post, requestMethod);
        Assert.Equal("https://example.test/api/ghas/events", requestUrl);
        Assert.Equal("secret-function-key", functionKey);
        Assert.Equal("""{"id":"initialload-1"}""", requestBody);
        Assert.Equal("application/json", contentType);
    }

    [Fact]
    public async Task PublishAsync_RetriesTransientResponsesAndHonorsRetryAfter()
    {
        var attempts = 0;
        var delays = new List<TimeSpan>();
        using var client = new HttpClient(new RecordingHandler((_, _) =>
        {
            attempts++;
            var response = new HttpResponseMessage(
                attempts == 1 ? HttpStatusCode.ServiceUnavailable : HttpStatusCode.Accepted);
            if (attempts == 1)
            {
                response.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.Zero);
            }

            return Task.FromResult(response);
        }));
        var publisher = CreatePublisher(
            client,
            (delay, _) =>
            {
                delays.Add(delay);
                return Task.CompletedTask;
            });

        await publisher.PublishAsync("""{"id":"initialload-1"}""", "initialload-1");

        Assert.Equal(2, attempts);
        Assert.Equal([TimeSpan.Zero], delays);
    }

    [Fact]
    public async Task PublishAsync_RetriesNetworkFailure()
    {
        var attempts = 0;
        var delayCount = 0;
        using var client = new HttpClient(new RecordingHandler((_, _) =>
        {
            attempts++;
            return attempts == 1
                ? Task.FromException<HttpResponseMessage>(new HttpRequestException("Connection unavailable."))
                : Task.FromResult(new HttpResponseMessage(HttpStatusCode.Accepted));
        }));
        var publisher = CreatePublisher(
            client,
            (_, _) =>
            {
                delayCount++;
                return Task.CompletedTask;
            });

        await publisher.PublishAsync("""{"id":"initialload-1"}""", "initialload-1");

        Assert.Equal(2, attempts);
        Assert.Equal(1, delayCount);
    }

    [Fact]
    public async Task PublishAsync_DoesNotRetryPermanentResponse()
    {
        var attempts = 0;
        using var client = new HttpClient(new RecordingHandler((_, _) =>
        {
            attempts++;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.BadRequest));
        }));
        var publisher = CreatePublisher(client);

        var exception = await Assert.ThrowsAsync<HttpRequestException>(() =>
            publisher.PublishAsync("""{"id":"initialload-1"}""", "initialload-1"));

        Assert.Equal(HttpStatusCode.BadRequest, exception.StatusCode);
        Assert.Equal(1, attempts);
    }

    [Fact]
    public async Task PublishAsync_StopsAfterFourTransientResponses()
    {
        var attempts = 0;
        using var client = new HttpClient(new RecordingHandler((_, _) =>
        {
            attempts++;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
        }));
        var publisher = CreatePublisher(client, (_, _) => Task.CompletedTask);

        var exception = await Assert.ThrowsAsync<HttpRequestException>(() =>
            publisher.PublishAsync("""{"id":"initialload-1"}""", "initialload-1"));

        Assert.Equal(HttpStatusCode.ServiceUnavailable, exception.StatusCode);
        Assert.Equal(4, attempts);
    }

    [Fact]
    public void Constructor_RejectsInsecureOrCredentialBearingEndpoints()
    {
        using var client = new HttpClient();

        Assert.Throws<ArgumentException>(() =>
            new BackfillWebhookPublisher(client, new Uri("http://example.test/api/ghas/events"), "key"));
        Assert.Throws<ArgumentException>(() =>
            new BackfillWebhookPublisher(client, new Uri("https://example.test/api/ghas/events?code=key"), "key"));
    }

    private static BackfillWebhookPublisher CreatePublisher(
        HttpClient client,
        Func<TimeSpan, CancellationToken, Task>? delayAsync = null) =>
        new(client, new Uri("https://example.test/api/ghas/events"), "secret-function-key", delayAsync);

    private sealed class RecordingHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> sendAsync) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            sendAsync(request, cancellationToken);
    }
}
