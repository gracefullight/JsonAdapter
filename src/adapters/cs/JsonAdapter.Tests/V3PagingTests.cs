using System.Collections.Concurrent;
using System.Data;
using System.Data.Common;
using System.Text.Json.Nodes;
using Microsoft.Data.Sqlite;
using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Strict v3 paging (contract B.6) against v3ListUsers: paging only when page
/// is present, integers only, size clamped to the configured max, the default
/// size when size is absent, and the {page,size,total} envelope with no
/// total_pages. The factory config sets DefaultSize 2 and MaxSize 3.
/// </summary>
public sealed class V3PagingTests
{
    [Fact]
    public async Task PagedReadReturnsThePageEnvelope()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "2"), ("size", "2"));

        Assert.Equal(200, status);
        var data = (JsonArray)body["data"]!;
        Assert.Equal(2, data.Count);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(2, (int?)page["page"]);
        Assert.Equal(2, (int?)page["size"]);
        Assert.Equal(4, (int?)page["total"]);
        Assert.Null(page["total_pages"]);
        Assert.Equal("carol", (string?)((JsonObject)data[0]!)["name"]);
    }

    [Fact]
    public async Task MissingSizeUsesTheConfiguredDefault()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"), ("page", "1"));

        Assert.Equal(200, status);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(2, (int?)page["size"]);
        Assert.Equal(2, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task SizeAboveTheMaxIsClamped()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "50"));

        Assert.Equal(200, status);
        Assert.Equal(3, (int?)((JsonObject)body["page"]!)["size"]);
        Assert.Equal(3, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task SizeWithoutPageIsIgnored()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.NotNull(body["data"]);
        Assert.Null(body["page"]);
        Assert.Equal(4, ((JsonArray)body["data"]!).Count);
    }

    [Fact]
    public async Task PageBeyondTheLastReturnsNoRowsButTheTotal()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "9"), ("size", "2"));

        Assert.Equal(200, status);
        Assert.Empty((JsonArray)body["data"]!);
        Assert.Equal(4, (int?)((JsonObject)body["page"]!)["total"]);
    }

    [Fact]
    public async Task NonIntegerPageAndSizeAreA400Problem()
    {
        using var harness = new AdapterHarness();
        foreach (var value in new[] { "one", "1.5", "" })
        {
            using var page = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", value)));
            await V3Http.AssertProblemAsync(page, 400, "bad_request");

            using var size = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", "1"), ("size", value)));
            await V3Http.AssertProblemAsync(size, 400, "bad_request");
        }
    }

    [Fact]
    public async Task PageOrSizeBelowOneIsA400Problem()
    {
        using var harness = new AdapterHarness();
        foreach (var value in new[] { "0", "-1" })
        {
            using var page = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", value)));
            await V3Http.AssertProblemAsync(page, 400, "bad_request");

            using var size = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", "1"), ("size", value)));
            await V3Http.AssertProblemAsync(size, 400, "bad_request");
        }
    }

    [Fact]
    public async Task PagedReadHonorsFiltersAndCountsTheFilteredSet()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "2"),
            ("filter", """[{"column":"age","op":"gte","value":30}]"""));

        Assert.Equal(200, status);
        Assert.Equal(2, ((JsonArray)body["data"]!).Count);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(3, (int?)page["total"]);
    }

    [Fact]
    public async Task TotalFalseOnAFullPageReportsHasMoreWithoutTotalOrCount()
    {
        // Four rows at size 2: page 1 is full and a third row exists.
        RecordingProvider.Reset();
        using var harness = new PagingRecordingHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "1"), ("size", "2"), ("total", "false"));

        Assert.Equal(200, status);
        var data = (JsonArray)body["data"]!;
        Assert.Equal(2, data.Count);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(1, (int?)page["page"]);
        Assert.Equal(2, (int?)page["size"]);
        Assert.True((bool?)page["hasMore"]);
        Assert.Null(page["total"]);

        // The statement recorder proves no COUNT was prepared or executed.
        Assert.DoesNotContain(RecordingProvider.Statements, sql => sql.Contains("COUNT(*)"));
    }

    [Fact]
    public async Task TotalFalseOnTheLastPageReportsNoMore()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsers"), ("page", "2"), ("size", "2"), ("total", "false"));

        Assert.Equal(200, status);
        var page = (JsonObject)body["page"]!;
        Assert.False((bool?)page["hasMore"]);
        Assert.Null(page["total"]);
        Assert.Equal("carol", (string?)((JsonObject)((JsonArray)body["data"]!)[0]!)["name"]);
    }

    [Fact]
    public async Task KeysetWalkReturnsEveryRowOnceInOrder()
    {
        using var harness = new AdapterHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsersKeyset"), ("after", ""), ("size", "2"));

        Assert.Equal(200, status);
        var data = (JsonArray)body["data"]!;
        // created_at desc (the factory keyset): dave (04-01), carol (03-01).
        Assert.Equal("dave", (string?)((JsonObject)data[0]!)["name"]);
        Assert.Equal("carol", (string?)((JsonObject)data[1]!)["name"]);
        var page = (JsonObject)body["page"]!;
        Assert.Equal(2, (int?)page["size"]);
        Assert.True((bool?)page["hasMore"]);
        var cursor = (string?)page["next"];
        Assert.False(string.IsNullOrEmpty(cursor));

        var (status2, body2) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsersKeyset"), ("after", cursor!), ("size", "2"));
        Assert.Equal(200, status2);
        var data2 = (JsonArray)body2["data"]!;
        Assert.Equal("bob", (string?)((JsonObject)data2[0]!)["name"]);
        Assert.Equal("alice", (string?)((JsonObject)data2[1]!)["name"]);
        var page2 = (JsonObject)body2["page"]!;
        Assert.False((bool?)page2["hasMore"]);
        Assert.True(page2["next"] is null || page2["next"]!.GetValueKind() == System.Text.Json.JsonValueKind.Null);
    }

    [Fact]
    public async Task KeysetWithPageIsBadRequest()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, System.Net.Http.HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query([("name", "v3ListUsersKeyset"), ("after", ""), ("page", "1")]));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task KeysetWithTotalIsBadRequest()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, System.Net.Http.HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query([("name", "v3ListUsersKeyset"), ("after", ""), ("total", "false")]));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task KeysetOnQueryWithoutKeysetIsBadRequest()
    {
        using var harness = new AdapterHarness();
        using var response = await V3Http.SendAsync(harness.Client, System.Net.Http.HttpMethod.Get,
            "/json_adapter?" + TestHttp.Query([("name", "v3ListUsers"), ("after", "")]));
        await V3Http.AssertProblemAsync(response, 400, "bad_request");
    }

    [Fact]
    public async Task MalformedCursorIsBadRequest()
    {
        using var harness = new AdapterHarness();
        foreach (var cursor in new[]
        {
            "not a cursor!!",
            "eyJ2IjoxLCJ2YWx1ZXMiOls0MF19",
            "eyJ2IjoxLCJ2YWx1ZXMiOls0MCx7fV19",
            "eyJ2IjoyLCJ2YWx1ZXMiOls0MCwyXX0",
            "eyJ2IjoxLCJ2YWx1ZXMiOls0MCxudWxsXX0",
        })
        {
            using var response = await V3Http.SendAsync(harness.Client, System.Net.Http.HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query([("name", "v3ListUsersKeyset"), ("after", cursor)]));
            await V3Http.AssertProblemAsync(response, 400, "bad_request");
        }
    }

    [Fact]
    public async Task KeysetReadRunsNoCount()
    {
        RecordingProvider.Reset();
        using var harness = new PagingRecordingHarness();
        var (status, body) = await V3Http.GetAsync(harness.Client,
            ("name", "v3ListUsersKeyset"), ("after", ""), ("size", "2"));

        Assert.Equal(200, status);
        Assert.True((bool?)((JsonObject)body["page"]!)["hasMore"]);
        Assert.DoesNotContain(RecordingProvider.Statements, sql => sql.Contains("COUNT(*)"));
    }

    [Fact]
    public async Task TotalTrueAndAbsentKeepTheDefaultEnvelopeUnchanged()
    {
        using var harness = new AdapterHarness();
        foreach (var total in new string?[] { null, "true" })
        {
            var query = new List<(string, string)> { ("name", "v3ListUsers"), ("page", "2"), ("size", "2") };
            if (total is not null)
            {
                query.Add(("total", total));
            }
            var (status, body) = await V3Http.GetAsync(harness.Client, query.ToArray());

            Assert.Equal(200, status);
            var page = (JsonObject)body["page"]!;
            Assert.Equal(4, (int?)page["total"]);
            Assert.Null(page["hasMore"]);
        }
    }

    [Fact]
    public async Task DefaultPagedReadRunsCountAndPageInOneTransaction()
    {
        RecordingProvider.Reset();
        RecordingProvider.RecordingEnabled = true;
        try
        {
            using var harness = new PagingRecordingHarness();
            var (status, body) = await V3Http.GetAsync(harness.Client,
                ("name", "v3ListUsers"), ("page", "1"), ("size", "2"));

            Assert.Equal(200, status);
            Assert.Equal(4, (int?)((JsonObject)body["page"]!)["total"]);

            // One transaction began and committed; the COUNT and the page
            // statement both ran inside it (between begin and commit).
            Assert.Single(RecordingProvider.BegunTransactions);
            Assert.Single(RecordingProvider.CommittedTransactions);
            Assert.Empty(RecordingProvider.RolledBackTransactions);
            var transaction = RecordingProvider.BegunTransactions.Single();
            Assert.Contains(RecordingProvider.Statements,
                sql => sql.Contains("COUNT(*)") && RecordingProvider.StatementTransactions[sql] == transaction);
            Assert.Contains(RecordingProvider.Statements,
                sql => sql.Contains("ja_page") && RecordingProvider.StatementTransactions[sql] == transaction);
        }
        finally
        {
            RecordingProvider.RecordingEnabled = false;
        }
    }

    [Fact]
    public async Task BogusTotalIsA400Problem()
    {
        using var harness = new AdapterHarness();
        foreach (var value in new[] { "bogus", "1", "0", "yes", "" })
        {
            using var page = await V3Http.SendAsync(harness.Client, HttpMethod.Get,
                "/json_adapter?" + TestHttp.Query(("name", "v3ListUsers"), ("page", "1"), ("size", "2"), ("total", value)));
            await V3Http.AssertProblemAsync(page, 400, "bad_request");
        }
    }

    [Fact]
    public async Task TotalWithoutPageIsIgnoredLikeSize()
    {
        // The documented rule (B.6): without page, total is ignored exactly
        // as size is — no paging envelope, no refusal, even for bogus values.
        using var harness = new AdapterHarness();
        foreach (var value in new[] { "false", "true", "bogus" })
        {
            var (status, body) = await V3Http.GetAsync(harness.Client, ("name", "v3ListUsers"), ("total", value));

            Assert.Equal(200, status);
            Assert.Null(body["page"]);
            Assert.Equal(4, ((JsonArray)body["data"]!).Count);
        }
    }
}

/// <summary>
/// Boots the adapter against SQLite through a recording provider whose
/// invariant name contains "sqlite", so the statement log captures every
/// prepared command and the transaction each one ran in. Seeding and the
/// other connection keep the stock SQLite factory.
/// </summary>
internal sealed class PagingRecordingHarness : IDisposable
{
    public JsonAdapterFactory Factory { get; }
    public HttpClient Client { get; }

    public PagingRecordingHarness()
    {
        RecordingProvider.Register();
        Factory = new JsonAdapterFactory(extraConfig: new Dictionary<string, string?>
        {
            ["JsonAdapter:V3:Connections:main:Provider"] = RecordingProvider.InvariantName,
        });
        Client = Factory.CreateClient();
    }

    public void Dispose()
    {
        Client.Dispose();
        Factory.Dispose();
    }
}

/// <summary>
/// A DbProviderFactory over Microsoft.Data.Sqlite that records each prepared
/// statement's SQL and the transaction it was enlisted in, plus every begun,
/// committed and rolled-back transaction. Registered once under the
/// "JaTestRecordingSqlite" invariant name (which still contains "sqlite", so
/// the adapter's snapshot-isolation detection treats it as SQLite).
/// </summary>
internal sealed class RecordingProvider : DbProviderFactory
{
    public const string InvariantName = "JaTestRecordingSqlite";

    public static readonly ConcurrentBag<string> Statements = new();
    public static readonly ConcurrentDictionary<string, RecordingTransaction?> StatementTransactions = new();
    public static readonly ConcurrentBag<RecordingTransaction> BegunTransactions = new();
    public static readonly ConcurrentBag<object> CommittedTransactions = new();
    public static readonly ConcurrentBag<object> RolledBackTransactions = new();
    public static volatile bool RecordingEnabled = true;

    private static bool registered;

    public static void Register()
    {
        if (registered)
        {
            return;
        }
        DbProviderFactories.RegisterFactory(InvariantName, new RecordingProvider());
        registered = true;
    }

    public static void Reset()
    {
        while (Statements.TryTake(out _)) { }
        StatementTransactions.Clear();
        while (BegunTransactions.TryTake(out _)) { }
        while (CommittedTransactions.TryTake(out _)) { }
        while (RolledBackTransactions.TryTake(out _)) { }
    }

    public override DbConnection CreateConnection()
    {
        return new RecordingConnection(new SqliteConnection());
    }

    private sealed class RecordingConnection(DbConnection inner) : DbConnection
    {
        public override string? ConnectionString { get => inner.ConnectionString; set => inner.ConnectionString = value; }
        public override string Database => inner.Database;
        public override string DataSource => inner.DataSource;
        public override string ServerVersion => inner.ServerVersion;
        public override ConnectionState State => inner.State;
        public override void Open() => inner.Open();
        public override void Close() => inner.Close();
        public override void ChangeDatabase(string databaseName) => inner.ChangeDatabase(databaseName);
        protected override DbTransaction BeginDbTransaction(IsolationLevel isolationLevel)
        {
            var transaction = new RecordingTransaction(inner.BeginTransaction(isolationLevel));
            if (RecordingEnabled)
            {
                BegunTransactions.Add(transaction);
            }
            return transaction;
        }
        protected override DbCommand CreateDbCommand() => new RecordingCommand(inner.CreateCommand());
        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                inner.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    private sealed class RecordingCommand(DbCommand inner) : DbCommand
    {
        public override string? CommandText { get => inner.CommandText; set => inner.CommandText = value; }
        public override int CommandTimeout { get => inner.CommandTimeout; set => inner.CommandTimeout = value; }
        public override CommandType CommandType { get => inner.CommandType; set => inner.CommandType = value; }
        public override bool DesignTimeVisible { get => inner.DesignTimeVisible; set => inner.DesignTimeVisible = value; }
        public override UpdateRowSource UpdatedRowSource { get => inner.UpdatedRowSource; set => inner.UpdatedRowSource = value; }
        protected override DbConnection? DbConnection { get => inner.Connection; set => inner.Connection = value; }
        protected override DbParameterCollection DbParameterCollection => inner.Parameters;
        private RecordingTransaction? recordingTransaction;

        // Unwrap: the recorder's transaction must never reach the inner
        // provider, which only accepts its own transaction type. The wrapper
        // is remembered so Record() can attribute the statement to it.
        protected override DbTransaction? DbTransaction
        {
            get => recordingTransaction ?? inner.Transaction;
            set
            {
                recordingTransaction = value as RecordingTransaction;
                inner.Transaction = recordingTransaction?.Inner ?? value;
            }
        }
        public override void Cancel() => inner.Cancel();
        public override int ExecuteNonQuery() => inner.ExecuteNonQuery();
        public override object? ExecuteScalar() => inner.ExecuteScalar();
        public override void Prepare() => inner.Prepare();
        protected override DbParameter CreateDbParameter() => inner.CreateParameter();
        protected override DbDataReader ExecuteDbDataReader(CommandBehavior behavior) => inner.ExecuteReader(behavior);

        private void Record()
        {
            if (!RecordingEnabled)
            {
                return;
            }
            var sql = inner.CommandText ?? "";
            Statements.Add(sql);
            // DbTransaction here is this wrapper's view (the recording
            // transaction when enlisted), not the inner provider's.
            StatementTransactions[sql] = DbTransaction as RecordingTransaction;
        }

        public override Task<int> ExecuteNonQueryAsync(CancellationToken cancellationToken)
        {
            Record();
            return inner.ExecuteNonQueryAsync(cancellationToken);
        }

        public override Task<object?> ExecuteScalarAsync(CancellationToken cancellationToken)
        {
            Record();
            return inner.ExecuteScalarAsync(cancellationToken);
        }

        protected override Task<DbDataReader> ExecuteDbDataReaderAsync(CommandBehavior behavior, CancellationToken cancellationToken)
        {
            Record();
            return inner.ExecuteReaderAsync(behavior, cancellationToken);
        }
    }

    public sealed class RecordingTransaction(DbTransaction inner) : DbTransaction
    {
        public DbTransaction Inner => inner;

        public override IsolationLevel IsolationLevel => inner.IsolationLevel;
        protected override DbConnection? DbConnection => inner.Connection;
        public override void Commit() => inner.Commit();
        public override void Rollback() => inner.Rollback();
        public override Task CommitAsync(CancellationToken cancellationToken)
        {
            if (RecordingEnabled)
            {
                CommittedTransactions.Add(this);
            }
            return inner.CommitAsync(cancellationToken);
        }

        public override Task RollbackAsync(CancellationToken cancellationToken)
        {
            if (RecordingEnabled)
            {
                RolledBackTransactions.Add(this);
            }
            return inner.RollbackAsync(cancellationToken);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                inner.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
