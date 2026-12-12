# Changelog

## Unreleased

### Fixed

* Classic ASP adapter: fixes from the second real IIS run (all 140 shared
  conformance cases through IIS Express + SQLite ODBC; 17 passed before,
  140/140 since). The generator's per-folder/per-type variables were never
  `Dim`'d (every generated config failed under `Option Explicit`) and its
  manifest path resolved against the wrong directory; the query endpoint
  never included `ja_upload_helpers.asp`, so `JaRandomHex` was undefined
  and every v3 query failed; the upload endpoint lacked the DB includes
  its tracking code needs. The effective-timeout reader collided with the
  config builder helper of the same name (VBScript keeps the last
  definition) and is now `JaV3EffectiveTimeout`. Empty manifest lists
  (`"params": []`) returned un-dimensioned arrays whose `UBound` throws,
  killing the configuration check; the keyset condition's terms count was
  never maintained (empty `WHERE`); keyset columns were `Set` from an
  array (Err 424); base64url cursors went through `ADODB.Stream`, whose
  byte elements VBScript cannot read — mint/decode now hand-roll UTF-8.
  The manifest loader was not idempotent per config (a second load read
  its own merged entries as inline duplicates) and its mtime comparison
  ran the Then branch on conversion error, so a manifest that appeared
  after a failed first read was never picked up until recycle — both
  fixed and hand-verified on IIS (missing → restored → edited, no
  recycle). Upload MIME detection read bytes via `AscB(stream.Read)`
  (always empty); byte inspection now reads single bytes with
  `AscB(MidB(head, i, 1))`/`LenB` over a prefix sliced once (array element reads still throw).
  The multipart parser took file content out of its windows-1252 string
  form and converted it back — a text round trip whose handling of the
  charset's undefined bytes (0x81/8D/8F/90/9D, common in real
  JPEG/PNG/PDF files and UTF-8 Korean text) is implementation-defined
  and corrupts files on stacks that surface them as the replacement
  character. The string form now only finds positions (one character
  is one byte in a single-byte charset); file content is sliced from
  one binary `ADODB.Stream` by byte offset (`CopyTo`), and text fields
  are decoded as UTF-8 from their binary slice, so uploaded bytes are
  stored byte-exact by construction (hand-verified on IIS: a
  PNG-signature file carrying every byte value stores identical).
  The `JaV3Utf8Bytes` cursor encoder also normalised its signed
  `AscW` results: code units U+8000+ (all Hangul) previously emitted
  negative "bytes". Upload claiming pre-seeded `res("paths")` then
  `Add`ed it (raises), and `adExecuteNoRecords` fails through MSDASQL —
  both claim/sweep executes are plain `Execute` now. Absent uploads
  travel as `Empty`, never a `Nothing` object (ByRef entry raised 91).
  `conformance/run-http.mjs` gains `--seed-uploads`: deployed runs now
  seed `seed_uploads`/`seed_files` (cases 90–97) like the in-process
  harnesses. `scripts/check-asp.py` guards each bug class. No client or
  other-adapter behaviour changes; v2 responses are unchanged.

* Build output names now match `package.json`. `npm run build` (tsup with
  an unnamed `src/index.ts` entry) emitted `dist/index.mjs`,
  `dist/index.cjs` and `dist/index.js`, while `main`, `module`,
  `browser`, `unpkg`, `jsdelivr` and `exports` declare
  `dist/json-adapter.mjs`, `dist/json-adapter.cjs` and
  `dist/json-adapter.js` — the package entry points pointed at files
  that did not exist. The tsup entry is now named (`json-adapter`), so
  the build emits the declared names; declarations stay in
  `dist/types/` where `types` points. `site/build.mjs` and
  `examples/quickstart-php` (plus `site/README.md` and the quickstart
  README) now reference `dist/json-adapter.js`. A new check
  (`scripts/check-build-outputs.mjs`, run in CI after `npm run build`)
  fails when any path named in `package.json` (`main`, `module`,
  `browser`, `unpkg`, `jsdelivr`, `types`, every `exports` target and
  every `bin` target) does not exist after the build. No client or
  adapter behaviour changes. The root `json_adapter.js` shipped in
  `files` is a stale v1.2 jQuery-era copy (see the pull request).
* Demo site (Korean pages): the run result's "Request" and "Response"
  headings stayed in English while "Output" was translated. The
  headings now use the localized labels (요청/응답), and
  `test/site-examples.test.ts` fails when a Korean UI string is left
  untranslated or a Korean page title/intro/paragraph matches the
  English one.
* Demo site URL is now <https://gracefullight.dev/json-adapter/> (the
  account's custom domain; `gracefullight.github.io/json-adapter`
  redirects there) in `README.md`, `README.ko.md`, `site/README.md`
  and this changelog, replacing the `github.io` URL.

### Added

* Classic ASP manifest cache fix (review of this change): the ASP loader
  no longer stores Scripting.Dictionary objects in Application state
  (IIS refuses apartment-threaded objects there, ASP 0197, so nothing was
  ever cached and inline definitions silently won over duplicates). It
  now caches only plain values (the manifest's raw text, resolved path
  and `DateLastModified`), stats the file per request, re-reads only on
  change (the lock is taken only to replace the cache), and computes the
  merged queries, duplicate set and broken flag per request on the
  request's own config — so an edited manifest takes effect on the next
  request and a duplicate answers `500 server_error` as contracted. New
  conformance case 140 (the duplicate probe, declared inline via the
  fixture beside the manifest) runs in every harness and, in the
  generator's `manifest-duplicate` mode, on IIS. `scripts/check-asp.py`
  now refuses any Application write that is not provably a plain value.
* A runnable `examples/quickstart-php/` example (PHP built-in server +
  SQLite, two commands) using the real PHP adapter referenced in place
  from `src/adapters/php`, with a seed script, a v3 config
  (listUsers with filter + paging, getUser, insertUser, updateUser, and a
  keyset list), one list/add/edit HTML page, and an auth-hook placeholder
  with a local-use safety note. No adapter or client behaviour changes.
* A GitHub Pages demo site under `site/` (English and Korean), built by
  `npm run build:site` and deployed by `.github/workflows/pages.yml`.
  The site runs the real client from `src/` in the browser against a
  clearly labelled in-browser simulation of protocol v3 — reads with
  filters, page and keyset paging, writes, batch writes/reads,
  idempotency replay and upload refusals — with editable, runnable
  snippets per task page. `test/site-examples.test.ts` runs every
  snippet against the simulation so the examples cannot rot. The
  simulated backend ships only in the site build, never in the npm
  package or the library bundle.
* The shared query manifest and generated TypeScript types (contract
  B.3.2/B.3.3), in every adapter (PHP, .NET, JSP, Classic ASP) and the
  client. One neutral JSON file now holds the v3 query definitions only —
  per query its `kind`, `connection`, `sql`, `params`, `server_params`,
  `array_params`, `filters`, `keyset` and `timeout`, exactly the concepts
  the adapters already have — with a JSON Schema at
  `docs/query-manifest.schema.json` for editor validation. The file holds
  no secrets (connections are named); each adapter keeps its connection
  strings, credentials, upload and idempotency settings in its own config
  as today. Each adapter can be pointed at a manifest with one setting —
  PHP `v3.manifest`, .NET `V3.Manifest`, JSP `queryManifest`, Classic ASP
  `query_manifest` — and loads its queries from there. Queries declared
  inline keep working alongside it; a name declared in both places is a
  configuration problem (reported by the configuration check, and that
  query answers `500 server_error`), and a missing or unparsable manifest
  is reported by the check and makes only the manifest queries unavailable
  (`404 unknown_query`) without breaking inline ones. The configuration
  check (and PHP's `check-config.php`) validates manifest queries with the
  same rules as inline ones. `conformance/fixture.json` now names
  `conformance/manifest.json`, and the three in-process harnesses plus the
  generated Classic ASP config (`manifest-only` mode) load it through each
  adapter's manifest support, so the shared suite proves all four adapters
  read the same file the same way (new cases 138–139; Classic ASP is
  covered by the same cases on IIS via the HTTP runner and by
  `scripts/check-asp.py` statically).
  A small Node command shipped with the package (`json-adapter-gen-types`,
  a bin entry with no runtime dependency) reads a manifest and writes a
  TypeScript declaration: one entry per query with its kind, its client
  parameter names (server parameters excluded, array parameters typed as
  arrays), whether it accepts filters and which columns, and whether it
  supports keyset paging. The manifest may optionally declare value types
  (`param_types`) and a read's row shape (`row`) with simple scalar type
  names; when present the generated types use them, when absent parameters
  are scalars and rows are records — adapters ignore the hints at run time
  and the JSON Schema documents them. The client gains a typed entry point
  (`createTypedClient<Q>()` in `src/v3`) that takes the generated type:
  with it, `query`, `mutate`, `batch`, `queryAll` and the filter builder
  accept only declared query names, require the declared parameters,
  reject unknown ones at compile time, and type the rows when a row shape
  is declared. Without the generated type everything behaves and types as
  today; no run-time behaviour changes. Type-level tests
  (`test/v3-typed.ts`, checked by `tsc`; runtime delegation in
  `test/v3-typed.test.ts`) prove a wrong name, a missing parameter, an
  extra parameter and a scalar for an array parameter are compile errors,
  and a valid call compiles. v2 and existing v3 requests and configs are
  unchanged.

* Keyset (cursor) paging for v3 reads (contract B.6), in every adapter (PHP,
  .NET, JSP, Classic ASP) and the client. A read query may declare a `keyset`
  — an ordered list of 1 to 3 `{column, order}` entries in each adapter's
  config idiom (`keyset`/`Keyset`/`JaV3Keyset(def, Array(JaV3KeysetColumn(...)))`;
  the columns must be `NOT NULL` and together identify a row uniquely — end
  with a unique key). The presence of `after` selects it (`after=`/`null`
  first page, `after=<cursor>`/`"<cursor>"` later pages, in GET, body reads
  and batch-read entries alike); `size` defaults and clamps exactly as in
  page paging. The adapter wraps the filtered SQL and adds the portable
  row-value condition (`(c1 > ?) OR (c1 = ? AND c2 > ?)`, `<` for desc), the
  keyset ORDER BY and a `size + 1` limit — all cursor values bound — so deep
  pages stay fast (no OFFSET grows with depth, no page clamp) and an insert
  between pages cannot shift or repeat rows. The response is
  `{ data, page: { size, hasMore, next } }` with `next` the opaque cursor
  (base64url of `{v: 1, values: [...]}`) of the last returned row, or `null`
  at the end; the cursor is unsigned by design (it can only move the caller's
  position inside rows its query, filters and server parameters already
  allow). `after` beside `page` or `total`, `after` on a query without a
  keyset, and a malformed cursor (not base64url, wrong version/shape/arity,
  a non-scalar or null value) are all `400 bad_request`; a keyset column
  missing from, or `NULL` in, a result row is `500 server_error`. The
  configuration check validates the declaration in every adapter. Page
  paging, body/batch reads, writes, uploads and v2 are unchanged. Client:
  read options accept `after` (string or null) with `size`, the page type
  gains `next`, and `queryKeysetPages` iterates pages until `next` is null.
  Shared conformance cases 115–130 (first/middle/last pages over a two-column
  keyset, asc and desc, the insert-between-pages walk, filter/body/batch
  forms, the refusals, malformed cursors, the size clamp) run in every
  harness; Classic ASP is covered by the same cases on IIS via the HTTP
  runner and by `scripts/check-asp.py` statically.
* Per-query execution time limits and request ids (contract B.3.1/B.8), in
  every adapter (PHP, .NET, JSP, Classic ASP) and the client. A v3 query may
  declare `timeout` (whole seconds; PHP/JSP `timeout`, .NET `Timeout`,
  Classic ASP `JaV3QueryTimeout(def, seconds)`), and each adapter may declare
  one default for all v3 queries (PHP `v3.query_timeout`, .NET
  `V3.QueryTimeout`, JSP top-level `queryTimeout`, Classic ASP top-level
  `query_timeout`); unset means no limit, exactly as before, and the
  configuration check reports a value that is not a positive integer.
  Enforcement is per statement with what the platform offers — JDBC
  `Statement.setQueryTimeout`, ADO.NET `DbCommand.CommandTimeout`, ADO
  `Command.CommandTimeout`; PHP/PDO has no portable timeout, so it applies
  the database's own mechanism per driver (pgsql `SET LOCAL
  statement_timeout` inside a transaction, mysql `MAX_EXECUTION_TIME` for
  SELECTs, the sqlsrv query-timeout attribute) and enforces nothing on
  sqlite and other drivers, which the configuration check and the PHP README
  say plainly. A paged read's COUNT and page query each get the limit; a
  statement the driver reports as stopped answers the new `504 timeout`
  (title `Query timeout`) — a batch rolls back and carries its `step`, a
  batch-read entry fails alone — recognised only by each adapter's signals
  (JDBC: `SQLTimeoutException`, SQLState 57014/HYT00/HY008, MySQL 3024;
  ADO.NET: `TimeoutException` in the chain, `*TimeoutExpired*` types,
  errors -2/3024; ADO: error -2 or the timeout wording; PHP: SQLSTATE
  57014, MySQL 3024, SQLSTATE HYT00; SQL Server error 105 is a syntax
  error and never matches) — and stays `500 server_error` otherwise. No timed-out statement leaves a transaction
  open. Every v3 response (success, problem, upload, replay) now carries
  `X-Request-Id`: a request header of 1 to 64 characters from
  `A-Z a-z 0-9 . _ -` is echoed, anything else generates a random id
  (Classic ASP reuses `JaRandomHex`), and the same id appears in every log
  line for the request and in the auth hook context (`requestId`; PHP/ASP
  `request_id`). Bodies gain no field and v2 responses are untouched. The
  client (`src/v3`) exposes `requestId` on results and `JsonAdapterError`
  and accepts a caller-supplied `requestId` option on every call; a
  cross-origin site must expose the header
  (`Access-Control-Expose-Headers: X-Request-Id`) and allow it on requests.
  Shared conformance cases 131–137 cover the response header on a read, a
  write, a problem, an upload and a replay, a valid id echoed, an invalid
  one replaced, and the generated shape.
* Reads in the request body and batch reads (contract B.2.5/B.2.6), in every
  adapter (PHP, .NET, JSP, Classic ASP) and the client. A v3 read may travel
  as `POST { "read": { name, params?, filter?, page?, size?, total? } }` with
  real JSON types instead of the GET query string — for long filter lists
  that would not fit in a URL, and to keep parameter values out of web-server
  access logs. The response is exactly what the same read answers over GET;
  a write query named in `read` is refused `405 wrong_method`. A batch read
  `POST { "reads": [ entry, ... ] }` (1 to 20 entries, a fixed contract
  bound) runs each entry independently — authorized, validated and run on
  its own, in order, with no transaction across entries and one entry
  failing not stopping the others — and answers `200 { "results": [
  { "status": n, "body": ... }, ... ] }`, one result per entry; only a
  malformed envelope is a whole-request `400`. A body may carry exactly one
  of `read`, `reads`, `batch`, or the single-write `name` (any combination,
  or `uploads` beside a read, is `400 bad_request`); `Idempotency-Key` is
  ignored on reads, exactly like on GET. Auth hooks are called per read with
  operation `read` and method `POST` — hook authors must key on the
  operation, not the HTTP method. GET reads, writes, batches, uploads and v2
  are unchanged. Client: `query` gains an explicit `body: true` option
  (never automatic, so a new client keeps working against an older server),
  and a new `queryAll(entries)` sends a batch read and resolves with the
  per-entry results; envelope and transport failures reject with
  `JsonAdapterError` as usual. Shared conformance cases 98–114 cover both
  shapes in every harness, including a long filter list that would not fit
  in a URL.
* Upload tracking and claiming (contract B.9, opt-in; a site that configures
  nothing behaves exactly as today, and v2 is untouched). The site creates a
  tracking table (`ja_uploads`: `path` primary key, `claimed` flag,
  `created_at`; CREATE TABLE examples for MySQL, PostgreSQL, SQL Server and
  SQLite in the contract) and names it with its connection in the adapter's
  upload config (PHP `uploads.tracking`, .NET `Uploads.Tracking`, JSP
  `uploads.tracking`, Classic ASP `tracking_connection` / `tracking_table` /
  `tracking_ttl_hours` on the uploads dictionary; an invalid identifier is
  `500 server_error` and the configuration check reports it, a missing
  connection, and a non-positive TTL). A tracked v3 upload inserts its row
  before answering `201` — a failed insert deletes the file just stored and
  answers `500`, so a file never exists without its row — and gains a `path`
  field (`<folder>/<file>`), the value to pass back. A v3 write or batch body
  may carry `"uploads": ["<path>", ...]` (1 to 50 paths): the rows are marked
  claimed inside the same transaction as the write or batch (a single write
  with `uploads` runs in a transaction like a keyed write), verified by
  affected count — an unknown or already-claimed path rolls everything back
  with the new `409 upload_unclaimed` code (title `Upload not claimable`),
  and `uploads` without tracking for the write's connection is `400
  bad_request`. Keyed writes claim in the key transaction and cover
  `uploads` in the fingerprint, so replays never claim twice. On each v3
  upload the adapter also sweeps unclaimed files older than the TTL
  (`ttl_hours`, default 24) — at most once per fixed 1-hour interval
  (Application state in Classic ASP, a static in .NET/JSP, a `ja_sweep_stamp`
  file beside the uploads in PHP) and at most 100 files per sweep, resolving
  each path inside the configured folders before unlinking (a row pointing
  elsewhere is logged and skipped, never followed); a sweep failure is
  logged and never fails the upload. The client (`src/v3`) accepts
  `uploads: string[]` on `mutate`/`batch` and documents `UploadResult.path`
  as the claim value. Shared conformance cases 89–97 pin every adapter to
  the same behaviour, with per-adapter unit tests beside them. Classic ASP
  cannot run in CI: `scripts/check-asp.py` guards the new code statically,
  and the shared cases 89–97 (plus the two new manual checks in
  `src/adapters/asp/README.md`) cover it on IIS.

### Repository layout

* The four backend adapters moved under `src/adapters/` with lowercase
  names. The protocol and behaviour are unchanged; this is a pure move
  plus path fixes (CI, scripts, harnesses and documentation). Links into
  the old folders need updating:

  | Old path | New path |
  | --- | --- |
  | `PHP/` | `src/adapters/php/` |
  | `CS/` | `src/adapters/cs/` |
  | `JSP/` | `src/adapters/jsp/` |
  | `ASP/` | `src/adapters/asp/` |

### Fixed

* Upload tracking portability (contract B.9): no tracking statement carries a
  SQL row limit any more — the sweep reads at most 100 rows in client code
  (a PDO fetch loop, a DbDataReader loop, JDBC `setMaxRows`, the Classic ASP
  recordset counter), so it no longer fails on SQL Server and Oracle, which
  reject `LIMIT`; and `claimed` is an integer-like 0/1 column on every
  database (TINYINT on MySQL, SMALLINT on PostgreSQL, BIT on SQL Server,
  INTEGER on SQLite), with every adapter statement using only the literals
  `0` and `1` — the JSP sweeps and claims no longer compare against
  `FALSE`/`TRUE`, which failed on integer and BIT columns.

### Tests

* The .NET and JSP upload sweep tests can no longer race each other (shared
  conformance cases 95–96 flaked once in CI and passed on rerun with no code
  change): the sweep's once-per-interval gate is a static in production
  (`LastSweep` in .NET, `lastSweepMillis` in JSP), the tests reset it by
  reflection, and xUnit runs test classes in parallel by default — so a
  parallel class's reset could discard a sweep's slot claim, or its tracked
  upload could stamp the gate inside the hour, and the sweep case's upload
  then skipped its sweep. The two .NET classes that reset the gate
  (`V3ConformanceTests`, `V3UploadTrackingTests`) now share one xUnit
  collection with `DisableParallelization = true`, and the two JSP classes
  (`V3ConformanceTest`, `UploadTrackingTest`) hold a shared test-only lock
  across each case/test — JSP has no xUnit-style collection, and surefire
  runs classes sequentially today, so the lock guards a future parallel
  configuration. No adapter behaviour changes; the reflection resets and
  the gate itself are untouched.
* Shared v3 upload conformance cases (conformance/cases 70–88) in every
  adapter's in-process harness (PHP, .NET, JSP) and the HTTP runner
  (`conformance/run-http.mjs`): a valid image upload (201 with the stored
  fields, matched only on the server-generated name and url), a valid
  non-image upload, the auth outcomes (no hook configured 403, deny 403,
  no identity 401), an unknown upload type, a disallowed extension and
  content type, bytes that are not the image the extension claims, a file
  over the size limit and an image over the dimension limit (both 413), a
  non-multipart request and a missing file part (both 400), a file name
  with path separators/dot segments and a double extension (stored under
  a generated name inside the configured folder), an executable extension,
  `X-JA-Version: 2` answering in the v2 shape, an unsupported version
  (400), and an `Idempotency-Key` on an upload (400). The case format
  gains a multipart `upload` block (form fields plus one file part: name,
  content type, bytes as base64 or a named fixture under
  `conformance/files/`); `conformance/fixture.json` gains the upload
  policy the cases need (folders, allowed extensions/MIME types, size and
  dimension limits) and each harness stores into a per-run scratch
  directory it creates and removes. `conformance/run-http.mjs` derives
  the upload endpoint from the query endpoint URL and sends real
  multipart bodies; its reset hook now also clears the deployed upload
  folders. `conformance/generate-asp-config.mjs` now generates the upload
  policy from the fixture, and `conformance/README.md` documents the
  Windows/IIS upload run (folders in the generated config, cleared by the
  reset page). No adapter behaviour changes beyond the contract
  clarifications below; existing v2/v3 requests and configurations keep
  working unchanged.

### Fixed

* .NET v3 uploads: an upload whose `type` names no configured rule group
  now answers `415 unsupported_type` like PHP, JSP and Classic ASP (and a
  disallowed extension/MIME), instead of `400 bad_request`. The contract
  (B.9) now states this mapping and that a non-multipart request or a
  missing file part is `400 bad_request`. Only this v3 response is
  corrected; the v2 upload refusal is unchanged.

* The remaining v3 adapter differences the shared conformance suite left
  open are settled in the contract (`docs/backend-contract.md` Part B) and
  in every adapter (PHP, .NET, JSP and Classic ASP). Existing v3 requests
  and configurations keep working unchanged, and v2 is untouched; only the
  v3 responses named here are corrected:
  * Each problem code has exactly one fixed `title` (contract B.7 lists
    them). `unsupported_type` (415) now answers `Unsupported type` in
    every adapter, on the query endpoint and the upload endpoint alike —
    .NET previously answered `Unsupported upload type` from its shared
    title table, and the other adapters' upload paths now use the same
    fixed title. The conformance case for the 415 write refusal compares
    the exact problem body.
  * A single v3 write reports `insertId` only when its statement is an
    `INSERT` or `REPLACE` and the database reported an id (contract
    B.2.2), the same rule batch steps already followed (B.2.3). Previously
    a single write reported whatever the driver returned: an `UPDATE`
    could carry generated keys (JSP on H2) or a stale connection-scoped id
    from an earlier statement on a pooled connection. A single-write
    `INSERT` keeps its `insertId` exactly as before; v2 `insert_id`
    responses are not touched. Conformance case 36 now pins an `UPDATE`
    answering `{ "affected": 1 }` only, and case 37 keeps requiring the
    `insertId` of a single `INSERT`.
  * Insert ids are assigned by the database, not the adapter (contract
    B.2.2): gaps after a rolled-back insert are normal — SQLite returns the
    id to the pool, sequence-based databases skip past it — and clients
    must not assume they are consecutive. The conformance case for a failed
    keyed write keeps its `anyOf` matcher for the retry insert id and
    references this rule; it is now the only matcher the suite uses, the
    `problem` matcher being unnecessary once titles are fixed.

## 3.2.0

### Added

* Server-supplied query parameters in protocol v3, in every adapter (PHP,
  .NET, JSP and Classic ASP): a v3 query definition may declare
  `server_params` (`ServerParams` in .NET configuration, `JaV3ServerParams`
  wrapping in Classic ASP) whose values come only from the auth hook on allow,
  never from the client. The hook gains a value-carrying form beside its
  existing allow/deny/unauthenticated result (PHP
  `['allow' => true, 'params' => [...]]`, .NET `JsonAdapterAuthOutcome` via
  `AuthorizeV3Async`'s outcome override, JSP `JsonAdapterServerParams` after
  `ALLOW`, Classic ASP `JaAuthAllowWithParams`), and the adapter binds the
  values through the same named-binding path as client parameters, for reads
  and writes. Hooks that return only the decision keep working unchanged.
  A client that sends a declared server parameter name is refused with
  `400 bad_request`; a declared server parameter the hook did not supply (or
  supplied as a non-scalar) is refused with `403 forbidden` and the query
  never runs. Server values never appear in responses or problem details
  when debug is off. v2 is untouched. The contract is in
  `docs/backend-contract.md` Part B (B.3 query configuration, B.4 named
  parameters, B.8 authentication) and `docs/openapi-v3.yaml`.
* Array query parameters for `IN` lists in protocol v3, in every adapter
  (PHP, .NET, JSP and Classic ASP): a v3 query definition may declare
  `array_params` (`ArrayParams` in .NET configuration, `JaV3ArrayParams`
  wrapping in Classic ASP) naming the client parameters that take a JSON
  array of scalars. The adapter expands each `:name` occurrence into one
  bound placeholder per element (never concatenated) — for reads and
  writes, and when the same name appears twice in one statement — so
  `WHERE id IN (:ids)` works with `{ "ids": [1, 2, 3] }`. An empty array,
  more elements than the existing `filters.max_in_values` bound (default
  100), a non-scalar element, a scalar sent for an array parameter, or an
  array sent for a scalar parameter is refused with `400 bad_request` in
  every adapter; server-supplied parameters stay scalar. Existing v3
  requests and configurations keep working unchanged. The client types
  (`QueryParams` values) accept arrays of scalars (`QueryParamValue`, now
  exported). v2 is untouched. The contract is in
  `docs/backend-contract.md` Part B.3/B.4 and `docs/openapi-v3.yaml`.
* Batch writes in one transaction in protocol v3, in every adapter (PHP,
  .NET, JSP and Classic ASP): a `POST` body `{ "batch": [ step, ... ] }` runs
  1 to 50 write steps in one database transaction on one connection — either
  every step applies or none does. Every step must be a configured
  `kind: write` query; the auth hook runs for every step and every step's
  parameters (server-supplied and array parameters included) are validated
  before the transaction starts. A step may declare
  `expect: { "affected": n }` — a mismatch rolls the whole batch back with
  `409 batch_failed` — and a parameter value may be `{ "$insertId": k }` to
  bind an earlier step's insert id (the only object allowed as a parameter
  value, and only inside a batch); a forward reference is refused before
  anything runs, and a reference to a step that reported no insert id rolls
  back with the same `409`. A step reports `insertId` only when it itself
  inserted — on connection-scoped drivers (PHP `lastInsertId()`, .NET
  `last_insert_rowid()`, Classic ASP `@@IDENTITY`, and JDBC drivers that
  return keys for `UPDATE`s) a batch step reports an id only for
  `INSERT`/`REPLACE` statements, never a stale id from an earlier step.
  Every batch failure tied to one step carries its
  zero-based index in the problem body's `step` field. Statements that commit
  implicitly (for example MySQL DDL) cannot be rolled back. The client gains
  `db.batch(steps)` returning the results array, with `BatchStep`/`BatchExpect`/
  `InsertIdRef` types and the same `JsonAdapterError`; single `mutate` calls
  are unchanged. Existing v3 requests and configurations keep working
  unchanged, and v2 is untouched. The contract is in
  `docs/backend-contract.md` Part B.2.3 and `docs/openapi-v3.yaml`.
* Idempotency keys for writes in protocol v3, in every adapter (PHP,
  .NET, JSP and Classic ASP): a write or batch `POST` may carry an
  `Idempotency-Key: <key>` header (1 to 128 visible ASCII characters;
  anything else is `400 bad_request`). The site creates an idempotency
  table in the write's database and names it in that connection's adapter
  config (PHP `hosts.<connection>.idempotency_table`, .NET
  `V3.Connections.<name>.IdempotencyTable`, JSP `hosts.<name>.idempotency_table`,
  Classic ASP `JaV3ConnectionDef(connStr, table)`); the adapter never
  creates or cleans the table, and a keyed request whose connection names
  no table is `400 bad_request` with the write never run. The key row and
  the write commit or roll back together in one transaction on the same
  connection, so a failed request leaves no key behind. A same-fingerprint
  repeat answers the stored body with `Idempotency-Replayed: true` and
  runs nothing (authorization still runs first, replays included); the
  same key with a different fingerprint is `409 idempotency_mismatch` and
  never returns the stored body; a key whose first request is still
  running is `409 idempotency_in_progress`. The fingerprint covers the
  query/step names, client parameters (batch references and expectations
  included) and bound server-supplied values. Reads ignore the header;
  uploads carrying it are refused with `400`. The client gains an
  `idempotencyKey` option on `mutate`/`batch`, a `replayed` flag on the
  results, and a `createIdempotencyKey()` helper; it does not retry on its
  own. Existing v3 requests and configurations keep working unchanged, and
  v2 is untouched. The contract is in `docs/backend-contract.md` B.2.4 and
  `docs/openapi-v3.yaml`.
* Consistent paging totals and an optional total in protocol v3, in every
  adapter (PHP, .NET, JSP and Classic ASP) and the client: a paged read now
  runs its `SELECT COUNT(*) FROM (...)` and its page query on one connection
  inside one transaction, ended (commit or roll back) on every path, so a
  write between the two statements can no longer make `total` disagree with
  the rows. Snapshot isolation (`REPEATABLE READ`) is requested only where
  the database gives a consistent snapshot without read locks —
  MySQL/MariaDB (already its default), PostgreSQL and SQLite — detected from
  what each adapter already knows (PDO driver name, JDBC
  `DatabaseMetaData` product name, the .NET provider setting, the ADO
  `"DBMS Name"` property; no new setting). On SQL Server and every other
  database the default isolation level is kept and never raised, because
  `REPEATABLE READ` there takes shared locks on everything the COUNT reads;
  `total` can still drift there under concurrent writes, where
  `total=false` is recommended when exact totals are not needed. A paged
  read accepts a `total` query-string field, `"true"` (the default) or
  `"false"` (case-insensitive; anything else with `page` present is
  `400 bad_request`; `total` without `page` is ignored exactly as `size`
  is). With `total=false` no COUNT runs: the adapter fetches `size + 1`
  rows, returns at most `size`, and answers
  `{ data, page: { page, size, hasMore } }` with no `total` field. The
  client gains a `total` paging option (`db.query(..., { total: false })`)
  and `Page.total`/`Page.hasMore` are optional accordingly; the default
  client request is byte-for-byte what it was. Existing v3 requests,
  responses and configurations keep working unchanged, and v2 is untouched.
  The contract is in `docs/backend-contract.md` B.6 and
  `docs/openapi-v3.yaml`.
* A v3 configuration check in every adapter (PHP, .NET, JSP and Classic
  ASP): one validation routine per adapter checks every v3 query definition
  ahead of requests — kind, sql and connection; every `:name` placeholder
  declared and every declared parameter used (`::` casts ignored);
  `params`/`server_params`/`array_params` overlap rules; `{filters}` marker
  rules for reads and writes; filter column identifiers; collisions with
  the engine-generated `ja_f…`/`ja_limit`/`ja_offset`/`ja_a…` parameter
  names; a configured idempotency table name and the paging dialect — and
  returns the complete list of problems (query name plus a plain sentence
  each). Per-request behaviour does not change: a valid query keeps working
  while another is broken, and a broken query still answers its existing
  `500`. In .NET and JSP the problems are logged at application start
  without stopping the application; PHP gains a deploy-step script
  (`php PHP/bin/check-config.php path/to/config.php`) that prints the
  problems and exits non-zero when there are any; Classic ASP runs the
  check once per application start on the first v3 request and logs the
  problems with `JaLog`. The routine's rule functions are reused in the
  request path where an engine already performs the same check, so the two
  cannot drift. No new settings, environment variables or switches. The
  contract is in `docs/backend-contract.md` Part B ("configuration check").

### Fixed

* Classic ASP (v2 and v3): on SQL Server the insert id now comes from
  `SCOPE_IDENTITY()` appended to the write batch itself
  (`; SELECT SCOPE_IDENTITY() AS insert_id`, read from the following
  recordset), instead of a follow-up `SELECT @@IDENTITY`, which returns
  the identity a trigger inserted into another table. A separate
  `SCOPE_IDENTITY()` statement would run in another scope and return
  `NULL`. SQL Server is detected narrowly from the open connection's
  DBMS name (`Microsoft SQL Server` for OLE DB and ODBC-through-MSDASQL);
  only when that property cannot be read does detection fall back to the
  `Provider` value and the `Driver=` value of the connection string (not
  a substring search over the whole string, and not
  `paging.dialect = "offset_fetch"`, which Oracle, PostgreSQL and DB2
  also accept). No new setting is required. Other databases keep the
  previous follow-up behaviour, and the response shape is unchanged.
* JSP adapter: a host may now set `jndiDataSource` (a container JNDI
  `DataSource` name, e.g. `jdbc/AppPool`) instead of `dsn`/`user`/
  `password`. Connections are then borrowed from the container's pool
  and returned on `close()`. Existing `dsn` configs are unchanged.
* Auth hook examples no longer hold a session lock while the adapter
  runs: the PHP example (config and README) opens the session with
  `read_and_close`, the Classic ASP README documents session-state
  serialization and `EnableSessionState=False` for the endpoints, and
  the JSP and .NET hook examples note their read-only/no-session
  behaviour. Request and response shapes are unchanged everywhere.
* PHP adapter: `::` casts in SQL (for example `::text`) are no longer
  mistaken for `:name` parameters. The placeholder scan now ignores
  `::` casts, like the PostgreSQL PDO driver, so a cast is no longer
  reported as an undeclared placeholder.
* PHP adapter: `in`/`notin` filter lists are now bounded by
  `filters.max_in_values` (default 100), the same bound array
  parameters use. A longer list is refused with `400 bad_request`
  instead of running.
* Classic ASP, found by running the shared v3 conformance suite against
  IIS Express for the first time (69/69 cases pass; see
  `conformance/README.md` for the exact repeat steps):
  * A Dictionary read of a missing `__count` key auto-created it,
    inflating the v2 parameter count by one — every v2 request carrying
    parameters was refused with `invalid parameter` (`JaMergeBindings`
    now Exists-guards the read).
  * `JaV3LookupIdempotency` read each recordset field twice (IsNull,
    then CStr), and through MSDASQL a long field raises the multi-step
    OLE DB error on the second read, so every idempotency
    replay/mismatch answered 500 (each field is now read once).
  * On SQLite the insert id came from `SELECT @@IDENTITY` (T-SQL only —
    a syntax error there), so no write reported `insertId` (SQLite now
    reads `last_insert_rowid()` through the narrow DBMS Name detection;
    every other driver keeps `@@IDENTITY`).
  * The auth hook received only seven fixed headers, so custom headers
    a hook keys on never arrived (all `HTTP_*` headers are now
    enumerated; the seven known names keep their spelling).
  * Response headers were mutated by IIS: `Response.Charset` doubled
    the charset (`; Charset=utf-8` appended to a Content-Type that
    already carries it) and an AddHeader Cache-Control gained
    `,private` (the charset now rides in ContentType only and
    Cache-Control uses the `Response.CacheControl` property).
  * The internal `__replayed` marker leaked into replay bodies (it is
    now stripped before sending, and the stored body goes out verbatim).
  * Uploads were always refused because the multipart boundary pattern
    used a POSIX `[:space:]` class VBScript RegExp does not support
    (the boundary is now read up to the next parameter separator).
  * The conformance HTTP runner reset the database between a case's
    repeat/after steps, erasing the state those steps prove (it now
    resets once per case, like the in-process harnesses).
  * The generated ASP conformance config gained the `v2GetUser` query
    the version-selection case sends; the config's hook emulates "no
    hook configured" for the `none` header (reads run, writes refused),
    and its deny-step check no longer raises on uploads (whose context
    name is Null).
  * `scripts/check-asp.py` gained a guard per bug class.
  * Existing v2/v3 requests and configs keep working; the only wire
    change beyond the fixes is the corrected response headers above,
    which the contract already requires verbatim.

### Tests

* A shared, language-neutral conformance suite for protocol v3
  (`conformance/`): one fixture describing the test world once
  (`conformance/fixture.json` — connections, the v3 query definitions,
  paging bounds, the idempotency table, and what the auth hook does for
  which request header — plus per-dialect schema files under
  `conformance/test/`) and one JSON file per case under
  `conformance/cases/` (exact expected status, headers and body; two small
  matchers only where a value is volatile). A thin harness per adapter runs
  every case in process inside the existing php, dotnet and java CI jobs
  (PHP `PHP/tests/V3ConformanceTest.php`, .NET
  `CS/JsonAdapter.Tests/V3ConformanceTests.cs`, JSP
  `JSP/src/test/java/com/jsonadapter/V3ConformanceTest.java`), reseeding
  from the fixture before each case and reporting failures by case file
  name, so the four implementations can no longer drift unnoticed.
  `conformance/run-http.mjs` (plain Node, no new dependencies) runs the
  same cases against a deployed adapter given a base URL and a database
  reset hook; `conformance/README.md` documents deploying the fixture per
  adapter, and `conformance/generate-asp-config.mjs` generates the Classic
  ASP `config.asp` for the fixture from `fixture.json` — the path to
  running the suite against Classic ASP on a Windows/IIS machine, since
  Classic ASP has no CI runtime. Cases cover version selection, reads,
  parameter refusals, every filter operator and its refusals, paging
  (default total, `total=false`, bad values, clamps), writes, server
  parameters, array parameters, batch writes (commit, rollback, failed
  expectations, `$insertId` references and their refusals, mixed
  connections, denied steps, step bounds), idempotency keys (first use,
  replay, mismatch, failed writes leaving no key, no table configured,
  malformed keys, denied callers), auth outcomes with no hook configured,
  and the problem bodies for every status the contract lists with debug
  off. No behaviour change: existing per-adapter tests are kept, no new
  settings, environment variables or switches, and no workflow changes.

## 3.1.0

Protocol v3 is now the default and protocol v2 is opt-in. Previously a request
without `X-JA-Version` was served as v2 and `X-JA-Version: 3` selected v3; now a
request without the header (or with `X-JA-Version: 3`) is served as v3, and
`X-JA-Version: 2` selects the unchanged v2 behavior. Any other present value is
still `400 bad_request`. This applies to the query and the upload endpoint in
every adapter (PHP, JSP, .NET and Classic ASP).

* Upgrade the client bundle together with the server files: an old 2.x client
  bundle (one that sends no `X-JA-Version` header) now receives v3 responses
  from the upgraded server and breaks.
* The 2.x client API now sends `X-JA-Version: 2` on every request (reads,
  writes and uploads), so old call sites keep working against an upgraded
  server. The 3.x API keeps speaking v3.
* The iframe fallback of `db.file.upload` (only used when `FormData` is
  unavailable) posts a plain HTML form and cannot set the header; with it the
  upload would reach the v3 endpoint. Browsers without `FormData` are
  effectively unsupported now.
* Tests in every adapter were updated: an absent header now means v3, and the
  v2 suites send `X-JA-Version: 2`.

## 3.0.0

JsonAdapter 3.0 adds a promise-based client API speaking protocol v3, and the
v3 contract in all four backend adapters (PHP, .NET, JSP and Classic ASP).
The 2.x API and protocol v2 keep working unchanged: a request without the
`X-JA-Version` header is served exactly as before.

### Added

* The 3.0 promise API speaking backend protocol v3 (`X-JA-Version: 3`),
  exported beside the unchanged 2.x API:
  * `db.configure(options)` merges settings and returns them: `endpoint`,
    `uploadEndpoint`, `headers` (an object or a per-request function returning
    one, also async, for CSRF tokens), `credentials` (default `same-origin`),
    `timeout`, `logLevel` and a custom `fetch` implementation.
  * `db.query<T>(name, params?, options?)` runs a read and resolves with the
    rows; with `options.page` it resolves with `{ data, page }`. TypeScript
    overloads make the return type follow whether `page` was given. Options:
    `filter` (`{ column, op, value }[]` with the contract's `FilterOp` union),
    `page`, `size`, `signal`, `timeout`.
  * `db.mutate(name, params?, options?)` runs a write and resolves with
    `{ affected, insertId? }`.
  * `db.upload(file, { folder, type?, signal?, onProgress? })` posts a `File`,
    `Blob` or file input as multipart form data; `onProgress` switches it to
    `XMLHttpRequest` upload progress. There is no iframe fallback.
  * `db.where(column, op, value)` builds one filter object.
  * `db.JsonAdapterError` is the rejection type of every v3 call: `status`,
    `code`, `title`, `detail` and `response` come from the RFC 9457 problem
    details body, and transport failures use status `0` with `network_error`,
    `timeout`, `aborted` or `bad_response`.
  * Types exported from `src/index.ts`: `JsonAdapterOptions`, `QueryOptions`,
    `MutateOptions`, `UploadOptions`, `Filter`, `FilterOp`, `Page`, `Paged<T>`,
    `MutateResult` and `UploadResult`. The IIFE global `db` gets the same
    members.
  * Without `configure` the endpoint still comes from the script directory, so
    the IIFE build keeps working; in ESM/CJS bundles with no detectable script
    directory, `query`, `mutate` and `upload` reject with a clear
    `JsonAdapterError` instead of guessing `/common/adapter`.
* `db.setLogLevel(level)` / `db.getLogLevel()` control client logging with levels `debug`, `info`, `warn`, `error`, and `silent`. The `LogLevel` string-union type is exported from the package. Default is `silent` to preserve the previous behavior where nothing was logged unless debug mode was enabled (including internal error/warn traces that were previously gated behind debug mode).
* `docs/backend-contract.md` Part B and `docs/openapi-v3.yaml`: the protocol v3
  wire format and the adapter rules it shares (version selection, named
  queries and parameters, canonical filter operators, strict paging, RFC 9457
  problem details, the three-value auth result, uploads).
* Protocol v3 in every backend adapter, served beside v2 from the same
  endpoint files: the PHP adapter (`src/query_v3.php`), the .NET adapter
  (`QueryEngineV3.cs`), the JSP adapter (`V3Engine.java`) and the Classic ASP
  adapter (`inc/ja_v3.asp`, `inc/ja_v3_db.asp`, `inc/ja_upload_v3.asp`).
* `docs/migration-2-to-3.md`: the v2-to-v3 migration guide for client calls
  and for each adapter's server configuration.
* `docs/backend-contract.md`: the wire format and the security contract the
  backend adapters implement, written so the .NET, JSP and Classic ASP
  adapters can be built from it alone.
* `PHP/`: the PHP backend adapter (`json_adapter.php`, `upload.php`) - PHP
  8.2+, PDO with prepared statements, queries run only from a per-host
  allowlist, validated filters behind a `{filters}` marker, bounded paging,
  a mandatory auth hook for writes and uploads, and a server-owned upload
  policy (extensions, content-detected MIME types, real size, dimensions,
  configured folders, server-generated names). No framework and no Composer
  runtime dependency; PHPUnit (Composer dev dependency) covers the contract
  against SQLite in `PHP/tests/`.
* `CS/`: the .NET backend adapter - an ASP.NET Core minimal API on .NET 10
  (`CS/JsonAdapter`) with the same per-host query allowlist, bound parameters
  through `System.Data.Common`, validated filters behind the `{filters}`
  marker, `ja_paging` paging with caps, a registered `IJsonAdapterAuth` hook
  gating writes and uploads, and the server-owned upload policy. xUnit tests
  (`CS/JsonAdapter.Tests`) cover the contract against SQLite through
  `WebApplicationFactory`; see `CS/README.md`.
* `ASP/`: the Classic ASP (VBScript) backend adapter for IIS
  (`json_adapter.asp`, `upload.asp`, shared includes under `inc/`, and
  `config.example.asp`). It follows the same contract as the PHP reference:
  allowlisted per-host queries, bound `ADODB.Command` parameters (never
  string-built SQL values), validated filter columns/signs with a `{filters}`
  marker, bounded paging (including `ja_paging=false/0/""` meaning no paging),
  a configurable auth hook gate (writes/uploads refused when not configured),
  multipart uploads parsed via `ADODB.Stream` with extension allowlist,
  magic-bytes MIME checks, real size/dimension limits, and server-generated
  names. It includes a small documented VBScript JSON reader/writer
  (`inc/ja_json.asp`) because Classic ASP has no built-in JSON support.
  **Unverified:** Classic ASP cannot run in GitHub Actions in this repo, so
  there is no automated runtime test; `ASP/README.md` documents IIS setup and
  a manual checklist covering the PHP test cases.
* `JSP/`: a Jakarta Servlet 6 (Java 21) Maven adapter with `JsonAdapterServlet`
  and `UploadServlet` (plus `json_adapter.jsp`/`upload.jsp` forwards), JDBC
  `PreparedStatement` execution, Jackson JSON handling, JSON/properties config,
  a `JsonAdapterAuth` hook, JUnit 5 + H2 tests covering the PHP-parity contract
  cases, and an OpenAPI conformance test that validates real responses against
  `docs/openapi.yaml`. CI runs it as a `java` job (`mvn -B -f JSP/pom.xml verify`).
* `docs/openapi.yaml`: the backend adapter API as an OpenAPI 3.1 document -
  one description shared by the PHP, .NET, JSP and Classic ASP adapters. It
  covers the query endpoint (GET with the `$.param` query string,
  POST/PUT/DELETE with the JSON body), the multipart upload endpoint, the
  response envelopes (read, paged read with the `page` envelope, write with
  `affected`/`insert_id`, upload, and the `{code: 0, message}` error body at
  HTTP 200 for refusals and 5xx for failures), the response headers, the sign
  enum, and the security rules (allowlist, bound parameters, the `{filters}`
  marker, the auth hook and the same-origin check) in the descriptions. Every
  adapter must conform to it.
* `PHP/tests/OpenApiConformanceTest.php`: PHPUnit conformance tests that
  validate the adapter's real responses - a plain read, a paged read, a
  write, a refusal and an upload result - against `docs/openapi.yaml`, using
  the `symfony/yaml` and `justinrainbow/json-schema` Composer dev
  dependencies.
* CI jobs for every adapter: `php` (PHPUnit on PHP 8.2 and 8.4 through
  `shivammathur/setup-php`), `dotnet` (`dotnet test CS` on .NET 10 through
  `actions/setup-dotnet`), `java` (`mvn -B -f JSP/pom.xml verify`), `asp` (a
  static check: UTF-8 without BOM, includes resolve, VBScript blocks balance,
  v3 problem codes match the contract) and `openapi` (Redocly CLI lint of
  both descriptions).

### Changed

* The 2.x API (`get`, `post`, `put`, `delete`, `filter`, `promise`,
  `file.upload`, `debug`) is marked `@deprecated` in JSDoc, pointing at the new
  API. No runtime deprecation warning is emitted and 2.x behaviour is
  unchanged; 2.x keeps speaking protocol v2.
* Internal client logging is routed through a single logger module that filters by level. Request/response tracing is `debug`, lifecycle messages are `info`, recoverable parameter/validation issues are `warn`, and request/upload/promise failures are `error`.
* `db.debug()` is deprecated (JSDoc) in favor of `db.setLogLevel()`. `db.debug(true)` maps to `debug` and `db.debug(false)` restores the default level; no runtime deprecation warning is emitted.
* The JavaScript client source is TypeScript 7 (`typescript@7.0.x`, checked with `tsc --noEmit`) split into modules under `src/` (`request`, `deferred`, `query-string`, `filter`, `promise`, `file`, `fill`, `format`, `debug`, `adapter-path`, `state`, `index`, and the v3 modules under `src/v3/`). The public API and runtime behavior are unchanged.
* Builds are produced by tsup (ESM `dist/json-adapter.mjs`, CommonJS `dist/json-adapter.cjs`, IIFE `dist/json-adapter.js` with global `db`). Rollup was removed. Declarations are emitted by `tsc` into `dist/types/` (tsup dts is not used because TS 7 no longer ships the JS compiler API it depends on) and keep `export as namespace db` for script-tag users.
* Package metadata points at the new build outputs and the `gracefullight/json-adapter` repository.
* Linting and formatting moved from ESLint to Biome: `eslint.config.mjs` is
  gone, replaced by `biome.json` with `@biomejs/biome` 2.6.10 as an exact
  devDependency. `npm run lint` runs `biome check` and `npm run format` runs
  `biome check --write`. The legacy `json_adapter.js` stays outside the
  formatter and linter so it is not rewritten.
* Development runs on Node.js 26 through mise (`mise.toml`), and git hooks
  run through hk (`hk.pkl`): Biome on pre-commit, `npm test` on pre-push,
  `mise run check` / `mise run fix` for the whole tree. The hooks install
  with `mise install && mise run hooks`.
* CI is a single job on Node 26 provisioned by `jdx/mise-action`: it runs
  `hk check --all`, `npm test` and `npm run build` on `actions/checkout` v7.
  The Node.js 22/24 matrix is gone.

### Fixed

* The v3 client derives the upload endpoint from the query endpoint by
  keeping its extension (`json_adapter.jsp` -> `upload.jsp`
  and `json_adapter.asp` -> `upload.asp`, not `upload.php`), and
  `/json_adapter` -> `/upload` for the .NET routes.
* The v3 client request timeout now covers reading the response body, not just
  receiving the headers: a server that sends headers and stalls the body is
  rejected with `timeout` instead of hanging.
* The PHP v3 upload maps `413 too_large` and `415 unsupported_type` from an
  explicit code on the refusal instead of searching the log message text.
* The .NET v3 engine rewrites `:name` placeholders to `@name` (leaving `::`
  casts alone), so SqlClient and MySqlConnector bind them too, and
  `Paging.Dialect` (`limit` | `offset_fetch`) pages SQL Server with
  `OFFSET ... FETCH NEXT`.
* The adapters agree on the contract's edge cases: an image over the
  configured dimensions is `413 too_large` everywhere, filter `op` names are
  matched case-sensitively in canonical lowercase everywhere, the page number
  is capped at 10000 everywhere, and a write query whose SQL contains
  `{filters}` is `500 server_error` everywhere.
* The Classic ASP v3 upload narrows `On Error Resume Next` to the individual
  statements that need it, so an unexpected error cannot silently skip a
  validation check.

## 2.0.0

Not released yet: this is the work on the `modernize` branch, shipped through
pull request #1.

### Added

* `src/index.js`: the 2.0 client as an ESM module with named exports
  (`get`, `post`, `put`, `delete`, `filter`, `debug`, `log`, `promise`, `file`,
  `fill`, `format`), replacing the single hand-written browser file.
* Rollup builds: `dist/json-adapter.esm.mjs` (ESM) and `dist/json-adapter.umd.js`
  (UMD, global `db`), plus `main`, `module`, `browser`, `unpkg`, `jsdelivr`,
  `exports` and `files` in `package.json` pointing at them.
* `types/index.d.ts`: TypeScript declarations for the public API, including the
  deferred's `.done/.fail/.always`, `.then/.catch/.finally`, `state()` and
  `promise()`, plus `export as namespace db` so TypeScript knows the global `db`
  the UMD build creates.
* `buildQueryParam`, a `$.param`-compatible serializer, so `GET` query strings
  (`ja_param[]`, `ja_filter[0][column]`) keep their 1.x shape without jQuery.
* `wrap`, `tap`, `whenAll`, `jaError`, `toArgs` and `toErrorArgs`: the small
  compatibility layer that keeps jQuery-style deferred callbacks on native
  promises.
* Test suite (`test/`) on vitest with jsdom, a shared fetch spy, and
  `helpers.js`/`setup.js`.
* Tooling: eslint flat config, `.editorconfig`, `.gitattributes`, npm scripts
  (`lint`, `test`, `build`, `prepare`) and the CI workflow on Node.js 22 and 24.
* `README.ko.md` (the Korean documentation) and this file.

### Changed

* jQuery is gone. Requests go through `fetch`, form handling through
  `document.querySelectorAll`, uploads through `FormData` and the iframe fallback
  through DOM APIs.
* Requests return a promise-based deferred instead of a `$.ajax` jqXHR. The
  third argument of a handler is a fetch `Response`.
* `db.promise.end()` combines the collected requests with `whenAll` instead of
  `$.when`; single-request sessions stay unwrapped.
* Failure payloads are tagged (`jaError`) so `.fail`/`.always` keep the
  `(response, status, cause)` shape: HTTP errors are
  `(response, 'error', null)`, unparsable bodies are
  `(response, 'parsererror', null)`, network failures are
  `(null, 'error', <Error>)`.
* `db.filter` normalizes the sign with `String(sign)` before matching the array
  signs.
* `db.fill` compares the input `type` case-insensitively and matches radio and
  checkbox values against the stringified data value.
* `db.file.upload` reads the input with `document.getElementById` instead of
  `$('#' + target)`.
* `package.json` entry points moved from `json_adapter.js` to the generated
  `dist/` builds, and `json_adapter.js` stays in the package as the legacy build.
* The package is named `@gracefullight/json-adapter` with
  `publishConfig.access: public` — the unscoped `json-adapter` name on npm
  belongs to an unrelated package. It is not published yet; until it is, install
  it from GitHub with `npm install github:gracefullight/json-adapter` (the
  `prepare` script builds `dist/` during the install).

### Fixed

* `db.filter` no longer throws when the sign is not a string (1.x called
  `toLowerCase()` on it directly).
* `db.fill` recognizes `type="RADIO"` / `type="Checkbox"`; 1.x compared the
  attribute case-sensitively and left those controls unfilled.
* Array-shaped payloads are no longer mistaken for a deferred's argument list:
  internal results carry a `jaArgs` marker, so a handler receives
  `(arrayPayload, 'success', response)` instead of the payload spread across the
  arguments.
* A rejection with no `.fail`/`.catch` handler is ignored instead of surfacing as
  an unhandled promise rejection, the way jQuery deferreds behaved.
* `db.file.upload` no longer depends on jQuery event normalization
  (`e.originalEvent`) to reach the selected file.
* Query serialization, `db.promise` sessions and `db.format.innerJoin` were
  pinned with tests while the request layer was replaced.
* The UMD build is `dist/json-adapter.umd.js`, not `.cjs`: legacy servers
  (IIS for Classic ASP and .NET, old Apache) do not serve the `.cjs` extension
  as JavaScript. The package has no `"type": "module"`, so `.js` still loads
  with `require`.

### Breaking

* jQuery is neither loaded nor required. Pages that relied on the adapter
  bringing jQuery, or on jQuery being available because the adapter was loaded,
  must load it themselves.
* Deferreds are not jQuery deferreds: `.pipe`, `.progress`, `.resolve`,
  `.reject`, `$.Deferred`, `$.when` and the `$.ajax` hooks
  (`$.ajaxSetup`, prefilters, `xhrFields`, `dataType`, `beforeSend`) are gone.
* `.then` follows this wrapper's argument-spread convention, not jQuery 3
  promise semantics.
* Handlers receive a fetch `Response` instead of a jqXHR: `response.ok`,
  `response.status`, `response.headers` replace `jqXHR.status` and
  `jqXHR.responseText`.
* An environment with `fetch` and native `Promise` is required. Internet
  Explorer 11 is no longer supported.
* The published entry points are `dist/json-adapter.esm.mjs` and
  `dist/json-adapter.umd.js` rather than `json_adapter.js`.
* Working on the repository requires Node.js 22.12 or newer (vitest 5 and jsdom
  31). The published package only needs `fetch` and declares `engines.node`
  `>=18`.

## 1.2

* `options.host` connects to a specific database (`ja_host`).

## 1.1.1

* `db.fill` accepts per-field callbacks for `textarea`.

## 1.1

* `db.format.innerJoin` merges two query results on a shared column.

## 1.0

* Initial release: `db.get/post/put/delete`, `db.filter`, `db.promise`,
  `db.file.upload`, `db.fill`, `db.debug`, `db.log` on top of jQuery.
