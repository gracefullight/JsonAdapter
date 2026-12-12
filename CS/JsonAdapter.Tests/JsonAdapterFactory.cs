using System.Data.Common;
using System.Text.Json.Nodes;
using JsonAdapter;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Data.Sqlite;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;

namespace JsonAdapter.Tests;

/// <summary>
/// Boots the adapter with an in-memory config and a fresh SQLite database per
/// instance — the same way the PHP suite runs against SQLite. The keys mirror
/// the JsonAdapter section of appsettings.json; extraConfig entries override
/// the base ones. Paging defaults (size 2, max 3) and the filter cap (3) are
/// deliberately small so the caps are cheap to exercise.
/// </summary>
public sealed class JsonAdapterFactory : WebApplicationFactory<Program>
{
    private static readonly object SqliteGate = new();
    private static bool sqliteRegistered;

    private readonly Dictionary<string, string?> config;
    private readonly Action<IServiceCollection>? configureServices;
    private readonly bool isolateConfig;

    public string DbFile { get; }

    public string? UploadDir { get; }

    public JsonAdapterFactory(
        Action<IServiceCollection>? configureServices = null,
        bool debug = false,
        bool withUploads = false,
        Dictionary<string, string?>? extraConfig = null,
        bool isolateConfig = false)
    {
        this.isolateConfig = isolateConfig;
        RegisterSqlite();
        DbFile = Path.Combine(Path.GetTempPath(), "ja_test_" + Guid.NewGuid().ToString("N") + ".db");
        if (withUploads)
        {
            UploadDir = Path.Combine(Path.GetTempPath(), "ja_uploads_" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(UploadDir);
        }
        SeedDatabase();
        config = BuildConfig(DbFile, UploadDir, debug);
        if (extraConfig is not null)
        {
            foreach (var (key, value) in extraConfig)
            {
                config[key] = value;
            }
        }
        this.configureServices = configureServices;
    }

    private void SeedDatabase()
    {
        using var connection = new SqliteConnection("Data Source=" + DbFile);
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE users (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                age INTEGER,
                created_at TEXT
            );
            INSERT INTO users (name, age, created_at) VALUES ('alice', 30, '2026-01-01');
            INSERT INTO users (name, age, created_at) VALUES ('bob', 40, '2026-02-01');
            INSERT INTO users (name, age, created_at) VALUES ('carol', 20, '2026-03-01');
            INSERT INTO users (name, age, created_at) VALUES ('dave', 50, '2026-04-01');
            CREATE TABLE ja_idempotency_keys (
                idempotency_key TEXT PRIMARY KEY,
                fingerprint TEXT NOT NULL,
                response_body TEXT NULL,
                created_at TEXT NOT NULL
            );
            CREATE TABLE ja_uploads (
                path TEXT PRIMARY KEY,
                claimed INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL
            );
            """;
        command.ExecuteNonQuery();
    }

    public static Dictionary<string, string?> BuildConfig(string dbFile, string? uploadDir, bool debug)
    {
        var config = new Dictionary<string, string?>
        {
            ["JsonAdapter:Debug"] = debug ? "true" : "false",
            ["JsonAdapter:DefaultHost"] = "main",
            ["JsonAdapter:Paging:DefaultSize"] = "2",
            ["JsonAdapter:Paging:MaxSize"] = "3",
            ["JsonAdapter:Filters:MaxInValues"] = "3",
            ["JsonAdapter:Hosts:main:Provider"] = "Microsoft.Data.Sqlite",
            ["JsonAdapter:Hosts:main:ConnectionString"] = "Data Source=" + dbFile + ";Pooling=False",
            ["JsonAdapter:Hosts:main:Queries:getUser:Sql"] = "SELECT id, name, age FROM users WHERE id = ?",
            ["JsonAdapter:Hosts:main:Queries:getUser:Filters:0"] = "id",
            ["JsonAdapter:Hosts:main:Queries:getUser:Filters:1"] = "name",
            ["JsonAdapter:Hosts:main:Queries:getUser:Filters:2"] = "age",
            ["JsonAdapter:Hosts:main:Queries:listUsers:Sql"] = "SELECT id, name, age FROM users WHERE {filters}",
            ["JsonAdapter:Hosts:main:Queries:listUsers:Filters:0"] = "id",
            ["JsonAdapter:Hosts:main:Queries:listUsers:Filters:1"] = "name",
            ["JsonAdapter:Hosts:main:Queries:listUsers:Filters:2"] = "age",
            ["JsonAdapter:Hosts:main:Queries:listUsers:Filters:3"] = "created_at",
            ["JsonAdapter:Hosts:main:Queries:insertUser:Sql"] = "INSERT INTO users (name, age) VALUES (?, ?)",
            ["JsonAdapter:Hosts:main:Queries:insertUser:Write"] = "true",
            ["JsonAdapter:Hosts:main:Queries:updateUser:Sql"] = "UPDATE users SET name = ? WHERE {filters}",
            ["JsonAdapter:Hosts:main:Queries:updateUser:Write"] = "true",
            ["JsonAdapter:Hosts:main:Queries:updateUser:Filters:0"] = "id",
            ["JsonAdapter:Hosts:main:Queries:updateUser:Filters:1"] = "name",
            ["JsonAdapter:Hosts:main:Queries:deleteUser:Sql"] = "DELETE FROM users WHERE {filters}",
            ["JsonAdapter:Hosts:main:Queries:deleteUser:Write"] = "true",
            ["JsonAdapter:Hosts:main:Queries:deleteUser:Filters:0"] = "id",
            ["JsonAdapter:Hosts:main:Queries:customReport:Sql"] = "SELECT name FROM users WHERE age > ?",
            ["JsonAdapter:Hosts:main:Queries:customReport:Custom"] = "true",
            ["JsonAdapter:Hosts:main:Queries:customReport:Filters:0"] = "age",
            ["JsonAdapter:V3:Connections:main:Provider"] = "Microsoft.Data.Sqlite",
            ["JsonAdapter:V3:Connections:main:ConnectionString"] = "Data Source=" + dbFile + ";Pooling=False",
            ["JsonAdapter:V3:Connections:main:IdempotencyTable"] = "ja_idempotency_keys",
            // A second connection onto the same database file, so a batch mixing
            // connections can be refused (and verified to have run nothing).
            ["JsonAdapter:V3:Connections:other:Provider"] = "Microsoft.Data.Sqlite",
            ["JsonAdapter:V3:Connections:other:ConnectionString"] = "Data Source=" + dbFile + ";Pooling=False",
            ["JsonAdapter:V3:Queries:v3GetUser:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3GetUser:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3GetUser:Sql"] = "SELECT id, name, age FROM users WHERE id = :id",
            ["JsonAdapter:V3:Queries:v3GetUser:Params:0"] = "id",
            ["JsonAdapter:V3:Queries:v3GetUsersByIds:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3GetUsersByIds:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3GetUsersByIds:Sql"] = "SELECT id, name, age FROM users WHERE id IN (:ids) ORDER BY id",
            ["JsonAdapter:V3:Queries:v3GetUsersByIds:Params:0"] = "ids",
            ["JsonAdapter:V3:Queries:v3GetUsersByIds:ArrayParams:0"] = "ids",
            ["JsonAdapter:V3:Queries:v3GetUsersByIdsTwice:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3GetUsersByIdsTwice:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3GetUsersByIdsTwice:Sql"] = "SELECT id, name, age FROM users WHERE id IN (:ids) OR id IN (:ids) ORDER BY id",
            ["JsonAdapter:V3:Queries:v3GetUsersByIdsTwice:Params:0"] = "ids",
            ["JsonAdapter:V3:Queries:v3GetUsersByIdsTwice:ArrayParams:0"] = "ids",
            ["JsonAdapter:V3:Queries:v3DeactivateUsers:Kind"] = "write",
            ["JsonAdapter:V3:Queries:v3DeactivateUsers:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3DeactivateUsers:Sql"] = "UPDATE users SET age = 0 WHERE id IN (:ids)",
            ["JsonAdapter:V3:Queries:v3DeactivateUsers:Params:0"] = "ids",
            ["JsonAdapter:V3:Queries:v3DeactivateUsers:ArrayParams:0"] = "ids",
            ["JsonAdapter:V3:Queries:v3ListUsers:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3ListUsers:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3ListUsers:Sql"] = "SELECT id, name, age FROM users WHERE {filters} ORDER BY id",
            ["JsonAdapter:V3:Queries:v3ListUsers:Filters:0"] = "id",
            ["JsonAdapter:V3:Queries:v3ListUsers:Filters:1"] = "name",
            ["JsonAdapter:V3:Queries:v3ListUsers:Filters:2"] = "age",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Sql"] = "SELECT id, name, age, created_at FROM users WHERE {filters}",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Filters:0"] = "id",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Filters:1"] = "name",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Filters:2"] = "age",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Filters:3"] = "created_at",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Keyset:0:Column"] = "created_at",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Keyset:0:Order"] = "desc",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Keyset:1:Column"] = "id",
            ["JsonAdapter:V3:Queries:v3ListUsersKeyset:Keyset:1:Order"] = "desc",
            ["JsonAdapter:V3:Queries:v3InsertUser:Kind"] = "write",
            ["JsonAdapter:V3:Queries:v3InsertUser:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3InsertUser:Sql"] = "INSERT INTO users (name, age) VALUES (:name, :age)",
            ["JsonAdapter:V3:Queries:v3InsertUser:Params:0"] = "name",
            ["JsonAdapter:V3:Queries:v3InsertUser:Params:1"] = "age",
            ["JsonAdapter:V3:Queries:v3UpdateUser:Kind"] = "write",
            ["JsonAdapter:V3:Queries:v3UpdateUser:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3UpdateUser:Sql"] = "UPDATE users SET age = :age WHERE id = :id",
            ["JsonAdapter:V3:Queries:v3UpdateUser:Params:0"] = "age",
            ["JsonAdapter:V3:Queries:v3UpdateUser:Params:1"] = "id",
            ["JsonAdapter:V3:Queries:v3GetOwnUser:Kind"] = "read",
            ["JsonAdapter:V3:Queries:v3GetOwnUser:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3GetOwnUser:Sql"] = "SELECT id, name, age FROM users WHERE id = :userId",
            ["JsonAdapter:V3:Queries:v3GetOwnUser:ServerParams:0"] = "userId",
            ["JsonAdapter:V3:Queries:v3RenameOwnUser:Kind"] = "write",
            ["JsonAdapter:V3:Queries:v3RenameOwnUser:Connection"] = "main",
            ["JsonAdapter:V3:Queries:v3RenameOwnUser:Sql"] = "UPDATE users SET name = :name WHERE id = :userId",
            ["JsonAdapter:V3:Queries:v3RenameOwnUser:Params:0"] = "name",
            ["JsonAdapter:V3:Queries:v3RenameOwnUser:ServerParams:0"] = "userId",
            ["JsonAdapter:V3:Queries:v3InsertUserOther:Kind"] = "write",
            ["JsonAdapter:V3:Queries:v3InsertUserOther:Connection"] = "other",
            ["JsonAdapter:V3:Queries:v3InsertUserOther:Sql"] = "INSERT INTO users (name, age) VALUES (:name, :age)",
            ["JsonAdapter:V3:Queries:v3InsertUserOther:Params:0"] = "name",
            ["JsonAdapter:V3:Queries:v3InsertUserOther:Params:1"] = "age",
        };
        if (uploadDir is not null)
        {
            config["JsonAdapter:Uploads:Folders:doc:Dir"] = uploadDir;
            config["JsonAdapter:Uploads:Folders:doc:Url"] = "/storage/doc";
            config["JsonAdapter:Uploads:DefaultType"] = "document";
            config["JsonAdapter:Uploads:Types:image:Extensions:0"] = "png";
            config["JsonAdapter:Uploads:Types:image:MimeTypes:0"] = "image/png";
            config["JsonAdapter:Uploads:Types:image:MaxSize"] = "1000";
            config["JsonAdapter:Uploads:Types:image:MaxWidth"] = "2";
            config["JsonAdapter:Uploads:Types:image:MaxHeight"] = "2";
            config["JsonAdapter:Uploads:Types:document:Extensions:0"] = "txt";
            config["JsonAdapter:Uploads:Types:document:MimeTypes:0"] = "text/plain";
            config["JsonAdapter:Uploads:Types:document:MaxSize"] = "100";
        }
        return config;
    }

    protected override void ConfigureWebHost(IWebHostBuilder builder)
    {
        if (isolateConfig)
        {
            // Clear the default sources (appsettings.json ships in the test
            // output and its indexed upload lists merge by index with ours,
            // leaking entries the fixture policy forbids) so this factory's
            // in-memory config is the only source. The conformance harness
            // uses it; the hand-written tests keep the shipped file.
            builder.ConfigureAppConfiguration((_, configuration) => configuration.Sources.Clear());
        }
        builder.ConfigureAppConfiguration((_, configuration) => configuration.AddInMemoryCollection(config));
        if (configureServices is not null)
        {
            builder.ConfigureServices(configureServices);
        }
    }

    protected override void Dispose(bool disposing)
    {
        base.Dispose(disposing);
        try
        {
            File.Delete(DbFile);
        }
        catch (IOException)
        {
        }
        if (UploadDir is not null)
        {
            try
            {
                Directory.Delete(UploadDir, true);
            }
            catch (IOException)
            {
            }
        }
    }

    private static void RegisterSqlite()
    {
        lock (SqliteGate)
        {
            if (!sqliteRegistered)
            {
                DbProviderFactories.RegisterFactory("Microsoft.Data.Sqlite", SqliteFactory.Instance);
                sqliteRegistered = true;
            }
        }
    }
}

/// <summary>A factory plus its client, disposed together per test.</summary>
public sealed class AdapterHarness : IDisposable
{
    public JsonAdapterFactory Factory { get; }
    public HttpClient Client { get; }

    public AdapterHarness(
        Action<IServiceCollection>? configureServices = null,
        bool debug = false,
        Dictionary<string, string?>? extraConfig = null)
    {
        Factory = new JsonAdapterFactory(configureServices, debug, extraConfig: extraConfig);
        Client = Factory.CreateClient();
    }

    public void Dispose()
    {
        Client.Dispose();
        Factory.Dispose();
    }
}

/// <summary>A harness with the upload folder configured; auth defaults to AllowAllAuth.</summary>
public sealed class UploadHarness : IDisposable
{
    public JsonAdapterFactory Factory { get; }
    public HttpClient Client { get; }
    public string UploadDir => Factory.UploadDir!;

    public UploadHarness(
        Action<IServiceCollection>? configureServices = null,
        Dictionary<string, string?>? extraConfig = null)
    {
        configureServices ??= services => services.AddSingleton<IJsonAdapterAuth, AllowAllAuth>();
        Factory = new JsonAdapterFactory(configureServices, withUploads: true, extraConfig: extraConfig);
        Client = Factory.CreateClient();
    }

    public void Dispose()
    {
        Client.Dispose();
        Factory.Dispose();
    }

    public Task<(int Status, JsonObject Body)> UploadAsync(string? fileName, byte[]? content, params (string Key, string Value)[] fields)
    {
        return TestHttp.PostUploadAsync(Client, fileName, content, fields);
    }

    public Task<(int Status, JsonObject Body)> UploadV3Async(string? fileName, byte[]? content, params (string Key, string Value)[] fields)
    {
        return TestHttp.PostUploadAsync(Client, fileName, content, "3", fields);
    }
}
