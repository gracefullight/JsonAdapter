using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Data.Sqlite;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Upload tracking and claiming (contract B.9): the tracking row insert, the
/// claim inside the write transaction, the unclaimed sweep and the
/// configuration check rules. The shared cases live in
/// conformance/cases/89-97.json; these tests pin the .NET-specific edges (a
/// failed recording deletes the file, path resolution).
/// </summary>
[Collection(UploadSweepCollection.Name)]
public sealed class V3UploadTrackingTests
{
    private static Dictionary<string, string?> TrackingConfig() => new()
    {
        ["JsonAdapter:Uploads:Tracking:Connection"] = "main",
        ["JsonAdapter:Uploads:Tracking:Table"] = "ja_uploads",
        ["JsonAdapter:Uploads:Tracking:TtlHours"] = "24",
    };

    private static void SeedUploadRow(string dbFile, string path, int claimed = 0, string? createdAt = null)
    {
        using var connection = new SqliteConnection("Data Source=" + dbFile + ";Pooling=False");
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = "INSERT INTO ja_uploads (path, claimed, created_at) VALUES ($path, $claimed, $created_at)";
        var pathParam = command.CreateParameter();
        pathParam.ParameterName = "$path";
        pathParam.Value = path;
        command.Parameters.Add(pathParam);
        var claimedParam = command.CreateParameter();
        claimedParam.ParameterName = "$claimed";
        claimedParam.Value = claimed;
        command.Parameters.Add(claimedParam);
        var createdParam = command.CreateParameter();
        createdParam.ParameterName = "$created_at";
        createdParam.Value = createdAt ?? DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
        command.Parameters.Add(createdParam);
        command.ExecuteNonQuery();
    }

    private static long QueryScalar(string dbFile, string sql)
    {
        using var connection = new SqliteConnection("Data Source=" + dbFile + ";Pooling=False");
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = sql;
        return Convert.ToInt64(command.ExecuteScalar(), CultureInfo.InvariantCulture);
    }

    [Fact]
    public async Task TrackedUploadInsertsRowAndAnswersPath()
    {
        using var harness = new UploadHarness(extraConfig: TrackingConfig());
        var (status, body) = await harness.UploadV3Async("note.txt", Encoding.UTF8.GetBytes("hello"), ("folder", "doc"), ("type", "document"));

        Assert.Equal(201, status);
        var name = body["file"]!.GetValue<string>();
        Assert.Equal("doc/" + name, body["path"]!.GetValue<string>());
        Assert.True(File.Exists(Path.Combine(harness.UploadDir, name)));
        Assert.Equal(1, QueryScalar(harness.Factory.DbFile, $"SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/{name}' AND claimed = 0"));
    }

    [Fact]
    public async Task UntrackedUploadHasNoPathField()
    {
        using var harness = new UploadHarness();
        var (status, body) = await harness.UploadV3Async("note.txt", Encoding.UTF8.GetBytes("hello"), ("folder", "doc"), ("type", "document"));

        Assert.Equal(201, status);
        Assert.False(body.ContainsKey("path"));
    }

    [Fact]
    public async Task FailedRecordingDeletesTheStoredFileAndAnswers500()
    {
        using var harness = new UploadHarness(extraConfig: TrackingConfig());
        // Drop the tracking table so the recording insert fails.
        using (var connection = new SqliteConnection("Data Source=" + harness.Factory.DbFile + ";Pooling=False"))
        {
            connection.Open();
            using var command = connection.CreateCommand();
            command.CommandText = "DROP TABLE ja_uploads";
            command.ExecuteNonQuery();
        }

        var (status, body) = await harness.UploadV3Async("note.txt", Encoding.UTF8.GetBytes("hello"), ("folder", "doc"), ("type", "document"));
        Assert.Equal(500, status);
        Assert.Equal("server_error", (string?)body["code"]);
        Assert.Empty(Directory.GetFiles(harness.UploadDir));
    }

    [Fact]
    public async Task WriteClaimsUploadsInItsTransaction()
    {
        using var harness = new UploadHarness(extraConfig: TrackingConfig());
        SeedUploadRow(harness.Factory.DbFile, "doc/seeded.txt");
        var body = new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 22 },
            ["uploads"] = new JsonArray("doc/seeded.txt"),
        };

        var (status, _) = await V3Http.PostAsync(harness.Client, body);
        Assert.Equal(200, status);
        Assert.Equal(1, QueryScalar(harness.Factory.DbFile, "SELECT claimed FROM ja_uploads WHERE path = 'doc/seeded.txt'"));
    }

    [Fact]
    public async Task UnknownUploadPathRollsBackTheWrite()
    {
        using var harness = new UploadHarness(extraConfig: TrackingConfig());
        SeedUploadRow(harness.Factory.DbFile, "doc/real.txt");
        var body = new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 22 },
            ["uploads"] = new JsonArray("doc/real.txt", "doc/ghost.txt"),
        };

        using var request = new HttpRequestMessage(HttpMethod.Post, "/json_adapter")
        {
            Content = System.Net.Http.Json.JsonContent.Create(body),
        };
        using var response = await harness.Client.SendAsync(request);
        var problem = await V3Http.AssertProblemAsync(response, 409, "upload_unclaimed");
        Assert.Equal("Upload not claimable", (string?)problem["title"]);
        Assert.Equal(4, QueryScalar(harness.Factory.DbFile, "SELECT COUNT(*) FROM users"));
        Assert.Equal(0, QueryScalar(harness.Factory.DbFile, "SELECT claimed FROM ja_uploads WHERE path = 'doc/real.txt'"));
    }

    [Fact]
    public async Task UploadsWithoutTrackingIs400()
    {
        using var harness = new UploadHarness();
        var body = new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 22 },
            ["uploads"] = new JsonArray("doc/seeded.txt"),
        };

        using var request = new HttpRequestMessage(HttpMethod.Post, "/json_adapter")
        {
            Content = System.Net.Http.Json.JsonContent.Create(body),
        };
        using var response = await harness.Client.SendAsync(request);
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    /// <summary>Resets the sweep gate (a production static) by reflection, so the sweep test can run in-process.</summary>
    private static void ResetSweepGate()
    {
        var field = typeof(UploadHandler).GetField("LastSweep",
            System.Reflection.BindingFlags.Static | System.Reflection.BindingFlags.NonPublic);
        field?.SetValue(null, DateTimeOffset.MinValue);
    }

    [Fact]
    public async Task SweepRemovesOldUnclaimedButNotClaimedOrFresh()
    {
        ResetSweepGate();
        using var harness = new UploadHarness(extraConfig: TrackingConfig());
        SeedUploadRow(harness.Factory.DbFile, "doc/old-unclaimed.txt", 0, "2020-01-01 00:00:00");
        SeedUploadRow(harness.Factory.DbFile, "doc/old-claimed.txt", 1, "2020-01-01 00:00:00");
        SeedUploadRow(harness.Factory.DbFile, "doc/fresh.txt", 0);
        foreach (var name in new[] { "old-unclaimed.txt", "old-claimed.txt", "fresh.txt" })
        {
            File.WriteAllText(Path.Combine(harness.UploadDir, name), "x");
        }

        var (status, _) = await harness.UploadV3Async("trigger.txt", Encoding.UTF8.GetBytes("hello"), ("folder", "doc"), ("type", "document"));

        Assert.Equal(201, status);
        Assert.False(File.Exists(Path.Combine(harness.UploadDir, "old-unclaimed.txt")));
        Assert.True(File.Exists(Path.Combine(harness.UploadDir, "old-claimed.txt")));
        Assert.True(File.Exists(Path.Combine(harness.UploadDir, "fresh.txt")));
        Assert.Equal(0, QueryScalar(harness.Factory.DbFile, "SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/old-unclaimed.txt'"));
        Assert.Equal(1, QueryScalar(harness.Factory.DbFile, "SELECT COUNT(*) FROM ja_uploads WHERE path = 'doc/old-claimed.txt'"));
    }

    [Fact]
    public async Task SweepSkipsPathsOutsideTheUploadFolders()
    {
        ResetSweepGate();
        using var harness = new UploadHarness(extraConfig: TrackingConfig());
        SeedUploadRow(harness.Factory.DbFile, "../outside.txt", 0, "2020-01-01 00:00:00");
        SeedUploadRow(harness.Factory.DbFile, "doc/../escape.txt", 0, "2020-01-01 00:00:00");

        var (status, _) = await harness.UploadV3Async("trigger.txt", Encoding.UTF8.GetBytes("hello"), ("folder", "doc"), ("type", "document"));

        Assert.Equal(201, status);
        // Both seeded rows stay skipped; the trigger upload's own fresh row
        // is the third unclaimed row.
        Assert.Equal(3, QueryScalar(harness.Factory.DbFile, "SELECT COUNT(*) FROM ja_uploads WHERE claimed = 0"));
    }

    [Fact]
    public void ConfigCheckReportsTrackingProblems()
    {
        var good = new JsonAdapterOptions
        {
            Uploads = new JsonAdapterUploadsOptions
            {
                Tracking = new JsonAdapterUploadTrackingOptions { Connection = "main", Table = "ja_uploads", TtlHours = 24 },
            },
        };
        good.V3.Connections["main"] = new JsonAdapterConnectionOptions();
        Assert.Empty(V3ConfigCheck.Check(good));

        var badTable = new JsonAdapterOptions
        {
            Uploads = new JsonAdapterUploadsOptions
            {
                Tracking = new JsonAdapterUploadTrackingOptions { Connection = "main", Table = "ja uploads; DROP", TtlHours = 24 },
            },
        };
        badTable.V3.Connections["main"] = new JsonAdapterConnectionOptions();
        Assert.NotEmpty(V3ConfigCheck.Check(badTable));

        var badTtl = new JsonAdapterOptions
        {
            Uploads = new JsonAdapterUploadsOptions
            {
                Tracking = new JsonAdapterUploadTrackingOptions { Connection = "main", Table = "ja_uploads", TtlHours = 0 },
            },
        };
        badTtl.V3.Connections["main"] = new JsonAdapterConnectionOptions();
        Assert.NotEmpty(V3ConfigCheck.Check(badTtl));

        var badConnection = new JsonAdapterOptions
        {
            Uploads = new JsonAdapterUploadsOptions
            {
                Tracking = new JsonAdapterUploadTrackingOptions { Connection = "missing", Table = "ja_uploads", TtlHours = 24 },
            },
        };
        Assert.NotEmpty(V3ConfigCheck.Check(badConnection));
    }
}
