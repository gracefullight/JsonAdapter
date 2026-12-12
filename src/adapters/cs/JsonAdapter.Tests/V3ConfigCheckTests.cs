using JsonAdapter;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// The v3 configuration check (docs/backend-contract.md Part B, "configuration
/// check"): one failing case per rule, the complete list from a broken
/// config, none from a valid one, problems logged at error level at
/// application start without stopping it, and a broken query not stopping a
/// valid one from being served.
/// </summary>
public sealed class V3ConfigCheckTests
{
    private static JsonAdapterOptions ValidOptions() => new()
    {
        V3 = new JsonAdapterV3Options
        {
            Connections = new Dictionary<string, JsonAdapterConnectionOptions>
            {
                ["main"] = new()
                {
                    Provider = "Microsoft.Data.Sqlite",
                    ConnectionString = "Data Source=:memory:",
                    IdempotencyTable = "ja_idempotency_keys",
                },
            },
            Queries = new Dictionary<string, JsonAdapterV3QueryOptions>
            {
                ["getUser"] = new()
                {
                    Kind = "read",
                    Connection = "main",
                    Sql = "SELECT id, name FROM users WHERE id = :id",
                    Params = ["id"],
                },
                ["listUsers"] = new()
                {
                    Kind = "read",
                    Connection = "main",
                    Sql = "SELECT id, name FROM users WHERE {filters} ORDER BY id",
                    Params = [],
                    Filters = ["id", "name", "age"],
                },
                ["insertUser"] = new()
                {
                    Kind = "write",
                    Connection = "main",
                    Sql = "INSERT INTO users (name, age) VALUES (:name, :age)",
                    Params = ["name", "age"],
                },
            },
        },
    };

    private static List<string> Problems(Action<JsonAdapterOptions> mutate)
    {
        var options = ValidOptions();
        mutate(options);
        return V3ConfigCheck.Check(options);
    }

    [Fact]
    public void ValidConfigReturnsNoProblems()
    {
        Assert.Empty(V3ConfigCheck.Check(ValidOptions()));
    }

    [Theory]
    [InlineData("kind", "getUser: kind must be read or write.")]
    [InlineData("sql", "getUser: sql is missing or empty.")]
    [InlineData("connection", "getUser: the connection it names does not exist.")]
    [InlineData("undeclared", "getUser: placeholder :age is not declared.")]
    [InlineData("unused", "getUser: declared parameter age is not used in the sql.")]
    [InlineData("overlap", "getUser: server parameter id is also declared as a client parameter.")]
    [InlineData("arrayOutside", "getUser: array parameter age is not a declared client parameter.")]
    [InlineData("arrayServer", "getUser: array parameter id is also declared as a server parameter.")]
    [InlineData("writeMarker", "insertUser: a write query must not contain a {filters} marker.")]
    [InlineData("readColumnsNoMarker", "listUsers: a read that lists filter columns must contain exactly one {filters} marker.")]
    [InlineData("readMarkerNoColumns", "listUsers: a read with a {filters} marker must list at least one filter column.")]
    [InlineData("badFilterColumn", "listUsers: filter column name; DROP TABLE users is not a valid identifier.")]
    [InlineData("reservedF", "getUser: parameter ja_f0 collides with a name the engine generates.")]
    [InlineData("reservedLimit", "getUser: parameter ja_limit collides with a name the engine generates.")]
    [InlineData("reservedOffset", "getUser: parameter ja_offset collides with a name the engine generates.")]
    [InlineData("reservedA", "getUser: parameter ja_a1_0 collides with a name the engine generates.")]
    [InlineData("reservedK", "getUser: parameter ja_k0_1 collides with a name the engine generates.")]
    [InlineData("badTable", "connection main: the configured idempotency table name is not a valid identifier.")]
    [InlineData("badDialect", "the configured paging dialect \"nonsense\" is not valid; use \"limit\" or \"offset_fetch\".")]
    [InlineData("keysetWrite", "insertUser: a write query must not declare a keyset.")]
    [InlineData("keysetCount", "listUsers: the keyset must declare 1 to 3 columns.")]
    [InlineData("keysetBadColumn", "listUsers: a keyset column is not a valid identifier.")]
    [InlineData("keysetRepeated", "listUsers: keyset column age is repeated.")]
    [InlineData("keysetBadOrder", "listUsers: keyset column age must declare order asc or desc.")]
    [InlineData("timeoutZero", "getUser: timeout must be a positive integer in whole seconds.")]
    [InlineData("timeoutNegative", "getUser: timeout must be a positive integer in whole seconds.")]
    [InlineData("defaultTimeout", "the configured default query timeout (V3.QueryTimeout) must be a positive integer in whole seconds.")]
    public void OneProblemPerRule(string rule, string expected)
    {
        var problems = Problems(options =>
        {
            var getUser = options.V3.Queries["getUser"];
            var listUsers = options.V3.Queries["listUsers"];
            var insertUser = options.V3.Queries["insertUser"];
            switch (rule)
            {
                case "kind":
                    getUser.Kind = "delete";
                    break;
                case "sql":
                    getUser.Sql = "";
                    break;
                case "connection":
                    getUser.Connection = "missing";
                    break;
                case "undeclared":
                    getUser.Sql = "SELECT id FROM users WHERE id = :id AND age = :age";
                    break;
                case "unused":
                    getUser.Params = ["id", "age"];
                    break;
                case "overlap":
                    getUser.ServerParams = ["id"];
                    break;
                case "arrayOutside":
                    getUser.ArrayParams = ["age"];
                    break;
                case "arrayServer":
                    getUser.Sql = "SELECT id FROM users WHERE id = :id";
                    getUser.Params = ["id"];
                    getUser.ArrayParams = ["id"];
                    getUser.ServerParams = ["id"];
                    break;
                case "writeMarker":
                    insertUser.Sql = "INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}";
                    break;
                case "readColumnsNoMarker":
                    listUsers.Sql = "SELECT id, name FROM users ORDER BY id";
                    break;
                case "readMarkerNoColumns":
                    listUsers.Filters = [];
                    break;
                case "badFilterColumn":
                    listUsers.Filters = ["id", "name; DROP TABLE users"];
                    break;
                case "reservedF":
                    getUser.Sql = "SELECT id FROM users WHERE id = :ja_f0";
                    getUser.Params = ["ja_f0"];
                    break;
                case "reservedLimit":
                    getUser.Sql = "SELECT id FROM users WHERE id = :ja_limit";
                    getUser.Params = ["ja_limit"];
                    break;
                case "reservedOffset":
                    getUser.Sql = "SELECT id FROM users WHERE id = :ja_offset";
                    getUser.Params = ["ja_offset"];
                    break;
                case "reservedA":
                    getUser.Sql = "SELECT id FROM users WHERE id = :ja_a1_0";
                    getUser.Params = ["ja_a1_0"];
                    break;
                case "reservedK":
                    getUser.Sql = "SELECT id FROM users WHERE id = :ja_k0_1";
                    getUser.Params = ["ja_k0_1"];
                    break;
                case "badTable":
                    options.V3.Connections["main"].IdempotencyTable = "keys; DROP TABLE users";
                    break;
                case "badDialect":
                    options.Paging.Dialect = "nonsense";
                    break;
                case "keysetWrite":
                    insertUser.Keyset = [new JsonAdapterKeysetColumnOptions { Column = "id", Order = "asc" }];
                    break;
                case "keysetCount":
                    listUsers.Keyset =
                    [
                        new() { Column = "id", Order = "asc" },
                        new() { Column = "name", Order = "asc" },
                        new() { Column = "age", Order = "asc" },
                        new() { Column = "id", Order = "asc" },
                    ];
                    break;
                case "keysetBadColumn":
                    listUsers.Keyset = [new() { Column = "id; DROP TABLE users", Order = "asc" }];
                    break;
                case "keysetRepeated":
                    listUsers.Keyset =
                    [
                        new() { Column = "age", Order = "asc" },
                        new() { Column = "age", Order = "desc" },
                    ];
                    break;
                case "keysetBadOrder":
                    listUsers.Keyset = [new() { Column = "age", Order = "up" }];
                    break;
                case "timeoutZero":
                    getUser.Timeout = 0;
                    break;
                case "timeoutNegative":
                    getUser.Timeout = -5;
                    break;
                case "defaultTimeout":
                    options.V3.QueryTimeout = 0;
                    break;
                default:
                    throw new ArgumentOutOfRangeException(nameof(rule), rule, null);
            }
        });

        Assert.Contains(expected, problems);
    }

    private static string WriteManifest(string json)
    {
        var path = Path.Combine(Path.GetTempPath(), "ja_manifest_" + Guid.NewGuid().ToString("N") + ".json");
        File.WriteAllText(path, json);
        return path;
    }

    [Fact]
    public void ManifestQueryIsCheckedLikeAnInlineOne()
    {
        // Contract B.3.2: a manifest-only query loads through
        // V3.Manifest + LoadManifest and is checked by the same rules; a
        // broken manifest query is reported, its valid neighbour is not.
        var path = WriteManifest("""
            {
              "queries": {
                "manifestUser": {
                  "kind": "read",
                  "connection": "main",
                  "sql": "SELECT id, name FROM users WHERE id = :id",
                  "params": ["id"],
                  "param_types": { "id": "number" },
                  "row": { "id": "number", "name": "string" }
                },
                "manifestBroken": {
                  "kind": "read",
                  "connection": "main",
                  "sql": "SELECT id FROM users WHERE id = :id AND age = :undeclared",
                  "params": ["id"]
                }
              }
            }
            """);
        try
        {
            var options = ValidOptions();
            options.V3.Manifest = path;
            options.LoadManifest();
            var problems = V3ConfigCheck.Check(options);
            Assert.Contains("manifestBroken: placeholder :undeclared is not declared.", problems);
            Assert.DoesNotContain(problems, p => p.StartsWith("manifestUser:", StringComparison.Ordinal));
            Assert.DoesNotContain(problems, p => p.StartsWith("getUser:", StringComparison.Ordinal));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void DuplicateInlineAndManifestQueryIsReported()
    {
        var path = WriteManifest("""
            {
              "queries": {
                "getUser": {
                  "kind": "read",
                  "connection": "main",
                  "sql": "SELECT id, name FROM users WHERE id = :id",
                  "params": ["id"]
                }
              }
            }
            """);
        try
        {
            var options = ValidOptions();
            options.V3.Manifest = path;
            options.LoadManifest();
            Assert.True(options.V3.IsManifestDuplicate("getUser"));
            Assert.Contains("getUser: the query is declared both inline and in the query manifest.",
                V3ConfigCheck.Check(options));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void MissingManifestIsReportedAndLeavesInlineQueries()
    {
        var options = ValidOptions();
        options.V3.Manifest = Path.Combine(Path.GetTempPath(), "ja_no_such_manifest_" + Guid.NewGuid().ToString("N") + ".json");
        options.LoadManifest();
        var problems = V3ConfigCheck.Check(options);
        Assert.Contains(problems, p => p.Contains("could not be read or parsed", StringComparison.Ordinal));
        // Inline queries are untouched: no extra problems beyond the report.
        Assert.Equal(1, problems.Count);
        Assert.True(options.V3.Queries.ContainsKey("getUser"));
    }

    [Fact]
    public void UnparsableManifestIsReportedAndLeavesInlineQueries()
    {
        var path = WriteManifest("not json {");
        try
        {
            var options = ValidOptions();
            options.V3.Manifest = path;
            options.LoadManifest();
            Assert.Contains(V3ConfigCheck.Check(options),
                p => p.Contains("could not be read or parsed", StringComparison.Ordinal));
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public async Task ManifestQueryServesAndDuplicateAnswers500()
    {
        // Contract B.3.2 end to end: a manifest-only write runs; a name
        // declared both inline (the factory's v3GetUser) and in the
        // manifest answers 500 server_error.
        var path = WriteManifest("""
            {
              "queries": {
                "manifestInsert": {
                  "kind": "write",
                  "connection": "main",
                  "sql": "INSERT INTO users (name, age) VALUES (:name, :age)",
                  "params": ["name", "age"]
                },
                "v3GetUser": {
                  "kind": "read",
                  "connection": "main",
                  "sql": "SELECT id, name, age FROM users WHERE id = :id",
                  "params": ["id"]
                }
              }
            }
            """);
        try
        {
            using var harness = new AdapterHarness(
                services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>(),
                extraConfig: new Dictionary<string, string?>
            {
                ["JsonAdapter:V3:Manifest"] = path,
            });

            var (status, body) = await V3Http.PostAsync(harness.Client,
                new System.Text.Json.Nodes.JsonObject
                {
                    ["name"] = "manifestInsert",
                    ["params"] = new System.Text.Json.Nodes.JsonObject { ["name"] = "erin", ["age"] = 26 },
                });
            Assert.Equal(200, status);
            Assert.Equal(1, (int?)body["affected"]);

            using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3GetUser"), ("params", """{"id":1}""")));
            await V3Http.AssertProblemAsync(response, 500, "server_error");
        }
        finally
        {
            File.Delete(path);
        }
    }

    [Fact]
    public void DoubleColonCastIsNotAPlaceholder()
    {
        var problems = Problems(options =>
        {
            options.V3.Queries["getUser"].Sql = "SELECT id, (age::text) AS age_text FROM users WHERE id = :id";
        });
        Assert.Empty(problems);
    }

    [Fact]
    public void SeveralProblemsReturnAllOfThem()
    {
        var problems = Problems(options =>
        {
            options.V3.Queries["getUser"].Connection = "missing";
            options.V3.Queries["getUser"].Sql = "SELECT id FROM users WHERE id = :id AND age = :age";
            options.V3.Queries["insertUser"].Sql = "INSERT INTO users (name, age) VALUES (:name, :age) WHERE {filters}";
            options.V3.Connections["main"].IdempotencyTable = "bad table";
        });

        Assert.Contains("getUser: the connection it names does not exist.", problems);
        Assert.Contains("getUser: placeholder :age is not declared.", problems);
        Assert.Contains("insertUser: a write query must not contain a {filters} marker.", problems);
        Assert.Contains("connection main: the configured idempotency table name is not a valid identifier.", problems);
        Assert.Equal(4, problems.Count);
    }

    [Fact]
    public async Task FilteredReadDeclaringJaLimitStillAnswers200()
    {
        // The configuration check reports a declared ja_limit parameter, but
        // the request path must not change: before the check, a filtered
        // read declaring ja_limit answered 200 (only ja_f… names were
        // refused), and it still does. The narrowed guard refuses only the
        // filter-binding family this branch actually generates.
        using var harness = new AdapterHarness(extraConfig: new Dictionary<string, string?>
        {
            ["JsonAdapter:V3:Queries:v3FilteredLimit:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3FilteredLimit:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3FilteredLimit:Sql"] = "SELECT id, name FROM users WHERE age > :ja_limit AND {filters} ORDER BY id",
            ["JsonAdapter:V3:Queries:v3FilteredLimit:Params:0"] = "ja_limit",
            ["JsonAdapter:V3:Queries:v3FilteredLimit:Filters:0"] = "name",
        });

        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3FilteredLimit"),
            ("params", """{"ja_limit":25}"""),
            ("filter", """[{"column":"name","op":"eq","value":"alice"}]"""));

        Assert.Equal(200, status);
        Assert.Equal("alice", (string?)((System.Text.Json.Nodes.JsonObject)((System.Text.Json.Nodes.JsonArray)body["data"]!)[0]!)["name"]);

        // The same declaration is still reported by the configuration check.
        var options = ValidOptions();
        options.V3.Queries["v3FilteredLimit"] = new JsonAdapterV3QueryOptions
        {
            Kind = "read",
            Connection = "main",
            Sql = "SELECT id, name FROM users WHERE age > :ja_limit AND {filters} ORDER BY id",
            Params = ["ja_limit"],
            Filters = ["name"],
        };
        Assert.Contains("v3FilteredLimit: parameter ja_limit collides with a name the engine generates.",
            V3ConfigCheck.Check(options));
    }

    [Fact]
    public async Task StartupLogsProblemsAtErrorLevelAndDoesNotStopTheApplication()
    {
        var logs = new CapturingLoggerProvider();
        using var harness = new AdapterHarness(
            services => services.AddSingleton<ILoggerProvider>(logs),
            extraConfig: new Dictionary<string, string?>
            {
                ["JsonAdapter:V3:Queries:v3Broken:Kind"] = "read",
                ["JsonAdapter:V3:Queries:v3Broken:Connection"] = "main",
                ["JsonAdapter:V3:Queries:v3Broken:Sql"] = "SELECT id FROM users WHERE id = :id AND age = :undeclared",
                ["JsonAdapter:V3:Queries:v3Broken:Params:0"] = "id",
            });

        // The application started (the harness client exists) and logged the
        // problem at error level.
        Assert.Contains(
            logs.Entries,
            entry => entry.Level == LogLevel.Error
                && entry.Message.Contains("v3Broken: placeholder :undeclared is not declared.", StringComparison.Ordinal));

        // A valid query from the same configuration is still served.
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3GetUser"), ("params", """{"id":1}"""));
        Assert.Equal(200, status);
        Assert.Equal("alice", (string?)((System.Text.Json.Nodes.JsonObject)((System.Text.Json.Nodes.JsonArray)body["data"]!)[0]!)["name"]);

        // The broken query itself still answers its existing 500.
        using var response = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query(("name", "v3Broken"), ("params", """{"id":1}""")));
        await V3Http.AssertProblemAsync(response, 500, "server_error");
    }

    /// <summary>An ILoggerProvider that records formatted messages with their levels.</summary>
    private sealed class CapturingLoggerProvider : ILoggerProvider
    {
        public List<(LogLevel Level, string Message)> Entries { get; } = [];

        public ILogger CreateLogger(string categoryName) => new CapturingLogger(Entries);

        public void Dispose()
        {
        }
    }

    private sealed class CapturingLogger(List<(LogLevel Level, string Message)> entries) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state)
            where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            entries.Add((logLevel, formatter(state, exception)));
        }
    }
}
