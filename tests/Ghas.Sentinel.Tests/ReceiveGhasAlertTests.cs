using System.Text;
using System.Text.Json;
using Azure.Messaging.ServiceBus;
using Ghas.Sentinel.Function;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Logging.Abstractions;

namespace Ghas.Sentinel.Tests;

public sealed class ReceiveGhasAlertTests
{
    [Theory]
    [InlineData("ms.vss-alerts.alert-created-event")]
    [InlineData("ms.vss-alerts.alert-state-changed-event")]
    [InlineData("ms.vss-alerts.alert-updated-event")]
    public async Task Run_QueuesOriginalEnvelopeWithStableMessageId(string eventType)
    {
        var sender = new RecordingSender();
        var function = CreateFunction(sender);
        var payload = CreateEvent(eventType);
        using var cancellation = new CancellationTokenSource();

        var result = await function.Run(CreateRequest(payload), cancellation.Token);

        Assert.IsType<AcceptedResult>(result);
        var message = Assert.Single(sender.Messages);
        Assert.Equal(payload, message.Body.ToString());
        Assert.Equal("event-1", message.MessageId);
        Assert.Equal("application/json", message.ContentType);
        Assert.Equal(cancellation.Token, sender.CancellationToken);
    }

    [Fact]
    public async Task Run_QueuesInitialLoadEnvelopeWithDeterministicMessageId()
    {
        const string payload =
            """{"id":"initialload-123","eventType":"ghas.initial-load","eventAction":"InitialLoad","resource":{"alertId":1,"repositoryUrl":"https://dev.azure.com/contoso/Security/_git/app","state":"Active"}}""";
        var sender = new RecordingSender();

        var result = await CreateFunction(sender).Run(CreateRequest(payload), CancellationToken.None);

        Assert.IsType<AcceptedResult>(result);
        var message = Assert.Single(sender.Messages);
        Assert.Equal(payload, message.Body.ToString());
        Assert.Equal("initialload-123", message.MessageId);
    }

    [Fact]
    public async Task Run_RejectsInitialLoadEventsThatAreNotActive()
    {
        const string activeEvent =
            """{"id":"initialload-123","eventType":"ghas.initial-load","eventAction":"InitialLoad","resource":{"alertId":1,"repositoryUrl":"https://dev.azure.com/contoso/Security/_git/app","state":"Active"}}""";
        var sender = new RecordingSender();
        var function = CreateFunction(sender);
        var invalidEvents = new[]
        {
            activeEvent.Replace("\"Active\"", "\"Dismissed\"", StringComparison.Ordinal),
            activeEvent.Replace("\"Active\"", "\"Fixed\"", StringComparison.Ordinal),
            activeEvent.Replace(",\"state\":\"Active\"", string.Empty, StringComparison.Ordinal),
            activeEvent.Replace("\"Active\"", "1", StringComparison.Ordinal)
        };

        foreach (var payload in invalidEvents)
        {
            AssertProblem(
                await function.Run(CreateRequest(payload), CancellationToken.None),
                StatusCodes.Status400BadRequest);
        }

        Assert.Empty(sender.Messages);
    }

    [Theory]
    [InlineData("")]
    [InlineData("{")]
    [InlineData("[]")]
    [InlineData("42")]
    [InlineData("""{"id":"event","eventType":"build.complete","resource":{}}""")]
    [InlineData("""{"id":"event","eventType":"ghas.initial-load","resource":{}}""")]
    [InlineData("""{"id":"event","eventType":42,"resource":{}}""")]
    [InlineData("""{"id":"event","eventType":"ms.vss-alerts.alert-created-event"}""")]
    [InlineData("""{"eventType":"ms.vss-alerts.alert-created-event","resource":{"alertId":1}}""")]
    public async Task Run_RejectsInvalidEventsWithoutSending(string payload)
    {
        var sender = new RecordingSender();

        var result = await CreateFunction(sender).Run(CreateRequest(payload), CancellationToken.None);

        AssertProblem(result, StatusCodes.Status400BadRequest);
        Assert.Empty(sender.Messages);
    }

    [Fact]
    public async Task Run_RejectsInvalidAlertAndArrayPayloads()
    {
        var sender = new RecordingSender();
        var function = CreateFunction(sender);
        var payload = CreateEvent();
        foreach (var invalid in new[]
                 {
                     $"[{payload}]",
                     payload.Replace("\"alertId\":1", "\"alertId\":\"1\""),
                     payload.Replace("\"repositoryName\":\"app\"", "\"repositoryName\":\"..\""),
                     payload.Replace("event-1", new string('x', 129))
                 })
        {
            AssertProblem(await function.Run(CreateRequest(invalid), CancellationToken.None),
                StatusCodes.Status400BadRequest);
        }

        Assert.Empty(sender.Messages);
    }

    [Fact]
    public async Task Run_RejectsUnsupportedContentType()
    {
        var sender = new RecordingSender();
        var request = CreateRequest(CreateEvent());
        request.ContentType = "text/plain";

        AssertProblem(await CreateFunction(sender).Run(request, CancellationToken.None),
            StatusCodes.Status415UnsupportedMediaType);
        Assert.Empty(sender.Messages);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Run_EnforcesByteLimitWithAndWithoutContentLength(bool includeContentLength)
    {
        var sender = new RecordingSender();
        var function = CreateFunction(sender);
        var payload = CreateEvent();
        var atLimit = payload + new string(' ', 192 * 1024 - Encoding.UTF8.GetByteCount(payload));
        var request = CreateRequest(atLimit);
        request.ContentLength = includeContentLength ? 192 * 1024 : null;
        Assert.IsType<AcceptedResult>(await function.Run(request, CancellationToken.None));

        var oversized = CreateRequest(atLimit + " ");
        oversized.ContentLength = includeContentLength ? 192 * 1024 + 1 : null;
        AssertProblem(await function.Run(oversized, CancellationToken.None),
            StatusCodes.Status413PayloadTooLarge);
        Assert.Single(sender.Messages);
    }

    [Fact]
    public async Task Run_DoesNotAcknowledgeFailedSend()
    {
        var sender = new RecordingSender
        {
            Failure = new ServiceBusException("Unavailable", ServiceBusFailureReason.ServiceBusy)
        };

        AssertProblem(await CreateFunction(sender).Run(CreateRequest(CreateEvent()), CancellationToken.None),
            StatusCodes.Status503ServiceUnavailable);
        Assert.Empty(sender.Messages);
    }

    [Fact]
    public async Task Run_PropagatesNonTransientFailuresAndCancellation()
    {
        var sender = new RecordingSender { Failure = new UnauthorizedAccessException("Denied") };
        var function = CreateFunction(sender);
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            function.Run(CreateRequest(CreateEvent()), CancellationToken.None));
        sender.Failure = new OperationCanceledException();
        await Assert.ThrowsAsync<OperationCanceledException>(() =>
            function.Run(CreateRequest(CreateEvent()), CancellationToken.None));
        Assert.Empty(sender.Messages);
    }

    private static ReceiveGhasAlert CreateFunction(RecordingSender sender) =>
        new(sender, NullLogger<ReceiveGhasAlert>.Instance);

    private static HttpRequest CreateRequest(string payload)
    {
        var request = new DefaultHttpContext().Request;
        request.ContentType = "application/json; charset=utf-8";
        request.Body = new MemoryStream(Encoding.UTF8.GetBytes(payload));
        return request;
    }

    private static string CreateEvent(string eventType = "ms.vss-alerts.alert-created-event") =>
        $$$"""
        {"id":"event-1","eventType":"{{{eventType}}}","resource":{"alertId":1,"organizationName":"contoso","teamProjectName":"Security","repositoryName":"app","branchName":"main","state":"active"}}
        """;

    private static void AssertProblem(IActionResult result, int status)
    {
        var response = Assert.IsType<ObjectResult>(result);
        Assert.Equal(status, response.StatusCode);
        Assert.Equal(status, Assert.IsType<ProblemDetails>(response.Value).Status);
    }

    private sealed class RecordingSender : ServiceBusSender
    {
        public List<ServiceBusMessage> Messages { get; } = [];
        public Exception? Failure { get; set; }
        public CancellationToken CancellationToken { get; private set; }

        public override Task SendMessageAsync(
            ServiceBusMessage message, CancellationToken cancellationToken = default)
        {
            CancellationToken = cancellationToken;
            if (Failure is not null)
            {
                return Task.FromException(Failure);
            }

            Messages.Add(message);
            return Task.CompletedTask;
        }
    }
}
