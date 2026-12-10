using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Provider portability of the v3 engine (contract B.3/B.6): :name
/// placeholders are rewritten to @name so SqlClient and MySqlConnector bind
/// them too (:: casts stay casts), and Paging.Dialect selects LIMIT/OFFSET or
/// OFFSET/FETCH for the paged read.
/// </summary>
public sealed class V3PortabilityTests
{
    [Fact]
    public void NamedParametersAreRewrittenToAtNames()
    {
        Assert.Equal(
            "SELECT id, name FROM users WHERE id = @id AND status = @status",
            QueryEngineV3.RewriteParameters("SELECT id, name FROM users WHERE id = :id AND status = :status"));
    }

    [Fact]
    public void RepeatedParameterIsRewrittenEverywhere()
    {
        Assert.Equal(
            "SELECT * FROM t WHERE a = @id OR b = @id",
            QueryEngineV3.RewriteParameters("SELECT * FROM t WHERE a = :id OR b = :id"));
    }

    [Fact]
    public void DoubleColonCastsAreNotParameters()
    {
        // The cast's second colon is not a parameter (no @:id), and the
        // parameter before it is still rewritten.
        Assert.Equal(
            "SELECT @p::int AS value, x::text FROM t WHERE id = @id",
            QueryEngineV3.RewriteParameters("SELECT :p::int AS value, x::text FROM t WHERE id = :id"));
    }

    [Fact]
    public void InternalPagingNamesAreRewrittenToo()
    {
        Assert.Equal(
            "SELECT * FROM (SELECT * FROM t WHERE n = @n) AS ja_page LIMIT @ja_limit OFFSET @ja_offset",
            QueryEngineV3.RewriteParameters("SELECT * FROM (SELECT * FROM t WHERE n = :n) AS ja_page LIMIT :ja_limit OFFSET :ja_offset"));
    }

    [Fact]
    public void SqlWithoutNamedParametersIsUnchanged()
    {
        Assert.Equal(
            "SELECT id FROM users WHERE age > 30",
            QueryEngineV3.RewriteParameters("SELECT id FROM users WHERE age > 30"));
    }

    [Fact]
    public async Task LimitDialectIsTheDefaultForPagedReads()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "2"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.Equal(2, (int?)((JsonObject)body["page"]!)["page"]);
        Assert.Equal(2, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task OffsetFetchDialectPagesWithFetch()
    {
        // SQLite does not accept OFFSET/FETCH, so this only proves the option
        // reaches the SQL: the read fails as a server error instead of
        // silently ignoring the setting.
        using var harness = new AdapterHarness(extraConfig: new Dictionary<string, string?>
        {
            ["JsonAdapter:Paging:Dialect"] = "offset_fetch",
        });
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", "1"), ("size", "2")));

        await V3Http.AssertProblemAsync(response, 500, "server_error");
    }

    [Fact]
    public async Task UnknownDialectFallsBackToLimit()
    {
        using var harness = new AdapterHarness(extraConfig: new Dictionary<string, string?>
        {
            ["JsonAdapter:Paging:Dialect"] = "nonsense",
        });
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.Equal(2, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task PageAboveTheCapIsClampedTo10000()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "10001"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.Equal(QueryEngineV3.MaxPage, (int?)((JsonObject)body["page"]!)["page"]);
        Assert.Empty((JsonArray)body["data"]!);
    }

    [Fact]
    public async Task WriteQueryWithAFiltersMarkerIsAServerError()
    {
        using var harness = new AdapterHarness(
            services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>(),
            extraConfig: new Dictionary<string, string?>
            {
                ["JsonAdapter:V3:Queries:v3BadWrite:Kind"] = "write",
                ["JsonAdapter:V3:Queries:v3BadWrite:Connection"] = "main",
                ["JsonAdapter:V3:Queries:v3BadWrite:Sql"] = "UPDATE users SET name = :name WHERE {filters}",
                ["JsonAdapter:V3:Queries:v3BadWrite:Params:0"] = "name",
            });
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3BadWrite","params":{"name":"x"}}""", "application/json"));

        await V3Http.AssertProblemAsync(response, 500, "server_error");
    }
}
