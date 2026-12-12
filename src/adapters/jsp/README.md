# JsonAdapter JSP adapter

Jakarta Servlet 6 (Java 21) backend adapter for [JsonAdapter](../../../README.md). It implements the shared [backend contract](../../../docs/backend-contract.md) for both protocol versions: v2 (legacy, [OpenAPI](../../../docs/openapi.yaml)) and v3 (JsonAdapter 3.0, [OpenAPI](../../../docs/openapi-v3.yaml)).

## What it provides

- `com.jsonadapter.JsonAdapterServlet` mapped to `/json_adapter.jsp`, `/json_adapter.php`, and `/json_adapter`
- `com.jsonadapter.UploadServlet` mapped to `/upload.jsp`, `/upload.php`, and `/upload` (multipart via `@MultipartConfig`)
- Thin legacy JSP forwards: `json_adapter.jsp` and `upload.jsp`
- JDBC `PreparedStatement` execution only (no SQL string concatenation for values)
- JSON parsing/serialization with Jackson
- Config loading from a JSON file (or a simple `.properties` file) pointed to by the `jsonadapter.config` servlet context init param, system property, or `JSONADAPTER_CONFIG` environment variable

## Build

```sh
mvn -B -f src/adapters/jsp/pom.xml verify
```

This produces `src/adapters/jsp/target/jsonadapter-jsp-1.0.0-SNAPSHOT.war`.

## Deploy (Tomcat 11 / Jakarta Servlet 6)

1. Build the WAR with the command above.
2. Copy `src/adapters/jsp/src/main/resources/jsonadapter.example.jsonc` to a location on the server (for example `/etc/jsonadapter/config.json`) and edit it. The file is JSON with comments; the loader accepts `.json` and `.jsonc`.
3. Configure the config path for the webapp. One option is a Tomcat context descriptor:

```xml
<Context>
  <Parameter name="jsonadapter.config" value="/etc/jsonadapter/config.json" override="false" />
</Context>
```

4. Deploy the WAR to Tomcat 11 (Servlet 6.0 / Java 21 runtime).
5. Place the built JsonAdapter client script next to the adapter endpoints, or deploy the endpoints under the paths the client expects (`json_adapter.jsp` / `upload.jsp`).

The same servlet also answers `/json_adapter.php` and `/upload.php` for compatibility with existing client deployments.

## Configuration

The JSON config mirrors the PHP reference (`src/adapters/php/config.example.php`). Comments and trailing commas are accepted in JSON config files:

- `defaultHost`: host used when a request omits `ja_host`, and the fallback connection for v3 queries without `connection`.
- `auth.hook`: fully qualified class name implementing `com.jsonadapter.JsonAdapterAuth` (boolean) or `com.jsonadapter.JsonAdapterAuthorizer` (three-value); if it implements both, the authorizer is used. When `null`, reads run without the hook but every write and every upload is refused. When set, the hook is called for reads, writes, and uploads.
- `paging.defaultSize` / `paging.maxSize`: paging bounds (v2 caps the page at 10000; v3 validates page/size strictly).
- `filters.maxInValues`: maximum values allowed in `in`/`notin` filters.
- `hosts.<name>.dsn|user|password`: JDBC connection settings (a fresh
  `DriverManager` connection per request). Or set
  `hosts.<name>.jndiDataSource` to the JNDI name of a container
  `DataSource` (for example `"jdbc/AppPool"` or
  `"java:comp/env/jdbc/AppPool"`): connections then come from the
  container's connection pool and are returned on `close()`, and
  `dsn`/`user`/`password` are ignored for that host. Existing `dsn`
  configs keep working unchanged; the properties format accepts either
  `host.dsn`/`host.user`/`host.password` or `host.jndiDataSource`.
- `hosts.<name>.queries.<name>`: allowlisted SQL (`sql`) plus, for v2, `write`, `custom`, and `filters` (allowed columns for dynamic filters); for v3, `kind` (`read`/`write`), `connection`, `params` (allowed parameter names) and `filters` (allowed filter columns).

### Auth hook

Two hook interfaces are supported:

- `JsonAdapterAuth` (the v2 hook): `boolean allow(context, request)`. It keeps working unchanged; `true` maps to `ALLOW` and `false` to `DENY`, so it never produces 401.
- `JsonAdapterAuthorizer`: `AuthResult authorize(context, request)`, returning one of three values (the Java form of the PHP hook's `true`/`false`/`null`):

| Result | Meaning |
| --- | --- |
| `AuthResult.ALLOW` | the request proceeds |
| `AuthResult.DENY` | 403 forbidden (v3) / `unauthorized` (v2) |
| `AuthResult.UNAUTHENTICATED` | 401 unauthenticated (v3); refused like a deny in v2 |

Use the boolean `JsonAdapterAuth` for a simple allow/deny decision; use `JsonAdapterAuthorizer` when the adapter must distinguish "not logged in" (401) from "logged in but forbidden" (403). If a configured class implements both, the authorizer wins.

A hook may additionally implement `JsonAdapterServerParams` (`Map<String, Object> serverParams(context, request)`) to supply server parameter values (contract B.4) alongside an `ALLOW` decision: the adapter calls it only after `ALLOW` and binds the returned scalars to the query's declared `server_params` through the same named-parameter path as client values, for reads and writes. Hooks that do not implement it supply nothing and keep working unchanged; a declared server parameter with no supplied scalar is refused with `403 forbidden` and the query never runs. A client that sends a server parameter name is refused with `400 bad_request`; server values never appear in responses or problem details when debug is off.

A hook that throws is treated as `DENY` (logged server-side; the message only reaches the client when `debug` is on). When no hook is configured, v3 and v2 reads run and writes/uploads are refused.

The hook receives a context map with `method`, `operation` (`read` / `write` / `upload`), `name` (query name, absent for uploads), `headers`, and the v2 compatibility fields `isWrite`/`is_write` and `server`, plus the `HttpServletRequest`. Reads may also arrive in a POST body (contract B.2.5) or as batch-read entries (B.2.6): the hook is then called per read with `operation` `read`, `is_write` false and `method` `POST` — key the hook on the operation, not the HTTP method.

For writes, enforce same-origin with an exact origin comparison (never a prefix/substring match). Take the `Origin` header, or else the scheme + host + port parsed from `Referer`, and compare it with strict equality against a configured allowlist; refuse the write when neither header is present.

```java
package com.example;

import com.jsonadapter.AuthResult;
import com.jsonadapter.JsonAdapterAuthorizer;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpSession;
import java.net.URI;
import java.util.Map;
import java.util.Set;

public class OriginAuth implements JsonAdapterAuthorizer {
  private static final Set<String> ALLOWED = Set.of("https://your-site.example");

  @Override
  public AuthResult authorize(Map<String, Object> context, HttpServletRequest request) {
    // Read-only session check: getSession(false) never creates a session,
    // so it neither starts one nor holds a session lock. Do not call
    // getSession() (which creates one) just to read the user here.
    HttpSession session = request.getSession(false);
    Object user = session == null ? null : session.getAttribute("user");
    if (user == null) {
      return AuthResult.UNAUTHENTICATED;
    }
    boolean isWrite = Boolean.TRUE.equals(context.get("isWrite"));
    if (!isWrite) {
      return AuthResult.ALLOW;
    }

    String origin = request.getHeader("Origin");
    if (origin == null || origin.isBlank()) {
      String referer = request.getHeader("Referer");
      if (referer != null && !referer.isBlank()) {
        try {
          URI uri = URI.create(referer);
          origin = uri.getScheme() + "://" + uri.getHost() + (uri.getPort() == -1 ? "" : ":" + uri.getPort());
        } catch (IllegalArgumentException e) {
          origin = "";
        }
      } else {
        origin = "";
      }
    }
    return !origin.isBlank() && ALLOWED.contains(origin) ? AuthResult.ALLOW : AuthResult.DENY;
  }
}
```

Configure it as:

```json
{
  "auth": { "hook": "com.example.OriginAuth" }
}
```

## Protocol v3

v3 is the default protocol: a request without the `X-JA-Version` header (or with `X-JA-Version: 3`) is v3. `X-JA-Version: 2` selects the legacy v2 behavior; any other present value is refused with `400 bad_request`. Both versions share the same endpoint files.

### v3 query configuration

A v3 query is a normal entry in `hosts.<name>.queries` that declares `kind`:

| Field | Meaning |
| --- | --- |
| `kind` | `read` (GET) or `write` (POST JSON body) |
| `connection` | host name whose connection source (`jndiDataSource` pool or `dsn`) is used; defaults to `defaultHost` |
| `sql` | fixed SQL with `:name` placeholders (`{filters}` marks the filter position in reads) |
| `params` | allowed client parameter names; every declared name must be sent |
| `array_params` | optional: the subset of `params` sent as a JSON array of scalars; each `:name` expands into one bound `?` per element (for reads and writes, and when the name appears twice) |
| `server_params` | optional: server parameter names whose values come only from the auth hook (`JsonAdapterServerParams`), never from the client (sending one is `400`; a declared one the hook did not supply is `403`) |
| `filters` | allowed filter columns (read queries only) |

```json
"v3GetUser": {
  "kind": "read",
  "connection": "main",
  "sql": "SELECT id, name, age FROM users WHERE id = :id",
  "params": ["id"]
},
"v3ListUsers": {
  "kind": "read",
  "connection": "main",
  "sql": "SELECT id, name, age FROM users WHERE {filters} ORDER BY id",
  "params": [],
  "filters": ["id", "name", "age"]
},
"v3InsertUser": {
  "kind": "write",
  "connection": "main",
  "sql": "INSERT INTO users (name, age) VALUES (:name, :age)",
  "params": ["name", "age"]
}
```

v2 entries (`write`, `custom`, positional `?`) keep working unchanged, and a query may be used by both versions when its SQL fits both placeholder styles.

**Shared manifest**: point the top-level `queryManifest` setting at one
neutral JSON file whose `queries` object holds the same v3 definitions
(contract B.3.2; the format is
[../../../docs/query-manifest.schema.json](../../../docs/query-manifest.schema.json)),
and this adapter loads them at config-load time, onto the host each query's
`connection` names. The file holds no secrets — connections are named there
and the DSNs/credentials stay in this config — so a site running JSP and
another adapter writes the queries once. Inline v3 entries keep working
alongside it; a name declared in both places is reported by the
configuration check and answers `500 server_error`, and a missing or
unparsable manifest is reported by the check and makes only the manifest
queries unavailable (inline ones keep serving). Manifest queries are
validated by the check with the same rules as inline ones.

### v3 requests and responses

```text
GET /json_adapter.php?name=v3ListUsers&params=%7B%7D&filter=%5B%7B%22column%22%3A%22age%22%2C%22op%22%3A%22gte%22%2C%22value%22%3A18%7D%5D&page=1&size=20
X-JA-Version: 3
```

```text
POST /json_adapter.php
X-JA-Version: 3
Content-Type: application/json; charset=utf-8

{ "name": "v3InsertUser", "params": { "name": "Ada", "age": 36 } }
```

```text
POST /upload.php            (multipart/form-data, X-JA-Version: 3)
```

- Read success: `{ "data": [ ... ] }`, or `{ "data": [ ... ], "page": { "page": 1, "size": 20, "total": 123 } }` when `page` is present.
- Write success: `{ "affected": 1 }`, plus `"insertId"` only for an `INSERT`/`REPLACE` whose id the driver reported.
- Upload success: HTTP `201` with `{ "file": "...", "folder": "...", "size": 12345, "url": "..." }`.
- Paging: `page` and `size` must be integers; `page < 1`, a non-integer `page`/`size`, or `size < 1` is `400`; `size` above `paging.maxSize` is clamped, `page` is capped at 10000; a missing `size` uses `paging.defaultSize`; `size` without `page` is ignored. The optional `total` field (`"true"` by default, or `"false"`) controls the COUNT: with a total requested the COUNT and the page query run on one connection in one transaction (at `TRANSACTION_REPEATABLE_READ` where the JDBC `DatabaseMetaData` product name says MySQL/MariaDB, PostgreSQL or SQLite; every other database, SQL Server included, keeps its default isolation level, never raised, so `total` can still drift under concurrent writes there — prefer `total=false` when exact totals are not needed). `total=false` runs no COUNT: it fetches `size + 1` rows, returns at most `size`, and answers `page.hasMore` with no `total`. Any other `total` value with `page` present is `400 bad_request`; `total` without `page` is ignored exactly like `size`. A read query may instead declare a `keyset` — an ordered list of 1 to 3 `{ "column", "order" }` entries (`order` is `asc` or `desc`; a properties config uses `query.<name>.keyset = created_at:desc,id:desc`) — and the client selects cursor paging by sending `after` (empty for the first page, then the previous `page.next` cursor; `size` defaults and clamps as above, and no COUNT ever runs). The adapter wraps the filtered SQL and adds the portable row-value condition (`(c1 > ?) OR (c1 = ? AND c2 > ?)`, `<` for desc), the ORDER BY and a `size + 1` LIMIT, all cursor values bound — no OFFSET grows with depth. `after` beside `page` or `total`, or on a query without a keyset, is `400 bad_request`, as is a malformed cursor. The keyset columns MUST be `NOT NULL` and together identify a row uniquely (end with a unique key); a keyset column missing from, or `NULL` in, a result row is `500 server_error`.
- Filters use canonical `op` values: `eq`, `ne`, `lt`, `lte`, `gt`, `gte`, `in`, `notin`, `between`, `like` (case-sensitive: `EQ` is refused).
- A write query whose SQL contains a `{filters}` marker is refused with `500 server_error` (a configuration error), and an image over the configured dimensions is refused with `413 too_large`.
- Named parameters are validated against the query's `params` list and bound by name through `PreparedStatement` (objects are refused; arrays are refused except for a parameter declared in `array_params`, which expands into one bound placeholder per element — an empty list, more than `filters.maxInValues` elements, a non-scalar element, or a scalar sent for an array parameter is `400`).
- Method/kind mismatches are `405`, unknown names `404`, non-JSON write bodies `415`.
- A `{ "batch": [ step, ... ] }` POST body runs 1 to 50 write steps in ONE JDBC transaction on one connection (`setAutoCommit(false)`, commit or rollback on every path): the auth hook runs for every step and every step's parameters are validated before the transaction starts. A step may declare `expect: { "affected": n }` (a mismatch rolls the batch back with `409 batch_failed`), and a parameter value may be `{ "$insertId": k }` to bind an earlier step's insert id (the only object allowed as a parameter value, and only inside a batch). Every batch failure tied to one step carries its zero-based index in a `step` field; success answers `{ "results": [ { "affected": 1, ... }, ... ] }`. Statements that commit implicitly (for example MySQL DDL) cannot be rolled back. See contract B.2.3.
- A write or batch `POST` may carry an `Idempotency-Key: <key>` header (1 to 128 visible ASCII characters; anything else is `400 bad_request`). Name the host's idempotency table in that host's config (`idempotency_table` on the host entry; a properties config uses `host.idempotency_table`) — the site creates the table (key primary key, request fingerprint, stored response body, created-at; see contract B.2.4 for the CREATE TABLE examples and a cleanup statement to schedule), and the adapter never creates or cleans it. The key row commits or rolls back with the write on the same connection: a repeat with the same fingerprint answers the stored body with `Idempotency-Replayed: true` and runs nothing (auth still runs first), a different fingerprint is `409 idempotency_mismatch`, a key whose first request is still running is `409 idempotency_in_progress`, and a keyed request whose connection names no table is `400 bad_request`. Reads ignore the header; uploads carrying it are `400 bad_request`. Cross-origin, allow the header in `Access-Control-Allow-Headers` wherever `X-JA-Version` is allowed. See contract B.2.4.
- Query time limits (contract B.3.1): a query may declare `timeout` (whole
  seconds) and the top-level `queryTimeout` sets one default for all v3
  queries; a query's own value wins and unset means no limit. The limit is
  applied per statement as `Statement.setQueryTimeout` (a paged read's COUNT and page
  query each get it; bookkeeping statements never carry it). A statement the
  driver reports as stopped answers `504 timeout` (title `Query timeout`;
  a batch timeout rolls back and carries `step`, a batch-read timeout fails
  only that entry). Recognised signals (JDBC): `java.sql.SQLTimeoutException`
  anywhere in the chain, SQLState `57014`, `HYT00` or `HY008`, or MySQL
  vendor error `3024`; SQL Server error 105 is a syntax error and never
  matches. Anything else stays `500`. The configuration check requires
  positive integers.
- Every v3 response carries `X-Request-Id` (contract B.8): a request header
  of 1 to 64 characters from `A-Z a-z 0-9 . _ -` is echoed, anything else
  generates a random id. The same id appears in every log line and in the
  auth hook context (`requestId`); bodies gain no field and v2 is untouched.
  Cross-origin, expose it through `Access-Control-Expose-Headers:
  X-Request-Id` and allow the request header through
  `Access-Control-Allow-Headers`.
- Upload tracking (contract B.9) is opt-in: set `uploads.tracking` (`connection`, `table`, optional `ttl_hours`; a properties config uses `uploads.tracking.connection` / `.table` / `.ttl_hours`) — the site creates the table (path primary key, `claimed` as an integer 0/1 flag, created-at; see contract B.9.1 for the CREATE TABLE examples) and the adapter never creates it. A tracked v3 upload inserts its row before answering `201` (a failed insert deletes the file and answers `500`) and the body gains `path` (`<folder>/<file>`); a write or batch body `"uploads": ["<path>", ...]` (1 to 50) claims those rows inside its transaction — an unknown or already-claimed path rolls everything back with `409 upload_unclaimed`, and `uploads` without tracking for the write's connection is `400 bad_request`. Each v3 upload also sweeps unclaimed files older than the TTL (24 hours by default; at most once per hour via a static, at most 100 per sweep) without ever failing the upload. Without `uploads.tracking` nothing changes.

Errors are RFC 9457 problem details with `Content-Type: application/problem+json; charset=utf-8` and a stable `code` (`bad_request`, `unauthenticated`, `forbidden`, `unknown_query`, `wrong_method`, `batch_failed`, `too_large`, `unsupported_type`, `server_error`). The `detail` field is present only when `debug` is on. Every response carries `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`.

## Contract notes

- Reads (`getDBFunc`, allowed `getDBCust`) run over GET only; writes (`setDBFunc`) run over POST/PUT/DELETE only.
- `ja_paging=false` (or missing/`0`/empty) means no paging. `ja_paging=true` or `ja_paging=1` means page 1 with the default size. An object like `ja_paging[page]=2&ja_paging[size]=20` requests a specific page.
- Dynamic filters are applied only for queries that declare an allowlisted `filters` list and contain the `{filters}` marker exactly once.
- Uploads validate folder, extension, server-detected MIME (magic bytes), max size, and image dimensions. Client-supplied type/size/folder path/MIME are not trusted.
- Errors return HTTP 200 with `{ "code": 0, "message": "..." }` for handled v2 refusals (5xx only for unhandled failures); v3 errors are RFC 9457 problem details with the real HTTP status. Every response includes JSON/no-store/nosniff headers.

## Tests

JUnit 5 tests use an in-memory H2 database and servlet request/response test doubles. The suite covers the PHP-parity v2 cases (allowlist, unknown name, filter column/sign refusal, injection-shaped values, custom type off, writes refused without auth, paging rules/caps, upload refusals) and v3 (reads, paging rules and clamping, every filter operator plus a refused column, writes with `insertId`, 404/405/415, version header rules, the three auth results and the no-hook rules, v3 uploads). Two conformance suites validate real responses (success and errors) against `docs/openapi.yaml` and `docs/openapi-v3.yaml`.
