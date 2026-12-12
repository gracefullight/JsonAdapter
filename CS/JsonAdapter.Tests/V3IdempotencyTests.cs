using System.Data.Common;
using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Idempotency keys (docs/backend-contract.md B.2.4): a keyed write stores
/// its key row in the same transaction; a same-fingerprint repeat replays
/// the stored body with Idempotency-Replayed: true and runs nothing; a
/// different fingerprint mismatches; a failure leaves no key behind;
/// authorization runs first on every request, replays included.
/// </summary>
public sealed class V3IdempotencyTests
{
    private static JsonObject InsertBody(string name, int age) => new()
    {
        ["name"] = "v3InsertUser",
        ["params"] = new JsonObject { ["name"] = name, ["age"] = age },
    };

    private static async Task<int> CountUsersAsync(AdapterHarness harness)
    {
        var (_, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"));
        return ((JsonArray)body["data"]!).Count;
    }

    private static async Task<int> CountKeysAsync(AdapterHarness harness)
    {
        using var connection = new SqliteConnection("Data Source=" + harness.Factory.DbFile);
        await connection.OpenAsync();
        using var command = connection.CreateCommand();
        command.CommandText = "SELECT COUNT(*) FROM ja_idempotency_keys";
        return Convert.ToInt32(await command.ExecuteScalarAsync());
    }

    private static async Task<HttpResponseMessage> KeyedPostAsync(AdapterHarness harness, JsonObject body, string key)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/json_adapter")
        {
            Content = System.Net.Http.Json.JsonContent.Create(body),
        };
        request.Headers.Add("Idempotency-Key", key);
        return await harness.Client.SendAsync(request);
    }

    private static string? Replayed(HttpResponseMessage response) =>
        response.Headers.TryGetValues("Idempotency-Replayed", out var values) ? values.FirstOrDefault() : null;

    [Fact]
    public async Task FirstKeyedWriteStoresAndReturnsNormally()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1001");

        Assert.Equal(200, (int)response.StatusCode);
        Assert.Null(Replayed(response));
        var body = JsonNode.Parse(await response.Content.ReadAsStringAsync())!.AsObject();
        Assert.Equal(1, (int?)body["affected"]);
        Assert.NotNull(body["insertId"]);
        Assert.Equal(5, await CountUsersAsync(harness));
        Assert.Equal(1, await CountKeysAsync(harness));
    }

    [Fact]
    public async Task RepeatWithSameKeyReplaysStoredBodyAndInsertsNoSecondRow()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var first = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1002");
        var firstBody = await first.Content.ReadAsStringAsync();

        using var repeat = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1002");

        Assert.Equal(200, (int)repeat.StatusCode);
        Assert.Equal("true", Replayed(repeat));
        Assert.Equal(firstBody, await repeat.Content.ReadAsStringAsync());
        Assert.Equal(5, await CountUsersAsync(harness));
        Assert.Equal(1, await CountKeysAsync(harness));
    }

    [Fact]
    public async Task SameKeyWithDifferentParamsIs409Mismatch()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var first = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1003");
        Assert.Equal(200, (int)first.StatusCode);

        using var repeat = await KeyedPostAsync(harness, InsertBody("frank", 23), "order-1003");
        var body = await V3Http.AssertProblemAsync(repeat, 409, "idempotency_mismatch");
        Assert.Null(body["affected"]);
        Assert.Equal(5, await CountUsersAsync(harness));
    }

    [Fact]
    public async Task FailedKeyedWriteLeavesNoKeyBehind()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var nullName = InsertBody("frank", 23);
        ((JsonObject)nullName["params"]!)["name"] = null;
        var batch = new JsonObject
        {
            ["batch"] = new JsonArray(InsertBody("eve", 22), nullName),
        };
        using var failed = await KeyedPostAsync(harness, batch, "order-1004");
        await V3Http.AssertProblemAsync(failed, 500, "server_error");
        Assert.Equal(0, await CountKeysAsync(harness));
        Assert.Equal(4, await CountUsersAsync(harness));

        // The same key may be retried: the failed attempt stored nothing.
        using var retry = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1004");
        Assert.Equal(200, (int)retry.StatusCode);
        Assert.Equal(1, await CountKeysAsync(harness));
        Assert.Equal(5, await CountUsersAsync(harness));
    }

    [Fact]
    public async Task HeaderWithoutAConfiguredTableIs400AndNothingRuns()
    {
        using var harness = new AdapterHarness(
            services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>(),
            extraConfig: new Dictionary<string, string?> { ["JsonAdapter:V3:Connections:main:IdempotencyTable"] = null });
        using var response = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1005");

        await V3Http.AssertProblemAsync(response, 400, "bad_request");
        Assert.Equal(4, await CountUsersAsync(harness));
    }

    [Fact]
    public async Task InvalidTableIdentifierIs500()
    {
        using var harness = new AdapterHarness(
            services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>(),
            extraConfig: new Dictionary<string, string?> { ["JsonAdapter:V3:Connections:main:IdempotencyTable"] = "keys; DROP TABLE users" });
        using var response = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1006");

        await V3Http.AssertProblemAsync(response, 500, "server_error");
        Assert.Equal(4, await CountUsersAsync(harness));
    }

    [Fact]
    public async Task BatchWithAKeyReplaysTheWholeResultsArray()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        JsonObject BatchBody() => new()
        {
            ["batch"] = new JsonArray(InsertBody("eve", 22), InsertBody("frank", 23)),
        };
        using var first = await KeyedPostAsync(harness, BatchBody(), "batch-2001");
        var firstBody = await first.Content.ReadAsStringAsync();

        using var repeat = await KeyedPostAsync(harness, BatchBody(), "batch-2001");

        Assert.Equal(200, (int)repeat.StatusCode);
        Assert.Equal("true", Replayed(repeat));
        var repeatBody = await repeat.Content.ReadAsStringAsync();
        Assert.Equal(firstBody, repeatBody);
        var body = JsonNode.Parse(repeatBody)!.AsObject();
        Assert.Equal(2, ((JsonArray)body["results"]!).Count);
        Assert.Equal(6, await CountUsersAsync(harness));
        Assert.Equal(1, await CountKeysAsync(harness));
    }

    [Fact]
    public async Task DeniedCallerGets403EvenForAStoredKey()
    {
        // A hook whose decision flips between calls: the first keyed write
        // commits, then the same key with the same body must still be
        // refused by the hook (403) instead of replayed.
        var flip = new FlipAuth();
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(flip));
        using var first = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1007");
        Assert.Equal(200, (int)first.StatusCode);

        flip.Allow = false;
        using var denied = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1007");
        await V3Http.AssertProblemAsync(denied, 403, "forbidden");
        flip.Allow = true;
        Assert.Equal(5, await CountUsersAsync(harness));
    }

    private sealed class FlipAuth : IJsonAdapterAuth
    {
        public bool Allow { get; set; } = true;

        public Task<bool> AuthorizeAsync(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
            => Task.FromResult(Allow);

        public Task<JsonAdapterAuthResult> AuthorizeV3Async(JsonAdapterAuthContext context, CancellationToken cancellationToken = default)
            => Task.FromResult(Allow ? JsonAdapterAuthResult.Allow : JsonAdapterAuthResult.Deny);
    }

    [Fact]
    public async Task MalformedKeyIs400()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        foreach (var badKey in new[] { "has space", new string('a', 129) })
        {
            using var response = await KeyedPostAsync(harness, InsertBody("eve", 22), badKey);
            await V3Http.AssertProblemAsync(response, 400, "bad_request");
        }
        Assert.Equal(4, await CountUsersAsync(harness));
    }

    [Fact]
    public async Task InProgressKeyIs409()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        // Seed a committed row with no body yet (a request still running),
        // with the fingerprint this exact write produces.
        var fingerprint = QueryEngineV3.ComputeFingerprintForTest(
            [new Dictionary<string, object?>
            {
                ["name"] = "v3InsertUser",
                ["params"] = new Dictionary<string, object?> { ["name"] = "eve", ["age"] = 22L },
                ["server"] = new Dictionary<string, object?>(),
            }]);
        using (var connection = new SqliteConnection("Data Source=" + harness.Factory.DbFile))
        {
            await connection.OpenAsync();
            using var command = connection.CreateCommand();
            command.CommandText = "INSERT INTO ja_idempotency_keys (idempotency_key, fingerprint, response_body, created_at) VALUES ('order-1010', @fp, NULL, '2026-01-01 00:00:00')";
            var parameter = command.CreateParameter();
            parameter.ParameterName = "@fp";
            parameter.Value = fingerprint;
            command.Parameters.Add(parameter);
            await command.ExecuteNonQueryAsync();
        }

        using var response = await KeyedPostAsync(harness, InsertBody("eve", 22), "order-1010");
        await V3Http.AssertProblemAsync(response, 409, "idempotency_in_progress");
        Assert.Equal(4, await CountUsersAsync(harness));
    }

    [Fact]
    public async Task ServerParamsArePartOfTheFingerprint()
    {
        // Same key and client params, different hook-supplied server value:
        // a mismatch, never another user's stored response.
        var auth = new ServerParamsAuth { Params = new() { ["userId"] = 2 } };
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(auth));
        JsonObject Rename() => new()
        {
            ["name"] = "v3RenameOwnUser",
            ["params"] = new JsonObject { ["name"] = "robert" },
        };
        using var first = await KeyedPostAsync(harness, Rename(), "own-3001");
        Assert.Equal(200, (int)first.StatusCode);

        auth.Params = new() { ["userId"] = 3 };
        using var mismatch = await KeyedPostAsync(harness, Rename(), "own-3001");
        await V3Http.AssertProblemAsync(mismatch, 409, "idempotency_mismatch");
    }

    [Fact]
    public async Task ReadIgnoresTheHeader()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var request = new HttpRequestMessage(HttpMethod.Get, "/json_adapter?name=v3GetUser&params=%7B%22id%22%3A1%7D");
        request.Headers.Add("Idempotency-Key", "not a valid key");
        using var response = await harness.Client.SendAsync(request);
        Assert.Equal(200, (int)response.StatusCode);
        Assert.Equal(0, await CountKeysAsync(harness));
    }

    [Fact]
    public async Task UploadWithTheHeaderIs400()
    {
        using var harness = new UploadHarness();
        using var request = new HttpRequestMessage(HttpMethod.Post, "/upload");
        var content = new MultipartFormDataContent
        {
            { new StringContent("doc"), "folder" },
            { new StringContent("document"), "type" },
            { new ByteArrayContent("hello"u8.ToArray()), "file", "notes.txt" },
        };
        request.Content = content;
        request.Headers.Add("Idempotency-Key", "order-1011");
        using var response = await harness.Client.SendAsync(request);
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }
}
