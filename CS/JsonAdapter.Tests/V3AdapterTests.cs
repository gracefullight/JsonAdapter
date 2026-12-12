using System.Text;
using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// The v3 query endpoint (docs/backend-contract.md Part B): named parameters,
/// canonical filters, strict method/kind checks and problem details, against
/// the factory's v3GetUser / v3ListUsers / v3InsertUser / v3UpdateUser
/// allowlist. Requests without X-JA-Version must stay v2 — the version
/// selection tests pin that too.
/// </summary>
public sealed class V3AdapterTests
{
    [Fact]
    public async Task ReadWithNamedParametersReturnsRows()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":2}"""));

        Assert.Equal(200, status);
        var data = (JsonArray)body["data"]!;
        var row = (JsonObject)data[0]!;
        Assert.Equal(2, (int?)row["id"]);
        Assert.Equal("bob", (string?)row["name"]);
        Assert.Equal(40, (int?)row["age"]);
    }

    [Fact]
    public async Task ReadWithoutParamsOnAParamlessQueryRuns()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"));

        Assert.Equal(200, status);
        Assert.Equal(4, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task MissingNameIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter");
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task UnknownQueryIsA404Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "nope")));
        await V3Http.AssertProblemAsync(response, 404, "unknown_query");
    }

    [Fact]
    public async Task EmptyNameIsA404Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "")));
        await V3Http.AssertProblemAsync(response, 404, "unknown_query");
    }

// Body reads and batch reads (contract B.2.5/B.2.6): a POST read answers
// exactly like the GET read, with real JSON types; batch entries are
// independent and each carries its own status and body.
    [Fact]
    public async Task BodyReadAnswersLikeTheGetRead()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.PostAsync(harness.Client,
            JsonNode.Parse("""{"read":{"name":"v3GetUser","params":{"id":2}}}""")!.AsObject());

        Assert.Equal(200, status);
        var row = (JsonObject)((JsonArray)body["data"]!)[0]!;
        Assert.Equal("bob", (string?)row["name"]);
        Assert.Null(body["page"]);
    }

    [Fact]
    public async Task BodyReadWithPagingAndTotalFalse()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.PostAsync(harness.Client,
            JsonNode.Parse("""{"read":{"name":"v3ListUsers","params":{},"page":2,"size":2,"total":false}}""")!.AsObject());

        Assert.Equal(200, status);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(2, (int?)page["page"]);
        Assert.Equal(false, (bool?)page["hasMore"]);
        Assert.Null(page["total"]);
    }

    [Fact]
    public async Task BodyReadRefusesTheGetStringFormsForPaging()
    {
        using var harness = new AdapterHarness();
        foreach (var raw in new[]
        {
            """{"read":{"name":"v3ListUsers","page":"1"}}""",
            """{"read":{"name":"v3ListUsers","page":1,"size":"2"}}""",
            """{"read":{"name":"v3ListUsers","page":1,"total":"false"}}""",
            """{"read":{"name":"v3ListUsers","page":1.5}}""",
        })
        {
            using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
                content: V3Http.Content(raw, "application/json"));
            await V3Http.AssertProblemAsync(response, 400, "bad_request");
        }
    }

    [Fact]
    public async Task WriteQueryInABodyReadIs405()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"read":{"name":"v3InsertUser","params":{"name":"x","age":1,"status":"active"}}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 405, "wrong_method");
    }

    [Fact]
    public async Task MixedBodyShapesAre400()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"read":{"name":"v3GetUser","params":{"id":1}},"name":"v3UpdateUser"}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task UploadsBesideReadsIs400()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"reads":[{"name":"v3GetUser","params":{"id":1}}],"uploads":[{"path":"/storage/x.png"}]}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task BatchReadRunsEntriesIndependently()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.PostAsync(harness.Client,
            JsonNode.Parse("""{"reads":[{"name":"v3GetUser","params":{"id":1}},{"name":"nope"},{"name":"v3GetUser","params":{}}]}""")!.AsObject());

        Assert.Equal(200, status);
        var results = (JsonArray)body["results"]!;
        Assert.Equal(200, (int?)((JsonObject)results[0]!)["status"]);
        Assert.Equal(404, (int?)((JsonObject)results[1]!)["status"]);
        Assert.Equal("unknown_query", (string?)((JsonObject)((JsonObject)results[1]!)["body"]!)["code"]);
        Assert.Equal(400, (int?)((JsonObject)results[2]!)["status"]);
    }

    [Fact]
    public async Task BatchReadEnvelopeBoundsAre400()
    {
        using var harness = new AdapterHarness();
        foreach (var raw in new[]
        {
            """{"reads":[]}""",
            """{"reads":{"name":"v3GetUser"}}""",
            """{"reads":[{"name":"v3GetUser","params":{"id":1}},"nope"]}""",
        })
        {
            using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
                content: V3Http.Content(raw, "application/json"));
            await V3Http.AssertProblemAsync(response, 400, "bad_request");
        }
    }

    [Fact]
    public async Task GetOnAWriteQueryIsA405Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "v3InsertUser")));
        await V3Http.AssertProblemAsync(response, 405, "wrong_method");
    }

    [Fact]
    public async Task PostOnAReadQueryIsA405Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter", content: V3Http.Content("""{"name":"v3GetUser"}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 405, "wrong_method");
    }

    [Fact]
    public async Task PutMethodIsA405Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Put, "/json_adapter", content: V3Http.Content("""{"name":"v3GetUser"}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 405, "wrong_method");
    }

    [Fact]
    public async Task UnknownParameterIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser"), ("params", """{"id":2,"extra":1}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task MissingDeclaredParameterIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task NonScalarParameterValueIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser"), ("params", """{"id":[1]}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task ArrayParameterWithOneValueRuns()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUsersByIds"), ("params", """{"ids":[2]}"""));

        Assert.Equal(200, status);
        var data = (JsonArray)body["data"]!;
        Assert.Single(data);
        Assert.Equal("bob", (string?)((JsonObject)data[0]!)["name"]);
    }

    [Fact]
    public async Task ArrayParameterWithManyValuesRuns()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUsersByIds"), ("params", """{"ids":[1,3]}"""));

        Assert.Equal(200, status);
        var names = ((JsonArray)body["data"]!).Select(row => (string?)((JsonObject)row!)["name"]).ToArray();
        Assert.Equal(new[] { "alice", "carol" }, names);
    }

    [Fact]
    public async Task ArrayParameterNameUsedTwiceRuns()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUsersByIdsTwice"), ("params", """{"ids":[1,3]}"""));

        Assert.Equal(200, status);
        var names = ((JsonArray)body["data"]!).Select(row => (string?)((JsonObject)row!)["name"]).ToArray();
        Assert.Equal(new[] { "alice", "carol" }, names);
    }

    [Fact]
    public async Task EmptyArrayParameterIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUsersByIds"), ("params", """{"ids":[]}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task OversizedArrayParameterIsA400Problem()
    {
        // The test factory caps Filters.MaxInValues at 3.
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUsersByIds"), ("params", """{"ids":[1,2,3,4]}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task NonScalarArrayElementIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUsersByIds"), ("params", """{"ids":[[1]]}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task ScalarForAnArrayParameterIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUsersByIds"), ("params", """{"ids":1}""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task WriteWithAnArrayParameterRuns()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3DeactivateUsers",
            ["params"] = new JsonObject { ["ids"] = new JsonArray(1, 2) },
        });

        Assert.Equal(200, status);
        Assert.Equal(2, (int?)body["affected"]);
        var (_, read) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":1}"""));
        Assert.Equal(0, (int?)((JsonObject)((JsonArray)read["data"]!)[0]!)["age"]);
    }

    [Fact]
    public async Task MalformedParamsJsonIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser"), ("params", "{not json")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task ParamsThatAreNotAnObjectAreA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser"), ("params", "[1,2]")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task NonJsonWriteBodyIsA415Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter", content: V3Http.Content("name=v3InsertUser", "application/x-www-form-urlencoded"));
        var body = await V3Http.AssertProblemAsync(response, 415, "unsupported_type");
        Assert.Equal("Unsupported type", (string?)body["title"]);
    }

    [Fact]
    public async Task MalformedWriteBodyIsA400Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter", content: V3Http.Content("{broken", "application/json"));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task WriteBodyWithUnexpectedFieldsIsA400Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve","age":1},"filter":[]}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task WriteBodyNameMustBeAString()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":7}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task WriteReturnsAffectedAndInsertId()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 99 },
        });

        Assert.Equal(200, status);
        Assert.Equal(1, (int?)body["affected"]);
        Assert.Equal(5, (int?)body["insertId"]);
    }

    [Fact]
    public async Task WriteUpdateHasNoInsertId()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3UpdateUser",
            ["params"] = new JsonObject { ["age"] = 41, ["id"] = 2 },
        });

        Assert.Equal(200, status);
        Assert.Equal(1, (int?)body["affected"]);
        Assert.Null(body["insertId"]);
        var (_, read) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":2}"""));
        Assert.Equal(41, (int?)((JsonObject)((JsonArray)read["data"]!)[0]!)["age"]);
    }

    [Fact]
    public async Task SingleUpdateAfterInsertReportsNoStaleInsertId()
    {
        // Single writes follow the batch rule (contract B.2.2):
        // last_insert_rowid() is connection-scoped, so after an INSERT on the
        // same connection an UPDATE must not report that id.
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        var (_, insert) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3InsertUser",
            ["params"] = new JsonObject { ["name"] = "eve", ["age"] = 99 },
        });
        Assert.Equal(5, (int?)insert["insertId"]);
        var (status, body) = await V3Http.PostAsync(harness.Client, new JsonObject
        {
            ["name"] = "v3UpdateUser",
            ["params"] = new JsonObject { ["age"] = 41, ["id"] = 2 },
        });

        Assert.Equal(200, status);
        Assert.Equal(1, (int?)body["affected"]);
        Assert.Null(body["insertId"]);
    }

    [Fact]
    public async Task WriteWithMissingDeclaredParameterIsA400Problem()
    {
        using var harness = new AdapterHarness(services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>());
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Post, "/json_adapter",
            content: V3Http.Content("""{"name":"v3InsertUser","params":{"name":"eve"}}""", "application/json"));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task EveryCanonicalFilterOperatorRuns()
    {
        using var harness = new AdapterHarness();
        var expected = new Dictionary<string, (string[] Names, string Column, JsonNode Value)>
        {
            ["eq"] = (["alice"], "age", 30),
            ["ne"] = (["bob", "carol", "dave"], "age", 30),
            ["lt"] = (["carol"], "age", 30),
            ["lte"] = (["alice", "carol"], "age", 30),
            ["gt"] = (["bob", "dave"], "age", 30),
            ["gte"] = (["alice", "bob", "dave"], "age", 30),
            ["like"] = (["bob", "carol"], "name", "%o%"),
            ["in"] = (["alice", "dave"], "age", new JsonArray(30, 50)),
            ["notin"] = (["bob", "carol"], "age", new JsonArray(30, 50)),
            ["between"] = (["alice", "bob"], "age", new JsonArray(30, 40)),
        };
        foreach (var (op, (names, column, value)) in expected)
        {
            var filter = new JsonArray(new JsonObject
            {
                ["column"] = column,
                ["op"] = op,
                ["value"] = value.DeepClone(),
            });
            var (status, body) = await V3Http.GetAsync(harness.Client,
                ("name", "v3ListUsers"), ("filter", filter.ToJsonString()));
            Assert.Equal(200, status);
            var got = ((JsonArray)body["data"]!).Select(row => (string?)((JsonObject)row!)["name"]).ToArray();
            Assert.True(names.SequenceEqual(got), $"op {op}: expected [{string.Join(",", names)}] got [{string.Join(",", got)}]");
        }
    }

    [Fact]
    public async Task MultipleFiltersCombineWithAnd()
    {
        using var harness = new AdapterHarness();
        var filter = new JsonArray(
            new JsonObject { ["column"] = "age", ["op"] = "gte", ["value"] = 20 },
            new JsonObject { ["column"] = "age", ["op"] = "lte", ["value"] = 40 });
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("filter", filter.ToJsonString()));

        Assert.Equal(200, status);
        var got = ((JsonArray)body["data"]!).Select(row => (string?)((JsonObject)row!)["name"]).ToArray();
        Assert.Equal(new[] { "alice", "bob", "carol" }, got);
    }

    [Fact]
    public async Task RefusedColumnIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"),
                ("filter", """[{"column":"created_at","op":"eq","value":"2026-01-01"}]""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task NonCanonicalOperatorCaseIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"),
                ("filter", """[{"column":"age","op":"EQ","value":30}]""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task InListAboveTheCapIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"),
                ("filter", """[{"column":"age","op":"in","value":[1,2,3,4]}]""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task BetweenWithOneValueIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"),
                ("filter", """[{"column":"age","op":"between","value":[30]}]""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task FilterEntryWithoutColumnOrOpIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("filter", """[{"column":"age"}]""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task FiltersOnAQueryWithoutTheMarkerAreA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3GetUser"),
                ("params", """{"id":1}"""), ("filter", """[{"column":"age","op":"eq","value":30}]""")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task MalformedFilterJsonIsA400Problem()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("filter", "[not json")));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task ProblemBodiesHideDetailOutsideDebug()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "nope")));
        var body = await V3Http.AssertProblemAsync(response, 404, "unknown_query");
        Assert.Equal(new List<string> { "type", "title", "status", "code" }, body.AsObject().Select(pair => pair.Key));
    }

    [Fact]
    public async Task DebugModeAddsDetailToProblemBodies()
    {
        using var harness = new AdapterHarness(debug: true);
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "nope")));
        await V3Http.AssertProblemAsync(response, 404, "unknown_query", withDetail: true);
    }

    [Fact]
    public async Task SuccessAndProblemResponsesCarryTheSafetyHeaders()
    {
        using var harness = new AdapterHarness();
        using var ok = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers")));
        V3Http.AssertSafetyHeaders(ok);
        _ = await V3Http.ReadAsync(ok);

        using var problem = await V3Http.SendAsync(harness.Client, HttpMethod.Get, "/json_adapter?" + TestHttp.Query(("name", "nope")));
        V3Http.AssertSafetyHeaders(problem);
        _ = await V3Http.AssertProblemAsync(problem, 404, "unknown_query");
    }

    [Fact]
    public async Task VersionTwoHeaderKeepsTheV2Protocol()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("ja_type", "getDBFunc"), ("ja_name", "getUser"), ("ja_param[]", "2")), version: "2");
        var (status, body) = await TestHttp.ReadAsync(response);

        Assert.Equal(200, status);
        Assert.Equal(1, (int?)body["code"]);
        Assert.Equal("bob", (string?)((JsonArray)body["data"]!)[0]!["name"]);
    }

    [Fact]
    public async Task UnrecognizedVersionHeadersAreA400Problem()
    {
        using var harness = new AdapterHarness();
        // An empty header value is dropped by the HTTP client itself, so an
        // empty value is indistinguishable from an absent header on the wire.
        foreach (var version in new[] { "4", "9", "v3", "abc" })
        {
            using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3GetUser")), version: version);
            await V3Http.AssertProblemAsync(response, 400, "bad_request");
        }
    }

    [Fact]
    public async Task V3ReadIgnoresJaTypeAndJaHostQueryKeys()
    {
        using var harness = new AdapterHarness();
        // v3 reads only name/params/filter/page/size; leftover v2 query keys
        // are ignored, and ja_host selects nothing — the connection comes
        // from the query configuration.
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("ja_type", "getDBFunc"), ("ja_host", "other"));

        Assert.Equal(200, status);
        Assert.Equal(4, ((JsonArray)body["data"]!).Count);
    }
}
