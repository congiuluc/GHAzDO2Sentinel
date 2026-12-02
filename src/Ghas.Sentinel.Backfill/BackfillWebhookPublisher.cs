using System.Net;
using System.Text;

namespace Ghas.Sentinel.Backfill;

public sealed class BackfillWebhookPublisher
{
    private const int MaxAttempts = 4;
    private readonly HttpClient _httpClient;
    private readonly Uri _endpoint;
    private readonly string _functionKey;
    private readonly Func<TimeSpan, CancellationToken, Task> _delayAsync;

    public BackfillWebhookPublisher(
        HttpClient httpClient,
        Uri endpoint,
        string functionKey,
        Func<TimeSpan, CancellationToken, Task>? delayAsync = null)
    {
        ArgumentNullException.ThrowIfNull(httpClient);
        ArgumentNullException.ThrowIfNull(endpoint);
        ArgumentException.ThrowIfNullOrWhiteSpace(functionKey);

        if (endpoint.Scheme != Uri.UriSchemeHttps ||
            endpoint.Query.Length > 0 ||
            endpoint.Fragment.Length > 0 ||
            endpoint.UserInfo.Length > 0)
        {
            throw new ArgumentException(
                "The webhook endpoint must use HTTPS and must not contain credentials, a query string, or a fragment.",
                nameof(endpoint));
        }

        _httpClient = httpClient;
        _endpoint = endpoint;
        _functionKey = functionKey;
        _delayAsync = delayAsync ?? Task.Delay;
    }

    public async Task PublishAsync(
        string envelope,
        string eventId,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(envelope);
        ArgumentException.ThrowIfNullOrWhiteSpace(eventId);

        for (var attempt = 1; attempt <= MaxAttempts; attempt++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Post, _endpoint)
            {
                Content = new StringContent(envelope, Encoding.UTF8, "application/json")
            };
            request.Headers.Add("x-functions-key", _functionKey);

            try
            {
                using var response = await _httpClient.SendAsync(
                    request,
                    HttpCompletionOption.ResponseHeadersRead,
                    cancellationToken);

                if (response.StatusCode == HttpStatusCode.Accepted)
                {
                    return;
                }

                if (!IsTransient(response.StatusCode) || attempt == MaxAttempts)
                {
                    throw new HttpRequestException(
                        $"The GHAS webhook returned HTTP {(int)response.StatusCode} while publishing event {eventId}.",
                        null,
                        response.StatusCode);
                }

                var delay = GetRetryDelay(response, attempt);
                response.Dispose();
                await _delayAsync(delay, cancellationToken);
            }
            catch (HttpRequestException exception) when (
                exception.StatusCode is null && attempt < MaxAttempts)
            {
                await _delayAsync(GetExponentialDelay(attempt), cancellationToken);
            }
            catch (OperationCanceledException) when (
                !cancellationToken.IsCancellationRequested && attempt < MaxAttempts)
            {
                await _delayAsync(GetExponentialDelay(attempt), cancellationToken);
            }
        }
    }

    private static bool IsTransient(HttpStatusCode statusCode) =>
        statusCode is HttpStatusCode.RequestTimeout or HttpStatusCode.TooManyRequests ||
        (int)statusCode >= 500;

    private static TimeSpan GetRetryDelay(HttpResponseMessage response, int attempt)
    {
        var retryAfter = response.Headers.RetryAfter;
        var requestedDelay = retryAfter?.Delta ??
                             (retryAfter?.Date is { } date
                                 ? date - DateTimeOffset.UtcNow
                                 : null);
        return requestedDelay is { } delay
            ? TimeSpan.FromSeconds(Math.Clamp(delay.TotalSeconds, 0, 30))
            : GetExponentialDelay(attempt);
    }

    private static TimeSpan GetExponentialDelay(int attempt) =>
        TimeSpan.FromSeconds(Math.Pow(2, attempt - 1));
}
