# Backend adapter contract

The wire format and the security rules every JsonAdapter backend adapter must
follow. The client (`src/index.js`, documented in the
[README](../README.md#wire-format)) is fixed; this document is written so the
PHP, .NET, JSP and Classic ASP adapters can each be built from it alone. The
reference implementation lives in [`src/adapters/php/`](../src/adapters/php/README.md).

The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

The same contract is available as OpenAPI 3.1 documents:
[openapi.yaml](openapi.yaml) describes v2, and [openapi-v3.yaml](openapi-v3.yaml)
describes v3. Each adapter must conform to the document for the protocol version
it implements — the PHP adapter proves that its v2 responses match
[openapi.yaml](openapi.yaml) in `src/adapters/php/tests/OpenApiConformanceTest.php`.

This document covers two protocol versions:

- **v2 (legacy, still supported)** — the original wire format used by existing
  pages. A request selects it with the `X-JA-Version: 2` header. Adapters MUST
  keep accepting v2 requests exactly as before.
- **v3 (the default)** — the 3.0 wire format. A request with no
  `X-JA-Version` header, or with `X-JA-Version: 3`, is v3.

## Version selection and compatibility

| Topic | v2 (legacy, still supported) | v3 (default) |
| --- | --- | --- |
| Version selection | `X-JA-Version: 2` header | No `X-JA-Version` header, or `X-JA-Version: 3`; any other present value is refused with `400 bad_request` (reserved for future versions) |
| Endpoints | `json_adapter.*`, `upload.*` | Same endpoint files |
| Operation choice | Client sends `ja_type` (`getDBFunc` / `getDBCust` / `setDBFunc`) and HTTP method | Server decides from the configured query kind (`read` / `write`) |
| Read | `GET` with `ja_type=getDBFunc` (or `getDBCust`) | `GET` with `name`, `params`, optional `filter`, optional `page`/`size`; or `POST` with a `{ "read": { ... } }` body (B.2.5) carrying the same fields with real JSON types |
| Write | `POST` / `PUT` / `DELETE` with `ja_type=setDBFunc` | `POST` JSON body `{ "name", "params" }` |
| Delete / update | Separate HTTP verbs carrying `setDBFunc` | A write query; the query's SQL defines the effect |
| Database selection | Client sends `ja_host` | No `host`; each query declares its connection in server config |
| Custom/raw query | `ja_type=getDBCust` / `getDBCust` flag | Removed; no client-selected custom query |
| Parameters | Positional `ja_param` array bound to `?` in order | Named `params` object bound to `:name` placeholders |
| Filters | `ja_filter` objects with `sign` aliases (`i`, `ni`, `btw`, ...) | `filter` objects with canonical `op` values |
| Success envelope | `{ "code": 1, "data": ... }` for reads and writes | Read: `{ "data": ... }` or `{ "data": ..., "page": ... }`; write: `{ "affected": n, "insertId"?: n }` |
| Handled error | HTTP 200 with `{ "code": 0, "message": "..." }` | HTTP 4xx/5xx with RFC 9457 `application/problem+json` |
| Error detail | `detail` only when debug is on | `detail` only when debug is on |

v2 and v3 share the same deployment model, the same server-side allowlist
principle, the same filter-column allowlist rule, the same upload safety rules,
and the same response safety headers. Adapters MAY serve both versions from one
endpoint implementation.

---

## Part A — v2 (legacy, still supported)

The v2 protocol is the original JsonAdapter wire format, selected by
`X-JA-Version: 2`. Adapters MUST continue to accept v2 requests exactly as
described here so existing pages keep working.

### A.1. Endpoints and deployment

An adapter serves two endpoints next to the built JsonAdapter script:

| Endpoint | Purpose | Requests |
| --- | --- | --- |
| `json_adapter.php` | database queries | GET, POST, PUT, DELETE |
| `upload.php` | file uploads | POST (multipart) |

The client resolves both relative to the directory its own script was served
from. There is no runtime option to change them.

### A.2. Wire format

#### A.2.1 Query requests

Every query request carries the same logical payload. The HTTP method decides
how it is transported and which operations are allowed (section A.3.5):

| Field | Meaning |
| --- | --- |
| `ja_host` | host id selecting a database connection; absent for 1.x pages that never sent it — the adapter MAY map that case to a configured default host |
| `ja_type` | `getDBFunc` (read), `getDBCust` (custom read), `setDBFunc` (write) |
| `ja_name` | query name; the adapter looks this up in its server-side allowlist |
| `ja_param` | positional parameter values, one element per SQL placeholder |
| `ja_paging` | the paging request (only on reads): `true`, `"true"` or `1` for page 1 at the adapter's default size, or `{ "page": 2, "size": 20 }` — GET serializes that object as `ja_paging[page]=2&ja_paging[size]=20`. The adapter MUST bound both values (section A.3.6) |
| `ja_decode` | reserved; the reference adapter ignores it |
| `ja_filter` | zero or more dynamic conditions (section A.2.3); never on plain inserts |

`GET` transports the payload as a query string, serialized the way jQuery's
`$.param` does (scalars become `ja_param[]=1`; objects become
`ja_param[0][key]=v`; filters become `ja_filter[0][column]=age`):

```text
GET /common/adapter/json_adapter.php?ja_host=main&ja_type=getDBFunc&ja_name=getUser&ja_param[]=1&ja_filter[0][column]=age&ja_filter[0][sign]=gt&ja_filter[0][value]=10&ja_filter[0][format]=
```

`POST`, `PUT` and `DELETE` transport the same payload as a JSON body:

```json
{
  "ja_host": "main",
  "ja_type": "setDBFunc",
  "ja_name": "updateUser",
  "ja_param": ["eunkwang"],
  "ja_filter": [
    { "column": "code", "sign": "eq", "value": 7, "format": "" }
  ]
}
```

Every query request carries these request headers:

| Header | Value |
| --- | --- |
| `content-type` | `application/json; charset=UTF-8` (even on GET, which has no body) |
| `x-ja-callfrom` | URL of the calling page — client-supplied, NEVER trust it for authorization |
| `x-ja-calltime` | unix time in seconds — client-supplied, never trust it |
| `cache-control` | `no-cache` |

A parameter element is a scalar (string, number, boolean or null) or a flat
object; a flat object is bound as its values in key order. Deeper nesting MUST
be refused. `GET` values are always strings after parsing — adapters SHOULD
let the database driver coerce types.

#### A.2.2 Upload requests

`upload.php` receives a `multipart/form-data` POST with the fields:

| Field | Meaning |
| --- | --- |
| `file` | the uploaded file |
| `folder` | client-chosen destination folder **name** (section A.3.7) |
| `type` | optional client hint (`image`, `video`, `document`, `excel`, …) selecting a configured rule group |
| `size` | client-claimed maximum size in MB — MUST be ignored |
| `width`, `height` | client-claimed maximum dimensions — MUST be ignored |

The client renders the response body as text and parses it as JSON (in old
browsers it reads the text out of a hidden iframe). The response MUST
therefore be pure JSON with no HTML wrapper — including error responses.

#### A.2.3 Filters

A filter is one dynamic condition:

| Field | Meaning |
| --- | --- |
| `column` | column name |
| `sign` | comparison type, case-insensitive (section A.3.3) |
| `value` | comparison value; an array for the multi-value signs |
| `format` | formatting hint, e.g. `DATE`; unknown values MUST be ignored |

When the client sends `null` as a value it sends the empty string instead.
The client already rejects non-array values for `btw`, `between`, `in`, `i`,
`notin` and `ni`; the adapter MUST re-validate everything (clients do not
have to be trusted to enforce anything).

### A.3. Security contract

#### A.3.1 Allowlisted queries

* Queries run only by name from a server-side allowlist: a configuration file
  maps `ja_name` to a fixed SQL statement with placeholders, per `ja_host`.
  The client never sends SQL, fragments of SQL, or operator characters —
  anything beyond host, name, parameters, paging and filters MUST be ignored
  or refused.
* `ja_host` MUST be one of the configured host names (or the configured
  default when absent). An unknown or missing host is an error.
* `ja_name` MUST exist in that host's allowlist. An unknown name is an error.
* The number of bound values MUST equal the number of placeholders in the
  final statement. A mismatch is an error.

#### A.3.2 Parameter binding

Every value — `ja_param` entries and filter values alike — MUST reach the
database as a bound parameter through the platform's parameter-binding API
(PDO prepared statements in PHP). String concatenation of values into SQL is
forbidden. Values are never cast, unescaped or partially trusted before
binding.

#### A.3.3 Filters

A filter is only applied when all of the following hold; otherwise the
adapter MUST refuse the request:

1. `column` is in the query's allowed column list. The allowed list lives in
   the adapter configuration, never in client input. As defense in depth,
   columns MUST also match `^[A-Za-z_][A-Za-z0-9_.]*$` before being placed
   into SQL.
2. `sign` (case-insensitive) maps to exactly one fixed operator:

| Client sign | SQL operator | Value shape |
| --- | --- | --- |
| `eq` | `=` | scalar |
| `ne` | `<>` | scalar |
| `lt` | `<` | scalar |
| `le` | `<=` | scalar |
| `gt` | `>` | scalar |
| `ge` | `>=` | scalar |
| `like` | `LIKE` | scalar (wildcards are part of the value, chosen by the site) |
| `in`, `i` | `IN (?, …)` | array, 1 … N values (adapters MUST bound N; the reference adapter uses `filters.max_in_values`, default 100) |
| `notin`, `ni` | `NOT IN (?, …)` | array, 1 … N values |
| `btw`, `between` | `BETWEEN ? AND ?` | array of exactly 2 values |

   Any other sign is an error.
3. Every value satisfies the shape above, and array elements are scalars.
4. The query's SQL contains a `{filters}` marker exactly once, written
   directly after `WHERE` (e.g. `… WHERE {filters}`): the adapter replaces it
   with the conditions joined by ` AND `, or with `1 = 1` when there are no
   filters. A filter sent to a query without the marker MUST be refused —
   a silently dropped condition can turn a targeted `UPDATE`/`DELETE` into a
   full-table write. Placeholders on both sides of the marker keep their
   textual order: bind left-side parameters, then filter values, then
   right-side parameters.

`format` is advisory. The reference adapter only converts values for `DATE`
(`Y-m-d`); any other value is ignored. `format` never changes the operator
or the column.

#### A.3.4 Custom queries

`ja_type=getDBCust` selects the custom-query branch. It MUST be refused
unless the named query is explicitly marked as allowed for it (the reference
adapter's `custom` flag). Default: refused.

#### A.3.5 HTTP methods

| Method | Allowed `ja_type` | Rule |
| --- | --- | --- |
| GET | `getDBFunc`, `getDBCust` | reads only: the named query MUST NOT be marked as a write |
| POST, PUT, DELETE | `setDBFunc` | the named query MUST be marked as a write |

Anything else is refused: GET never runs a write query, and POST/PUT/DELETE
never run a read query.

#### A.3.6 Paging

The adapter first decides whether `ja_paging` requests paging. On GET every
scalar is a query-string string, so the client's `paging: false` arrives as
the literal string `"false"` and MUST be treated as paging off: a non-empty
string is not automatically truthy. The decision rule is:

| `ja_paging` value | Paging requested? |
| --- | --- |
| an object/array: `{ "page": 2, "size": 20 }`, or GET `ja_paging[page]=2&ja_paging[size]=20` | yes |
| boolean `true` | yes |
| boolean `false` | no |
| string `"true"` or `"1"` (case-insensitive) | yes |
| string `"false"`, `"0"` or `""` (case-insensitive) | no |
| `null`, or the field absent | no |

The reference adapter implements this decision in `ja_paging_requested()` in
`src/adapters/php/src/database.php`.

Paging is a read-only concern and everything the client sends lives in
`ja_paging`: `true`, `"true"` or `1` means page 1 at the adapter's default
page size, and an object carries the requested inputs as `page` and `size`
(serialized `ja_paging[page]=2&ja_paging[size]=20` on GET). When paging is
requested, the adapter MUST apply a maximum page size and MUST bound the page
number. The reference adapter defaults missing or invalid fields to page 1
and `paging.default_size`, caps `size` at `paging.max_size`, caps the page at
10000, and answers with the paging envelope below. Total row count is taken
from `SELECT COUNT(*)` over the same filtered statement.

#### A.3.7 Authentication, CSRF and uploads

* The adapter MUST expose an authentication hook the integrating site
  implements (session check, same-origin or token check on writes). The
  reference adapter calls it with
  `array{method: string, is_write: bool, server: array, headers: array}` and
  expects `true` to allow the request.
* The adapter MUST refuse every write — `setDBFunc` on POST/PUT/DELETE, and
  every upload — while the hook is not configured. Reads, however, run
  without the auth hook: while no hook is configured, anyone who can reach
  the endpoint can run every allowlisted read query anonymously. A site that
  must not expose a query to anonymous users MUST configure the hook.
* When the hook is configured it is called for every query request — reads
  included — and every upload; a `false` return refuses the request.
* CSRF guidance for the hook: enforce same-origin on writes by comparing the
  exact origin against a configured allowlist. Take the `Origin` header, or
  else the scheme + host + port parsed from `Referer` with `parse_url`, and
  require strict equality with one of the allowed origins
  (`in_array($origin, $allowedOrigins, true)`); refuse the write when neither
  header is present. Prefix and substring checks MUST NOT be used:
  `str_starts_with($origin, 'https://your-site.example')` is bypassed by
  `https://your-site.example.evil.com`. Alternatively require a per-session
  token header the site's pages send — a custom header cannot be attached
  cross-origin without a CORS preflight, which makes its presence itself
  evidence of same-origin or CORS-approved code. `x-ja-callfrom` is
  client-controlled and MUST NOT be trusted alone.

Upload rules:

* Allowed extensions, allowed MIME types, maximum size and (for images)
  maximum dimensions are decided by server configuration, keyed by the client
  `type` hint (a configured default MAY cover requests without `type`).
* The adapter MUST NOT trust the client's `type`, `size`, `folder`, file name
  or declared content type. It MUST determine the MIME type itself (e.g.
  from file content) and the real size from the received file.
* `folder` MUST be one of the configured folder names, each mapped to a
  server directory. The raw client string is never used as a path.
* Stored file names are generated by the server (random, with a validated
  extension). The original name is never part of the stored name.
* Uploads are stored outside the web root, or in a directory with script
  execution disabled, and served through the application. Configured public
  URLs (when any) point at that serving path.
* An image claiming to be an image (a `type` group with dimension limits)
  MUST be decoded to verify dimensions; failure to decode is a refusal.

#### A.3.8 Errors

* Handled errors (unknown query, invalid filter, refused write, bad upload,
  …) answer HTTP 200 with the error body below, so the client's success
  handler receives the structured result and `db.promise.result` sees a falsy
  `code`.
* Unhandled failures answer HTTP 5xx with the same error shape.
* Messages are short, stable and generic (`unknown query`, `invalid filter`,
  `upload refused`, …). Exception text, SQL, stack traces, configuration and
  log detail never reach the client; they go to the server log only.

The error body, always:

```json
{ "code": 0, "message": "unknown query" }
```

#### A.3.9 Responses

* Success (read): `{ "code": 1, "data": [ …rows ] }`, plus
  `"page": { "page": 1, "size": 20, "total": 123, "total_pages": 7 }` when
  paging was requested.
* Success (write): `{ "code": 1, "data": { "affected": 1, "insert_id": "42" } }`
  (`insert_id` present when the driver reports one).
* Success (upload): `{ "code": 1, "data": { "file": "<generated name>", "folder": "<configured name>", "size": 12345, "url": "<public url>" } }`.
* Response headers on every response:

| Header | Value |
| --- | --- |
| `Content-Type` | `application/json; charset=utf-8` |
| `X-Content-Type-Options` | `nosniff` |
| `Cache-Control` | `no-store` |

The client treats a truthy `code` as success (`db.promise.result`) and parses
every 2xx body as JSON; a non-2xx status or a non-JSON body surfaces as a
`fail` with `error`/`parsererror`.

### A.4. Reference adapter (PHP)

* `src/adapters/php/json_adapter.php`, `src/adapters/php/upload.php`: endpoints.
* `src/adapters/php/src/http.php`: configuration load, request parsing, JSON responses,
  logging, the auth hook.
* `src/adapters/php/src/database.php`: allowlist lookup, filter building, paging, PDO
  execution.
* `src/adapters/php/src/upload_handler.php`: the upload rules.
* `src/adapters/php/config.example.php`: documented configuration; copy to `config.php`.
* `src/adapters/php/tests/`: PHPUnit suite (Composer dev dependency) against SQLite.

Configuration keys: `debug`, `log`, `default_host`, `auth.hook`,
`paging.default_size`, `paging.max_size`, `filters.max_in_values`,
`hosts.<name>.{dsn,user,password,options,queries}`,
`hosts.<name>.queries.<name>.{sql,write,custom,filters}`, and
`uploads.{folders,types,default_type}` — see `src/adapters/php/config.example.php` and
[`src/adapters/php/README.md`](../src/adapters/php/README.md).

### A.5. Checklist for another-language adapters

1. Parse both transports (query string with `$.param` shapes, JSON body).
2. Load host → connection and query → SQL from a server-side config.
3. Refuse unknown/missing host and name; refuse `getDBCust` without the
   custom flag; enforce the method/type matrix.
4. Bind every parameter and filter value; enforce placeholder counts.
5. Enforce the column allowlist, sign table and value shapes; require the
   `{filters}` marker.
6. Bound paging; add the count + page envelope.
7. Implement the auth hook and refuse unconfigured writes and uploads.
8. Enforce the upload policy server-side; generate file names; store safely.
9. Answer with the JSON shapes and headers above; log details server-side.
10. Reproduce the PHPUnit coverage in the platform's test suite.

---

## Part B — v3 (JsonAdapter 3.0)

v3 is the default protocol. A request without an `X-JA-Version` header, or with
`X-JA-Version: 3`, is served by v3. A request with `X-JA-Version: 2` MUST be
handled by the v2 rules above. Adapters MUST keep accepting v2 requests
unchanged.

### B.1. Endpoints and version selection

v3 uses the same endpoint files as v2 (for example `json_adapter.php` and
`upload.php`). The adapter selects the protocol by request header:

| Header | Protocol |
| --- | --- |
| missing | v3 (default) |
| `X-JA-Version: 3` | v3 |
| `X-JA-Version: 2` | v2 (legacy) |
| present with any other value | refused with `400 bad_request` (reserved for future versions) |

A missing `X-JA-Version` header means v3. A present value that is neither `3`
nor `2` MUST be refused with `400 bad_request` and code `bad_request`; it MUST
NOT be treated as v2 or v3. This keeps future protocol versions unambiguous.

The `X-JA-Version` header is a normal custom header. Cross-origin browser
requests that include it trigger a CORS preflight, which is part of the CSRF
defence described in section B.8.

### B.2. Operations

v3 has two data operations. The operation is decided by the server's query
configuration, not by the client. The client never sends a database host, a
query type, or a raw/custom query.

#### B.2.1 Read

- Method: `GET`
- Query-string fields:
  - `name` (string, required): query name from the server allowlist.
  - `params` (string, required when the query declares parameters): a
    URL-encoded JSON object whose keys are parameter names.
  - `filter` (string, optional): a URL-encoded JSON array of filter objects.
  - `page` (integer, optional): 1-based page number. Paging happens only when
    `page` is present.
  - `size` (integer, optional): page size; meaningful only when `page` is
    present.
  - `total` (string, optional): `"true"` (the default) or `"false"`; whether a
    paged read also computes the total row count. Meaningful only when `page`
    is present (B.6).
  - `after` (string, optional): selects keyset (cursor) paging when present
    (B.6). Empty asks for the first page; a cursor from an earlier response's
    `page.next` asks for the page after it. `after` together with `page`, or
    with `total`, is `400 bad_request`. Meaningful only on a read query that
    declares a keyset (B.3); on any other query it is `400 bad_request`.

The configured query MUST declare `kind: read` (or equivalent). A read query
called with `POST` is refused with `405 wrong_method`.

Example (read without paging):

```http
GET /common/adapter/json_adapter.php?name=getUser&params=%7B%22id%22%3A7%7D HTTP/1.1
X-JA-Version: 3
Accept: application/json
```

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "data": [
    { "id": 7, "name": "Ada" }
  ]
}
```

Example (read with paging and a filter):

```http
GET /common/adapter/json_adapter.php?name=listUsers&params=%7B%22status%22%3A%22active%22%7D&filter=%5B%7B%22column%22%3A%22age%22%2C%22op%22%3A%22gte%22%2C%22value%22%3A18%7D%5D&page=1&size=20 HTTP/1.1
X-JA-Version: 3
Accept: application/json
```

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "data": [
    { "id": 7, "name": "Ada", "age": 36 }
  ],
  "page": {
    "page": 1,
    "size": 20,
    "total": 1
  }
}
```

#### B.2.2 Write

- Method: `POST`
- Request header: `Content-Type: application/json; charset=utf-8`
- JSON body:

```json
{
  "name": "updateUser",
  "params": {
    "name": "Grace",
    "id": 7
  }
}
```

A write body MAY also carry a top-level `"uploads": ["<path>", ...]` field that
claims previously uploaded files in the same transaction as the write (B.9):
1 to 50 paths, each the exact `path` value an upload response returned. While
the field is absent the request runs exactly as before. The full claim and
cleanup rules are in B.9.

The configured query MUST declare `kind: write` (or equivalent). A write query
called with `GET` is refused with `405 wrong_method`. A POST whose `Content-Type`
is not `application/json` (or a JSON media type with that base type) is refused
with `415 unsupported_type`. Writes take no client filters; any WHERE clause
belongs to the server-side query definition.

Example (write):

```http
POST /common/adapter/json_adapter.php HTTP/1.1
X-JA-Version: 3
Content-Type: application/json; charset=utf-8

{
  "name": "updateUser",
  "params": {
    "name": "Grace",
    "id": 7
  }
}
```

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "affected": 1
}
```

When the statement is an `INSERT` or `REPLACE` and the database reports an
inserted identity, the adapter includes it:

```json
{
  "affected": 1,
  "insertId": 42
}
```

`insertId` is present **only** when the write's statement is an `INSERT` or
`REPLACE` — judged by the first SQL keyword after leading whitespace and
comments — and the database reported an id for it. This rule applies to single
writes exactly as it does to batch steps (B.2.3): a write that is not an insert
never reports an `insertId`, never a stale id from an earlier statement on the
same (possibly pooled) connection, and never generated keys a driver returns
for an `UPDATE`. A single-write `INSERT` keeps reporting its `insertId` exactly
as before. (v2 `insert_id` responses are not affected by this rule.)

`insertId` is a number when the driver reports a numeric identity; adapters MAY
return a string when the underlying driver reports a non-numeric identity.

Insert ids are assigned by the **database**, not the adapter. Gaps in insert ids
are normal: a rolled-back insert may consume its id (sequence-based databases
skip past it) or return it to the pool (SQLite reuses it). Clients MUST NOT
assume insert ids are consecutive.

#### B.2.3 Batch write

A batch runs a list of named writes in **one database transaction**: either
every step applies or none does. It is not a unit-of-work layer — there is no
entity tracking; the client sends plain write steps, in order.

- Method: `POST` (same endpoint and JSON content type as a single write)
- Request body: `{ "batch": [ step, ... ] }`, where each step is
  `{ "name": "...", "params": { ... }, "expect": { "affected": n } }`
  (`params` and `expect` are optional; a step with no `expect` accepts any
  affected count). A body that carries `batch` MUST NOT also carry `name` or
  `params` at the top level — that is `400 bad_request`. A batch body MAY also
  carry a top-level `"uploads": ["<path>", ...]` (1 to 50 paths), claimed inside
  the batch transaction exactly like a single write (B.9).
- The batch holds **1 to 50 steps**. The bound is fixed by this contract; there
  is no setting for it. Zero steps or more than 50 is `400 bad_request`.

Example (an order and its lines in one transaction):

```json
{
  "batch": [
    { "name": "insertOrder", "params": { "customer": "Ada", "total": 42 } },
    { "name": "insertLine", "params": { "orderId": { "$insertId": 0 }, "sku": "A1", "qty": 2 }, "expect": { "affected": 1 } }
  ]
}
```

Rules:

- Every step MUST name a configured `kind: write` query, and all steps MUST use
  the same connection. A read query in a batch, or steps on different
  connections, is `400 bad_request` and nothing runs.
- Authorization: the auth hook runs for **every** step (operation `write`, that
  step's name) before anything executes. One refusal refuses the whole batch
  with that step's `401`/`403`, and nothing runs. A step that declares server
  parameters binds them from that step's hook allow exactly as a single write
  does (B.4/B.8); array parameters (B.4) likewise work per step.
- Parameter validation for **all** steps happens before the transaction starts
  wherever possible: declared/missing/unknown/server-parameter checks, array
  shape checks, and `$insertId` reference checks (below). A step that fails
  validation refuses the whole batch with that step's error (`400`, `403`,
  `500` as in B.4/B.7) and the failing step index (see Errors), before any
  statement runs.
- Execution then runs the steps in order inside one transaction. Any database
  error, a failed `expect`, or a missing referenced insert id rolls the whole
  transaction back — a failure in the middle leaves nothing saved. The adapter
  MUST commit or roll back on every path, including errors thrown while reading
  results; a transaction is never left open.
- `expect.affected` (optional, a non-negative integer; anything else is
  `400 bad_request`): when present, the step's actual affected count MUST equal
  it, or the transaction rolls back and the batch is refused with
  `409 batch_failed` (title `Batch failed`).
- Insert id references: a step parameter value may be `{ "$insertId": k }`
  where `k` is the zero-based index of an **earlier** step. At execution the
  adapter binds that step's reported `insertId` in place of the object. A
  reference to a later step, to the step itself, or beyond the batch is
  `400 bad_request` before anything runs. If the referenced step reported no
  insert id, the transaction rolls back with the same `409 batch_failed` shape
  as a failed expectation. `{ "$insertId": k }` is the **only** object allowed
  as a parameter value, and only in a batch; every other object value is
  refused exactly as in B.4 (`400 bad_request`). A reference is valid only for a
  scalar parameter: sending one for an array parameter is `400 bad_request`
  (before anything runs, in every adapter).
- A step reports `insertId` only when **that step itself** inserted. On drivers
  whose insert id is connection-scoped (PDO `lastInsertId()`, ADO.NET
  `LastInsertRowId` / `last_insert_rowid()`, Classic ASP `@@IDENTITY`), the
  value survives earlier steps on the shared connection, so an `UPDATE` after
  an `INSERT` would otherwise report the earlier step's id as its own; some
  JDBC drivers likewise return generated keys for `UPDATE`s. In a batch, an
  insert id is therefore reported only when the step's statement is an
  `INSERT` or `REPLACE` — judged by the first SQL keyword after leading
  whitespace and comments — in every adapter except SQL Server's same-batch
  `SCOPE_IDENTITY()`, which already returns `NULL` for a non-insert. The same
  rule applies to single writes (B.2.2).
- Every batch failure — validation, authorization, database error, a step
  stopped by its time limit (`504 timeout`, B.3.1), failed
  expectation, missing insert id — carries the zero-based failing step index in
  the problem body's `step` field (B.7). Failures that are not tied to one step
  (a malformed body, a step count outside 1…50, mixed connections, `name`/`params`
  beside `batch`) carry no `step`.
- Success: HTTP `200` `{ "results": [ { "affected": 1, "insertId": 42 }, ... ] }`,
  one entry per step in order, with the same fields as a single write (B.2.2).

Statements that commit implicitly (for example MySQL DDL such as `CREATE TABLE`)
cannot be rolled back: a batch containing one can commit its earlier steps even
when a later step fails. Sites MUST NOT put implicitly-committing statements in
a batch when atomicity matters.

#### B.2.4 Idempotency keys for writes

A v3 write or batch `POST` MAY carry the request header
`Idempotency-Key: <key>`. The key lets a caller that timed out after the server
already committed safely retry the same request: the adapter recognises the
repeat and answers with the stored response instead of running the write a
second time. Requests without the header behave exactly as before. Reads ignore
the header entirely. An upload carrying the header is refused with
`400 bad_request` (idempotency is not supported for uploads).

- The key MUST be 1 to 128 visible ASCII characters (bytes `0x21`–`0x7E`).
  Anything else (empty, longer, spaces, control or non-ASCII characters) is
  `400 bad_request`, and nothing runs.
- The site creates an idempotency table in the application database and names
  it in the adapter configuration **for that connection** (B.3) — one config
  idiom per adapter, the same concept: PHP `hosts.<connection>.idempotency_table`,
  .NET `V3.Connections.<name>.IdempotencyTable`, JSP
  `hosts.<name>.idempotency_table`, Classic ASP a `JaV3ConnectionDef(connStr,
  table)` connections entry (a query may instead carry its own
  `idempotency_table`). The table name MUST match
  `^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$` (a plain or
  schema-qualified identifier); a configured name that does not match is
  `500 server_error` when a keyed request arrives for that connection. The
  adapter never creates the table and never cleans it.
- A keyed request whose connection has **no** idempotency table configured is
  refused with `400 bad_request` and the write does not run: the caller asked
  for a guarantee the server cannot give.
- The key row lives in the application database on the **same connection** as
  the write, so the key and the write commit or roll back together.

The table (the site creates it; column names are fixed by this contract):

| Column | Meaning |
| --- | --- |
| `idempotency_key` | the client key; the primary key |
| `fingerprint` | opaque adapter-defined hash/text of the request (below) |
| `response_body` | the stored success response body (JSON text), `NULL` until the write has run |
| `created_at` | when the key was first seen (UTC) |

```sql
-- MySQL
CREATE TABLE ja_idempotency_keys (
  idempotency_key VARCHAR(128) NOT NULL PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  response_body MEDIUMTEXT NULL,
  created_at TIMESTAMP NOT NULL
);

-- PostgreSQL
CREATE TABLE ja_idempotency_keys (
  idempotency_key VARCHAR(128) PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  response_body TEXT NULL,
  created_at TIMESTAMPTZ NOT NULL
);

-- SQL Server
CREATE TABLE ja_idempotency_keys (
  idempotency_key NVARCHAR(128) NOT NULL PRIMARY KEY,
  fingerprint NVARCHAR(MAX) NOT NULL,
  response_body NVARCHAR(MAX) NULL,
  created_at DATETIME2 NOT NULL
);

-- SQLite
CREATE TABLE ja_idempotency_keys (
  idempotency_key TEXT PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  response_body TEXT NULL,
  created_at TEXT NOT NULL
);
```

Cleanup is the site's job: schedule a periodic delete of old rows, for example
`DELETE FROM ja_idempotency_keys WHERE created_at < <cutoff>;` with the cutoff
written in the database's own syntax (e.g. MySQL
`created_at < UTC_TIMESTAMP() - INTERVAL 7 DAY`, PostgreSQL
`created_at < now() - interval '7 days'`, SQL Server
`created_at < DATEADD(day, -7, SYSDATETIME())`, SQLite
`created_at < datetime('now', '-7 days')`). Keep keys at least as long as the
longest realistic client retry window.

Flow for a keyed request:

1. The auth hook runs first, exactly as for an unkeyed request — per step for a
   batch — including on replays: a stored response is only ever answered to a
   caller the hook allows (B.8).
2. Parameters are validated exactly as for an unkeyed request (a batch
   validates every step first, B.2.3), and the adapter computes a request
   **fingerprint** covering: the query name or the ordered batch step names,
   the client parameter values (batch `$insertId` references and `expect`
   values included), the claimed `uploads` paths when the body carries them
   (B.9), and the **server-supplied parameter values** bound for
   this request — so one user can never replay another user's stored response.
   The fingerprint is adapter-defined and opaque (a hash of a canonical
   encoding in PHP/.NET/JSP; Classic ASP MAY store the canonical text itself
   when no hash function is reliably available).
3. The adapter opens a transaction on the write's connection (a batch keeps
   its single transaction), inserts the key row with the fingerprint and a
   `NULL` response body, then runs the write (or the batch steps), stores the
   success response body in the row, and commits. Any failure rolls back, so a
   failed request leaves no key behind and may be retried with the same key.
4. A repeat of a stored key with the **same** fingerprint runs nothing and
   answers `200` with the stored body and the response header
   `Idempotency-Replayed: true`. A repeat with a **different** fingerprint
   answers `409 idempotency_mismatch` (title `Idempotency mismatch`) and never
   returns the stored body.
5. If inserting the key row fails, the adapter rolls back and looks the key
   up to decide, rather than relying on driver-specific duplicate-key error
   codes: a stored row with the same fingerprint and a body is a replay
   (step 4), a different fingerprint is `409 idempotency_mismatch`, and a row
   whose body is not yet stored belongs to a request still running — that is
   `409 idempotency_in_progress` (title `Idempotency in progress`), and the
   client SHOULD retry later. If no row is found, the insert failed for
   another reason and the adapter answers that original error.

Only success bodies are stored: a refused or failed request (validation,
authorization, database error, failed batch expectation) stores nothing and
may be retried. Reads ignore the header, so a key used on a read reserves
nothing. The client library does not retry automatically (B.2.4 is a server
contract); a caller that chooses to retry reuses the same key.

Reads ignore the header too when they arrive in a body or a batch (B.2.5,
B.2.6): a keyed body read runs like any read and reserves nothing.

#### B.2.5. Read in the request body

A read may travel in a `POST` body instead of the GET query string — for long
filter lists that would not fit in a URL, and to keep parameter values out of
web-server access logs. The POST goes to the same query endpoint with
`Content-Type: application/json` and carries one read object:

```json
{
  "read": {
    "name": "listUsers",
    "params": { "status": "active" },
    "filter": [ { "column": "age", "op": "gte", "value": 18 } ],
    "page": 1,
    "size": 20,
    "total": false
  }
}
```

A keyset read in the body instead carries `"after": null` (first page) or
`"after": "<cursor>"` (the page after that cursor) — never `page`/`total`
beside it (B.6).

- Every field but `name` is optional, with the same meaning and validation as
  the GET fields of B.2.1, except that values keep their real JSON types:
  `params` is a JSON object (not a URL-encoded JSON string), `filter` a JSON
  array, `page`/`size` JSON numbers, and `total` a JSON boolean. A field of
  the wrong JSON type is `400 bad_request` — values are never guessed or
  coerced from strings.
- The response is exactly what the same read answers over GET: same status,
  same headers, same body. The query MUST be `kind: read`; a write query
  named in `read` is refused `405 wrong_method`, the way a write called with
  GET is refused. A read query sent as a single write (`{ "name": <read
  query> }`) stays `405 wrong_method` exactly as before (B.2.2) — only the
  `read` shape runs a read over POST.
- A body may carry exactly one of `read`, `reads`, `batch`, or the
  single-write `name`. Any combination is `400 bad_request`: the four shapes
  never mix in one body. A body with none of them is `400 bad_request` too.
- `uploads` and `Idempotency-Key` apply to writes only: with `read` or
  `reads` the header is ignored exactly like on GET reads, and a body that
  carries `uploads` beside `read` or `reads` is `400 bad_request`.
- Authorization: the auth hook is called per read with operation `read` and
  that query's name, exactly as for a GET read, with `is_write` false; the
  context's `method` is `POST`. Without a hook, body reads run like GET reads
  do (they need no hook; a declared server parameter still refuses with `403
  forbidden`, B.4). **Hook authors: reads can now arrive over POST — key the
  hook on the operation, not the HTTP method.** A hook that allows only GET
  reads (or that treats every POST as a write) will refuse — or worse,
  mis-authorize — legitimate body reads.
- Unknown fields inside `read` are refused with `400 bad_request`, like the
  unknown top-level fields of a write body.

#### B.2.6. Batch read

A `POST` may carry several reads in one round trip:

```json
{
  "reads": [
    { "name": "getUser", "params": { "id": 7 } },
    { "name": "listUsers", "params": {}, "page": 1, "size": 20 }
  ]
}
```

- `reads` holds **1 to 20 entries**. The bound is fixed by this contract; there
  is no setting for it. Each entry is shaped exactly like the `read` object of
  B.2.5, with the same validation.
- Entries are independent: each is authorized, validated and run on its own,
  in order, and one entry failing does not stop the others. There is **no
  transaction across entries** — each entry runs as its own read (a paged
  entry still runs its COUNT and page query in one transaction, per B.6), and
  a failure in a later entry never undoes an earlier one. This is unlike the
  batch write (B.2.3), which is all-or-nothing.
- The response is always `200` with one result per entry, in order:

```json
{
  "results": [
    { "status": 200, "body": { "data": [ { "id": 7, "name": "Ada" } ] } },
    { "status": 403, "body": { "type": "about:blank", "title": "Forbidden", "status": 403, "code": "forbidden" } }
  ]
}
```

  A successful entry's `body` is that read's success body (B.6); a failed
  entry's `body` is that entry's problem body (B.7), and its `status` is that
  problem's HTTP status. So an unknown query, a hook denial, bad parameters,
  a write query named in an entry (`405 wrong_method`), and even a database
  failure (`500 server_error`, or a `504 timeout` when that entry's statement
  was stopped by its time limit, B.3.1) for one entry are reported inside its own
  result while the other entries still run.
- Only a malformed envelope is a `400 bad_request` for the whole request:
  `reads` is not an array, holds 0 or more than 20 entries, or an entry is not
  a JSON object. A malformed entry *inside* an otherwise well-formed envelope
  (a missing `name`, a wrong-typed field) is that entry's own `400` result,
  not the envelope's — the envelope checks above are the only ones that fail
  the whole request.
- `Idempotency-Key` is ignored (B.2.5) and `uploads` is `400 bad_request`,
  exactly as for a single body read.

### B.3. Query configuration

Each v3 query is defined in server-side configuration. The client supplies only
the query `name` and bound `params`.

A v3 query definition MUST declare:

| Field | Meaning |
| --- | --- |
| `kind` | `read` or `write` |
| `connection` / host binding | the server-side database connection to use |
| `sql` | fixed SQL text containing only named placeholders such as `:id` |
| `params` | the allowed client parameter names for this query |
| `array_params` | optional: the subset of `params` that are array parameters (B.4) — spelled `ArrayParams` in .NET configuration and declared with `JaV3ArrayParams(def, names)` wrapping a `JaV3QueryDef` in Classic ASP; PHP and JSP use `array_params` |
| `server_params` | optional: the server parameter names for this query — values come only from the auth hook (B.8), never from the client |
| `filters` | for read queries that accept filters: the allowlisted column names |
| `keyset` | optional, read queries only: the keyset (cursor) paging declaration — an ordered list of 1 to 3 `{ "column", "order" }` entries (`order` is `asc` or `desc`), in the adapter's config idiom (PHP/JSP `keyset`, .NET `Keyset`, Classic ASP `JaV3Keyset(def, Array(...))` wrapping a `JaV3QueryDef`) |
=======
| `timeout` | optional: a per-statement time limit in whole seconds for this query (B.3.1) — spelled `Timeout` in .NET configuration and declared with `JaV3QueryTimeout(def, seconds)` wrapping a `JaV3QueryDef` in Classic ASP; PHP and JSP use `timeout` |

The v3 configuration MAY also declare one default time limit that applies to
every v3 query of the adapter — one config idiom per adapter, the same
concept: PHP `v3.query_timeout`, .NET `V3.QueryTimeout`, JSP a top-level
`queryTimeout`, Classic ASP a top-level `query_timeout` config entry. A
query's own `timeout` overrides the default. Neither set means no limit,
exactly as before (B.3.1).

#### B.3.2. The shared query manifest

A site that runs more than one adapter — or moves between adapters — should
not have to write the same v3 queries in every adapter's config idiom. A
**query manifest** is one neutral JSON file holding the v3 query definitions
only, in exactly the concepts of this section:

```json
{
  "queries": {
    "getUser": {
      "kind": "read",
      "connection": "main",
      "sql": "SELECT id, name, age FROM users WHERE id = :id",
      "params": ["id"],
      "param_types": { "id": "number" },
      "row": { "id": "number", "name": "string", "age": "number" }
    },
    "listUsers": {
      "kind": "read",
      "connection": "main",
      "sql": "SELECT id, name, age FROM users WHERE {filters} ORDER BY id",
      "params": [],
      "filters": ["id", "name", "age"]
    },
    "getUsersByIds": {
      "kind": "read",
      "connection": "main",
      "sql": "SELECT id, name, age FROM users WHERE id IN (:ids)",
      "params": ["ids"],
      "array_params": ["ids"]
    },
    "updateUser": {
      "kind": "write",
      "connection": "main",
      "sql": "UPDATE users SET name = :name WHERE id = :id",
      "params": ["name", "id"],
      "timeout": 10
    }
  }
}
```

- The top level carries one member, `queries`: an object mapping each query
  name to its definition, with the same fields as B.3 (`kind`, `connection`,
  `sql`, `params`, `array_params`, `server_params`, `filters`, `keyset`,
  `timeout`). `params`, `server_params`, `array_params` and `filters` default
  to empty when absent, exactly as an inline definition that omits them.
- The manifest holds **no secrets**: a query names its connection by name
  (`connection`), never by connection string. Each adapter keeps its
  connection strings, credentials, upload and idempotency settings in its own
  configuration, exactly as today — those stay out of the manifest. A site
  that runs two adapters points both at the same file, with the connection
  names the file uses present in each adapter's own configuration.
- A query definition MAY also carry two optional **type hints**, used only by
  the TypeScript generator (B.3.3) and ignored by every adapter at run time:
  `param_types`, an object mapping a declared client parameter name to a
  simple scalar type name (`string`, `number`, `boolean`), and `row`, for a
  read query, an object mapping a result column name to the same simple
  scalar type names. A hint naming an undeclared parameter, or a value that
  is not a simple scalar type name, is not a configuration problem — the
  generator refuses it (B.3.3) and the adapters ignore the hints entirely.
- The manifest's shape is described by the JSON Schema in
  [`query-manifest.schema.json`](query-manifest.schema.json) (next to this
  document), so editors validate a manifest as it is written. The schema
  documents the type hints as well.

Each adapter MAY be pointed at a manifest file with one setting — the same
concept in each adapter's config idiom: PHP `v3.manifest` (a filesystem
path), .NET `V3.Manifest` (a filesystem path), JSP a top-level
`queryManifest` (a filesystem path), Classic ASP a top-level `query_manifest`
config entry (a filesystem path). Unset, no manifest is read and every query
comes from the adapter's own configuration, exactly as before.

Rules, identical in every adapter:

- Queries declared **inline** in the adapter's own configuration keep working
  unchanged, whether or not a manifest is configured.
- A name declared **both** inline and in the manifest is a configuration
  problem: the configuration check reports it, and a request for that name
  answers `500 server_error` (the adapter never guesses which definition
  wins). The request is refused before the auth hook decides, like every
  unknown-name-adjacent configuration error at lookup time.
- A **missing or unparsable** manifest is reported by the configuration check
  and makes the manifest queries unavailable — a request for a name only the
  manifest declared answers `404 unknown_query` — **without breaking inline
  ones**: inline queries keep serving exactly as before. "Unparsable" means
  the file cannot be read, is not JSON, or its top level is not an object
  carrying a `queries` object. A query definition inside an otherwise
  parsable manifest that is not an object, or carries a field of the wrong
  shape (a `params` that is not an array of strings, a `timeout` that is not
  a number, a `keyset` entry that is not an object), is treated as an absent
  definition: the check reports it, and a request for that name answers
  `500 server_error` when the definition is present but unusable — adapters
  either drop the unusable field (leaving a definition the check then
  reports through the ordinary per-query rules) or refuse the query as
  `500`; what MUST hold is that an unparsable manifest never breaks inline
  queries and never silently runs a different query than the file declares.
- The manifest is read in the adapter's own idiom and cadence: PHP reads it
  per request (its configuration is re-read per request), .NET and JSP read
  it when the adapter configuration loads, and Classic ASP stats the file
  on every v3 request and re-reads it only when its path or
  last-modified time changed (caching only the raw text — plain values —
  in Application state, never objects, which IIS refuses there; the
  parsed merge and the duplicate/broken state are computed per request
  on the request's own config). Editing the file takes effect on the
  adapter's next configuration load — for Classic ASP, on the next
  request after the edit.

#### B.3.3. Generated TypeScript types

The client package ships a small Node command, `json-adapter-gen-types`
(basically `node bin/json-adapter-gen-types.mjs <manifest.json>`, no runtime
dependency), that reads a manifest and writes a TypeScript declaration file:
one entry per query carrying, for the typed client (Part B.11 in the
client's `src/v3`):

- the query `kind`;
- its client parameter names — server parameters excluded — with a declared
  `param_types` hint applied where present (parameters without a hint are
  scalars: `string | number | boolean | null`), and array parameters typed
  as arrays of their scalar type;
- whether the query accepts filters, and which columns;
- whether it supports keyset paging (it declares a `keyset`);
- for a read with a `row` hint, the row shape (otherwise rows are records).

The command refuses (exits non-zero, writes nothing) a manifest it cannot
read or parse, a query whose `kind` is not `read`/`write`, a `param_types`
hint naming an undeclared parameter or carrying a value other than `string`,
`number` or `boolean`, and a `row` hint carrying such a value. Generated
output is deterministic: queries in manifest order, stable formatting.

The generated type is consumed by a **typed entry point** on the client
(`src/v3`): with it, `query`, `mutate`, `batch`, `queryAll` and the filter
builder accept only declared query names, require the declared parameters,
reject unknown parameters at compile time, and type read rows when a `row`
shape is declared. Without a generated type everything behaves and is typed
exactly as today. There is **no run-time behaviour change**: the typed entry
point issues byte-for-byte the same requests. (The typed client's exact
generic shape is documented in the README's "Typed queries" section; it is a
client-side convenience over this manifest, not a wire feature.)
>>>>>>> f23f7b6 (feat: query time limits and request ids)

The connection a query names MAY declare an idempotency table for keyed writes
(B.2.4) — the name of a table the site created in that connection's database,
in the adapter's config idiom for that connection. An upload tracking table
(B.9) is declared in the adapter's upload configuration instead: it names the
one connection whose database holds the table, so it is not per-query.

Rules:

- The query name MUST exist in the server allowlist. An unknown name is refused
  with `404 unknown_query`.
- The query's `kind` MUST match the HTTP method. A mismatch is refused with
  `405 wrong_method`.
- There is no `host` field in the v3 request and no client-selected connection.
- There is no `custom`/raw query mode in v3. Every executable query is a named
  server-side definition.
- A query MAY declare a `keyset` for cursor paging (B.6): an ordered list of
  1 to 3 entries, each a `column` and an `order` (`asc` or `desc`). It is a
  read-only declaration — a write query carrying one is a configuration error
  (`500 server_error` at request time, reported by the configuration check).
  Column names follow the same identifier pattern filters use
  (`^[A-Za-z_][A-Za-z0-9_.]*$`). Two requirements belong to the schema, not to
  validation, and MUST be documented wherever a keyset is declared: every
  keyset column MUST be `NOT NULL`, and together the columns MUST identify a
  row uniquely — end the list with a unique key (for example `created_at`
  then the primary key `id`). A keyset value that is missing from a result
  row, or `NULL` in it, answers `500 server_error` (a configuration error):
  the adapter never guesses a page position. When a keyset request arrives
  for a query whose declaration is broken (wrong shape, a bad or duplicate
  column, a bad direction), the adapter answers `500 server_error` and logs
  it; validation itself is the configuration check's job (below).

#### B.3.1. Query time limits

A v3 query definition MAY declare `timeout`: a time limit in **whole seconds**
for each statement the query runs; the v3 configuration MAY declare one
default for all v3 queries (B.3). A query's own value wins over the default.
**Neither set means no limit, exactly as today** — no statement timeout is
applied and no behaviour changes. A set value MUST be a positive integer
(whole seconds, at least 1); the configuration check reports any other value
(zero, negative, fractional, non-numeric) — at request time an invalid value
is treated as unset rather than failing requests, exactly like the tracking
`ttl_hours` fallback (B.9.1).

The limit bounds **one statement**, not the request: each statement a query
runs gets the limit independently — a paged read's COUNT and its page query
each get it (B.6), and every batch step gets its own query's limit (a batch
step stopped by its limit rolls the whole transaction back and answers with
that step's `timeout` problem, B.2.3/B.7; a batch-read entry stopped by its
limit fails only that entry, B.2.6). The adapter's own bookkeeping statements
(idempotency key insert/store/lookup, upload claims and tracking) are not
query statements and never carry the limit.

Enforcement uses what each platform really offers:

- **JSP (JDBC)**: `Statement.setQueryTimeout(seconds)` on every prepared
  statement the query runs. A stopped statement is recognised only by:
  `java.sql.SQLTimeoutException` anywhere in the exception chain (what
  `setQueryTimeout` raises on JDBC 4 drivers, including mssql-jdbc and
  MySQL Connector/J), SQLState `57014` (PostgreSQL), SQLState `HYT00` or
  `HY008`, or MySQL vendor error `3024`.
- **.NET (ADO.NET)**: `DbCommand.CommandTimeout` (seconds) on every command
  the query runs. A stopped command is recognised only by: a
  `System.TimeoutException` anywhere in the inner-exception chain (Npgsql
  reports a command timeout that way), a provider exception whose type name
  contains `TimeoutExpired` (SqlClient's and Npgsql's timeout types), or
  provider error number `-2` (SqlClient) or `3024` (MySQL).
- **Classic ASP (ADO)**: `Command.CommandTimeout` (seconds) on every command
  the query runs. A stopped command is recognised only by: ADO error `-2`
  (SQL Server timeout expired), the connection's native error `105` on the
  `Errors` collection is **not** used — SQL Server error `105` is "Unclosed
  quotation mark after the character string", a syntax error — or the
  provider wording "timeout expired" / "execution timeout" in the error
  description.
- **PHP (PDO)**: PDO has no portable statement timeout, so the adapter
  applies the database's own mechanism per driver, and documents exactly
  what is covered:
  - **pgsql**: `SET LOCAL statement_timeout = <milliseconds>` (a bare
    integer — an unquoted unit suffix is a syntax error) as the first
    statement inside a transaction — every query statement then bounds
    itself; a statement stopped by it reports SQLSTATE `57014`.
  - **mysql**: `SET SESSION MAX_EXECUTION_TIME = <milliseconds>` before the
    statement — covers `SELECT` statements only (that is the mechanism's own
    scope); a stopped SELECT reports driver error `3024`.
  - **sqlsrv**: the `Query timeout` PDO connection attribute; a stopped
    statement reports SQLSTATE `HYT00`.
  - **sqlite and every other driver**: no portable mechanism exists, so the
    limit is **not enforced** — the adapter never pretends otherwise, and the
    configuration check and the PHP README say so for these drivers.

A statement stopped by the limit answers **504 `timeout` (title `Query
timeout`)** — never a generic 500 — only for the signals listed above for
that adapter, and for no other failure; in particular SQL Server error
`105` ("Unclosed quotation mark after the character string") is a syntax
error and never answers `504`. Where a driver cannot report a timeout by
one of those signals, the failure stays the existing `500 server_error`; no
adapter guesses from elapsed time or message text. The
504 problem never leaks beyond the fixed shape: with debug on, its `detail`
names the timeout, never SQL or driver text beyond what a 500 detail would
carry, and with debug off there is no `detail`, exactly like every problem.

The adapter MUST leave the connection usable or discard it: no timed-out
statement may leave a transaction open. A batch (and a keyed or claiming
single write) rolls its transaction back on a timeout exactly as on any
database error; a paged read ends its transaction on every path (B.6). On
platforms whose driver aborts the transaction when a statement is cancelled
(PostgreSQL), the rollback is the discard — the connection is never reused
with a transaction still open.

### B.4. Named parameters

v3 queries use named placeholders in SQL, for example:

```sql
SELECT id, name FROM users WHERE id = :id
```

The client supplies values as a JSON object:

```json
{ "id": 7 }
```

Rules:

- Each query declares its parameter names. A missing declared parameter is
  refused with `400 bad_request`.
- An unknown parameter key not declared by the query is refused with
  `400 bad_request`.
- A query MAY also declare server parameters (`server_params`, spelled in each
  adapter's config idiom — e.g. `ServerParams` in .NET configuration,
  `server_params` in JSP configuration, `JaV3ServerParams(def, names)`
  wrapping a `JaV3QueryDef` in Classic ASP). A server parameter's value comes only from the auth hook's
  result (B.8); the client MUST NOT send it. A client that sends a parameter
  whose name is a declared server parameter of that query is refused with
  `400 bad_request`, and the value is never taken from the client. The adapter
  binds each declared server parameter through the same named-binding path as
  client parameters, for reads and writes. A server parameter name MUST NOT
  also be declared as a client parameter; that overlap is a configuration
  error (`500 server_error`). Every `:placeholder` in the SQL MUST be declared
  as a client parameter or a server parameter; an undeclared placeholder is
  `500 server_error`.
- A declared server parameter that the hook did not supply — no hook is
  configured, or the hook supplied nothing for it — is refused with
  `403 forbidden`, the same status and code in every adapter, and the query
  MUST NOT run. A server-parameter value supplied by the hook MUST be a scalar
  (`string`, `number`, `boolean`, `null`); a non-scalar server value is
  refused the same way (`403 forbidden`), never run. An undeclared server
  parameter name supplied by the hook is ignored (the hook may supply values
  for whatever queries it serves); a hook-supplied value for a name the query
  declares only as a client parameter is likewise never bound — client
  parameters keep coming from the client.
- Server parameter values MUST NOT appear in any response, and MUST NOT
  appear in problem details when debug is off (the `detail` field, when
  present under debug, names the parameter but never its value).
- Parameter values MUST be bound by name through the platform's
  parameter-binding API. Values are never concatenated into SQL.
- Parameter values are scalars (`string`, `number`, `boolean`, `null`). Arrays
  and objects are refused with `400 bad_request` — except for array parameters
  (next bullet).
- A query MAY declare array parameters: names, drawn from `params`, that the
  client sends as a JSON array of scalars instead of one scalar (B.3,
  `array_params`). For an array parameter the adapter MUST expand each
  `:name` placeholder in the SQL into one bound placeholder per element —
  for example `WHERE id IN (:ids)` with `ids = [1, 2, 3]` binds three
  values — never by concatenating element values into the SQL text. The
  expansion applies for reads and writes, and every occurrence of the name
  in the SQL expands independently, so the same name used twice in one
  statement works. Each element is bound through the platform's
  parameter-binding API in the adapter's binding style (named placeholders
  in PHP, `@name` placeholders in .NET, positional `?` in Classic ASP).
- Array parameter refusals, identical in every adapter, are `400
  bad_request`: an empty array; more elements than the adapter's existing
  `filters.max_in_values` bound (default 100 — the same bound the `in` /
  `notin` filters use; no separate setting); a non-scalar element; a scalar
  sent for an array parameter; an array sent for a scalar parameter.
  Objects are refused for every parameter, array ones included.
- An `array_params` name that is not declared in `params` is a configuration
  error (`500 server_error`). Server parameters stay scalar (B.4 above): an
  array parameter name MUST NOT also be a server parameter, and a
  hook-supplied non-scalar server value is refused with `403 forbidden` as
  before.
- Adapters MUST NOT rely on object key order for binding semantics; binding is
  by parameter name.

For v2 requests, adapters continue to bind positional `?` placeholders as
defined in Part A.

### B.5. Filters (read only)

v3 filters are sent only on read requests. Writes take no client filters.

Filter JSON shape:

```json
[
  { "column": "age", "op": "gte", "value": 18 }
]
```

Each filter object:

| Field | Meaning |
| --- | --- |
| `column` | column name; MUST be in the query's configured filter allowlist |
| `op` | comparison operator (lowercase canonical name) |
| `value` | comparison value; array for `in`, `notin`, `between` |

Allowed operators:

| `op` | SQL operator | Value shape |
| --- | --- | --- |
| `eq` | `=` | scalar |
| `ne` | `<>` | scalar |
| `lt` | `<` | scalar |
| `lte` | `<=` | scalar |
| `gt` | `>` | scalar |
| `gte` | `>=` | scalar |
| `in` | `IN (...)` | non-empty array of scalars |
| `notin` | `NOT IN (...)` | non-empty array of scalars |
| `between` | `BETWEEN ? AND ?` | array of exactly 2 scalars |
| `like` | `LIKE` | scalar string/pattern value |

Rules:

- `column` MUST be present in the query's filter allowlist. As defense in depth,
  columns MUST also match `^[A-Za-z_][A-Za-z0-9_.]*$` before being placed into
  SQL.
- `op` MUST be one of the operators above, spelled exactly as the lowercase
  canonical name. The match is case-sensitive: `EQ` or `Gte` is an unknown
  operator and is refused with `400 bad_request`. Adapters MUST NOT lowercase
  or otherwise normalize `op`.
- `in` and `notin` require a non-empty array. `between` requires an array of
  exactly two values. Scalar operators require a scalar value.
- Every filter value element MUST be scalar and MUST be bound; never
  concatenated.
- A filter sent to a query that does not allow filters is refused with
  `400 bad_request`.
- The adapter applies only configured/validated columns and operators. Client
  input never supplies SQL fragments or operator characters.
- A write query's SQL MUST NOT contain a `{filters}` marker: writes take no
  client filters, so the marker could never be filled and would reach the
  database as literal text. An adapter that finds it in a write refuses with
  `500 server_error` (a configuration error) and logs it. Every adapter treats
  this identically; reads keep the marker as described above.

Example (filter request):

```http
GET /common/adapter/json_adapter.php?name=listUsers&params=%7B%7D&filter=%5B%7B%22column%22%3A%22status%22%2C%22op%22%3A%22eq%22%2C%22value%22%3A%22active%22%7D%2C%7B%22column%22%3A%22age%22%2C%22op%22%3A%22between%22%2C%22value%22%3A%5B18%2C65%5D%7D%5D HTTP/1.1
X-JA-Version: 3
```

### B.6. Success responses

v3 success responses use HTTP `200` with `Content-Type: application/json;
charset=utf-8` (except upload, which uses HTTP `201`).

#### Read without paging

```json
{
  "data": [
    { "id": 7, "name": "Ada" }
  ]
}
```

#### Read with paging

Paging is requested only when `page` is present. When `page` is present, the
response includes a `page` object:

```json
{
  "data": [
    { "id": 7, "name": "Ada" }
  ],
  "page": {
    "page": 1,
    "size": 20,
    "total": 123
  }
}
```

The same read with `total=false` runs no COUNT and carries `hasMore` instead
of `total`:

```json
{
  "data": [
    { "id": 7, "name": "Ada" }
  ],
  "page": {
    "page": 1,
    "size": 20,
    "hasMore": true
  }
}
```

Rules (one rule, no silent guessing):

- `page` and `size` MUST be integers.
- `page` below 1, a non-integer `page`, or a non-integer `size` is refused with
  `400 bad_request`.
- `size` below 1 is refused with `400 bad_request`.
- `size` above the configured maximum is clamped to the maximum.
- A missing `size` (when `page` is present) uses the configured default size.
- `page.page` and `page.size` in the response report the values actually applied.
- `page` above a maximum of 10000 is clamped to 10000, the same upper bound v2
  applies (Part A, section A.3.6); `page.page` reports the applied value. Every
  adapter applies this cap, the ASP adapter included.
- `page.total` is the total number of rows matching the query and filters.
- `size` without `page` is ignored (no paging envelope is returned).
- The total count is computed over the same filtered query.
- `total` (optional): `"true"` (the default) or `"false"` — the literal
  strings only, case-insensitive. Any other value (`"1"`, `"0"`, `"yes"`, `""`,
  …) is refused with `400 bad_request`. Values are never guessed. Without
  `page`, `total` is ignored exactly as `size` is (no paging envelope, no
  refusal — even a bogus value, because no paging parameter is validated on an
  unpaged read).
- With `total=false` the adapter runs **no** `COUNT` query at all. It fetches
  `size + 1` rows, returns at most `size`, and answers
  `{ "data": [...], "page": { "page": n, "size": s, "hasMore": true|false } }`
  with **no `total` field** (`hasMore` is true when the extra row exists). Use
  it when the caller only needs to know whether a next page exists and exact
  totals are not needed — the COUNT is the expensive half of a paged read.
- With a total requested (the default, `total` absent or `"true"`) the adapter
  runs the COUNT and the page query **on one connection inside one
  transaction**, and ends that transaction on every path (commit or roll
  back, including errors). The adapter asks for snapshot isolation only where
  the database gives a consistent snapshot without read locks: MySQL/MariaDB
  (`REPEATABLE READ`, already its default), PostgreSQL (`REPEATABLE READ`),
  SQLite (a transaction is already a snapshot). On SQL Server and any other
  database the adapter keeps the default isolation level — it MUST NOT raise
  it, because `REPEATABLE READ` there takes shared locks on everything the
  COUNT reads and would block writers on existing sites. Detection comes from
  what the adapter already knows (the PDO driver name, the JDBC
  `DatabaseMetaData` product name, the .NET provider setting, the ADO
  `"DBMS Name"` property); there is no new setting.
- Where `total` is guaranteed to match the rows: on the three databases above
  (MySQL/MariaDB, PostgreSQL, SQLite) the COUNT and the page see the same
  snapshot, so `total` always agrees with the rows of that read. On SQL Server
  and any other database the two statements still run in one transaction on
  one connection, but at the default isolation level a concurrent write
  between them can still make `total` drift from the rows returned.
  Recommendation: on SQL Server (and "other" databases) prefer `total=false`
  when an exact total is not needed.

#### Read with keyset (cursor) paging

Keyset paging is selected by the presence of `after` (B.2.1/B.2.5) on a query
that declares a `keyset` (B.3). It replaces OFFSET paging: the adapter adds a
row-value condition on the declared columns to the outer query, so the walk
stays fast at any depth and rows inserted between pages cannot shift or
repeat what the caller already saw.

```http
GET /common/adapter/json_adapter.php?name=listUsers&params=%7B%7D&after=&size=2 HTTP/1.1
X-JA-Version: 3
```

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "data": [
    { "id": 7, "name": "Ada" },
    { "id": 9, "name": "Grace" }
  ],
  "page": {
    "size": 2,
    "hasMore": true,
    "next": "eyJ2IjoxLCJ2IjpbXSwiaWQiOjlZXQ"
  }
}
```

Selection and validation:

- On GET, `after=` (present, empty) asks for the first page and
  `after=<cursor>` for the page after that cursor. In a body read or a
  batch-read entry, `"after": null` or `"after": "<cursor>"` — a non-string,
  non-null `after` is `400 bad_request`. Without `after` there is no keyset
  paging, exactly as without `page` there is no page paging.
- `size` works as in page paging — same default, same clamp, same refusals
  (`size < 1` or non-integer is `400 bad_request`); the response reports the
  size actually applied.
- `after` together with `page` is `400 bad_request`; `after` together with
  `total` is `400 bad_request` (no COUNT is ever run for a keyset read, so a
  total cannot be promised). On GET, `total` present with any value beside
  `after` is refused; in a body, `total` present beside `after` is refused.
- `after` on a query without a keyset declaration is `400 bad_request`.
- The cursor is validated before it is used: it MUST decode as base64url to a
  JSON object `{ "v": 1, "values": [ ... ] }` (the version marker `v` is `1`)
  holding exactly as many scalar values (string, number, boolean — never
  null, array or object) as the query declares keyset columns. Anything else
  — not base64url, not that JSON shape, the wrong version, the wrong number
  of values, a non-scalar — is `400 bad_request`.

Execution: the adapter wraps the configured SQL after filters and parameters,
exactly as page paging does, and adds the keyset condition and ordering on
the outer query. For columns `c1`, `c2` with cursor values `v1`, `v2` the
portable condition is `(c1 > ?) OR (c1 = ? AND c2 > ?)` (with `<` for a
`desc` column, and each earlier column's direction at its own level), plus
`ORDER BY c1, c2` with their directions, plus a row limit of `size + 1` in
the adapter's paging dialect (`LIMIT` or `OFFSET 0 ROWS FETCH NEXT`). Every
cursor value is bound, never concatenated; the configured columns are placed
into SQL only after the identifier-pattern check. No OFFSET grows with depth
and no page number (and no 10000 clamp) exists in this mode. The wrap is
`SELECT * FROM (<configured SQL>) AS ja_page [WHERE <condition>] ORDER BY
... <limit>` — the first page (`after` empty/null) carries no condition.

Response: `{ "data": [...], "page": { "size": n, "hasMore": true|false,
"next": "<cursor>"|null } }` — at most `size` rows; `next` is the cursor of
the last returned row when `hasMore` is true, otherwise `null` (there is no
`page` number, no `total`). The cursor is base64url of a small JSON object
`{ "v": 1, "values": [...] }` holding the last row's keyset values. It is
opaque to the client: pass it back verbatim as the next `after`. It carries
no secret and needs no signature — by design: a client can only move its own
position inside the rows the query, its filters and its server-supplied
parameters already allow, so tampering with a cursor can only skip or repeat
rows for that caller, never reach rows the query would not return.

#### Write

```json
{
  "affected": 1
}
```

With an insert identity:

```json
{
  "affected": 1,
  "insertId": 42
}
```

### B.7. Errors

v3 errors use RFC 9457 Problem Details.

- Content type: `application/problem+json; charset=utf-8`
- Status: the HTTP status of the error
- Body fields:

| Field | Meaning |
| --- | --- |
| `type` | problem type URI; use `about:blank` unless a more specific stable URI is defined |
| `title` | short stable human-readable summary |
| `status` | HTTP status code |
| `code` | stable machine-readable JsonAdapter error code |
| `step` | batch failures only (B.2.3): the zero-based index of the failing step; present on every batch failure tied to one step, omitted otherwise |
| `detail` | optional diagnostic detail; present only when the adapter's debug setting is on |

The adapter MUST NOT leak SQL, stack traces, configuration, internal paths, or
exception messages in v3 error responses unless debug is explicitly enabled.
When debug is disabled, `detail` is omitted.

Each problem code has exactly one fixed `title`, used for every response with
that code in every adapter, on the query and upload endpoints alike:

| `code` | `title` |
| --- | --- |
| `bad_request` | `Bad request` |
| `unauthenticated` | `Unauthenticated` |
| `forbidden` | `Forbidden` |
| `unknown_query` | `Unknown query` |
| `wrong_method` | `Wrong method` |
| `batch_failed` | `Batch failed` |
| `idempotency_mismatch` | `Idempotency mismatch` |
| `idempotency_in_progress` | `Idempotency in progress` |
| `upload_unclaimed` | `Upload not claimable` |
| `timeout` | `Query timeout` |
| `too_large` | `Upload too large` |
| `unsupported_type` | `Unsupported type` |
| `server_error` | `Server error` |

Error mapping:

| Status | `code` | When |
| --- | --- | --- |
| 400 | `bad_request` | malformed JSON/query, missing or unknown params, bad filter shape/operator/value, invalid paging values (non-integer `page`/`size`, `page` below 1, `size` below 1, a `total` value other than `true`/`false`), `after` beside `page` or beside `total`, `after` on a query without a keyset declaration, a malformed keyset cursor (not base64url, wrong version or shape, the wrong number of values, a non-scalar value), a body combining two of `read`/`reads`/`batch`/`name` (or carrying none), `uploads` beside `read`/`reads`, an unknown field inside a `read` entry, a body-read field of the wrong JSON type, a malformed `reads` envelope (not an array, 0 or more than 20 entries, an entry that is not an object — B.2.6), or a present `X-JA-Version` value other than `3` or `2` |
| 401 | `unauthenticated` | no authenticated identity when the auth hook requires one |
| 403 | `forbidden` | auth hook refused the request (including a hook that throws), no hook is configured for a write/upload, or a declared server parameter has no hook-supplied value (B.4) |
| 404 | `unknown_query` | query name is not in the server allowlist |
| 405 | `wrong_method` | read query called with POST as a single write, write query called with GET, write query named in a body `read`/`reads` entry (B.2.5/B.2.6); also unsupported HTTP methods for the endpoint |
| 409 | `batch_failed` | a batch step's `expect.affected` differed from the actual affected count, or a step referenced the insert id of a step that reported none; the whole transaction was rolled back (B.2.3) |
| 409 | `idempotency_mismatch` | the `Idempotency-Key` was already used with a different request fingerprint; the stored body is never returned (B.2.4) |
| 409 | `idempotency_in_progress` | another request with the same `Idempotency-Key` is still running and has not committed yet; the client should retry later (B.2.4) |
| 409 | `upload_unclaimed` | a write/batch `uploads` path is unknown to the tracking table or already claimed; nothing was written — the whole transaction rolled back (B.9) |
| 413 | `too_large` | upload exceeds configured size limit |
| 415 | `unsupported_type` | non-JSON `Content-Type` for a v3 write body, or upload content type/extension not allowed / content sniffing rejects the file |
| 500 | `server_error` | unexpected/internal failure, including a broken keyset declaration on a keyset read and a keyset column missing from (or NULL in) a result row |
| 504 | `timeout` | a statement was stopped by the query's time limit (B.3.1), reported distinguishably by the driver (SQLSTATE, driver error number or exception type); in a batch the problem carries the step index, in a batch read only that entry fails; where no timeout can be told apart the failure stays `500 server_error` |

Example (unknown query):

```http
GET /common/adapter/json_adapter.php?name=missing&params=%7B%7D HTTP/1.1
X-JA-Version: 3
```

```http
HTTP/1.1 404 Not Found
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Unknown query",
  "status": 404,
  "code": "unknown_query"
}
```

Example (bad request, debug disabled):

```http
HTTP/1.1 400 Bad Request
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Bad request",
  "status": 400,
  "code": "bad_request"
}
```

Example (wrong method):

```http
HTTP/1.1 405 Method Not Allowed
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Wrong method",
  "status": 405,
  "code": "wrong_method"
}
```

Example (unauthenticated):

```http
HTTP/1.1 401 Unauthorized
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Unauthenticated",
  "status": 401,
  "code": "unauthenticated"
}
```

Example (forbidden):

```http
HTTP/1.1 403 Forbidden
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Forbidden",
  "status": 403,
  "code": "forbidden"
}
```

Example (server error):

```http
HTTP/1.1 500 Internal Server Error
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Server error",
  "status": 500,
  "code": "server_error"
}
```

Example (batch read, one entry denied; the other entry still runs, B.2.6):

```http
HTTP/1.1 200 OK
Content-Type: application/json; charset=utf-8

{
  "results": [
    { "status": 200, "body": { "data": [ { "id": 7, "name": "Ada" } ] } },
    { "status": 403, "body": { "type": "about:blank", "title": "Forbidden", "status": 403, "code": "forbidden" } }
  ]
}
```

Example (batch failure, debug disabled; `step` is the zero-based failing step):

```http
HTTP/1.1 409 Conflict
Content-Type: application/problem+json; charset=utf-8

{
  "type": "about:blank",
  "title": "Batch failed",
  "status": 409,
  "code": "batch_failed",
  "step": 1
}
```

Example (query timeout, debug disabled; a batch failure carries `step` too):

```http
HTTP/1.1 504 Gateway Timeout
Content-Type: application/problem+json; charset=utf-8
X-Request-Id: 4f3c2a1b8e7d6c5b4a39281706f5e4d3

{
  "type": "about:blank",
  "title": "Query timeout",
  "status": 504,
  "code": "timeout"
}
```

Example (debug enabled detail):

```json
{
  "type": "about:blank",
  "title": "Bad request",
  "status": 400,
  "code": "bad_request",
  "detail": "missing declared parameter: id"
}
```

### B.8. Authentication, CSRF, and response headers

The auth hook is required for every write and every upload. For reads, the hook
MAY be used by the integrating site to enforce authentication/authorization.

Auth hook result (so 401 and 403 are decidable):

- The hook returns one of three outcomes: `allow`, `deny`, or
  `unauthenticated`. On `allow` it MAY also supply server parameter values
  (B.4) alongside the decision. Existing hooks that return only the decision
  keep working unchanged in every adapter.
- Per language mapping: PHP returns `true` (allow), `false` (deny), or `null`
  (unauthenticated); to supply server parameters it returns
  `['allow' => true, 'params' => ['userId' => 7]]` — an array with an
  `allow` element (`true` = allow, `false` = deny, `null` = unauthenticated)
  and a `params` element holding the server parameter values (scalars keyed
  by parameter name). A PHP hook that returns the bare `true`/`false`/`null`
  (the pre-existing form, including every v2 hook) supplies no values.
  .NET, Java, and ASP MUST use the equivalent three-value result (for example
  an enum) or a nullable boolean with the same meaning (`true` = allow,
  `false` = deny, `null` = unauthenticated) and MUST document which form they
  use; on allow they supply values through the matching result shape
  documented below. Supplying parameters never changes the decision mapping.
- `allow`: the request proceeds, binding any declared server parameters from
  the supplied values.
- `deny`: the adapter refuses the request with `403 forbidden`.
- `unauthenticated`: the adapter refuses the request with `401 unauthenticated`.
- A hook that throws/raises an exception is treated as `403 forbidden` (the
  exception is logged server-side; no detail is leaked to the client unless
  debug is on).

How each adapter's hook supplies server parameters on allow:

- **PHP**: return `['allow' => true, 'params' => ['userId' => 7]]` (see above).
  v2 calls ignore any `params` element, exactly like the bare boolean form.
- **.NET**: overriding `AuthorizeV3OutcomeAsync` returns a
  `JsonAdapterAuthOutcome` carrying `Result`
  (`Allow`/`Deny`/`Unauthenticated`) and `ServerParams`, a
  `Dictionary<string, object?>` of scalar values keyed by parameter name
  (empty by default). Returning the bare `JsonAdapterAuthResult` enum from
  `AuthorizeV3Async` keeps working unchanged and supplies nothing;
  `AuthorizeAsync` (v2) is untouched.
- **JSP/Java**: `JsonAdapterAuthorizer` keeps returning the three-value
  `AuthResult`; a hook that also supplies values additionally implements
  `JsonAdapterServerParams` (`Map<String, Object> serverParams(context,
  request)`), which the adapter calls only after an `ALLOW` result. The
  boolean `JsonAdapterAuth` hook is unchanged and supplies nothing.
- **Classic ASP**: `JaAuthAllow` returns `True`/`False`/`Null` exactly as
  before; to supply values it returns a `Scripting.Dictionary` created by
  `JaAuthAllowWithParams(params)` — the helper sets the dictionary's `allow`
  element to `True` and its `params` element to the values dictionary
  (name -> scalar). A dictionary without that shape is never an allow.

For reads, the hook runs before parameter validation (so a client-sent server
parameter is refused only after the allow decision), and writes follow the
same order. The supplied values are consulted only for the query's declared
`server_params`; any other supplied name is ignored (B.4).

When no hook is configured:

- v3 writes and uploads are refused with `403 forbidden` (and the adapter MUST
  log that the hook is missing). This preserves the v2 "unconfigured write is
  refused" safety rule.
- v3 reads run without the hook, as in v2 — except that a query declaring
  server parameters cannot run: every declared server parameter is missing,
  so the request is refused with `403 forbidden` per B.4 and the query MUST
  NOT run. Configuring the hook to supply the values is the only way such a
  query runs.

The hook receives request context including:

| Field | Meaning |
| --- | --- |
| `method` | HTTP method |
| `operation` | `read`, `write`, or `upload` |
| `name` | query name for read/write operations; absent or null for upload |
| `headers` | request headers |
| `requestId` | the request id of this v3 request (B.8, "Request ids"): the valid client-supplied `X-Request-Id` or the generated one, exactly as answered in the response header. Spelled `request_id` in the PHP hook context and `request_id` in the Classic ASP context dictionary |

#### Request ids

Every v3 response — success, problem, upload and idempotency replay alike —
carries a response header `X-Request-Id`:

- When the request sends an `X-Request-Id` header of **1 to 64 characters
  from `A-Z a-z 0-9 . _ -`**, that value is used verbatim. Any other value
  (empty — indistinguishable from an absent header on most stacks —, longer,
  or holding any other character, whitespace included) is **ignored** and a
  new id is generated; a malformed request id never refuses a request.
- A generated id is random, drawn from the platform's secure random source
  where one exists (PHP `random_bytes`, .NET
  `System.Security.Cryptography.RandomNumberGenerator`, JSP
  `java.security.SecureRandom`; Classic ASP reuses its existing
  `JaRandomHex(byteCount, config)`), and matches the same `^[A-Za-z0-9._-]{1,64}$`
  shape: adapters generate 32 lowercase hex characters (16 bytes).
- The id is not a credential and carries no meaning: the same request id is
  used for the response header of that request (an idempotency replay of an
  earlier request answers with the **new** request's id, never the stored
  request's), in every log line the adapter writes for the request, and in
  the auth hook context's `requestId` field (above) — so a failed client
  request can be matched to its server log lines by the id alone.
- Response **bodies** do not carry the id: no new field in success or problem
  bodies. v2 responses are not touched at all (no `X-Request-Id` header, no
  log or hook-context change).

A cross-origin browser caller that wants to read the id MUST be allowed to:
the deploying site exposes the header through
`Access-Control-Expose-Headers: X-Request-Id` and allows the request header
through `Access-Control-Allow-Headers` wherever `X-JA-Version` is allowed
(see the client notes in the README).

Reads can now arrive over `POST` as well as `GET` (B.2.5/B.2.6): a body read
or batch-read entry calls the hook with operation `read`, `is_write` false and
`method` `POST`. **Hook authors MUST key on the operation, not the HTTP
method** — a hook that treats every `POST` as a write (or every `GET` as a
read) mis-authorizes body reads.

For v2 compatibility, adapters MAY also provide the v2 context fields
(`is_write`, `server`) when calling existing hooks.

CSRF defence for browser-based callers:

- The custom `X-JA-Version` header makes v3 requests non-simple for CORS,
  forcing a browser preflight for cross-origin calls. A cross-origin site that
  sends `Idempotency-Key` MUST also allow that header in
  `Access-Control-Allow-Headers`, and MAY expose `Idempotency-Replayed` through
  `Access-Control-Expose-Headers` so browser code can read it (B.2.4).
- The auth hook SHOULD enforce an origin allowlist by comparing the `Origin`
  header (or the origin derived from `Referer` as a fallback) with strict
  equality against configured allowed origins.
- The integrating site MAY require an additional CSRF/session header. The v3
  client will allow pages to send extra headers.
- `x-ja-callfrom` remains client-controlled and MUST NOT be trusted as an auth
  or CSRF decision by itself.

Response headers on every v3 response (success and error):

| Header | Value |
| --- | --- |
| `Content-Type` | `application/json; charset=utf-8` for success; `application/problem+json; charset=utf-8` for errors |
| `Cache-Control` | `no-store` |
| `X-Content-Type-Options` | `nosniff` |
| `X-Request-Id` | the request id (above): the valid client-supplied value echoed, or a generated one; present on success, problem, upload and replay responses alike |

### B.9. Uploads

v3 uploads use the same endpoint file as v2 and the same server-side safety
rules. A v3 upload is any upload request that is not `X-JA-Version: 2` (no
header or `X-JA-Version: 3`).

Rules (same as v2, restated):

- Method: `POST` `multipart/form-data`. A request that is not
  `multipart/form-data`, or that carries no `file` part, is refused with
  `400 bad_request`.
- `folder` MUST be a configured folder name mapped server-side to a storage
  location. The raw client string is never used as a path.
- `type` is a client hint that selects a configured rule group. Allowed
  extensions, allowed MIME types, maximum size, and image dimension limits come
  from server configuration. A `type` that names no configured rule group is
  refused with `415 unsupported_type`: no rules allow the upload.
- The adapter MUST ignore client-claimed `size`, `width`, and `height` limits
  for enforcement; it measures real size and real image dimensions.
- The adapter MUST determine MIME type from file content (sniffing) and MUST
  validate extension and content type against the configured rule group.
- Stored file names are server-generated (random) and keep a validated
  extension. The original name is never used as the stored name.
- The auth hook is required for every upload. Unauthenticated uploads return
  `401 unauthenticated`; forbidden uploads return `403 forbidden`.
- Store uploads outside the web root or in a location with script execution
  disabled; serve through an application path when needed.
- An image whose decoded width or height exceeds the configured `max_width` /
  `max_height` is refused with `413 too_large`, the same status and code as an
  oversize file. A file that claims to be an image but does not decode stays
  `415 unsupported_type`. Every adapter (PHP, .NET, JSP and ASP) follows this
  mapping.
- An `Idempotency-Key` header on an upload is refused with `400 bad_request`:
  idempotency is supported for writes and batches only (B.2.4).

Success response (HTTP `201 Created`):

```http
POST /common/adapter/upload.php HTTP/1.1
X-JA-Version: 3
Content-Type: multipart/form-data; boundary=----ja

------ja
Content-Disposition: form-data; name="folder"

images
------ja
Content-Disposition: form-data; name="file"; filename="cat.png"
Content-Type: image/png

...binary...
------ja--
```

```http
HTTP/1.1 201 Created
Content-Type: application/json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "file": "f3a1c2.png",
  "folder": "images",
  "size": 12345,
  "url": "https://cdn.example.com/images/f3a1c2.png",
  "path": "images/f3a1c2.png"
}
```

`url` is included when the adapter can produce a safe public URL; otherwise it
is omitted.

`path` — the exact value a later write or batch claims with its top-level
`uploads` field (B.2.2/B.2.3, below) — is included **only when upload tracking
is configured** (below). It is the configured folder name and the generated
file name joined by one `/` (`<folder>/<file>`), never a filesystem path and
never the `url`. While tracking is not configured the success body is exactly
as before.

#### B.9.1. Upload tracking (opt-in)

An upload and the write that stores its path are two requests. When the write
fails, or never comes, the file would stay on disk forever with nothing
knowing it is unused. Tracking ties the two together: the upload records the
file, the write that uses it claims it, and a periodic sweep removes what
nobody claimed. It is **opt-in**: a site that configures no tracking behaves
exactly as today (no `path` field, no rows, writes carrying `uploads` refused).

The site creates a tracking table in its application database and names it,
with its connection, in the adapter's upload configuration — one config idiom
per adapter, the same concept:

- PHP: `uploads.tracking` — `{ "connection": "main", "table":
  "ja_uploads", "ttl_hours": 24 }` (the `connection` key names a `hosts`
  entry).
- .NET: `Uploads.Tracking` — `{ "Connection": "main", "Table": "ja_uploads",
  "TtlHours": 24 }` (the connection is a `V3.Connections` name).
- JSP: `uploads.tracking` — `{ "connection": "main", "table": "ja_uploads",
  "ttl_hours": 24 }` (the connection is a host name).
- Classic ASP: the uploads dictionary carries `tracking_connection`,
  `tracking_table` and `tracking_ttl_hours` entries (or a `tracking`
  dictionary with `connection`, `table`, `ttl_hours`).

The table name MUST match
`^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$` (a plain or
schema-qualified identifier), exactly like the idempotency table: a
configured name that does not match is `500 server_error` when a tracking
operation runs, and the configuration check reports it. The tracking table
MUST live on the connection the tracking configuration names; a write on any
other connection cannot claim from it (below). The adapter never creates the
table.

The table (the site creates it; column names are fixed by this contract):

| Column | Meaning |
| --- | --- |
| `path` | the stored path (`<folder>/<file>`, the upload response's `path` value); the primary key |
| `claimed` | `0` while unclaimed, `1` once a write has claimed it — an integer-like 0/1 column on every database (never a native boolean), and every tracking statement uses only the literals `0` and `1` |
| `created_at` | when the upload was recorded (UTC) |

```sql
-- MySQL
CREATE TABLE ja_uploads (
  path VARCHAR(512) NOT NULL PRIMARY KEY,
  claimed TINYINT NOT NULL DEFAULT 0,
  created_at TIMESTAMP NOT NULL
);

-- PostgreSQL
CREATE TABLE ja_uploads (
  path VARCHAR(512) PRIMARY KEY,
  claimed SMALLINT NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL
);

-- SQL Server
CREATE TABLE ja_uploads (
  path NVARCHAR(512) NOT NULL PRIMARY KEY,
  claimed BIT NOT NULL DEFAULT 0,
  created_at DATETIME2 NOT NULL
);

-- SQLite
CREATE TABLE ja_uploads (
  path TEXT PRIMARY KEY,
  claimed INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL
);
```

`ttl_hours` is the time-to-live for unclaimed files (B.9.3): the site MAY set
it in the tracking configuration; the default is 24 hours. A non-positive or
non-numeric value is a configuration error (the configuration check reports
it; at request time it is treated as the default rather than failing uploads
or writes).

When tracking is configured, a successful v3 upload inserts its row
(`path`, not claimed, now) **before** answering `201`. If the insert fails,
the adapter deletes the file it just stored and answers `500 server_error`:
a tracked file must never exist without its row. (The insert runs on the
tracking connection, outside any write — an upload has no write transaction.)

#### B.9.2. Claiming uploads in a write or batch

A v3 write body and a v3 batch body MAY carry a top-level
`"uploads": ["<path>", ...]` — 1 to 50 paths, each the exact `path` value an
upload response returned (B.2.2/B.2.3). While the field is absent the request
runs exactly as before. The adapter then:

- validates the shape before anything runs: `uploads` MUST be a JSON array of
  1 to 50 non-empty strings; duplicates collapse (claiming the same path
  twice in one request is one claim). Anything else is `400 bad_request`.
- refuses with `400 bad_request` when tracking is not configured for the
  write's connection — the tracking configuration names a different
  connection than the write's, or no tracking is configured at all: the
  caller asked to claim files the server cannot tie to this write.
- runs the write exactly as before, and marks those rows claimed **inside the
  same transaction** as the write or the batch, after the write's statements.
  A single write carrying `uploads` runs in a transaction like a keyed write
  does (B.2.4), even without an idempotency key. The claim is verified by its
  effect: one `UPDATE … SET claimed = 1 WHERE claimed = 0 AND path IN (…)` over
  the deduplicated paths must affect exactly as many rows as there are paths —
  if any path is unknown or already claimed it affects fewer, nothing is
  written, the transaction rolls back (the write's effects included) and the
  adapter answers `409 upload_unclaimed` (title `Upload not claimable`). A
  batch claim failure rolls the whole batch back the same way; it is not tied
  to one step, so it carries no `step` field. A database error while claiming
  (missing table, broken connection) rolls back and answers `500
  server_error`, never a partial claim.
- keeps idempotency working: a keyed write or batch carrying `uploads`
  claims inside the same transaction as the key row, and the fingerprint
  covers `uploads` (B.2.4) — a replay answers the stored body without
  claiming twice (the rows are already claimed), and the same key with
  different `uploads` is `409 idempotency_mismatch`, never a second claim.

A failed write (database error, failed `expect.affected`, auth refusal)
leaves the named files unclaimed, so the caller may fix the write and retry
with the same paths — until the sweep removes them (B.9.3). Claiming does not
check that the file still exists on disk; the row is the record.

#### B.9.3. Cleaning up unclaimed files (the sweep)

No always-on component runs: on a v3 upload request, when tracking is
configured, the adapter opportunistically sweeps unclaimed files older than
the time-to-live. The sweep is opportunistic and bounded:

- At most once per interval: the adapter remembers the last sweep time where
  its platform allows — Application state in Classic ASP, a static in .NET
  and JSP, a small timestamp file beside the uploads in PHP (one file,
  `ja_sweep_stamp` in the first configured upload folder's directory). The
  interval is fixed by this contract at **1 hour**; there is no setting for
  it. A sweep that fails to record its time (unwritable stamp location)
  simply does not run that time.
- At most **100 files per sweep** (fixed by this contract; no setting). The
  adapter selects unclaimed rows older than `ttl_hours` (oldest first, at
  most the bound), deletes each file, then deletes its row. No tracking
  statement uses a SQL row limit (`LIMIT` is a syntax error on SQL Server
  and Oracle): the sweep reads at most 100 rows in client code.
- Deleting stays inside the configured upload folders: the row's `path` is
  `<folder>/<file>`; the adapter resolves the folder name against the
  configured folders and the file name against the folder directory (a
  resolved path must sit directly inside that directory — no separators, no
  `..`). A row whose path does not resolve inside a configured folder is
  logged and skipped, never followed, and its row is left in place (the next
  sweep retries it the same way). A claimed row is never selected.
- A sweep failure (database error, one undeletable file) is logged and never
  fails the upload that triggered it; the upload proceeds exactly as it
  would without tracking. One bad row does not stop the rest of the sweep.
- A file that is already gone from disk is not an error: its row is deleted.
- The sweep runs on the tracking connection with its own short transaction
  per row handled, never inside the upload's own recording.

Because uploads are the trigger, cleanup cadence follows upload traffic: a
site with no uploads runs no sweep. Sites needing a guaranteed cadence MAY
call the upload endpoint periodically with the site's own credentials.

v2 uploads never record, claim, or sweep: tracking is a v3 feature, and a v2
upload on a tracking-configured site stores its file without a row, exactly
as today.

Error examples:

```http
HTTP/1.1 413 Content Too Large
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Upload too large",
  "status": 413,
  "code": "too_large"
}
```

```http
HTTP/1.1 415 Unsupported Media Type
Content-Type: application/problem+json; charset=utf-8
X-Content-Type-Options: nosniff
Cache-Control: no-store

{
  "type": "about:blank",
  "title": "Unsupported type",
  "status": 415,
  "code": "unsupported_type"
}
```

### Configuration check

Every adapter MUST provide one validation routine that checks every v3 query
definition ahead of requests and returns the complete list of problems — the
query name plus a plain sentence each — rather than reporting the first
failure when a request for that query arrives. The rules are the same in
every adapter:

- `kind` is `read` or `write`; `sql` is present; the connection it names
  exists.
- Every `:name` placeholder in the SQL is declared in `params` or
  `server_params` (a `::` cast is not a placeholder); every declared
  `params` and `server_params` name is used in the SQL.
- `params` and `server_params` do not overlap; `array_params` is a subset of
  `params` and is never a server parameter.
- A write has no `{filters}` marker; a read that lists filter columns has
  exactly one marker, and a read with a marker lists at least one column;
  filter column names match the identifier pattern the engine already
  enforces (`^[A-Za-z_][A-Za-z0-9_.]*$`).
- No declared parameter name collides with the names the engines generate
  (the `ja_f…`, `ja_limit`, `ja_offset`, `ja_a…` and `ja_k…` keyset-cursor
  families); the check reports it instead of letting a binding be
  overwritten silently.
- A configured idempotency table name and the paging dialect have valid
  values.
- A configured upload tracking table name is a valid identifier, its
  connection exists, and its `ttl_hours` (when set) is a positive number
  (B.9.1).
- A declared `keyset` (on a read query) is a list of 1 to 3 entries; each
  entry's `column` matches the identifier pattern the filter columns use
  (`^[A-Za-z_][A-Za-z0-9_.]*$`), no column repeats, and each `order` is
  `asc` or `desc`. A write query must not declare one.
  (`500 server_error` at request time when a keyset read actually uses a
  broken declaration.)
- A configured per-query `timeout` and the adapter-wide default time limit
  (when set) are positive integers in whole seconds (B.3.1). On PHP, a limit
  configured for a driver with no enforcement mechanism (sqlite and every
  driver other than pgsql, mysql and sqlsrv) is reported as not enforced —
  the check never lets a site believe a limit holds where it does not.
- A configured query manifest (B.3.2) is read and validated with the same
  rules as inline definitions: a missing or unparsable manifest is reported,
  every manifest query is checked by all the rules above, and a name declared
  both inline and in the manifest is reported once per such name. The check
  never fails because the manifest is broken — it reports it and still checks
  every inline query.

Where the check runs is adapter-defined, but per-request behaviour never
changes: a valid query keeps working while another is broken, and a broken
query still answers its existing `500 server_error`. The check only reports
earlier — at application start (logged, never fatal) in .NET and JSP, as a
command-line script that exits non-zero in PHP, and once per application
start on the first v3 request (logged) in Classic ASP. The routine's rule
functions are reused in the request path where an engine already performs
the same check, so the two cannot drift; no response changes, and there are
no new settings, environment variables or switches.

### B.10. v3 checklist for adapters

1. Detect `X-JA-Version`: missing means v3 (the default); `3` means v3; `2` means the v2 rules unchanged; any other present value is refused with `400 bad_request`.
2. Route reads to `GET` + query config `kind: read`; route writes to `POST` + query config `kind: write`.
3. Refuse method/kind mismatches with `405 wrong_method`.
4. Resolve queries by server-side name only; return `404 unknown_query` for unknown names.
5. Bind named params by name; refuse missing/unknown params with `400 bad_request`. For a declared array parameter, expand each `:name` occurrence into one bound placeholder per element (never concatenated) and refuse an empty/oversized/non-scalar-element array, a scalar for an array parameter, or an array for a scalar parameter with `400 bad_request`.
6. Validate filters against the query allowlist and operator rules; bind filter values.
7. Apply paging only when `page` is present; enforce integer `page`/`size` rules (no silent guessing), clamp `size` above max, default missing `size`, report applied `page.size`, and return `page.total`. `total=true` (the default) runs the COUNT and the page query on one connection in one transaction (snapshot isolation only on MySQL/MariaDB, PostgreSQL and SQLite — never raised on SQL Server), ending the transaction on every path; `total=false` runs no COUNT, fetches `size + 1` rows and returns `page.hasMore` with no `total`. Any other `total` value is `400 bad_request`; `total` without `page` is ignored like `size`.
8. Enforce auth hook result mapping (`allow`/`deny`/`unauthenticated`; PHP `true`/`false`/`null`; .NET/Java/ASP equivalent) and return RFC 9457 errors; no hook configured means writes/uploads `403` (logged) and reads run.
9. Apply v2-equivalent upload safety rules and return the v3 upload success/error shapes.
10. Emit `Cache-Control: no-store` and `X-Content-Type-Options: nosniff` on every response.
11. Batch writes (B.2.3): accept `{ "batch": [...] }` with 1–50 steps and no top-level `name`/`params`; every step must be a `kind: write` query on one shared connection; run the auth hook per step and validate every step's parameters (server/array parameters and `$insertId` references included) before the transaction starts; then run all steps in order in one transaction, bind each `$insertId` reference to the earlier step's insert id, roll back on any database error, failed `expect.affected`, or missing referenced insert id, and commit or roll back on every path — never leaving a transaction open. Failed expectations answer `409 batch_failed`; every batch failure tied to one step carries its zero-based `step` index.
12. Configuration check: provide one validation routine checking every v3 query definition ahead of requests (kind/sql/connection, placeholder and declaration agreement ignoring `::` casts, params/server_params/array_params overlap rules, `{filters}` marker rules for reads and writes, filter column identifiers, engine-generated `ja_*` name collisions, idempotency table name and paging dialect) and returning the complete list of problems (query name plus a plain sentence each); run it at application start (logged, never fatal), as an exit-code script, or once per application start as the adapter's idiom requires — per-request behaviour never changes.
13. Idempotency keys (B.2.4): a v3 write/batch `POST` may carry `Idempotency-Key` (1–128 visible ASCII, else `400 bad_request`); reads ignore it and uploads refuse it with `400`. The connection's configured idempotency table (identifier pattern, else `500 server_error` when a keyed request arrives; absent, `400 bad_request` and nothing runs) stores the key with a fingerprint covering the query/step names, client parameters (with batch `$insertId` references and `expect` values), any `uploads`, and the bound server-supplied values. Run the auth hook first on every request, replays included. In one transaction on the write's connection: insert the key row, run the write/batch, store the success body, commit — any failure rolls back and leaves no key. A repeat with the same fingerprint answers the stored body with `Idempotency-Replayed: true` and runs nothing; a different fingerprint answers `409 idempotency_mismatch` and never the stored body. When the key insert fails, roll back and look the key up to decide replay / mismatch / `409 idempotency_in_progress` instead of trusting driver duplicate-key codes; no row found means answer the original error. The adapter never creates or cleans the table.
14. Body reads and batch reads (B.2.5/B.2.6): accept `{ "read": { ... } }` and `{ "reads": [ entry, ... ] }` (1–20 entries) on the query endpoint's `POST`, with real JSON types for `params`/`filter`/`page`/`size`/`total`/`after` and the same validation, authorization, responses and errors as the GET read. A body carries exactly one of `read`, `reads`, `batch`, `name` — any combination (or none, or `uploads` beside `read`/`reads`) is `400 bad_request`; `Idempotency-Key` is ignored. A write query named in `read`/`reads` is `405 wrong_method` (a read query as a single write stays `405` too). The auth hook runs per read with operation `read`, `is_write` false and `method` `POST` — document that hooks must key on the operation, not the method. Batch-read entries are independent (no transaction across entries): each is authorized, validated and run on its own in order, and the response is `200 { "results": [ { "status": n, "body": ... }, ... ] }` with that entry's problem body on failure; only a malformed envelope (not an array, 0 or more than 20 entries, a non-object entry) is a whole-request `400`.
15. Upload tracking and claiming (B.9): opt-in via the upload configuration naming the tracking table and its connection (identifier pattern, else `500 server_error` when a tracking operation runs; the configuration check reports it, a missing connection, and a non-positive `ttl_hours`). A tracked v3 upload inserts its row before answering `201` (delete the file and answer `500` when the insert fails) and its success body gains `path` (`<folder>/<file>`); untracked uploads and v2 uploads are unchanged. A write/batch body `uploads` (1–50 non-empty strings, duplicates collapse, else `400 bad_request`) claims inside the write's transaction — a single write with `uploads` runs in a transaction like a keyed write — verifying by affected count: unknown or already-claimed paths roll everything back with `409 upload_unclaimed` (title `Upload not claimable`, no `step` for batches); tracking absent or on another connection is `400 bad_request`. Keyed writes claim in the key transaction and cover `uploads` in the fingerprint, so replays never claim twice.
16. Unclaimed cleanup (B.9.3): on a v3 upload, at most once per fixed 1-hour interval (Application state in Classic ASP, a static in .NET/JSP, a stamp file beside the uploads in PHP), delete at most 100 unclaimed rows older than `ttl_hours` (default 24) and their files, oldest first. Resolve each row's path inside the configured folders before unlinking (directly inside the folder directory; a row pointing elsewhere is logged and skipped, never followed); a missing file still loses its row. A sweep failure is logged and never fails the upload; no always-on component exists.
17. Keyset (cursor) paging (B.6): a read query may declare `keyset` — 1 to 3 ordered `{column, order}` entries (identifier-pattern columns, `asc`/`desc`; the columns MUST be `NOT NULL` and together unique — end with a unique key). The presence of `after` selects it (`after=`/`null` first page, `after=<cursor>`/`"<cursor>"` later pages; body/batch entries carry it as a JSON string or null); `size` defaults/clamps as in page paging. `after` beside `page` or beside `total` is `400`; `after` on a query without a keyset is `400`; a malformed cursor (not base64url of `{v:1, values:[...]}`, wrong version/arity, a non-scalar or null value) is `400`. Wrap the filtered SQL and add the portable condition `(c1 > ?) OR (c1 = ? AND c2 > ?)` per column direction (`<` for desc), `ORDER BY` the columns with their directions, and a `size + 1` limit in the paging dialect — all cursor values bound, never concatenated, no growing OFFSET, no page clamp, no COUNT. Answer `{data, page:{size, hasMore, next}}` with `next` the opaque cursor (base64url of `{v:1, values:[...]}`) of the last returned row when `hasMore`, else `null`; the cursor is unsigned by design (it can only move the caller's position inside rows its query/filters/server params already allow). A keyset column missing from or NULL in a result row, or a broken keyset declaration used by a keyset read, is `500 server_error`. The configuration check validates the declaration (shape, count, identifier, no duplicate column, direction, read-only).
18. Query time limits (B.3.1): accept an optional per-query `timeout` and one adapter-wide default (same concept in each adapter's config idiom;unset means no limit, exactly as before; a query's own value wins). The configuration check requires positive integers in whole seconds. Apply the limit per statement with what the platform offers — JDBC `Statement.setQueryTimeout`, ADO.NET `DbCommand.CommandTimeout`, ADO `Command.CommandTimeout`; PHP/PDO has no portable timeout, so apply the database's own mechanism per driver (pgsql `SET LOCAL statement_timeout` inside a transaction, mysql `MAX_EXECUTION_TIME` for SELECTs, the sqlsrv query-timeout attribute) and never claim enforcement the driver does not provide (sqlite and others: not enforced, and the check/README say so). The COUNT and the page query each get the limit; bookkeeping statements never carry it. A statement the driver reports as stopped by the limit answers `504 timeout` (title `Query timeout`) — batch: transaction rolled back, problem carries `step`; batch read: only that entry fails — where it cannot be told apart the existing `500 server_error` stays. No timed-out statement leaves a transaction open: commit or roll back (or discard) on every path.
19. Request ids (B.8): every v3 response (success, problem, upload, replay) carries `X-Request-Id` — the request's `X-Request-Id` header verbatim when it is 1–64 characters from `A-Z a-z 0-9 . _ -`, otherwise a generated random id (32 lowercase hex from the platform's secure source; Classic ASP `JaRandomHex(16, config)`). The same id appears in every log line for the request and in the auth hook context (`requestId`; PHP/ASP `request_id`). Bodies gain no field; v2 responses are untouched.
20. Shared query manifest (B.3.2): accept one optional manifest path setting (same concept per adapter: PHP `v3.manifest`, .NET `V3.Manifest`, JSP top-level `queryManifest`, Classic ASP top-level `query_manifest`) naming a neutral JSON file whose `queries` object holds the v3 definitions (kind/connection/sql/params/server_params/array_params/filters/keyset/timeout; `param_types`/`row` type hints are generator-only and ignored at run time). Connections are named, never secret-bearing, in the manifest. Inline queries keep working alongside it; a name declared in both places is reported by the configuration check and answers `500 server_error`. A missing or unparsable manifest is reported by the check, makes manifest queries unavailable (`404 unknown_query`), and never breaks inline queries. The configuration check validates manifest queries with the same rules as inline ones.
