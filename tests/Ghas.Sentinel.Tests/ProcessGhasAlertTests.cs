using System.IO.Compression;
using System.Net;
using System.Text.Json;
using Azure.Core;
using Azure.Core.Pipeline;
using Azure.Messaging.ServiceBus;
using Azure.Monitor.Ingestion;
using Ghas.Sentinel.Core;
using Ghas.Sentinel.Function;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;

namespace Ghas.Sentinel.Tests;

public sealed class ProcessGhasAlertTests
{
    [Fact]
    public async Task Run_UploadsCompactStateChangedEventAsSingleLogObject()
    {
        const string payload = """
        {
          "id": "event-789",
          "eventType": "ms.vss-alerts.alert-state-changed-event",
          "createdDate": "2026-11-25T15:26:03.2448945Z",
          "resource": {
            "alertId": 789,
            "organizationName": "contoso",
            "projectId": "project-1",
            "teamProjectName": "Security",
            "repositoryName": "app",
            "branchName": "main",
            "alertType": "code",
            "severity": "high",
            "state": "dismissed",
            "dismissal": {
              "message": "Test dismissal",
              "dismissalType": "falsePositive"
            }
          }
        }
        """;
        var handler = new CapturingHandler();
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var message = ServiceBusModelFactory.ServiceBusReceivedMessage(body: BinaryData.FromString(payload));

        await function.Run([message], actions, CancellationToken.None);

        Assert.Same(message, Assert.Single(actions.Completed));
        Assert.Empty(actions.Abandoned);
        Assert.NotNull(handler.RequestBody);
        using var document = JsonDocument.Parse(handler.RequestBody);
        Assert.Equal(JsonValueKind.Array, document.RootElement.ValueKind);
        Assert.Equal(1, document.RootElement.GetArrayLength());
        var log = document.RootElement[0];
        Assert.Equal(JsonValueKind.Object, log.ValueKind);
        Assert.Equal("event-789", log.GetProperty("EventId").GetString());
        Assert.Equal("StateChanged", log.GetProperty("EventAction").GetString());
        Assert.Equal(789, log.GetProperty("AlertId").GetInt64());
        Assert.Equal("project-1", log.GetProperty("ProjectId").GetString());
        Assert.Equal("https://dev.azure.com/contoso/Security/_git/app", log.GetProperty("RepositoryUrl").GetString());
        Assert.Equal("https://dev.azure.com/contoso/Security/_git/app/alerts/789", log.GetProperty("AlertUrl").GetString());
        Assert.Equal("refs/heads/main", log.GetProperty("GitRef").GetString());
        Assert.Equal("code", log.GetProperty("AlertType").GetString());
        Assert.Equal("high", log.GetProperty("Severity").GetString());
        Assert.Equal("dismissed", log.GetProperty("State").GetString());
        Assert.Equal("falsePositive", log.GetProperty("DismissalType").GetString());
        Assert.Equal("Test dismissal", log.GetProperty("DismissalMessage").GetString());
    }

    [Fact]
    public async Task Run_UploadsMultipleMessagesAndJsonArraysInOneBatch()
    {
        var handler = new CapturingHandler();
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var first = CreateMessage("message-1", CreateEvent("event-1", 1));
        var second = CreateMessage(
            "message-2",
            $"[{CreateEvent("event-2", 2)},{CreateEvent("event-3", 3)}]");

        await function.Run([first, second], actions, CancellationToken.None);

        Assert.Equal([first, second], actions.Completed);
        Assert.Empty(actions.Abandoned);
        using var document = JsonDocument.Parse(Assert.Single(handler.RequestBodies));
        var records = document.RootElement.EnumerateArray().ToArray();
        Assert.Equal(["event-1", "event-2", "event-3"],
            records.Select(record => record.GetProperty("EventId").GetString()));
        Assert.All(records, record => Assert.Equal(JsonValueKind.Object, record.ValueKind));
    }

    [Fact]
    public async Task Run_RetriesInvalidMessagesWithoutUploadingPartialJsonArrays()
    {
        var handler = new CapturingHandler();
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var malformed = CreateMessage("malformed", "{");
        var invalidArray = CreateMessage(
            "invalid-array",
            $"[{CreateEvent("must-not-upload", 1)},{{\"id\":\"missing-resource\"}}]");
        var emptyArray = CreateMessage("empty-array", "[]");
        var nonObject = CreateMessage("non-object", "[42]");
        var invalidUnicode = CreateMessage(
            "invalid-unicode",
            """{"id":"\uD800","resource":{"alertId":1,"repositoryUrl":"https://dev.azure.com/contoso/Security/_git/app"}}""");
        var invalidToolUnicode = CreateMessage(
            "invalid-tool-unicode",
            """{"id":"invalid-tool","resource":{"alertId":1,"repositoryUrl":"https://dev.azure.com/contoso/Security/_git/app","tools":[{"other":"\uD800"}]}}""");
        var invalidAlertId = CreateMessage(
            "invalid-alert-id",
            """{"id":"invalid","resource":{"alertId":"1","repositoryUrl":"https://dev.azure.com/contoso/Security/_git/app"}}""");
        var valid = CreateMessage("valid", CreateEvent("valid-event", 2));

        await function.Run(
            [malformed, invalidArray, emptyArray, nonObject, invalidUnicode, invalidToolUnicode, invalidAlertId, valid],
            actions,
            CancellationToken.None);

        Assert.Equal(
            [malformed, invalidArray, emptyArray, nonObject, invalidUnicode, invalidToolUnicode, invalidAlertId],
            actions.Abandoned);
        Assert.Same(valid, Assert.Single(actions.Completed));
        using var document = JsonDocument.Parse(Assert.Single(handler.RequestBodies));
        var record = Assert.Single(document.RootElement.EnumerateArray());
        Assert.Equal("valid-event", record.GetProperty("EventId").GetString());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Run_RetriesFailedUploadChunkAndCompletesOtherMessages(bool failureIsLast)
    {
        var handler = new CapturingHandler(records =>
            records.EnumerateArray().Any(record =>
                record.GetProperty("EventId").GetString() == "event-failure")
                ? HttpStatusCode.BadRequest
                : HttpStatusCode.NoContent);
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var failed = CreateMessage("failed", CreateEvent("event-failure", 1, new string('x', 1_048_576)));
        var succeeded = CreateMessage(
            "succeeded",
            CreateEvent("event-success", 2, failureIsLast ? new string('y', 1_048_576) : null));
        var messages = failureIsLast ? new[] { succeeded, failed } : [failed, succeeded];

        await function.Run(messages, actions, CancellationToken.None);

        Assert.Equal(2, handler.RequestBodies.Count);
        Assert.Same(failed, Assert.Single(actions.Abandoned));
        Assert.Same(succeeded, Assert.Single(actions.Completed));
    }

    [Fact]
    public async Task Run_RetriesEveryMessageInAFailedMultiMessageChunk()
    {
        var handler = new CapturingHandler(records =>
            records.EnumerateArray().Any(record =>
                record.GetProperty("EventId").GetString() == "event-failure")
                ? HttpStatusCode.BadRequest
                : HttpStatusCode.NoContent);
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var messages = Enumerable.Range(0, 6)
            .Select(index => CreateMessage(
                $"message-{index}",
                CreateEvent(index == 1 ? "event-failure" : $"event-{index}", index, new string('x', 240_000))))
            .ToArray();

        await function.Run(messages, actions, CancellationToken.None);

        Assert.Equal(2, handler.RequestBodies.Count);
        Assert.Equal(messages.Take(4), actions.Abandoned);
        Assert.Equal(messages.Skip(4), actions.Completed);
    }

    [Fact]
    public async Task Run_RetriesEntireMessageWhenOneArrayEntryFailsToUpload()
    {
        var handler = new CapturingHandler(records =>
            records.EnumerateArray().Any(record =>
                record.GetProperty("EventId").GetString() == "event-failure")
                ? HttpStatusCode.BadRequest
                : HttpStatusCode.NoContent);
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var message = CreateMessage(
            "array",
            $"[{CreateEvent("event-failure", 1, new string('x', 1_048_576))},{CreateEvent("event-success", 2)}]");

        await function.Run([message], actions, CancellationToken.None);

        Assert.Equal(2, handler.RequestBodies.Count);
        Assert.Same(message, Assert.Single(actions.Abandoned));
        Assert.Empty(actions.Completed);
    }

    [Fact]
    public async Task Run_DoesNotCompleteMessagesWhenIngestionFails()
    {
        var handler = new CapturingHandler(_ => HttpStatusCode.ServiceUnavailable);
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var first = CreateMessage("message-1", CreateEvent("event-1", 1));
        var second = CreateMessage("message-2", CreateEvent("event-2", 2));

        await function.Run([first, second], actions, CancellationToken.None);

        Assert.Empty(actions.Completed);
        Assert.Equal([first, second], actions.Abandoned);
    }

    [Fact]
    public async Task Run_LeavesMessagesUnsettledWhenTheTransportThrows()
    {
        var handler = new CapturingHandler(_ => throw new HttpRequestException("Simulated transport failure."));
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var message = CreateMessage("message", CreateEvent("event", 1));

        await Assert.ThrowsAsync<AggregateException>(() => function.Run([message], actions, CancellationToken.None));

        Assert.Empty(actions.Completed);
        Assert.Empty(actions.Abandoned);
    }

    [Fact]
    public async Task Run_LeavesAllMessagesUnsettledAfterPartialUploadAndTransportFailure()
    {
        var handler = new CapturingHandler(records =>
            records.EnumerateArray().Any(record =>
                record.GetProperty("EventId").GetString() == "event-failure")
                ? throw new HttpRequestException("Simulated transport failure.")
                : HttpStatusCode.NoContent);
        using var httpClient = new HttpClient(handler);
        var function = CreateFunction(httpClient);
        var actions = new RecordingMessageActions();
        var first = CreateMessage("first", CreateEvent("event-success", 1, new string('x', 1_048_576)));
        var second = CreateMessage("second", CreateEvent("event-failure", 2, new string('y', 1_048_576)));

        await Assert.ThrowsAsync<AggregateException>(() => function.Run([first, second], actions, CancellationToken.None));

        Assert.Equal(2, handler.RequestBodies.Count);
        Assert.Empty(actions.Completed);
        Assert.Empty(actions.Abandoned);
    }

    private static ProcessGhasAlert CreateFunction(HttpClient httpClient)
    {
        var options = new LogsIngestionClientOptions { Transport = new HttpClientTransport(httpClient) };
        options.Retry.MaxRetries = 0;
        var ingestionClient = new LogsIngestionClient(new Uri("https://test.invalid"), new TestCredential(), options);
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["LogsIngestion:DcrImmutableId"] = "dcr-test",
                ["LogsIngestion:StreamName"] = "Custom-Test"
            })
            .Build();
        return new ProcessGhasAlert(
            ingestionClient,
            configuration,
            new AlertNormalizerOptions(),
            NullLogger<ProcessGhasAlert>.Instance);
    }

    private static ServiceBusReceivedMessage CreateMessage(string messageId, string body) =>
        ServiceBusModelFactory.ServiceBusReceivedMessage(body: BinaryData.FromString(body), messageId: messageId);

    private static string CreateEvent(string eventId, long alertId, string? title = null) =>
        JsonSerializer.Serialize(new
        {
            id = eventId,
            eventType = "ms.vss-alerts.alert-created-event",
            resource = new
            {
                alertId,
                repositoryUrl = "https://dev.azure.com/contoso/Security/_git/app",
                title
            }
        });

    private sealed class RecordingMessageActions : ServiceBusMessageActions
    {
        public List<ServiceBusReceivedMessage> Completed { get; } = [];
        public List<ServiceBusReceivedMessage> Abandoned { get; } = [];

        public override Task CompleteMessageAsync(
            ServiceBusReceivedMessage message,
            CancellationToken cancellationToken = default)
        {
            Completed.Add(message);
            return Task.CompletedTask;
        }

        public override Task AbandonMessageAsync(
            ServiceBusReceivedMessage message,
            IDictionary<string, object>? propertiesToModify = default,
            CancellationToken cancellationToken = default)
        {
            Abandoned.Add(message);
            return Task.CompletedTask;
        }
    }

    private sealed class TestCredential : TokenCredential
    {
        public override AccessToken GetToken(TokenRequestContext requestContext, CancellationToken cancellationToken) =>
            new("test-token", DateTimeOffset.UtcNow.AddMinutes(5));

        public override ValueTask<AccessToken> GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            ValueTask.FromResult(GetToken(requestContext, cancellationToken));
    }

    private sealed class CapturingHandler(Func<JsonElement, HttpStatusCode>? statusSelector = null) : HttpMessageHandler
    {
        public List<string> RequestBodies { get; } = [];
        public string? RequestBody => RequestBodies.LastOrDefault();

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            var content = request.Content ?? throw new InvalidOperationException("Request content is missing.");
            await using var stream = await content.ReadAsStreamAsync(cancellationToken);
            await using var gzip = new GZipStream(stream, CompressionMode.Decompress);
            using var reader = new StreamReader(gzip);
            var body = await reader.ReadToEndAsync(cancellationToken);
            RequestBodies.Add(body);
            using var document = JsonDocument.Parse(body);
            var status = statusSelector?.Invoke(document.RootElement) ?? HttpStatusCode.NoContent;
            return new HttpResponseMessage(status);
        }
    }
}
