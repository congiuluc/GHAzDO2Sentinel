using System.Text.Json;
using Ghas.Sentinel.Core;

namespace Ghas.Sentinel.Tests;

public sealed class AlertNormalizerTests
{
    [Fact]
    public void Normalize_MapsCreatedEventAndExcludesSensitiveOptionalFieldsByDefault()
    {
        const string payload = """
        {
          "id": "event-123",
          "eventType": "ms.vss-alerts.alert-created-event",
          "createdDate": "2026-10-01T10:00:00Z",
          "resourceContainers": {
            "account": { "baseUrl": "https://dev.azure.com/contoso" },
            "project": { "id": "project-1" }
          },
          "resource": {
            "alertId": 123,
            "alertType": "secret",
            "severity": "high",
            "state": "active",
            "title": "Secret scanning alert",
            "repositoryUrl": "https://dev.azure.com/contoso/Security/_git/app",
            "gitRef": "refs/heads/main",
            "truncatedSecret": "do-not-ingest",
            "physicalLocations": [{ "filePath": "src/key.txt", "snippet": "sensitive-line" }],
            "logicalLocations": [{ "name": "package" }],
            "tools": [{ "name": "secret-scanner", "rules": [{ "opaqueId": "rule-1", "friendlyName": "Rule" }] }]
          }
        }
        """;

        var record = AlertNormalizer.Normalize(payload);
        var serialized = JsonSerializer.Serialize(record);

        Assert.Equal("Created", record.EventAction);
        Assert.Equal("event-123", record.EventId);
        Assert.Equal("Security", record.ProjectName);
        Assert.Equal("app", record.RepositoryName);
        Assert.Equal("https://dev.azure.com/contoso/Security/_git/app/alerts/123", record.AlertUrl);
        Assert.Equal("refs/heads/main", record.GitRef);
        Assert.Null(record.PhysicalLocations);
        Assert.Null(record.LogicalLocations);
        Assert.Null(record.RawEvent);
        Assert.DoesNotContain("do-not-ingest", serialized, StringComparison.Ordinal);
        Assert.DoesNotContain("sensitive-line", serialized, StringComparison.Ordinal);
        Assert.Equal("secret-scanner", record.ToolName);
    }

    [Fact]
    public void Normalize_MapsStateChangedEvent()
    {
        const string payload = """
        {
          "id": "event-456",
          "eventType": "ms.vss-alerts.alert-state-changed-event",
          "resource": {
            "alertId": 456,
            "repositoryUrl": "https://dev.azure.com/contoso/Security/_git/app",
            "state": "dismissed"
          }
        }
        """;

        var record = AlertNormalizer.Normalize(payload);

        Assert.Equal("StateChanged", record.EventAction);
        Assert.Equal("dismissed", record.State);
    }

    [Fact]
    public void Normalize_MapsCompactStateChangedServiceHook()
    {
        const string payload = """
        {
          "id": "event-789",
          "eventType": "ms.vss-alerts.alert-state-changed-event",
          "publisherId": "advsec",
          "resource": {
            "notificationId": "notification-1",
            "createdDate": "2026-11-25T15:25:56.8308163Z",
            "eventType": "stateChanged",
            "alertId": 789,
            "organizationName": "contoso",
            "projectId": "project-1",
            "teamProjectName": "Security",
            "repositoryId": "repository-1",
            "repositoryName": "app",
            "branchName": "main",
            "alertType": "code",
            "severity": "high",
            "introducedDate": "2026-04-22T08:32:35Z",
            "lastSeenDate": "2026-11-25T09:57:35.7605232Z",
            "state": "dismissed",
            "dismissal": {
              "message": "Test dismissal",
              "dismissalType": "falsePositive"
            }
          },
          "resourceContainers": {
            "account": { "baseUrl": "https://advsec.dev.azure.com/contoso/" },
            "project": { "id": "project-1" }
          },
          "createdDate": "2026-11-25T15:26:03.2448945Z"
        }
        """;
        const string fullAlert = """
        {
          "id": "event-previous",
          "resource": {
            "alertId": 789,
            "repositoryUrl": "https://dev.azure.com/contoso/Security/_git/app",
            "gitRef": "refs/heads/main",
            "state": "active"
          }
        }
        """;

        var record = AlertNormalizer.Normalize(payload);
        var previousRecord = AlertNormalizer.Normalize(fullAlert);

        Assert.Equal("event-789", record.EventId);
        Assert.Equal("StateChanged", record.EventAction);
        Assert.Equal(DateTimeOffset.Parse("2026-11-25T15:26:03.2448945Z"), record.TimeGenerated);
        Assert.Equal("https://advsec.dev.azure.com/contoso/", record.OrganizationUrl);
        Assert.Equal("project-1", record.ProjectId);
        Assert.Equal("Security", record.ProjectName);
        Assert.Equal("app", record.RepositoryName);
        Assert.Equal("https://dev.azure.com/contoso/Security/_git/app", record.RepositoryUrl);
        Assert.Equal("https://dev.azure.com/contoso/Security/_git/app/alerts/789", record.AlertUrl);
        Assert.Equal("refs/heads/main", record.GitRef);
        Assert.Equal(789, record.AlertId);
        Assert.Equal("code", record.AlertType);
        Assert.Equal("high", record.Severity);
        Assert.Equal("dismissed", record.State);
        Assert.Equal("falsePositive", record.DismissalType);
        Assert.Equal("Test dismissal", record.DismissalMessage);
        Assert.Null(record.Title);
        Assert.Null(record.Tools);
        Assert.Null(record.RawEvent);
        Assert.Equal(previousRecord.RepositoryUrl, record.RepositoryUrl);
        Assert.Equal(previousRecord.AlertId, record.AlertId);
        Assert.Equal(previousRecord.GitRef, record.GitRef);
    }

    [Theory]
    [InlineData("feature/login", "refs/heads/feature/login")]
    [InlineData("refs/heads/main", "refs/heads/main")]
    [InlineData("refs/tags/v1", "refs/tags/v1")]
    [InlineData(null, null)]
    [InlineData("", null)]
    public void Normalize_BuildsEscapedRepositoryUrlAndMapsBranch(
        string? branchName,
        string? expectedGitRef)
    {
        var payload = JsonSerializer.Serialize(new
        {
            id = "event-1",
            resource = new
            {
                alertId = 1,
                organizationName = "contoso",
                teamProjectName = "Security + Ops",
                repositoryName = "app #1",
                branchName
            }
        });

        var record = AlertNormalizer.Normalize(payload);

        Assert.Equal("Security + Ops", record.ProjectName);
        Assert.Equal("app #1", record.RepositoryName);
        Assert.Equal("https://dev.azure.com/contoso/Security%20%2B%20Ops/_git/app%20%231", record.RepositoryUrl);
        Assert.Equal(expectedGitRef, record.GitRef);
    }

    [Fact]
    public void Normalize_PrefersExplicitRepositoryUrlAndGitRef()
    {
        const string payload = """
        {
          "id": "event-1",
          "resource": {
            "alertId": 1,
            "repositoryUrl": "https://dev.azure.com/contoso/Security/_git/app",
            "gitRef": "refs/heads/original",
            "organizationName": "other",
            "teamProjectName": "OtherProject",
            "repositoryName": "other-repo",
            "branchName": "main"
          }
        }
        """;

        var record = AlertNormalizer.Normalize(payload);

        Assert.Equal("https://dev.azure.com/contoso/Security/_git/app", record.RepositoryUrl);
        Assert.Equal("Security", record.ProjectName);
        Assert.Equal("app", record.RepositoryName);
        Assert.Equal("refs/heads/original", record.GitRef);
    }

    [Fact]
    public void Normalize_RejectsInvalidExplicitRepositoryUrl()
    {
        const string payload = """
        {
          "id": "event-1",
          "resource": {
            "alertId": 1,
            "repositoryUrl": "not-an-absolute-url",
            "organizationName": "contoso",
            "teamProjectName": "Security",
            "repositoryName": "app"
          }
        }
        """;

        Assert.Throws<InvalidDataException>(() => AlertNormalizer.Normalize(payload));
    }

    [Theory]
    [InlineData(null, "Security", "app")]
    [InlineData("contoso", "", "app")]
    [InlineData("contoso", "Security", " ")]
    [InlineData("..", "Security", "app")]
    [InlineData("contoso", ".", "app")]
    [InlineData("contoso", "Security", "..")]
    public void Normalize_RejectsInvalidRepositoryCoordinates(
        string? organizationName,
        string? teamProjectName,
        string? repositoryName)
    {
        var payload = JsonSerializer.Serialize(new
        {
            id = "event-1",
            resource = new { alertId = 1, organizationName, teamProjectName, repositoryName }
        });

        var exception = Assert.Throws<InvalidDataException>(() => AlertNormalizer.Normalize(payload));

        Assert.Contains("repositoryUrl", exception.Message);
    }

    [Fact]
    public void InitialLoadEnvelope_IsStableAndNeverCopiesTruncatedSecret()
    {
        using var alert = JsonDocument.Parse("""
        {
          "alertId": 7,
          "alertType": "secret",
          "state": "active",
          "repositoryUrl": "https://dev.azure.com/contoso/Security/_git/app",
          "truncatedSecret": "masked-value",
          "additionalInformationMessage": "possible sensitive detail",
          "physicalLocations": [{ "filePath": "src/a.txt" }]
        }
        """);

        var first = InitialLoadEnvelopeFactory.Create(
            alert.RootElement,
            "https://dev.azure.com/contoso",
            "project-1",
            "Security",
            "repo-1");
        var second = InitialLoadEnvelopeFactory.Create(
            alert.RootElement,
            "https://dev.azure.com/contoso",
            "project-1",
            "Security",
            "repo-1");
        using var parsed = JsonDocument.Parse(first);
        using var parsedSecond = JsonDocument.Parse(second);
        var normalized = AlertNormalizer.Normalize(first);

        Assert.Equal(
            parsed.RootElement.GetProperty("id").GetString(),
            parsedSecond.RootElement.GetProperty("id").GetString());
        Assert.Equal("InitialLoad", normalized.EventAction);
        Assert.Null(normalized.PhysicalLocations);
        Assert.DoesNotContain("masked-value", first, StringComparison.Ordinal);
        Assert.DoesNotContain("possible sensitive detail", first, StringComparison.Ordinal);
        Assert.DoesNotContain("physicalLocations", first, StringComparison.Ordinal);
        Assert.StartsWith("initialload-", parsed.RootElement.GetProperty("id").GetString());
    }

    [Fact]
    public void InitialLoadEnvelope_RejectsClosedAlerts()
    {
        using var alert = JsonDocument.Parse("""
        {
          "alertId": 7,
          "state": "dismissed",
          "repositoryUrl": "https://dev.azure.com/contoso/Security/_git/app"
        }
        """);

        Assert.Throws<InvalidDataException>(() => InitialLoadEnvelopeFactory.Create(
            alert.RootElement,
            "https://dev.azure.com/contoso",
            "project-1",
            "Security",
            "repo-1"));
    }
}
