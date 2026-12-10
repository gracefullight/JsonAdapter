# Backend adapter contract

The wire format and the security rules every JsonAdapter backend adapter must
follow. The client (`src/index.js`, documented in the
[README](../README.md#wire-format)) is fixed; this document is written so the
PHP, .NET, JSP and Classic ASP adapters can each be built from it alone. The
reference implementation lives in [`PHP/`](../PHP/README.md).

The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

The same contract is available as an OpenAPI 3.1 document:
[openapi.yaml](openapi.yaml). It is one description for all four adapters, each
of which must conform to it — the PHP adapter proves that its responses match
the document in `PHP/tests/OpenApiConformanceTest.php`.

## 1. Endpoints and deployment

An adapter serves two endpoints next to the built JsonAdapter script:

| Endpoint | Purpose | Requests |
| --- | --- | --- |
| `json_adapter.php` | database queries | GET, POST, PUT, DELETE |
| `upload.php` | file uploads | POST (multipart) |

The client resolves both relative to the directory its own script was served
from. There is no runtime option to change them.

## 2. Wire format

### 2.1 Query requests

Every query request carries the same logical payload. The HTTP method decides
how it is transported and which operations are allowed (section 3.5):

| Field | Meaning |
| --- | --- |
| `ja_host` | host id selecting a database connection; absent for 1.x pages that never sent it — the adapter MAY map that case to a configured default host |
| `ja_type` | `getDBFunc` (read), `getDBCust` (custom read), `setDBFunc` (write) |
| `ja_name` | query name; the adapter looks this up in its server-side allowlist |
| `ja_param` | positional parameter values, one element per SQL placeholder |
| `ja_paging` | the paging request (only on reads): `true`, `"true"` or `1` for page 1 at the adapter's default size, or `{ "page": 2, "size": 20 }` — GET serializes that object as `ja_paging[page]=2&ja_paging[size]=20`. The adapter MUST bound both values (section 3.6) |
| `ja_decode` | reserved; the reference adapter ignores it |
| `ja_filter` | zero or more dynamic conditions (section 2.3); never on plain inserts |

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

### 2.2 Upload requests

`upload.php` receives a `multipart/form-data` POST with the fields:

| Field | Meaning |
| --- | --- |
| `file` | the uploaded file |
| `folder` | client-chosen destination folder **name** (section 3.7) |
| `type` | optional client hint (`image`, `video`, `document`, `excel`, …) selecting a configured rule group |
| `size` | client-claimed maximum size in MB — MUST be ignored |
| `width`, `height` | client-claimed maximum dimensions — MUST be ignored |

The client renders the response body as text and parses it as JSON (in old
browsers it reads the text out of a hidden iframe). The response MUST
therefore be pure JSON with no HTML wrapper — including error responses.

### 2.3 Filters

A filter is one dynamic condition:

| Field | Meaning |
| --- | --- |
| `column` | column name |
| `sign` | comparison type, case-insensitive (section 3.3) |
| `value` | comparison value; an array for the multi-value signs |
| `format` | formatting hint, e.g. `DATE`; unknown values MUST be ignored |

When the client sends `null` as a value it sends the empty string instead.
The client already rejects non-array values for `btw`, `between`, `in`, `i`,
`notin` and `ni`; the adapter MUST re-validate everything (clients do not
have to be trusted to enforce anything).

## 3. Security contract

### 3.1 Allowlisted queries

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

### 3.2 Parameter binding

Every value — `ja_param` entries and filter values alike — MUST reach the
database as a bound parameter through the platform's parameter-binding API
(PDO prepared statements in PHP). String concatenation of values into SQL is
forbidden. Values are never cast, unescaped or partially trusted before
binding.

### 3.3 Filters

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

### 3.4 Custom queries

`ja_type=getDBCust` selects the custom-query branch. It MUST be refused
unless the named query is explicitly marked as allowed for it (the reference
adapter's `custom` flag). Default: refused.

### 3.5 HTTP methods

| Method | Allowed `ja_type` | Rule |
| --- | --- | --- |
| GET | `getDBFunc`, `getDBCust` | reads only: the named query MUST NOT be marked as a write |
| POST, PUT, DELETE | `setDBFunc` | the named query MUST be marked as a write |

Anything else is refused: GET never runs a write query, and POST/PUT/DELETE
never run a read query.

### 3.6 Paging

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
`PHP/src/database.php`.

Paging is a read-only concern and everything the client sends lives in
`ja_paging`: `true`, `"true"` or `1` means page 1 at the adapter's default
page size, and an object carries the requested inputs as `page` and `size`
(serialized `ja_paging[page]=2&ja_paging[size]=20` on GET). When paging is
requested, the adapter MUST apply a maximum page size and MUST bound the page
number. The reference adapter defaults missing or invalid fields to page 1
and `paging.default_size`, caps `size` at `paging.max_size`, caps the page at
10000, and answers with the paging envelope below. Total row count is taken
from `SELECT COUNT(*)` over the same filtered statement.

### 3.7 Authentication, CSRF and uploads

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

### 3.8 Errors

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

### 3.9 Responses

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

## 4. Reference adapter (PHP)

* `PHP/json_adapter.php`, `PHP/upload.php`: endpoints.
* `PHP/src/http.php`: configuration load, request parsing, JSON responses,
  logging, the auth hook.
* `PHP/src/database.php`: allowlist lookup, filter building, paging, PDO
  execution.
* `PHP/src/upload_handler.php`: the upload rules.
* `PHP/config.example.php`: documented configuration; copy to `config.php`.
* `PHP/tests/`: PHPUnit suite (Composer dev dependency) against SQLite.

Configuration keys: `debug`, `log`, `default_host`, `auth.hook`,
`paging.default_size`, `paging.max_size`, `filters.max_in_values`,
`hosts.<name>.{dsn,user,password,options,queries}`,
`hosts.<name>.queries.<name>.{sql,write,custom,filters}`, and
`uploads.{folders,types,default_type}` — see `PHP/config.example.php` and
[`PHP/README.md`](../PHP/README.md).

## 5. Checklist for another-language adapters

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
