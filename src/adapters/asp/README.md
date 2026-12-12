# Classic ASP adapter

This is the Classic ASP (VBScript) implementation of the JsonAdapter backend contract ([../../../docs/backend-contract.md](../../../docs/backend-contract.md)) for IIS.

Classic ASP cannot run in GitHub Actions in this repository, so this adapter has no CI runtime test. It is covered by the static checks in [`scripts/check-asp.py`](../../../scripts/check-asp.py) and was executed for real against the shared protocol v3 conformance suite on a Windows machine with IIS Express (69/69 cases pass; exact repeat steps in [`../../../conformance/README.md`](../../../conformance/README.md)). Still review it and run the manual checklist below in your IIS/Classic ASP environment before production use.

## Files

| Path | What it is |
| --- | --- |
| `json_adapter.asp` | Query endpoint (GET/POST/PUT/DELETE) |
| `upload.asp` | Upload endpoint (multipart POST) |
| `config.example.asp` | Documented configuration; copy to `config.asp` |
| `web.config` | IIS request filtering: denies `.log` files and `config.asp` |
| `inc/ja_json.asp` | Small documented JSON reader/writer (VBScript, no external dependency) |
| `inc/ja_http.asp` | JSON responses, headers, logging, auth gate |
| `inc/ja_request.asp` | `$.param` query-string parsing and JSON body parsing (UTF-8 via `ADODB.Stream`) |
| `inc/ja_db.asp` / `ja_db_*.asp` | Allowlisted query execution, filter validation, parameter binding, paging |
| `inc/ja_upload*.asp` | Multipart parsing and server-side upload policy |
| `inc/ja_v3.asp` | v3 (3.0) request handling: version gate, read/write dispatch, problem bodies |
| `inc/ja_v3_db.asp` | v3 engine: named parameters, canonical filter operators, strict paging |
| `inc/ja_upload_v3.asp` | v3 upload: same safety rules, 201 body, problem-details errors |

## Setup (IIS)

1. Enable Classic ASP in IIS (Windows Features / IIS role service: **ASP**). Also enable **ISAPI Extensions** as required by your IIS version.
2. Deploy this `src/adapters/asp/` folder (or its contents) to the directory where the built JsonAdapter script is served. The client calls `<script dir>/json_adapter.asp` and `<script dir>/upload.asp`.
3. Copy `config.example.asp` to `config.asp` and fill in the connection string and the query allowlist. Keep `config.asp` private (it contains credentials); do not commit it.
4. Point `auth.enabled` / `JaAuthAllow` at your session and same-origin check. While auth is not configured, the adapter refuses every write (`setDBFunc`) and every upload; reads still run unauthenticated. Configure the hook when a query must not be exposed to anonymous users.

   **Session state serializes requests.** Classic ASP serializes concurrent requests that share a session when session state is enabled: while one request using a session runs, another request from the same session waits. If your `JaAuthAllow` hook does not read `Session(...)`, turn session state off on the two endpoint pages so parallel requests from one user are not queued:

   ```asp
   <%@LANGUAGE="VBSCRIPT" CODEPAGE="65001" EnableSessionState=False%>
   ```

   Put that directive at the top of `json_adapter.asp` and `upload.asp` (or set `enableSessionState="false"` for those pages in `web.config`). When the hook does need `Session("user")`, keep session state on and accept the serialization, or move the identity check out of the session (for example a signed cookie/header the hook validates without `Session`).
5. Configure the ADO provider/connection string for your database (SQL Server `SQLOLEDB`/`MSOLEDBSQL`, Access Jet/ACE, MySQL ODBC/OLE DB, etc.). The adapter binds every value through `ADODB.Command` parameters and never concatenates values into SQL.
6. Set `paging.dialect` to `"limit"` (MySQL/PostgreSQL/SQLite) or `"offset_fetch"` (SQL Server 2012+).
7. IIS request limits: raise **Maximum allowed content length** (Request Filtering) and Classic ASP limits (`AspMaxRequestEntityAllowed`, `maxRequestLength`) to at least the largest configured upload `max_size`.
8. Upload folders: create the configured upload directories outside the web root when possible. If an upload directory must be under the web root, disable script/execute permission on it (IIS Handler Permissions / Execute: None) and allow only static reads as needed. Grant the IIS app pool identity write access only to those upload directories.
9. Ensure `ADODB.Stream` is available (standard on Windows/IIS). The adapter uses it for UTF-8 request body decoding and multipart/file handling.
10. Set `debug = False` in production. Debug mode exposes internal detail in error bodies; details are otherwise logged server-side only.
11. Logging: `log` defaults to `""`, which writes no log file. Set it to an absolute path **outside** the web root (e.g. `C:\inetpub\logs\ja_adapter.log`, or a file under `App_Data`). A relative path, or a path that resolves under the web root, is refused and nothing is written, because IIS would serve the file (SQL error text, client IPs, exception details) as static content. Keep the shipped `web.config` in place: it denies `.log` files and `config.asp` through request filtering as a second line of defense.

## Protocol v3 (JsonAdapter 3.0)

The same endpoint files serve both protocols. The request header selects one:

| `X-JA-Version` | Protocol |
| --- | --- |
| missing | v3 (Part B) - the default |
| `3` | v3 (Part B) |
| `2` | v2 (Part A) - the legacy protocol, unchanged |
| any other value | refused: `400 application/problem+json` `bad_request` |

v3 requests carry no `ja_host`/`ja_type`: the server-side query definition
decides everything. v2 stays available for existing pages through the header.

### v3 configuration

v3 queries live in `cfg("queries")`, built with `JaV3QueryDef`:

```asp
Set queries3 = Server.CreateObject("Scripting.Dictionary")
queries3.Add "listUsersV3", JaV3QueryDef( _
    "read", "main", _
    "SELECT id, name, age FROM users WHERE status = :status AND {filters}", _
    Array("status"), Array("name", "age", "created_at"))
queries3.Add "updateUserV3", JaV3QueryDef( _
    "write", "main", _
    "UPDATE users SET name = :name WHERE id = :id", _
    Array("name", "id"), Empty)
cfg.Add "queries", queries3
```

| Field | Meaning |
| --- | --- |
| `kind` | `read` (GET) or `write` (POST JSON body) |
| `connection` | name in `cfg("connections")`; or put `connection_string` on the query |
| `sql` | fixed SQL with `:name` placeholders only |
| `params` | allowed client parameter names; each must be sent, unknown names are refused |
| `array_params` | optional: the subset of `params` sent as a JSON array of scalars; each `:name` occurrence expands into one bound `?` per element (for reads and writes, and when the name appears twice); declared by wrapping the definition in `JaV3ArrayParams(def, Array("ids"))` |
| `server_params` | optional: names whose values come only from the auth hook, never from the client; declared by wrapping the definition in `JaV3ServerParams(def, Array("userId"))` |
| `filters` | allowed filter columns (reads); the SQL needs one `{filters}` marker after `WHERE` |

`cfg("connections")` maps names to ADO connection strings, or to
`JaV3ConnectionDef(connStr, table)` dictionaries that also name the
connection's idempotency table for v3 keyed writes (contract B.2.4); a
plain connection string keeps working unchanged, and a query may instead
carry its own `idempotency_table` entry. `cfg("paging")`
(`default_size`, `max_size`, `dialect`) and `cfg("filters")`
(`max_in_values`) apply to v3 too.

**Shared manifest**: add a `query_manifest` entry naming one neutral JSON
file whose `queries` object holds the same v3 definitions (contract
B.3.2; the format is
[../../../docs/query-manifest.schema.json](../../../docs/query-manifest.schema.json)),
and this adapter loads them from it (only the raw text, path and
last-modified time are cached in Application state — plain values;
the parsed merge is computed per request, so an edited manifest takes
effect on the next request, no recycle needed). The file holds no secrets —
connections are named there and the connection strings stay in this config
— so a site running Classic ASP and another adapter writes the queries
once. Inline `JaV3QueryDef` entries keep working alongside it; a name
declared in both places is reported by the configuration check and answers
`500 server_error`, and a missing or unparsable manifest is reported by the
check and makes only the manifest queries unavailable (inline ones keep
serving). Manifest queries are validated by the check with the same rules
as inline ones.

The v3 configuration check (contract Part B, "configuration check") runs
once per application start on the first v3 request: `JaV3CheckConfigOnce`
sets an Application-scoped flag (`ja_v3_config_checked`) under
`Application.Lock` and logs every problem with `JaLog` (`v3 configuration
problem` lines). A recycle of the application pool clears the flag and the
next first v3 request re-runs it. There is no diagnostic page to open in a
browser. Per-request behaviour is unchanged: a valid query keeps working
while another is broken, and a broken query still answers its existing
`500 server_error`.

### v3 requests

```text
# read, no paging
GET /common/adapter/json_adapter.asp?name=getUserV3&params=%7B%22id%22%3A7%7D
X-JA-Version: 3

# read with filters and paging
GET /common/adapter/json_adapter.asp?name=listUsersV3&params=%7B%22status%22%3A%22active%22%7D&filter=%5B%7B%22column%22%3A%22age%22%2C%22op%22%3A%22gte%22%2C%22value%22%3A18%7D%5D&page=1&size=20
X-JA-Version: 3

# write
POST /common/adapter/json_adapter.asp
X-JA-Version: 3
Content-Type: application/json; charset=utf-8

{ "name": "updateUserV3", "params": { "name": "Grace", "id": 7 } }

# batch write: 1 to 50 write steps in ONE ADO transaction (BeginTrans /
# CommitTrans / RollbackTrans), all or nothing. A step may declare
# expect.affected, and a value may be { "$insertId": k } for an earlier step.
POST /common/adapter/json_adapter.asp
X-JA-Version: 3
Content-Type: application/json; charset=utf-8

{ "batch": [ { "name": "insertUserV3", "params": { "name": "Ada", "age": 36 } }, { "name": "updateUserV3", "params": { "name": "evie", "id": { "$insertId": 0 } }, "expect": { "affected": 1 } } ] }
```

Filter `op` values are the canonical `eq`, `ne`, `lt`, `lte`, `gt`, `gte`,
`in`, `notin`, `between`, `like`; the match is case-sensitive (`EQ` is refused).
Paging happens only when `page` is present;
`page`/`size` must be integers (`page >= 1`, `size >= 1`), `size` is clamped to
`paging.max_size`, `page` is capped at 10000, and a missing `size` uses
`paging.default_size`. The optional `total` field (`"true"` by default, or
`"false"`) controls the COUNT: with a total requested the COUNT and the page
query run on one connection in one ADO transaction, committed or rolled back
on every path (at ADO `adXactRepeatableRead` where the connection's
`"DBMS Name"` property says MySQL/MariaDB, PostgreSQL or SQLite; every other
database, SQL Server included, keeps its default isolation level, never
raised, so `total` can still drift under concurrent writes there — prefer
`total=false` when exact totals are not needed). `total=false` runs no COUNT:
it fetches `size + 1` rows, returns at most `size`, and answers `page.hasMore`
with no `total`. Any other `total` value with `page` present is
`400 bad_request`; `total` without `page` is ignored exactly like `size`.
A read query may instead declare a keyset with `JaV3Keyset(def,
Array(JaV3KeysetColumn("created_at", "desc"), JaV3KeysetColumn("id", "desc")))`
— 1 to 3 ordered columns with a direction each — and the client selects
cursor paging by sending `after` (empty for the first page, then the
previous `page.next` cursor; `size` defaults and clamps as above, and no
COUNT ever runs). The adapter wraps the filtered SQL and adds the portable
row-value condition (`(c1 > ?) OR (c1 = ? AND c2 > ?)`, `<` for desc), the
ORDER BY and a `size + 1` limit in the configured paging dialect, all
cursor values bound — no OFFSET grows with depth. `after` beside `page` or
`total`, or on a query without a keyset, is `400 bad_request`, as is a
malformed cursor. The keyset columns MUST be `NOT NULL` and together
identify a row uniquely (end with a unique key); a keyset column missing
from, or `NULL` in, a result row is `500 server_error`.
A write query whose SQL contains a `{filters}` marker is
refused with `500 server_error` (a configuration error), and an image over the
configured dimensions is refused with `413 too_large`.

A write or batch `POST` may carry an `Idempotency-Key: <key>` header
(1 to 128 visible ASCII characters; anything else is `400 bad_request`).
Name the connection's idempotency table with `JaV3ConnectionDef` — the site
creates the table (key primary key, request fingerprint, stored response
body, created-at; see contract B.2.4 for the CREATE TABLE examples and a
cleanup statement to schedule), and the adapter never creates or cleans
it. The key row commits or rolls back with the write on the same
connection: a repeat with the same fingerprint answers the stored body
with `Idempotency-Replayed: true` and runs nothing (auth still runs first),
a different fingerprint is `409 idempotency_mismatch`, a key whose first
request is still running is `409 idempotency_in_progress`, and a keyed
request whose connection names no table is `400 bad_request`. Reads ignore
the header; uploads carrying it are `400 bad_request`. The fingerprint is
the canonical request text (Classic ASP has no reliably available hash
function), stored verbatim — it grows with the request, so the
`fingerprint` column must be a long text type (`NVARCHAR(MAX)` /
`MEDIUMTEXT` / `TEXT`): a short or fixed-length (padded) column truncates
or pads the text, every repeat then fingerprints differently, and replays
answer `409 idempotency_mismatch` instead. `created_at` is written as
`"YYYY-MM-DD HH:MM:SS"` **local** server time — Classic ASP has no
reliable UTC clock (`Now()` is local) — so schedule cleanup against the
same clock, e.g. deleting rows older than seven local days. Cross-origin,
allow the header in `Access-Control-Allow-Headers` wherever
`X-JA-Version` is allowed. See contract B.2.4.

- Query time limits (contract B.3.1): wrap a query definition in
  `JaV3QueryTimeout(def, seconds)` to bound each of its statements, or set
  the top-level `query_timeout` config entry for one default; a query's own
  value wins and unset means no limit. The limit is applied per statement as
  ADO `Command.CommandTimeout` (a paged read's COUNT and page query each get
  it; bookkeeping statements never carry it). A statement ADO reports as
  stopped answers `504 timeout` (title `Query timeout`; a batch timeout
  rolls back and carries `step`, a batch-read timeout fails only that
  entry). Recognised signals (ADO): error `-2`, or the "timeout expired" /
  "execution timeout" wording; SQL Server error 105 is a syntax error and
  never matches. Anything else stays `500`. The
  configuration check requires positive whole seconds.
- Every v3 response carries `X-Request-Id` (contract B.8): a request header
  of 1 to 64 characters from `A-Z a-z 0-9 . _ -` is echoed, anything else
  generates a random id. The same id appears in every log line and in the
  auth hook context (`request_id`); bodies gain no field and v2 is untouched.
  Cross-origin, expose it through `Access-Control-Expose-Headers:
  X-Request-Id` and allow the request header through
  `Access-Control-Allow-Headers`.
Upload tracking (contract B.9) is opt-in: set `tracking_connection`,
`tracking_table` (and optionally `tracking_ttl_hours`) on the uploads
dictionary (or a `tracking` sub-dictionary with `connection`, `table`,
`ttl_hours`) — the site creates the table (path primary key, `claimed` as
an integer 0/1 flag, created-at; see contract B.9.1 for the CREATE TABLE
examples) and the adapter never creates it. A tracked v3 upload inserts its row before
answering `201` (a failed insert deletes the file and answers `500`) and
the body gains `path` (`<folder>/<file>`); a write or batch body
`"uploads": ["<path>", ...]` (1 to 50) claims those rows inside its
transaction — an unknown or already-claimed path rolls everything back
with `409 upload_unclaimed`, and `uploads` without tracking for the
write's connection is `400 bad_request`. Each v3 upload also sweeps
unclaimed files older than the TTL (24 hours by default; at most once per
hour via Application state, at most 100 per sweep) without ever failing
the upload. `created_at` is local server time (`"YYYY-MM-DD HH:MM:SS"`),
like the idempotency rows. Without the tracking entries nothing changes.

### v3 responses

- Read: `{ "data": [ ... ] }`, plus `"page": { "page", "size", "total" }` when paged, `"page": { "page", "size", "hasMore" }` with `total=false` (no COUNT runs), or `"page": { "size", "hasMore", "next" }` on a keyset read (`after` sent; `next` is the opaque cursor of the last returned row, or null on the last page).
- Write: `{ "affected": n }`, plus `"insertId"` only for an `INSERT`/`REPLACE`
  whose id the database reported (never a stale connection-scoped id).
- Batch write: `{ "results": [ { "affected": n, "insertId"? }, ... ] }`, one
  entry per step. The auth hook runs for every step and every step's parameters
  are validated before the transaction starts; a failed `expect.affected` or a
  missing referenced insert id rolls the whole batch back with
  `409 batch_failed`. Every batch failure tied to one step carries its
  zero-based index in a `step` field. Statements that commit implicitly (for
  example MySQL DDL) cannot be rolled back — see contract B.2.3.
- Upload: HTTP `201` with `{ "file", "folder", "size", "url"? }`.
- Errors: RFC 9457 `application/problem+json` with `type`, `title`, `status`,
  `code` (`bad_request`, `unauthenticated`, `forbidden`, `unknown_query`,
  `wrong_method`, `batch_failed`, `too_large`, `unsupported_type`,
  `server_error`) and `detail` only when `debug` is on. Every response keeps
  `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`.

### v3 auth hook result

The auth hook (`JaAuthAllow`) returns one of three values for v3:

| Return | Meaning | Response |
| --- | --- | --- |
| `True` | allow | the request proceeds |
| `False` | deny | `403 forbidden` |
| `Null` | unauthenticated | `401 unauthenticated` |

Reads may also arrive in a POST body (contract B.2.5) or as batch-read
entries (B.2.6): the hook is then called per read with `operation` `"read"`,
`is_write` False and `method` `"POST"`. Key the hook on the operation, not
the HTTP method — a hook that treats every POST as a write will refuse
legitimate body reads.

A hook that raises is treated as deny (`403`, logged server-side, no detail
unless debug is on). The hook receives `method`, `operation` (`read`, `write`,
`upload`), `name` (query name, `Null` for upload), `headers` and `server`.
When no hook is configured, v3 writes and uploads are refused with `403`
(logged) and reads run, as in v2. v2 requests keep the old behavior: the hook's
return is compared to `True`.

To supply server parameter values (contract B.4) alongside an allow, return
`JaAuthAllowWithParams(values)` instead of `True`, where `values` is a
Dictionary of name -> scalar (e.g. `"userId" -> 7`). The adapter binds them to
the query's declared `server_params` through the same named-parameter path as
client values, for reads and writes. A plain `True`/`False`/`Null` hook
supplies nothing and keeps working unchanged; a declared server parameter it
did not supply (or a query with no hook configured) is refused with
`403 forbidden` and the query never runs. A client that sends a server
parameter name is refused with `400 bad_request`; server values never appear
in responses or problem details when debug is off.

## Security notes

- Queries run only by name from the server-side allowlist in `config.asp`. The client never supplies SQL.
- Every parameter and filter value is bound through `ADODB.Command` parameters. String concatenation of values into SQL is forbidden.
- Filter columns must be allowlisted per query and must match `^[A-Za-z_][A-Za-z0-9_.]*$`.
- Filter signs are limited to the fixed allowlist (`eq`, `ne`, `lt`, `le`, `gt`, `ge`, `like`, `in`, `notin`/`ni`, `btw`/`between`). `in`/`notin` value counts are capped.
- `ja_filter` is applied only when the named query contains a `{filters}` marker. A filter sent to a query without the marker is refused.
- `ja_paging=false`, `"false"`, `"0"`, empty, or missing means no paging. `ja_paging=true`, `"true"`, `"1"`, or an object means paging. Page and size are capped (`paging.max_size`, page <= 10000).
- The auth hook example compares the exact origin (`Origin` header, or scheme+host+port parsed from `Referer`) against a configured allowlist using exact string comparison. It refuses writes when neither header is present. Prefix/substring checks are not used. `x-ja-callfrom` is client-controlled and must not be trusted for authorization.
- Uploads are refused when auth is not configured. The adapter checks the configured folder name, extension allowlist, magic-bytes MIME type, real size, and image dimensions; it generates server-side file names and never uses the client file name as the stored name.

## Manual test checklist (covering the PHP test cases)

Run these against a deployed `config.asp` pointing at a disposable test database/table (equivalent to the PHP SQLite fixture: `users(id, name, age, created_at)` with a few rows).

### Query / adapter behavior

- [ ] Allowlisted read query runs (`getUser` by id) and returns `{code:1,data:[...]}`.
- [ ] Unknown query name is refused with `{code:0,message:"unknown query"}`.
- [ ] Unknown host is refused with `{code:0,message:"unknown host"}`.
- [ ] Missing `ja_host` falls back to configured `default_host`.
- [ ] Missing `ja_type` is refused with `bad request`.
- [ ] Disallowed filter column is refused (`invalid filter`).
- [ ] Disallowed filter sign is refused (`invalid filter`).
- [ ] Filter value injection attempt (`' OR '1'='1`) is bound as data and does not change results.
- [ ] Filter column injection attempt (`name; DROP TABLE users--`) is refused and table still exists.
- [ ] Param injection attempt is bound as data and does not change results / table remains intact.
- [ ] `getDBCust` is refused by default; runs only for queries marked `custom`.
- [ ] Write is refused without auth hook configured (`unauthorized`).
- [ ] Write is refused when auth hook denies.
- [ ] Write runs when auth hook allows (`affected` returned; `insert_id` when available).
- [ ] Auth hook denial blocks reads too when auth is enabled.
- [ ] Server parameter bound from the hook: a query declaring `server_params` (via `JaV3ServerParams`) reads/writes with the hook-supplied value (`JaAuthAllowWithParams`), never the client's.
- [ ] Client-sent server parameter name is refused with `400 bad_request`.
- [ ] Declared server parameter the hook did not supply (or no hook configured) is refused with `403 forbidden` and the query never runs; an old-style `True` hook still works for queries without server parameters.
- [ ] Auth hook receives request context (method/is_write/server/headers) as expected.
- [ ] Array parameter bound per element (`JaV3ArrayParams`): an `IN (:ids)` read with 1 value and with N values returns the matching rows; the same name used twice in one statement works.
- [ ] Array parameter refusals are `400 bad_request`: empty array, more elements than `filters.max_in_values`, a non-scalar element, a scalar sent for an array parameter, and an array sent for a scalar parameter.
- [ ] Write with an array parameter (`deactivateUsersV3`-style `UPDATE ... WHERE id IN (:ids)`) affects the listed rows only.
- [ ] Batch of two writes commits in one ADO transaction and answers `{ "results": [...] }` with one entry per step.
- [ ] Batch rolls back when step 2 fails at the database (step 1's row is gone); a failed `expect.affected` rolls back with `409 batch_failed` and a `step` field naming the failing step.
- [ ] Batch `$insertId` reference binds the earlier step's insert id; a forward reference is `400 bad_request` before anything runs; a reference to a step that reported no insert id rolls back with `409 batch_failed`.
- [ ] Batch `[insert, update]`: the update step reports no `insertId` (the `@@IDENTITY` fallback is connection-scoped and must not leak the insert's id), and a `$insertId` reference to the update step rolls back with `409 batch_failed`.
- [ ] Single write after an insert on the same connection: an `UPDATE` answers `{ "affected": 1 }` with no `insertId` (never the stale `@@IDENTITY` / `last_insert_rowid()`); a single `INSERT` still reports its `insertId`.
- [ ] Batch step with `"params"` omitted works for a query without declared parameters (same as a single write).
- [ ] Batch refusals before anything runs: mixed connections, a read query in a batch, one step denied by the hook, more than 50 steps, and a body carrying both `batch` and `name`/`params` — each tied failure carries its `step` index.
- [ ] Batch steps bind server and array parameters per step exactly as single writes do.
- [ ] Idempotency: a keyed write stores its key row and answers normally; the same key + same parameters replays the stored body with `Idempotency-Replayed: true` and inserts no second row; the same key with different parameters (or a different query name) is `409 idempotency_mismatch` and never returns the stored body; a second user sending the same key for the same query (different server-supplied value) is `409 idempotency_mismatch`, never the first user's response.
- [ ] Idempotency: a failed keyed write leaves no key row (and the same key can be retried); a keyed request with no table configured for its connection is `400 bad_request` and nothing runs; a malformed key is `400`; a denied caller gets `403` even for a stored key; a batch with a key replays the whole `results` array; reads ignore the header and an upload carrying it is `400`.
- [ ] Idempotency table created with a long-text `fingerprint` column: check the stored fingerprint is the full canonical text (untruncated) and repeats replay instead of mismatching.
- [ ] GET cannot run a write type / write-marked query.
- [ ] POST/PUT/DELETE cannot run a read query.
- [ ] Unsupported method is refused (HTTP 405, JSON error body).
- [ ] Paging object (`ja_paging[page]=1&ja_paging[size]=100`) caps size to `max_size` and returns page envelope.
- [ ] Paging serves the requested page (`page=2`).
- [ ] `ja_paging=true` / `"true"` / `"1"` returns page 1 at default size.
- [ ] `ja_paging=false` / `"false"` / `"0"` / empty / missing returns no paging envelope.
- [ ] Paging counts filtered rows.
- [ ] v3 paged read with `total=false` returns `page.hasMore` (true on a full page with more rows, false on the last page), no `total` field, and runs no COUNT.
- [ ] v3 paged read with `total=bogus` is refused `400 bad_request`; `total` without `page` is ignored like `size`.
- [ ] v3 keyset read (`after=` first page, then `page.next`) walks every row exactly once in keyset order; an insert between pages does not shift or repeat rows; `after` with `page`/`total`, on a keyless query, or with a malformed cursor is `400 bad_request`; `size` clamps as in page paging. (Covered by conformance cases 115–130 via the HTTP runner.)
- [ ] v3 default paged read runs COUNT + page inside one transaction (both statements answer consistently).
- [ ] `in` filter refuses lists over the configured cap.
- [ ] `in`/`i` filter runs within the cap.
- [ ] `between`/`btw` requires exactly 2 values.
- [ ] Filters are refused for a query without a `{filters}` marker (including custom query without marker).
- [ ] PUT update with filters runs and only affects matching rows.
- [ ] DELETE with filters runs and only affects matching rows.
- [ ] Param count mismatch is refused (`invalid parameter`).
- [ ] Flat object params bind in key order.
- [ ] `DATE` format hint normalizes a datetime value to `YYYY-MM-DD`.
- [ ] Unknown format hint is ignored.
- [ ] Error shape is consistent (`{code:0,message:"..."}`; no detail unless debug).
- [ ] Debug mode adds `detail`; debug off omits it.
- [ ] v3 configuration check: with a broken v3 definition (undeclared placeholder, declared-but-unused parameter, write with a `{filters}` marker, server/client overlap, bad filter column, unknown connection, invalid idempotency table, bad `paging.dialect`, or a `ja_f…`/`ja_limit`/`ja_offset`/`ja_a…` parameter name), the first v3 request after an application-pool recycle logs one `v3 configuration problem` line per problem (query name plus a plain sentence) via `JaLog`, later requests do not re-log, and there is no diagnostic page a browser can open. A valid config logs nothing; a valid query still serves while another is broken, and the broken query still answers `500 server_error`.

### Upload behavior

- [ ] Accepted upload stores a server-generated name and returns file/folder/size/url.
- [ ] Bad extension is refused.
- [ ] Spoofed MIME/content is refused (extension allowed but detected content type not allowed).
- [ ] Unknown folder is refused.
- [ ] Oversize file is refused (real size, not client claim).
- [ ] Oversize image dimensions are refused.
- [ ] Image type refuses non-image content.
- [ ] Upload is refused without auth hook configured.
- [ ] Upload is refused when auth hook denies.
- [ ] Missing file field is refused.
- [ ] Unknown type is refused.
- [ ] Missing type falls back to configured default type.
- [ ] Upload tracking (with `tracking_connection`/`tracking_table` set and the table created): an accepted v3 upload inserts its row (path `<folder>/<file>`, unclaimed) and the body gains `path`; a write with `"uploads": ["<path>"]` claims the row in its transaction; an unknown or already-claimed path is `409 upload_unclaimed` with nothing written; `uploads` on a connection without tracking is `400 bad_request`; a keyed write with `uploads` replays without claiming twice.
- [ ] Upload sweep: seed an old unclaimed row + file (and an old claimed row, a fresh unclaimed row, and a row pointing outside the folders), then upload once — the old unclaimed file and row are gone, the claimed and fresh rows stay, the outside row stays and is logged, and the upload still answers `201`.
- [ ] Upload error shape is consistent (`{code:0,message:"upload refused"}` etc.).

### Transport / response checks

- [ ] GET query-string payload with `$.param` bracket shapes parses correctly (`ja_param[]`, `ja_filter[0][...]`, `ja_paging[page]/[size]`).
- [ ] POST/PUT/DELETE JSON body parses as UTF-8.
- [ ] Responses include `Content-Type: application/json; charset=utf-8`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`.
- [ ] Handled refusals return HTTP 200 with JSON `{code:0,...}` body.

## Known limitations / manual verification notes

- This adapter was authored from the PHP reference and contract. It has been run for real against the shared v3 conformance suite on IIS Express with SQLite through MSDASQL (69/69 cases pass; see `../../../conformance/README.md` for the repeat steps) — the SQL Server (`SCOPE_IDENTITY`) path still awaits a first live run. Test in your own IIS + Classic ASP + ADO environment before production use.
- VBScript has no native CSPRNG. `JaRandomHex` prefers `CAPICOM.Utilities.GetRandom`, then the .NET `RNGCryptoServiceProvider` when `mscorlib` is registered for COM interop, then `Scriptlet.TypeLib` GUIDs, and only falls back to `Rnd()` (logged) when none is available. The collision check on the stored file name stays in every case.
- MIME detection is magic-bytes based for the configured types (PNG/JPEG/GIF/WEBP/PDF and text heuristics). Extend `JaDetectMime` if you add types.
- Paging `dialect="offset_fetch"` uses SQL Server 2012+ syntax. Use `"limit"` for MySQL/PostgreSQL/SQLite.
- `insert_id` is best-effort. On SQL Server the write batch appends `SELECT SCOPE_IDENTITY() AS insert_id` and reads that recordset (skipping the closed row-count recordset ADO returns first), so a trigger inserting into another table cannot clobber the reported id (and the appended SELECT runs in the same scope — a separate statement would return `NULL`). SQL Server is detected narrowly from the open connection's DBMS name (`conn.Properties("DBMS Name")` contains `Microsoft SQL Server` for OLE DB and ODBC-through-MSDASQL alike); only when that property cannot be read does detection fall back to the `Provider` value and the `Driver=` value of the connection string. `paging.dialect` is deliberately not used: Oracle 12c+, PostgreSQL and DB2 also accept `OFFSET ... FETCH`, and appending T-SQL to their writes would fail every write. Other databases keep the pre-existing follow-up `SELECT @@IDENTITY AS insert_id`; confirm behavior for your driver or replace it in `JaExecuteWrite`.
- The multipart parser reads the whole request into memory. Before reading, the adapter refuses a body larger than the largest configured upload `max_size` plus a 64 KB multipart overhead allowance (v2: `upload refused`, v3: `413 too_large`), but keep IIS request limits and `max_size` conservative.
