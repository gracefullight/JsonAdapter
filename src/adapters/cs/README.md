# .NET adapter

An implementation of the JsonAdapter backend contract
([../../../docs/backend-contract.md](../../../docs/backend-contract.md)) as an ASP.NET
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
| `JsonAdapter/Program.cs` | the two endpoints, protocol selection and service wiring |
| `JsonAdapter/JsonAdapterOptions.cs` | the `JsonAdapter` config section (v2 and v3) |
| `JsonAdapter/QueryEngine.cs` | v2 allowlist, filters, paging, ADO.NET execution |
| `JsonAdapter/QueryEngineV3.cs` | protocol v3 engine (named params, canonical filters, problem details) |
| `JsonAdapter/JaProblem.cs` | RFC 9457 problem details for v3 errors |
| `JsonAdapter/JaDatabase.cs` | connection/insert-id/row plumbing shared by both engines |
| `JsonAdapter/UploadHandler.cs` | upload policy (v2 and v3) |
| `JsonAdapter/FileSignature.cs` | magic-byte content detection |
| `JsonAdapter/ImageDimensions.cs` | header-level image dimension decoding |
| `JsonAdapter/IJsonAdapterAuth.cs` | the auth hook interface (v2 boolean + v3 three-value result) |
| `JsonAdapter/SameOriginAuth.cs` | example same-origin hook |
| `JsonAdapter/appsettings.json` | documented configuration |
| `JsonAdapter.Tests/` | xUnit suite (`WebApplicationFactory` + SQLite) |

## Setup

1. Reference or deploy `src/adapters/cs/JsonAdapter` (host it with Kestrel behind a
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
`src/adapters/php/config.example.php`:

- `Hosts.<name>` — `Provider`, `ConnectionString` and the query allowlist.
  Each query has `Sql` (with `?` placeholders), optional `Write: true` for
  `setDBFunc` queries, optional `Custom: true` to opt into `getDBCust`, and
  `Filters` listing the columns dynamic conditions may use.
- A query that accepts dynamic conditions contains the `{filters}` marker
  exactly once, directly after `WHERE`; the adapter replaces it with the
  validated conditions, or with `1 = 1` when there are none. Filters sent to
  a query without the marker are refused.
- `Paging` — `DefaultSize` and `MaxSize` for reads, and `Dialect`
  (`limit` by default, or `offset_fetch`). The client sends the
  whole paging request inside `ja_paging`: `true`/`"true"`/`1` means page 1
  at `DefaultSize`, or `{ page: 2, size: 20 }` requests them explicitly (the
  GET query string serializes it as
  `ja_paging[page]=2&ja_paging[size]=20`). The size is capped at `MaxSize`
  and the page at 10000. There is no `ja_page`/`ja_size`.
  `Dialect` picks the paging SQL: `limit` emits `LIMIT @ja_limit OFFSET
  @ja_offset` (SQLite, PostgreSQL, MySQL) and `offset_fetch` emits `OFFSET
  @ja_offset ROWS FETCH NEXT @ja_limit ROWS ONLY` with an `ORDER BY` for SQL
  Server 2012+. The same option applies to v3 reads.
- `Filters.MaxInValues` — the longest value list an in/notin filter accepts.
- `Uploads.Folders` — the client folder name mapped to a server directory
  and an optional public URL.
- `Uploads.Types` — allowed extensions, content-detected MIME types,
  `MaxSize` and image dimension limits, keyed by the client `type` hint.

## Protocol v3 (the default)

Protocol selection is per request: a request without the `X-JA-Version`
header (or with `X-JA-Version: 3`) gets the v3 protocol below;
`X-JA-Version: 2` gets exactly the v2 behavior described above; any other
present value is refused with `400 bad_request`.
The v3 wire format is specified in
[docs/backend-contract.md](../../../docs/backend-contract.md) Part B and
[docs/openapi-v3.yaml](../../../docs/openapi-v3.yaml).

```json
"V3": {
  "Connections": {
    "main": {
      "Provider": "Microsoft.Data.Sqlite",
      "ConnectionString": "Data Source=json_adapter.db"
    }
  },
  "Queries": {
    "getUser": {
      "Kind": "read",
      "Connection": "main",
      "Sql": "SELECT id, name, age FROM users WHERE id = :id",
      "Params": ["id"]
    },
    "listUsers": {
      "Kind": "read",
      "Connection": "main",
      "Sql": "SELECT id, name, age FROM users WHERE {filters} ORDER BY id",
      "Filters": ["id", "name", "age"]
    },
    "insertUser": {
      "Kind": "write",
      "Connection": "main",
      "Sql": "INSERT INTO users (name, age) VALUES (:name, :age)",
      "Params": ["name", "age"]
    }
  }
}
```

- `V3.Manifest` (optional) — path to the shared query manifest (contract
  B.3.2: one neutral JSON file whose `queries` object holds the same
  definitions in the manifest's spelling — `kind`, `connection`, `sql`,
  `params`, `array_params`, `server_params`, `filters`, `keyset`,
  `timeout`; the format is
  [../../../docs/query-manifest.schema.json](../../../docs/query-manifest.schema.json)).
  The file holds no secrets — connections are named there and the
  connection strings stay in this configuration — so a site running .NET
  and another adapter writes the queries once. The manifest merges into
  `V3.Queries` at startup, before the configuration check; inline queries
  keep working alongside it, a name declared in both places is reported by
  the check and answers `500 server_error`, and a missing or unparsable
  manifest is reported by the check and makes only the manifest queries
  unavailable (inline ones keep serving). Manifest queries are validated
  by the check with the same rules as inline ones.
- `V3.Connections` — databases keyed by connection name. The client never
  names a connection; each query declares the one it uses. There is no
  `ja_host`, no `ja_type` and no custom/raw mode in v3.
- `V3.Queries` — the v3 allowlist, keyed by the query name the client sends.
  `Kind` decides the operation: `read` runs on GET, `write` on POST; a
  mismatch is refused with `405 wrong_method`.
- `Sql` carries only named `:name` placeholders (a double colon is a cast,
  not a parameter). The engine rewrites them to `@name` before binding, the
  marker SqlClient, MySqlConnector, Microsoft.Data.Sqlite and Npgsql all
  accept (a `::` cast is left untouched). Values are bound by name, never
  concatenated; a request value outside `Params`, or a declared name the
  request omits, is `400`. The subset listed in `ArrayParams` (optional)
  instead takes a JSON array of scalars: each `:name` expands into one bound
  `@name` placeholder per element — for reads and writes and when the name
  appears twice — and an empty list, more than `Filters.MaxInValues`
  elements, a non-scalar element, a scalar sent there, or an array sent for
  a scalar parameter is `400`. `ServerParams` (optional) lists names whose values
  come only from the auth hook on allow — never from the client (sending one
  is `400`; a declared one the hook did not supply is `403 forbidden`).
- A write query must not contain a `{filters}` marker: writes take no client
  filters, so it is refused with `500 server_error` (a configuration error)
  instead of reaching the database as literal text.
- A read that accepts dynamic conditions contains the `{filters}` marker
  exactly once, directly after `WHERE` — the same marker as v2 — and lists
  the columns under `Filters`. Filters are objects `{column, op, value}`
  with the canonical operators `eq, ne, lt, lte, gt, gte, in, notin,
  between, like` (strictly lowercase); filter bindings are named `:ja_f0…`,
  so request parameter names starting with `ja_f` are reserved and refused.
- Reads page only when `page` is present: `page`/`size` must be integers
  (`page < 1`, `size < 1` or a non-integer is `400`), `size` above
  `Paging.MaxSize` is clamped, a missing `size` uses `Paging.DefaultSize`,
  and `size` without `page` is ignored. A paged read answers
  `{ data, page: { page, size, total } }`. The optional `total` field
  (`"true"` by default, or `"false"`) controls the COUNT: with a total
  requested the COUNT and the page query run on one connection in one
  transaction (at `IsolationLevel.RepeatableRead` where the configured
  provider name says MySQL/MariaDB, PostgreSQL or SQLite; every other
  provider, SQL Server included, keeps its default isolation level, never
  raised, so `total` can still drift under concurrent writes there — prefer
  `total=false` when exact totals are not needed). `total=false` runs no
  COUNT: it fetches `size + 1` rows, returns at most `size`, and answers
  `page.hasMore` with no `total`. Any other `total` value with `page`
  present is `400 bad_request`; `total` without `page` is ignored exactly
  like `size`. A read query may instead declare `Keyset` — an ordered list
  of 1 to 3 `{ Column, Order }` entries (`Order` is `asc` or `desc`) — and
  the client selects cursor paging by sending `after` (empty for the first
  page, then the previous `page.next` cursor; `size` defaults and clamps as
  above, and no COUNT ever runs). The adapter wraps the filtered SQL and
  adds the portable row-value condition
  (`(c1 > ?) OR (c1 = ? AND c2 > ?)`, `<` for desc), the ORDER BY and a
  `size + 1` limit in the configured paging dialect, all cursor values
  bound — no OFFSET grows with depth. `after` beside `page` or `total`, or
  on a query without a keyset, is `400 bad_request`, as is a malformed
  cursor. The keyset columns MUST be `NOT NULL` and together identify a row
  uniquely (end with a unique key); a keyset column missing from, or `NULL`
  in, a result row is `500 server_error`.
- Writes are `POST` with an `application/json` body `{ name, params }` (a
  non-JSON content type is `415 unsupported_type`) and answer
  `{ affected, insertId? }`, with `insertId` only for an `INSERT`/`REPLACE`
  whose id the database reported.
- A `{ batch: [...] }` body runs 1 to 50 write steps in ONE database
  transaction on one connection: the auth hook runs for every step and every
  step's parameters are validated before the transaction starts, then the steps
  run in order and either all commit or all roll back. A step may declare
  `expect: { "affected": n }` (a mismatch rolls the batch back with
  `409 batch_failed`), and a parameter value may be `{ "$insertId": k }` to
  bind an earlier step's insert id (the only object allowed as a parameter
  value, and only inside a batch). Every batch failure tied to one step carries
  its zero-based index in the problem body's `step` field. Statements that
  commit implicitly (for example MySQL DDL) cannot be rolled back. See contract
  B.2.3.
- A write or batch `POST` may carry an `Idempotency-Key: <key>` header
  (1 to 128 visible ASCII characters; anything else is `400 bad_request`).
  Name the connection's idempotency table on the connection itself
  (`V3.Connections.<name>.IdempotencyTable`) — the site creates the table
  (key primary key, request fingerprint, stored response body,
  created-at; see contract B.2.4 for the CREATE TABLE examples and a
  cleanup statement to schedule), and the adapter never creates or cleans
  it. The key row commits or rolls back with the write on the same
  connection: a repeat with the same fingerprint answers the stored body
  with `Idempotency-Replayed: true` and runs nothing (auth still runs
  first), a different fingerprint is `409 idempotency_mismatch`, a key
  whose first request is still running is `409 idempotency_in_progress`,
  and a keyed request whose connection names no table is `400 bad_request`.
  Reads ignore the header; uploads carrying it are `400 bad_request`.
  Cross-origin, allow the header in `Access-Control-Allow-Headers`
  wherever `X-JA-Version` is allowed. See contract B.2.4.
- Query time limits (contract B.3.1): a query may declare `Timeout` (whole
  seconds) and `V3.QueryTimeout` sets one default for all v3 queries; a
  query's own value wins and unset means no limit. The limit is applied per
  statement as `DbCommand.CommandTimeout` (a paged read's COUNT and page
  query each get it; bookkeeping statements never carry it). A statement the
  driver reports as stopped answers `504 timeout` (title `Query timeout`;
  a batch timeout rolls back and carries `step`, a batch-read timeout fails
  only that entry). Recognised signals (ADO.NET): a `TimeoutException`
  anywhere in the inner chain (Npgsql's shape), a provider type whose name
  contains `TimeoutExpired`, or provider error `-2` (SqlClient) or `3024`
  (MySQL); SQL Server error 105 is a syntax error and never matches.
  Anything else stays `500`. The configuration check requires positive
  integers.
- Every v3 response carries `X-Request-Id` (contract B.8): a request header
  of 1 to 64 characters from `A-Z a-z 0-9 . _ -` is echoed, anything else
  generates a random id. The same id appears in every log line and in the
  auth hook context (`RequestId`); bodies gain no field and v2 is untouched.
  Cross-origin, expose it through `Access-Control-Expose-Headers:
  X-Request-Id` and allow the request header through
  `Access-Control-Allow-Headers`.
- Upload tracking (contract B.9) is opt-in: set `Uploads.Tracking`
  (`Connection`, `Table`, optional `TtlHours`) — the site creates the table
  (path primary key, `claimed` as an integer 0/1 flag, created-at; see
  contract B.9.1 for the CREATE TABLE examples) and the adapter never
  creates it. A tracked v3
  upload inserts its row before answering `201` (a failed insert deletes
  the file and answers `500`) and the body gains `path`
  (`<folder>/<file>`); a write or batch body `"uploads": ["<path>", ...]`
  (1 to 50) claims those rows inside its transaction — an unknown or
  already-claimed path rolls everything back with `409 upload_unclaimed`,
  and `uploads` without tracking for the write's connection is
  `400 bad_request`. Each v3 upload also sweeps unclaimed files older than
  the TTL (24 hours by default; at most once per hour via a static, at
  most 100 per sweep) without ever failing the upload. Without
  `Uploads.Tracking` nothing changes.
- Uploads with `X-JA-Version: 3` follow the same server-side rules as v2 but
  answer `201 Created` with the bare data object
  (`{ file, folder, size, url? }`).

Every failure on a v3 request is an RFC 9457 problem details document —
`application/problem+json; charset=utf-8` with `type`, `title`, `status` and
a stable `code`: `bad_request`, `unauthenticated`, `forbidden`,
`unknown_query`, `wrong_method`, `batch_failed`, `too_large`,
`unsupported_type`, `server_error`, each with its one fixed title (contract
B.7). `detail` is added only when `Debug` is on.
A batch failure tied to one step also carries that step's zero-based index in
a `step` field. Every response
carries `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`.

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
ASP.NET Core sessions are read-only here in effect: the shipped
`SameOriginAuth` does not touch `HttpContext.Session`, and the adapter
never enables session middleware itself. If your own hook reads
`HttpContext.Session`, add session middleware explicitly and know that
concurrent requests sharing one session no longer queue the way PHP's or
Classic ASP's session lock queues them — keep the read cheap and do not
hold a session lock across the database work.

v3 requests call `AuthorizeV3Async` instead, whose three-value result —
`JsonAdapterAuthResult.Allow`, `Deny` or `Unauthenticated` — decides between
running the request, `403 forbidden` and `401 unauthenticated`. The default
implementation maps the v2 boolean (`true` → Allow, `false` → Deny); a
boolean cannot say "no identity", so implementations that want to separate
401 from 403 override `AuthorizeV3Async`. Reads may also arrive in a POST
body (contract B.2.5) or as batch-read entries (B.2.6): the hook is then
called per read with `Operation` `read`, `IsWrite` false and `Method`
`POST`. Key the hook on the operation, not the HTTP method — a hook that
treats every POST as a write will refuse legitimate body reads. A throwing
hook refuses with 403
either way, and the hook context gains the v3 fields `Operation`
(`read`/`write`/`upload`) and `Name` (the query name; null for uploads).
While no hook is registered, v3 behaves like v2: reads run and every write
and upload is refused with 403.

On Allow, a hook may also supply server parameter values (contract B.4) by
overriding `AuthorizeV3OutcomeAsync` and returning a
`JsonAdapterAuthOutcome` whose `ServerParams` holds scalars keyed by name;
the adapter binds them to the query's declared `ServerParams` through the
same named path as client values, for reads and writes. Returning the bare
enum (or the v2 boolean via the default) supplies nothing and keeps working
unchanged; a declared server parameter with no supplied scalar is refused
with `403 forbidden` and the query never runs. A client that sends a server
parameter name is refused with `400 bad_request`; server values never appear
in responses or problem details when `Debug` is off.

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
dotnet test src/adapters/cs
```

xUnit boots the app with `WebApplicationFactory` and runs the whole contract
against a fresh SQLite database per test — no database server needed. The
tests cover the allowlist, unknown host/name, filter column/sign refusal,
injection attempts, custom queries being opt-in, writes refused without the
auth hook, `ja_paging` paging and its caps, and the upload refusals
(extension, spoofed content type, unknown folder, oversize file and image).
The v3 suites cover the same rules on the v3 wire format — named parameters,
canonical filters, strict paging, the three-value auth hook, problem details
and the version selection — plus conformance against `docs/openapi-v3.yaml`.

## Notes

- Paging and COUNT(*) wrap the query as
  `SELECT * FROM (<query>) LIMIT ? OFFSET ?` — SQLite, PostgreSQL and MySQL
  accept it; SQL Server uses `Paging.Dialect: "offset_fetch"` for
  `OFFSET ? ROWS FETCH NEXT ? ROWS ONLY`.
- The `DATE` format hint normalizes strings with
  `DateTime.TryParse` (invariant culture) and 8-digit numbers as
  `yyyyMMdd`; unknown hints are ignored.
- `insert_id` is read from the driver's well-known property
  (`LastInsertRowId` for SQLite, `LastInsertedId` for MySQL); providers
  without one report no `insert_id`, as the contract allows. v3 reports the
  same value as `insertId` (a number, not a string), only for an
  `INSERT`/`REPLACE` write, and omits it when the driver has none. Insert ids
  are assigned by the database; gaps after a rollback are normal.
- v3 named parameters are rewritten from `:name` to `@name` and bound as
  `ParameterName = "@id"` for `:id` — the marker Microsoft.Data.Sqlite,
  Npgsql, MySqlConnector and Microsoft.Data.SqlClient all accept. The
  rewrite skips `::` casts; adjust `QueryEngineV3.RewriteParameters` if a
  provider wants another prefix.
