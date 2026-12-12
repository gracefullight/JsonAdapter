using System.Text.Json.Nodes;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Covers the query contract (docs/backend-contract.md) against SQLite with no
/// auth hook configured: allowlist enforcement, bound parameters, filter rules,
/// the method/type matrix, and the error shape. src/adapters/php/tests/AdapterTest.php is
/// the counterpart.
/// </summary>
public sealed class AdapterTests
{
    [Fact]
    public async Task AllowlistedReadQueryRuns()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "2"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal("bob", Names(body)[0]);
    }

    [Fact]
    public async Task UnknownQueryNameIsRefused()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "dropAllTables"));
        Assert.Equal(200, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unknown query", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task UnknownHostIsRefused()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_host", "reporting"), ("ja_name", "getUser"), ("ja_param[]", "1"));
        Assert.Equal(200, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unknown host", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task MissingHostFallsBackToTheDefaultHost()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "1"));
        Assert.Equal(200, status);
        Assert.Equal("alice", Names(body)[0]);
    }

    [Fact]
    public async Task MissingOrUnknownJaTypeIsRefused()
    {
        using var harness = new AdapterHarness();
        var (_, missing) = await TestHttp.GetAsync(harness.Client, ("ja_name", "getUser"), ("ja_param[]", "1"));
        Assert.Equal(0, missing["code"]!.GetValue<int>());
        Assert.Equal("bad request", missing["message"]!.GetValue<string>());

        var (_, unknown) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "rawSql"), ("ja_name", "getUser"), ("ja_param[]", "1"));
        Assert.Equal(0, unknown["code"]!.GetValue<int>());
        Assert.Equal("bad request", unknown["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task FilterWithAColumnOutsideTheAllowlistIsRefused()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "password"), ("ja_filter[0][sign]", "eq"), ("ja_filter[0][value]", "x"));
        Assert.Equal(200, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task FilterWithAnUnsupportedSignIsRefused()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "name"), ("ja_filter[0][sign]", "DROP"), ("ja_filter[0][value]", "x"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task InjectionAttemptInAFilterValueStaysBound()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "name"), ("ja_filter[0][sign]", "eq"), ("ja_filter[0][value]", "' OR '1'='1"));
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Empty(Names(body));

        // Nothing was dropped or widened: every row is still there.
        var (_, all) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(4, Count(all));
    }

    [Fact]
    public async Task InjectionAttemptInAFilterColumnNameIsRefused()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "1=1 OR id"), ("ja_filter[0][sign]", "eq"), ("ja_filter[0][value]", "1"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task InjectionAttemptInJaParamStaysBound()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "1 OR 1=1"));
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Empty(Names(body));

        var (_, all) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(4, Count(all));
    }

    [Fact]
    public async Task CustomTypeIsRefusedWhenTheQueryIsNotMarkedCustom()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBCust"), ("ja_name", "getUser"), ("ja_param[]", "1"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("query type not allowed", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task CustomTypeRunsWhenTheQueryIsMarkedCustom()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBCust"), ("ja_name", "customReport"), ("ja_param[]", "25"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(3, Count(body));
    }

    [Fact]
    public async Task WritesAreRefusedWhileNoAuthHookIsRegistered()
    {
        using var harness = new AdapterHarness();
        var payload = new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "insertUser",
            ["ja_param"] = new JsonArray("eve", 99),
        };
        var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, payload);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());

        var (_, all) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(4, Count(all));
    }

    [Fact]
    public async Task GetCannotRunTheWriteType()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "setDBFunc"), ("ja_name", "insertUser"), ("ja_param[]", "eve"), ("ja_param[]", "99"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("query type not allowed", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task GetCannotRunAWriteMarkedQuery()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "deleteUser"), ("ja_filter[0][column]", "id"),
            ("ja_filter[0][sign]", "eq"), ("ja_filter[0][value]", "1"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("query type not allowed", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task PostCannotRunAReadQuery()
    {
        using var harness = new AdapterHarness();
        var payload = new JsonObject
        {
            ["ja_type"] = "getDBFunc",
            ["ja_name"] = "listUsers",
        };
        var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, payload);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("query type not allowed", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task UnsupportedMethodIsRefusedWithTheContractBody()
    {
        using var harness = new AdapterHarness();
        var payload = new JsonObject { ["ja_type"] = "getDBFunc", ["ja_name"] = "listUsers" };
        var (status, body) = await TestHttp.SendAsync(harness.Client, new HttpMethod("PATCH"), payload);
        Assert.Equal(405, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("method not allowed", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task NestedJaParamIsRefused()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[0][a][b]", "1"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid parameter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task ParameterCountMismatchIsRefused()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "1"), ("ja_param[]", "2"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid parameter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task InFilterOverTheConfiguredCapIsRefused()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "id"), ("ja_filter[0][sign]", "in"),
            ("ja_filter[0][value][]", "1"), ("ja_filter[0][value][]", "2"),
            ("ja_filter[0][value][]", "3"), ("ja_filter[0][value][]", "4"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task InAndNotInFilterRunInsideTheCap()
    {
        using var harness = new AdapterHarness();
        var (_, inside) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "id"), ("ja_filter[0][sign]", "in"),
            ("ja_filter[0][value][]", "1"), ("ja_filter[0][value][]", "2"));
        Assert.Equal(1, inside["code"]!.GetValue<int>());
        Assert.Equal(2, Count(inside));

        var (_, complement) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "id"), ("ja_filter[0][sign]", "notin"), ("ja_filter[0][value][]", "1"));
        Assert.Equal(3, Count(complement));
    }

    [Fact]
    public async Task BetweenFilterNeedsExactlyTwoValues()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "age"), ("ja_filter[0][sign]", "btw"), ("ja_filter[0][value][]", "20"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task BetweenLikeAndMultipleFiltersRun()
    {
        using var harness = new AdapterHarness();
        var (_, between) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "age"), ("ja_filter[0][sign]", "between"),
            ("ja_filter[0][value][]", "20"), ("ja_filter[0][value][]", "45"));
        Assert.Equal(3, Count(between));

        var (_, like) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "name"), ("ja_filter[0][sign]", "like"), ("ja_filter[0][value]", "a%"));
        Assert.Equal(new List<string> { "alice" }, Names(like));

        var (_, combined) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "age"), ("ja_filter[0][sign]", "gt"), ("ja_filter[0][value]", "20"),
            ("ja_filter[1][column]", "age"), ("ja_filter[1][sign]", "lt"), ("ja_filter[1][value]", "50"));
        Assert.Equal(2, Count(combined));
    }

    [Fact]
    public async Task DateFormatHintNormalizesTheBoundValue()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "created_at"), ("ja_filter[0][sign]", "eq"),
            ("ja_filter[0][value]", "2026-01-01 10:00:00"), ("ja_filter[0][format]", "DATE"));
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(new List<string> { "alice" }, Names(body));
    }

    [Fact]
    public async Task UnknownFormatHintIsIgnoredAndNeverChangesTheQuery()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "listUsers"),
            ("ja_filter[0][column]", "created_at"), ("ja_filter[0][sign]", "eq"),
            ("ja_filter[0][value]", "2026-01-01 10:00:00"), ("ja_filter[0][format]", "NOPE"));
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Empty(Names(body));
    }

    [Fact]
    public async Task FiltersOnAQueryWithoutTheMarkerAreRefused()
    {
        using var harness = new AdapterHarness();
        var (_, body) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBCust"), ("ja_name", "customReport"), ("ja_param[]", "25"),
            ("ja_filter[0][column]", "age"), ("ja_filter[0][sign]", "gt"), ("ja_filter[0][value]", "25"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task ErrorBodyCarriesOnlyCodeAndMessageByDefault()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "nope"));
        Assert.Equal(200, status);
        Assert.Equal(new List<string> { "code", "message" }, body.AsObject().Select(pair => pair.Key));
        Assert.NotEmpty(body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task DetailAppearsOnlyWhenDebugIsOn()
    {
        using var quiet = new AdapterHarness();
        var (_, quietBody) = await TestHttp.GetAsync(quiet.Client, ("ja_type", "getDBFunc"), ("ja_name", "nope"));
        Assert.False(quietBody.ContainsKey("detail"));

        using var debug = new AdapterHarness(debug: true);
        var (_, debugBody) = await TestHttp.GetAsync(debug.Client, ("ja_type", "getDBFunc"), ("ja_name", "nope"));
        Assert.True(debugBody.ContainsKey("detail"));
        Assert.NotEmpty(debugBody["detail"]!.GetValue<string>());
    }

    [Fact]
    public async Task EveryResponseCarriesTheContractHeaders()
    {
        using var harness = new AdapterHarness();
        using var request = new HttpRequestMessage(HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("ja_type", "getDBFunc"), ("ja_name", "nope")));
        request.Headers.Add("X-JA-Version", "2");
        using var response = await harness.Client.SendAsync(request);
        Assert.Equal("application/json", response.Content.Headers.ContentType?.MediaType);
        Assert.Equal("utf-8", response.Content.Headers.ContentType?.CharSet);
        Assert.Equal("nosniff", response.Headers.GetValues("X-Content-Type-Options").Single());
        Assert.Equal("no-store", response.Headers.GetValues("Cache-Control").Single());
    }

    internal static List<string> Names(JsonObject body)
        => ((JsonArray)body["data"]!).Select(row => row!["name"]!.GetValue<string>()).ToList();

    internal static int Count(JsonObject body) => ((JsonArray)body["data"]!).Count;
}
