using System.Text.Json;
using Azure.Messaging.ServiceBus;
using Azure.Monitor.Ingestion;
using Ghas.Sentinel.Core;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;

namespace Ghas.Sentinel.Function;

public sealed class ProcessGhasAlert(
    LogsIngestionClient ingestionClient,
    IConfiguration configuration,
    AlertNormalizerOptions normalizerOptions,
    ILogger<ProcessGhasAlert> logger)
{
    [Function(nameof(ProcessGhasAlert))]
    public async Task Run(
        [ServiceBusTrigger(
            "%QueueName%",
            Connection = "ServiceBusConnection",
            IsBatched = true,
            AutoCompleteMessages = false)]
        ServiceBusReceivedMessage[] messages,
        ServiceBusMessageActions messageActions,
        CancellationToken cancellationToken)
    {
        if (messages.Length == 0)
        {
            return;
        }

        var dcrImmutableId = configuration["LogsIngestion:DcrImmutableId"];
        var streamName = configuration["LogsIngestion:StreamName"];

        if (string.IsNullOrWhiteSpace(dcrImmutableId) || string.IsNullOrWhiteSpace(streamName))
        {
            throw new InvalidOperationException(
                "LogsIngestion:DcrImmutableId and LogsIngestion:StreamName are required.");
        }

        var pendingMessages = new List<PendingMessage>(messages.Length);
        foreach (var message in messages)
        {
            try
            {
                var records = AlertNormalizer.NormalizeEvents(message.Body.ToString(), normalizerOptions);
                var entries = records
                    .Select(record => (Record: record, Data: BinaryData.FromObjectAsJson(record)))
                    .ToArray();
                pendingMessages.Add(new PendingMessage(message, entries));
            }
            catch (Exception exception) when (exception is JsonException or InvalidDataException)
            {
                logger.LogWarning(
                    exception,
                    "Invalid GHAS event in Service Bus message {MessageId}; the message will be retried.",
                    message.MessageId);
                await messageActions.AbandonMessageAsync(message, cancellationToken: cancellationToken)
                    .ConfigureAwait(false);
            }
        }

        if (pendingMessages.Count == 0)
        {
            return;
        }

        var data = pendingMessages.SelectMany(message => message.Entries.Select(entry => entry.Data)).ToArray();
        var knownData = data.ToHashSet(ReferenceEqualityComparer.Instance);
        var failedData = new HashSet<BinaryData>(ReferenceEqualityComparer.Instance);
        // Keep each SDK failure callback associated with the chunk that was sent.
        var uploadOptions = new LogsUploadOptions { MaxConcurrency = 1 };
        uploadOptions.UploadFailed += args =>
        {
            foreach (var failedLog in args.FailedLogs)
            {
                if (failedLog is not BinaryData failedEntry || !knownData.Contains(failedEntry))
                {
                    throw new InvalidOperationException("Unable to identify a failed log entry.");
                }

                failedData.Add(failedEntry);
            }

            logger.LogError(args.Exception, "Failed to ingest {Count} GHAS log records.", args.FailedLogs.Count);
            return Task.CompletedTask;
        };

        var response = await ingestionClient.UploadAsync(
            dcrImmutableId,
            streamName,
            data,
            uploadOptions,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        if (response.IsError && failedData.Count == 0)
        {
            throw new InvalidOperationException(
                $"Logs Ingestion API returned HTTP {(int)response.Status}.");
        }

        foreach (var message in pendingMessages)
        {
            if (message.Entries.Any(entry => failedData.Contains(entry.Data)))
            {
                await messageActions.AbandonMessageAsync(message.Message, cancellationToken: cancellationToken)
                    .ConfigureAwait(false);
                continue;
            }

            await messageActions.CompleteMessageAsync(message.Message, cancellationToken).ConfigureAwait(false);
            foreach (var (record, _) in message.Entries)
            {
                logger.LogInformation(
                    "Ingested GHAS event {EventId} for alert {AlertId} with action {EventAction}.",
                    record.EventId,
                    record.AlertId,
                    record.EventAction);
            }
        }
    }

    private sealed record PendingMessage(
        ServiceBusReceivedMessage Message,
        (GhasAlertRecord Record, BinaryData Data)[] Entries);
}
