using System.Text.Json;
using Azure.Messaging.ServiceBus;
using Ghas.Sentinel.Core;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Logging;

namespace Ghas.Sentinel.Function;

public sealed class ReceiveGhasAlert(
    ServiceBusSender sender,
    ILogger<ReceiveGhasAlert> logger)
{
    // Leave room for broker properties within the Standard tier's 256 KiB message limit.
    private const int MaxPayloadBytes = 192 * 1024;

    [Function(nameof(ReceiveGhasAlert))]
    public async Task<IActionResult> Run(
        [HttpTrigger(AuthorizationLevel.Function, "post", Route = "ghas/events")] HttpRequest request,
        CancellationToken cancellationToken)
    {
        if (!request.HasJsonContentType())
        {
            logger.LogWarning("Rejected GHAS webhook with an unsupported content type.");
            return Problem(StatusCodes.Status415UnsupportedMediaType, "Content-Type must be application/json.");
        }

        if (request.ContentLength > MaxPayloadBytes)
        {
            return PayloadTooLarge();
        }

        var buffer = new byte[MaxPayloadBytes + 1];
        var length = 0;
        while (length < buffer.Length)
        {
            var read = await request.Body.ReadAsync(buffer.AsMemory(length), cancellationToken);
            if (read == 0)
            {
                break;
            }

            length += read;
        }

        if (length > MaxPayloadBytes)
        {
            return PayloadTooLarge();
        }

        var body = BinaryData.FromBytes(buffer.AsMemory(0, length));
        string eventId;
        try
        {
            using var document = JsonDocument.Parse(body);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object ||
                !root.TryGetProperty("eventType", out var eventType) ||
                eventType.ValueKind != JsonValueKind.String)
            {
                throw new InvalidDataException("The webhook requires a supported GHAS event.");
            }

            var eventTypeName = eventType.GetString();
            if (eventTypeName is not (
                    "ms.vss-alerts.alert-created-event" or
                    "ms.vss-alerts.alert-state-changed-event" or
                    "ms.vss-alerts.alert-updated-event" or
                    "ghas.initial-load"))
            {
                throw new InvalidDataException("The webhook requires a supported GHAS event.");
            }

            if (eventTypeName == "ghas.initial-load" && !HasActiveInitialLoadState(root))
            {
                throw new InvalidDataException("Initial-load events must contain an active alert.");
            }

            // Validate with the same rules as the consumer, but preserve the original envelope.
            var record = AlertNormalizer.Normalize(body.ToString());
            eventId = record.EventId;
            if (eventId.Length > 128)
            {
                throw new InvalidDataException("The event id exceeds the Service Bus message id limit.");
            }
        }
        catch (Exception exception) when (exception is JsonException or InvalidDataException)
        {
            logger.LogWarning("Rejected invalid GHAS webhook payload.");
            return Problem(StatusCodes.Status400BadRequest, "A valid GHAS alert event is required.");
        }

        try
        {
            await sender.SendMessageAsync(new ServiceBusMessage(body)
            {
                MessageId = eventId,
                ContentType = "application/json"
            }, cancellationToken);
        }
        catch (ServiceBusException exception) when (exception.IsTransient)
        {
            logger.LogError(exception, "Could not enqueue GHAS webhook event {EventId}.", eventId);
            return Problem(StatusCodes.Status503ServiceUnavailable, "The event could not be queued. Retry delivery.");
        }

        logger.LogInformation("Queued GHAS webhook event {EventId}.", eventId);
        return new AcceptedResult();
    }

    private ObjectResult PayloadTooLarge()
    {
        logger.LogWarning("Rejected GHAS webhook exceeding the payload size limit.");
        return Problem(StatusCodes.Status413PayloadTooLarge, "The event must not exceed 192 KiB.");
    }

    private static bool HasActiveInitialLoadState(JsonElement root) =>
        root.TryGetProperty("resource", out var resource) &&
        resource.ValueKind == JsonValueKind.Object &&
        resource.TryGetProperty("state", out var state) &&
        state.ValueKind == JsonValueKind.String &&
        string.Equals(state.GetString(), "Active", StringComparison.OrdinalIgnoreCase);

    private static ObjectResult Problem(int status, string title) => new(new ProblemDetails
    {
        Status = status,
        Title = title
    })
    {
        StatusCode = status,
        ContentTypes = { "application/problem+json" }
    };
}
