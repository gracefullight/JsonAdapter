using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>Writes run only when a registered auth hook allows them.</summary>
public sealed class AuthAllowedTests
{
    [Fact]
    public async Task PostWriteRunsWhenTheHookAllowsIt()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload());
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        var data = (JsonObject)body["data"]!;
        Assert.Equal(1, data["affected"]!.GetValue<int>());
        Assert.True(data.ContainsKey("insert_id"));
    }

    [Fact]
    public async Task PutUpdateWithFiltersRuns()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var payload = new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "updateUser",
            ["ja_param"] = new JsonArray("renamed"),
            ["ja_filter"] = new JsonArray(new JsonObject
            {
                ["column"] = "id",
                ["sign"] = "eq",
                ["value"] = 2,
            }),
        };
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Put, payload);
        Assert.Equal(200, status);
        Assert.Equal(1, ((JsonObject)body["data"]!)["affected"]!.GetValue<int>());

        var (_, read) = await TestHttp.GetAsync(harness.Client,
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "2"));
        Assert.Equal(new List<string> { "renamed" }, AdapterTests.Names(read));
    }

    [Fact]
    public async Task DeleteWithFiltersRuns()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var payload = new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "deleteUser",
            ["ja_filter"] = new JsonArray(new JsonObject
            {
                ["column"] = "id",
                ["sign"] = "eq",
                ["value"] = 3,
            }),
        };
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Delete, payload);
        Assert.Equal(200, status);
        Assert.Equal(1, ((JsonObject)body["data"]!)["affected"]!.GetValue<int>());

        var (_, read) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(3, AdapterTests.Count(read));
    }

    [Fact]
    public async Task FiltersOnAWriteWithoutTheMarkerAreRefused()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var payload = InsertUserPayload();
        payload["ja_filter"] = new JsonArray(new JsonObject
        {
            ["column"] = "id",
            ["sign"] = "eq",
            ["value"] = 1,
        });
        var (_, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, payload);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("invalid filter", body["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task FlatObjectParamsBindInKeyOrder()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var payload = new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "insertUser",
            ["ja_param"] = new JsonArray(new JsonObject { ["name"] = "flat", ["age"] = 7 }),
        };
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, payload);
        Assert.Equal(200, status);
        Assert.Equal(1, ((JsonObject)body["data"]!)["affected"]!.GetValue<int>());
    }

    [Fact]
    public async Task TheHookSeesTheMethodAndWhetherTheRequestIsAWrite()
    {
        var auth = new AllowAllAuth();
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(auth));
        await TestHttp.SendAsync(harness.Client, HttpMethod.Post, InsertUserPayload());
        Assert.NotNull(auth.LastContext);
        Assert.Equal("POST", auth.LastContext!.Method);
        Assert.True(auth.LastContext.IsWrite);

        await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal("GET", auth.LastContext.Method);
        Assert.False(auth.LastContext.IsWrite);
    }

    [Fact]
    public async Task ReadsRunThroughTheHookEvenWhenItIsConfigured()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(200, status);
        Assert.Equal(1, body["code"]!.GetValue<int>());
        Assert.Equal(4, AdapterTests.Count(body));
    }

    private static JsonObject InsertUserPayload() => new()
    {
        ["ja_type"] = "setDBFunc",
        ["ja_name"] = "insertUser",
        ["ja_param"] = new JsonArray("eve", 99),
    };
}

/// <summary>A hook that answers false stops writes, and reads too: the site owns that decision.</summary>
public sealed class AuthDeniedTests
{
    [Fact]
    public async Task WriteIsRefusedWhenTheHookDeniesIt()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, DenyAllAuth>());
        var payload = new JsonObject
        {
            ["ja_type"] = "setDBFunc",
            ["ja_name"] = "insertUser",
            ["ja_param"] = new JsonArray("eve", 99),
        };
        var (status, body) = await TestHttp.SendAsync(harness.Client, HttpMethod.Post, payload);
        Assert.Equal(200, status);
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());

        var (_, read) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(0, read["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", read["message"]!.GetValue<string>());
    }

    [Fact]
    public async Task DeniedHookRefusesReadsAsWell()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, DenyAllAuth>());
        var (_, body) = await TestHttp.GetAsync(harness.Client, ("ja_type", "getDBFunc"), ("ja_name", "listUsers"));
        Assert.Equal(0, body["code"]!.GetValue<int>());
        Assert.Equal("unauthorized", body["message"]!.GetValue<string>());
    }
}
