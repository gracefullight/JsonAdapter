# Migrating from JsonAdapter 2.x to 3.0

3.0 adds the promise API that speaks protocol v3, and v3 is now what a backend
adapter serves by default: a request without an `X-JA-Version` header is v3. The
2.x API is still there (marked deprecated in JSDoc only) and it now sends
`X-JA-Version: 2` on every request, so pages that keep calling the old
functions keep getting the v2 behavior.

**Upgrade the client bundle together with the server files.** A site that
replaces only the server adapter but keeps an old 2.x client bundle (one that
sends no `X-JA-Version` header) will now receive v3 responses it cannot parse,
and its pages will break. Deploy the new client file and the new server files
in the same release.

The wire contract is [backend-contract.md](backend-contract.md) (Part B is v3)
and [openapi-v3.yaml](openapi-v3.yaml).

## Client

The new API is opt-in: configure it once, then call `query`, `mutate` and
`upload` instead of `get`, `post`/`put`/`delete` and `file.upload`.

``` js
import * as db from '@gracefullight/json-adapter';

db.configure({
  endpoint: '/common/adapter/json_adapter.php',
  // uploadEndpoint defaults to the query endpoint with its extension
  // (upload.php, upload.jsp, upload.asp, or /upload for /json_adapter)
  headers: () => ({ 'X-CSRF-Token': document.querySelector('meta[name=csrf]').content }),
  credentials: 'same-origin',
  timeout: 10000,
});
```

| 2.x | 3.0 |
| --- | --- |
| `db.get({ host, name, param })` | `db.query(name, params)` |
| `db.post` / `db.put` / `db.delete` | `db.mutate(name, params)` with a write query defined on the server |
| `db.filter(col, sign, value)` then `db.get(...)` | `db.query(name, params, { filter: [...] })` (or `db.where(col, op, value)`) |
| `db.get({ paging: { page, size } })` | `db.query(name, params, { page, size })` |
| `db.promise.start()` / `db.promise.end()` | `Promise.all([...])` |
| `db.file.upload({ target, folder }, cb)` | `db.upload(fileInput, { folder })` |
| `db.debug(true)` | `db.configure({ logLevel: 'debug' })` (or `db.setLogLevel`) |

Differences to know about:

* There is no global filter queue: filters are passed per call, and the v3
  operators are the canonical `eq, ne, lt, lte, gt, gte, in, notin, between,
  like` (the old `sign` aliases such as `i`, `ni`, `btw` are v2-only).
* Errors reject with a `JsonAdapterError` (`status`, `code`, `title`,
  `detail`, `response`) instead of resolving through a jQuery-style deferred.
  Transport failures use status `0` with `network_error`, `timeout`,
  `aborted` or `bad_response`.
* The endpoint is configurable at runtime (`db.configure({ endpoint })`).
  Without it, the IIFE build still detects the script directory; in ESM/CJS
  bundles `query`, `mutate` and `upload` reject until it is configured.
* `db.upload` takes a `File`, `Blob` or file input, has no iframe fallback,
  and reports progress through `onProgress` (XMLHttpRequest) when given.

## Server

v3 is served by the same endpoint files as v2 and is the default protocol: a
request with no `X-JA-Version` header, or with `X-JA-Version: 3`, is v3, and
`X-JA-Version: 2` selects the legacy v2 contract. The v2 configuration and
queries keep working, so a migration can still be incremental on the server: add
v3 query definitions, move a call site, then remove the v2 one.

The general shape is the same in every adapter: a v3 query is a named entry
with a `kind` (`read` or `write`), a connection, fixed SQL with named
`:name` placeholders and the optional `{filters}` marker for reads, the
declared parameter names and the allowed filter columns. Reads are `GET`
(`name`, `params`, `filter`, `page`, `size`), writes are `POST` with a JSON
body `{ "name", "params" }`.

A query may also declare array parameters: names from `params` that the
client sends as a JSON array of scalars (for an `IN` list, for example).
The adapter expands each `:name` occurrence into one bound placeholder per
element — for reads and writes, and when the same name appears twice — and
never concatenates values into SQL. An empty array, more elements than
`filters.max_in_values` (default 100), a non-scalar element, a scalar sent
for an array parameter, or an array sent for a scalar parameter is refused
with `400 bad_request` in every adapter. Server parameters stay scalar.
Each adapter spells the declaration itself (`array_params` in PHP and JSP,
`ArrayParams` in .NET, `JaV3ArrayParams(def, names)` in Classic ASP), as
shown in the per-adapter sections below.

### PHP (`src/adapters/php/config.example.php`)

v3 queries live under `v3.queries.<name>`; `connection` names a key under
`hosts` (its DSN is reused):

``` php
'v3' => [
    'queries' => [
        'listUsers' => [
            'kind' => 'read',
            'connection' => 'main',
            'sql' => 'SELECT id, name FROM users WHERE {filters} ORDER BY id',
            'params' => [],
            'filters' => ['id', 'name'],
        ],
        'updateUser' => [
            'kind' => 'write',
            'connection' => 'main',
            'sql' => 'UPDATE users SET name = :name WHERE id = :id',
            'params' => ['name', 'id'],
        ],
        'getUsersByIds' => [
            'kind' => 'read',
            'connection' => 'main',
            'sql' => 'SELECT id, name FROM users WHERE id IN (:ids)',
            'params' => ['ids'],
            'array_params' => ['ids'],
        ],
    ],
],
```

The auth hook gains a three-value result (`true` allow, `false` deny -> 403,
`null` unauthenticated -> 401) and the context fields `operation` and
`name`. A hook written for v2 (returns a boolean) keeps working. On allow it
may also supply server parameter values for a query declaring
`server_params` by returning `['allow' => true, 'params' => ['userId' => 7]]`;
the bare boolean supplies nothing, so such a query is refused with `403
forbidden` until the hook supplies the values (the client never sends them;
sending one is `400 bad_request`).

### .NET (`src/adapters/cs/JsonAdapter/appsettings.json`)

`V3.Connections` holds the databases by name and `V3.Queries` the allowlist:

``` json
"V3": {
  "Connections": {
    "main": { "Provider": "Microsoft.Data.Sqlite", "ConnectionString": "Data Source=json_adapter.db" }
  },
  "Queries": {
    "getUser": {
      "Kind": "read",
      "Connection": "main",
      "Sql": "SELECT id, name FROM users WHERE id = :id",
      "Params": ["id"]
    },
    "getUsersByIds": {
      "Kind": "read",
      "Connection": "main",
      "Sql": "SELECT id, name FROM users WHERE id IN (:ids)",
      "Params": ["ids"],
      "ArrayParams": ["ids"]
    }
  }
}
```

`Paging.Dialect` (`limit` | `offset_fetch`) picks `LIMIT/OFFSET` or
`OFFSET ... FETCH NEXT` for the paged reads. `IJsonAdapterAuth` gains
`AuthorizeV3Async`, whose `JsonAdapterAuthResult` (`Allow`, `Deny`,
`Unauthenticated`) maps to the three outcomes; the default implementation
maps the v2 boolean. A query may declare `ServerParams` whose values come
only from the hook: override `AuthorizeV3OutcomeAsync` and return a
`JsonAdapterAuthOutcome` with `ServerParams` alongside `Allow`. The bare
enum and the v2 boolean supply nothing, unchanged.

### JSP (`src/adapters/jsp/src/main/resources/jsonadapter.example.jsonc`)

A v3 query is a normal entry under `hosts.<name>.queries` that declares
`kind`, `connection`, `params` and `filters`:

``` json
"v3ListUsers": {
  "kind": "read",
  "connection": "main",
  "sql": "SELECT id, name FROM users WHERE {filters} ORDER BY id",
  "params": [],
  "filters": ["id", "name"]
},
"v3GetUsersByIds": {
  "kind": "read",
  "connection": "main",
  "sql": "SELECT id, name FROM users WHERE id IN (:ids)",
  "params": ["ids"],
  "array_params": ["ids"]
}
```

The hook class may implement the boolean `JsonAdapterAuth` (unchanged) or
the three-value `JsonAdapterAuthorizer` (`ALLOW`, `DENY`, `UNAUTHENTICATED`).
A query may declare `server_params` whose values come only from the hook:
implement `JsonAdapterServerParams` as well and return the values after an
`ALLOW`. Hooks without it supply nothing, unchanged.

### Classic ASP (`src/adapters/asp/config.example.asp`)

v3 queries live in `cfg("queries")`, built with `JaV3QueryDef`, and
`cfg("connections")` maps names to ADO connection strings:

``` asp
Set queries3 = Server.CreateObject("Scripting.Dictionary")
queries3.Add "listUsersV3", JaV3QueryDef( _
    "read", "main", _
    "SELECT id, name FROM users WHERE {filters}", _
    Array(), Array("id", "name"))
queries3.Add "getUsersByIdsV3", JaV3ArrayParams(JaV3QueryDef( _
    "read", "main", _
    "SELECT id, name FROM users WHERE id IN (:ids)", _
    Array("ids"), Empty), Array("ids"))
cfg.Add "queries", queries3
```

The hook (`JaAuthAllow`) returns `True` (allow), `False` (deny -> 403) or
`Null` (unauthenticated -> 401) for v3; v2 keeps comparing the result to
`True`. A query may declare server parameters by wrapping its definition in
`JaV3ServerParams(def, names)`; the hook supplies their values on allow by
returning `JaAuthAllowWithParams(values)` instead of `True`. A plain `True`
supplies nothing, unchanged.

## Behaviour the adapters agree on in 3.0

* Filter `op` is matched case-sensitively in canonical lowercase.
* `page` is rejected below 1 and capped at 10000; `size` is clamped to the
  configured maximum.
* An image over the configured width/height is `413 too_large`.
* A write query whose SQL contains `{filters}` is `500 server_error` (a
  configuration error).
