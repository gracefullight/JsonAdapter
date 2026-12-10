# .NET adapter

An implementation of the JsonAdapter backend contract
([../docs/backend-contract.md](../docs/backend-contract.md)) as an ASP.NET
Core minimal API on .NET 10: one small project, ADO.NET through
`System.Data.Common` so any provider works (SQLite via Microsoft.Data.Sqlite
is used by the tests), parameterized commands only, and no other dependency.

## Endpoints

| Path | What it does |
| --- | --- |
| `POST/GET/PUT/DELETE /json_adapter` | query endpoint |
| `POST /upload` | upload endpoint (multipart) |

## Files

| Path | What it is |
| --- | --- |
| `JsonAdapter/Program.cs` | the two endpoints and service wiring |
| `JsonAdapter/JsonAdapterOptions.cs` | the `JsonAdapter` config section |
| `JsonAdapter/QueryEngine.cs` | allowlist, filters, paging, ADO.NET execution |
| `JsonAdapter/UploadHandler.cs` | upload policy |
| `JsonAdapter/FileSignature.cs` | magic-byte content detection |
| `JsonAdapter/ImageDimensions.cs` | header-level image dimension decoding |
| `JsonAdapter/IJsonAdapterAuth.cs` | the auth hook interface |
| `JsonAdapter/SameOriginAuth.cs` | example same-origin hook |
| `JsonAdapter/appsettings.json` | documented configuration |
| `JsonAdapter.Tests/` | xUnit suite (`WebApplicationFactory` + SQLite) |

## Setup

1. Reference or deploy `CS/JsonAdapter` (host it with Kestrel behind a
   reverse proxy, or under IIS — see below). The endpoints are `/json_adapter`
   and `/upload`.
2. Edit the `JsonAdapter` section of `appsettings.json` (or your environment
   equivalent): the provider, the connection string and the query allowlist.
   `Provider` is the `DbProviderFactories` invariant name, e.g.
   `Microsoft.Data.Sqlite`, `Npgsql`, `MySqlConnector`, `Microsoft.Data.SqlClient`.
3. Register the provider factory at startup before the first query —
   `DbProviderFactories` has no registry entry until someone registers one:

   ```csharp
   DbProviderFactories.RegisterFactory("Microsoft.Data.Sqlite", SqliteFactory.Instance);
   ```

   (The shipped `Program.cs` does not register a provider: pick the one your
   deployment uses. The test project registers SQLite itself.)
4. Register your `IJsonAdapterAuth` (see below). While nothing is registered
   the adapter refuses every write (`setDBFunc`) and every upload; reads
   still run, unauthenticated — configure the hook if a query must not be
   exposed to anonymous users.
5. Make sure the process can write to the configured upload directories, and
   that they live outside the web root (or have script execution disabled).

## Config

`appsettings.json` documents every key. The short version, mirroring
`PHP/config.example.php`:

- `Hosts.<name>` — `Provider`, `ConnectionString` and the query allowlist.
  Each query has `Sql` (with `?` placeholders), optional `Write: true` for
  `setDBFunc` queries, optional `Custom: true` to opt into `getDBCust`, and
  `Filters` listing the columns dynamic conditions may use.
- A query that accepts dynamic conditions contains the `{filters}` marker
  exactly once, directly after `WHERE`; the adapter replaces it with the
  validated conditions, or with `1 = 1` when there are none. Filters sent to
  a query without the marker are refused.
- `Paging` — `DefaultSize` and `MaxSize` for reads. The client sends the
  whole paging request inside `ja_paging`: `true`/`"true"`/`1` means page 1
  at `DefaultSize`, or `{ page: 2, size: 20 }` requests them explicitly (the
  GET query string serializes it as
  `ja_paging[page]=2&ja_paging[size]=20`). The size is capped at `MaxSize`
  and the page at 10000. There is no `ja_page`/`ja_size`.
- `Filters.MaxInValues` — the longest value list an in/notin filter accepts.
- `Uploads.Folders` — the client folder name mapped to a server directory
  and an optional public URL.
- `Uploads.Types` — allowed extensions, content-detected MIME types,
  `MaxSize` and image dimension limits, keyed by the client `type` hint.

## Auth hook

```csharp
builder.Services.AddSingleton<IJsonAdapterAuth, SameOriginAuth>();
```

`SameOriginAuth` is the shipped example: reads pass, and on writes it
compares the exact request origin — the `Origin` header, or the scheme +
host + port parsed from `Referer` — against `JsonAdapter:Auth:AllowedOrigins`
and refuses when neither header is present. Exact equality only: a prefix or
substring check would let `https://your-site.example.evil.com` through.

```json
"Auth": { "AllowedOrigins": ["https://your-site.example"] }
```

Implement `IJsonAdapterAuth` yourself for a session or token check instead;
it runs for every query request and every upload, and returns `true` to
allow. `x-ja-callfrom` is client-controlled and never sufficient on its own.

## Hosting under IIS so the client URL lines up

The client calls `<script dir>/json_adapter.php` and
`<script dir>/upload.php`; the .NET endpoints have no `.php` suffix. Either
serve the built adapter script from a directory whose `.php` requests are
rewritten to the endpoints (URL Rewrite):

```xml
<rule name="JsonAdapter endpoints" stopProcessing="true">
  <match url="^(json_adapter|upload)\.php$" />
  <action type="Rewrite" url="/{R:1}" />
</rule>
```

or move the endpoints: map the routes you want in `Program.cs`
(`app.Map("/json_adapter.php", ...)` works too). IIS checklist: install the
ASP.NET Core Hosting Bundle (ANCM), set the app pool to **No Managed Code**,
and give the pool identity read/write access to the upload directories.

## Tests

```bash
dotnet test CS
```

xUnit boots the app with `WebApplicationFactory` and runs the whole contract
against a fresh SQLite database per test — no database server needed. The
tests cover the allowlist, unknown host/name, filter column/sign refusal,
injection attempts, custom queries being opt-in, writes refused without the
auth hook, `ja_paging` paging and its caps, and the upload refusals
(extension, spoofed content type, unknown folder, oversize file and image).

## Notes

- Paging and COUNT(*) wrap the query as
  `SELECT * FROM (<query>) LIMIT ? OFFSET ?` — SQLite, PostgreSQL and MySQL
  accept it; for SQL Server translate `LIMIT/OFFSET` to `OFFSET/FETCH` (or
  set the provider's compatibility level that accepts them).
- The `DATE` format hint normalizes strings with
  `DateTime.TryParse` (invariant culture) and 8-digit numbers as
  `yyyyMMdd`; unknown hints are ignored.
- `insert_id` is read from the driver's well-known property
  (`LastInsertRowId` for SQLite, `LastInsertedId` for MySQL); providers
  without one report no `insert_id`, as the contract allows.
