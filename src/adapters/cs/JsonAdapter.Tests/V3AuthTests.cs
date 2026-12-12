using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// The v3 auth hook (contract B.8): three outcomes — Allow runs, Deny answers
/// 403 forbidden, Unauthenticated answers 401 unauthenticated — while the v2
/// boolean hook keeps its contract. Without a hook, v3 writes are refused and
/// reads run. The hook sees the operation (read/write/upload) and query name.
/// </summary>
public sealed class V3AuthTests
{
    [Fact]
    public async Task ReadsWithoutAnAuthHookRun()
    {
        using var harness = new AdapterHarness(configureServices: _ => { });
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"));

        Assert.Equal(200, status);
        Assert.Equal(4, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task WritesWithoutAnAuthHookAreA403Problem()
    {
        using var harness = new AdapterHarness(configureServices: _ => { });
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 403, "forbidden");
    }

    [Fact]
    public async Task TheV2BooleanHookMapsTrueToAllow()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 1 },
        });

        Assert.Equal(200, status);
        Assert.Equal(1, (int?)body["affected"]);
    }

    [Fact]
    public async Task TheV2BooleanHookMapsFalseToDeny()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, DenyAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 403, "forbidden");
    }

    [Fact]
    public async Task UnauthenticatedIsA401Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new V3ResultAuth { Result = JsonAdapterAuthResult.Unauthenticated }));
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 401, "unauthenticated");
    }

    [Fact]
    public async Task ExplicitDenyIsA403Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new V3ResultAuth { Result = JsonAdapterAuthResult.Deny }));
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 403, "forbidden");
    }

    [Fact]
    public async Task AThrowingHookIsA403Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, ThrowingAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 403, "forbidden");
    }

    [Fact]
    public async Task DenyAlsoBlocksReads()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new V3ResultAuth { Result = JsonAdapterAuthResult.Deny }));
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers")));
        await V3Http.AssertProblemAsync(response, 403, "forbidden");
    }

    [Fact]
    public async Task TheHookSeesOperationAndQueryName()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new V3ResultAuth { Result = JsonAdapterAuthResult.Allow }));
        var auth = (V3ResultAuth)harness.Factory.Services.GetRequiredService<IJsonAdapterAuth>();

        var (readStatus, _) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"));
        Assert.Equal(200, readStatus);
        Assert.NotNull(auth.LastContext);
        Assert.Equal("read", auth.LastContext!.Operation);
        Assert.Equal("v3ListUsers", auth.LastContext.Name);
        Assert.False(auth.LastContext.IsWrite);

        var (writeStatus, _) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 1 },
        });
        Assert.Equal(200, writeStatus);
        Assert.Equal("write", auth.LastContext!.Operation);
        Assert.Equal("v3InsertUser", auth.LastContext.Name);
        Assert.True(auth.LastContext.IsWrite);
    }

    [Fact]
    public async Task ServerParameterIsBoundFromTheHookForARead()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new ServerParamsAuth { Params = new Dictionary<string, object?> { ["userId"] = 2 } }));
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetOwnUser"));

        Assert.Equal(200, status);
        var row = (JsonObject)((JsonArray)body["data"]!)[0]!;
        Assert.Equal(2, (int?)row["id"]);
        Assert.Equal("bob", (string?)row["name"]);
    }

    [Fact]
    public async Task ServerParameterIsBoundFromTheHookForAWrite()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new ServerParamsAuth { Params = new Dictionary<string, object?> { ["userId"] = 2 } }));
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3RenameOwnUser",
            ["params"] = new JsonObject { ["name"] = "robert" },
        });

        Assert.Equal(200, status);
        Assert.Equal(1, (int?)body["affected"]);
        var (_, read) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":2}"""));
        Assert.Equal("robert", (string?)((JsonObject)((JsonArray)read["data"]!)[0]!)["name"]);
    }

    [Fact]
    public async Task ClientSentServerParameterIsA400Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth>(_ => new ServerParamsAuth { Params = new Dictionary<string, object?> { ["userId"] = 2 } }));
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetOwnUser"), ("params", """{"userId":1}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task MissingServerParameterIsA403ProblemAndNeverRuns()
    {
        using var harness = new AdapterHarness(configureServices: _ => { });
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetOwnUser")));
        var body = await V3Http.AssertProblemAsync(response, 403, "forbidden");
        Assert.Null(body["data"]);
    }

    [Fact]
    public async Task OldStyleHookStillWorksAndSuppliesNothing()
    {
        // The v2 boolean hook (via the default AuthorizeV3Async) still runs a
        // query without server parameters...
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, _) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":1}"""));
        Assert.Equal(200, status);

        // ...and supplies nothing, so a server-parameter query is refused.
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetOwnUser")));
        await V3Http.AssertProblemAsync(response, 403, "forbidden");
    }

    [Fact]
    public async Task TheHookStillGetsTheV2ContextOnV2Requests()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(
            ("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "1")), version: "2");
        var (status, _) = await TestHttp.ReadAsync(response);

        Assert.Equal(200, status);
        var auth = (AllowAllAuth)harness.Factory.Services.GetRequiredService<IJsonAdapterAuth>();
        Assert.NotNull(auth.LastContext);
        Assert.Null(auth.LastContext!.Operation);
        Assert.Null(auth.LastContext.Name);
        Assert.False(auth.LastContext.IsWrite);
    }
}
