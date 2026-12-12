# Shared protocol v3 conformance suite

One language-neutral fixture and one JSON file per case describe the whole
protocol v3 contract (docs/backend-contract.md Part B). Every adapter — PHP,
.NET, JSP today, Classic ASP on a Windows machine tomorrow — runs the same
cases, so behaviour drift between adapters is caught by the suite rather
than noticed by a person.

## Layout

- `manifest.json` — the shared query manifest (contract B.3.2): the v3
  query definitions (kind, connection, sql, params, server_params,
  array_params, filters, keyset, timeout, plus the generator-only
  `param_types`/`row` type hints on a few queries), the one file every
  adapter loads. `fixture.json` names it under `manifest`; the three
  in-process harnesses and `generate-asp-config.mjs` (in its
  `manifest-only` mode) load it through each adapter's manifest setting,
  so the suite proves all four adapters read the same file the same way.
- `fixture.json` — the test world, described once in neutral data:
  connections (with their idempotency table, or none),
  paging bounds (`paging`), the filter bound (`filters.max_in_values`),
  the upload policy (`uploads`: the folders a client may name — public url
  prefix per folder, directory supplied by each harness/deployment — the
  `default_type`, and the per-type allowed extensions, MIME types, size
  limit and image dimension limits), and
  what the auth hook does for which request: the header
  `fixture.auth.header` (`X-Conformance-Auth`) selects `allow`, `deny`,
  `unauthenticated`, `allow` with server values (`allow-server`,
  `allow-server-bob-3`), `allow-bare` (the old-style boolean hook that
  supplies nothing), or `none` (no hook configured at all). The separate
  `X-Conformance-Deny-Step` header denies one named batch step. The four
  seed users are listed under `schema.seed`.
- `test/conformance-schema.sql` — schema + seed in SQL the databases under
  test accept (SQLite, H2, MySQL, PostgreSQL). Where the DDL must differ,
  `test/conformance-schema-sqlserver.sql` is the SQL Server variant. The
  query SQL in `fixture.json` itself is portable.
- `cases/*.json` — one request and one expected response each: method,
  query string, headers, JSON body; expected status, the response headers
  that matter, and the JSON body. `state` names the database state the case
  needs (`seed` — a fresh reseed before each case — is the only state today).
  A case may add `repeat`/`expect_repeat` (the same request sent again right
  after, for idempotency) and `after`/`expect_after` (a follow-up read that
  proves what the first request did or did not change — batch rollback,
  denial, and so on). Comparison is exact by default. An upload case sends
  a multipart request instead: `request.upload` with `fields` (the form
  fields), and one optional `file` part (`name`, `content_type`, and the
  bytes as `bytes_base64` or as a `fixture` name under `conformance/files/`).
  A keyset-walk case (contract B.6) instead carries `steps`/`expect_steps`:
  each step replays the previous response's `page.next` as its `after` (GET
  query, body-read object, or first batch-read entry), so a walk returns
  every row exactly once and an insert between pages (case 118, via
  `repeat`) proves nothing shifts or repeats.
  Uploaded files land in a per-run scratch directory each harness creates
  and removes; the HTTP runner's reset hook clears the deployed folders
  (see below).
- `run-http.mjs` — the HTTP runner (below).

## Matchers

Two families remain in use, only where a value is genuinely volatile:

- `{"$matcher":"anyOf","of":[...]}` — the actual value must deep-equal one
  of the listed options. Used only in case 62 for the insert id after a
  rolled-back insert: insert ids are assigned by the database, not the
  adapter, and gaps after a rollback are normal — SQLite returns the id to
  the pool, H2 sequences skip past it (contract B.2.2). Clients must not
  assume insert ids are consecutive.
- `{"$matcher":"generatedFileName","extension":"png"}` and
  `{"$matcher":"generatedUrl","prefix":"/storage/images/"}` — the upload
  success body's generated name and the path built from it (contract B.9).
  The name must be a plain hex-stem server-generated name (adapters differ
  in its length) ending in the one validated extension (no separator or
  dot segment survives — this is what cases 83/84 assert about path
  separators and double extensions), and
  the url must be the configured folder prefix plus that generated name.
  Everything else in the upload body (folder, size) is compared exactly.
- `{"$matcher":"keysetCursor","values":[...]}` — a minted keyset cursor
  (contract B.6) decoded as base64url `{v: 1, values: [...]}` and checked
  against the expected values, so walk steps replay the adapter's own minted
  cursor instead of a fixture-hardcoded one.

The runners still understand one more matcher, which no case uses any more:

- `{"$matcher":"requestId"}` — used only for the `x-request-id` response
  header expectation (contract B.8): the actual value must be present and
  match `^[A-Za-z0-9._-]{1,64}$`. A generated id is random, so its exact
  value is never compared; a valid client-supplied id is compared exactly
  like any other header. The HTTP runner and all three in-process harnesses
  understand it. Cases 131–137 cover the header on a read, a write, a
  problem, an upload and a replay, a valid id echoed, an invalid one
  replaced, and the generated shape. No conformance case exercises a time
  limit (B.3.1): a real limit needs a slow statement, so each adapter pins
  its timeout path in its own tests (PHP driver-error classification, .NET
  provider-exception classification, JSP JDBC `setQueryTimeout` on H2) and
  the fixture's `timeout: 30` entries on `getUser`/`insertUser` only prove
  a configured limit leaves fast queries unchanged.
- `{"$matcher":"problem","status":415,"code":"unsupported_type","title":{...}}`
  — a problem body checked field by field: `type` is `about:blank`, the
  status and code match, the title matches (itself possibly an `anyOf`), and
  `detail` is absent (debug is off). This was needed while the contract left
  the 415 title open; B.7 now fixes one title per problem code, so problem
  bodies are compared exactly like everything else.

Everything else is compared exactly, including which keys exist: a problem
body with a stray `detail`, or a write result with a stale `insertId`,
fails.

## Running in CI (in process)

Each adapter has one harness test that loads the fixture, builds that
adapter's own config from it, reseeds the database before every case, and
runs every case against the adapter in process — inside the existing php,
dotnet and java CI jobs, with no workflow changes:

- PHP: `src/adapters/php/tests/V3ConformanceTest.php` (SQLite, `ja_handle_query_v3` /
  `ja_handle_query` dispatched exactly as `json_adapter.php` does,
  including version selection).
- .NET: `src/adapters/cs/JsonAdapter.Tests/V3ConformanceTests.cs` (SQLite through the
  test host, config built from the fixture).
- JSP: `src/adapters/jsp/src/test/java/com/jsonadapter/V3ConformanceTest.java` (H2).

Failures report the case file name. The per-adapter hand-written tests stay;
this suite complements them by pinning the adapters to each other.

## Running against a deployed adapter (HTTP)

`run-http.mjs` is plain Node, no new dependencies:

```
node conformance/run-http.mjs <base-url> [--reset <reset-url-or-command>] [--seed-uploads <url>]
```

`<base-url>` is the deployed query endpoint, for example
`http://localhost:8080/json_adapter.php`, `http://localhost:8080/json_adapter`
or `http://localhost/json_adapter.asp`. Once before every case (never
between its repeat/after steps, which observe the state the request step
left — exactly like the in-process harnesses) the runner resets the
database through `--reset`:

- an HTTP URL: it sends a GET with no body; the endpoint must reseed and
  answer 2xx; or
- anything else: a shell command that reseeds, run through the shell, e.g.
  `--reset "sqlite3 /srv/app.db < conformance/test/conformance-schema.sql"`.

The reset must run the fixture's schema file for the deployed database's
dialect (`conformance/test/*.sql`) on both the `main` and `other`
connections' databases if they differ. It must also clear the deployed
adapter's upload folders (the per-folder directories in its config — for
the fixture, one directory per folder under its storage root) so uploads
from earlier cases do not linger. For Classic ASP it must also clear the
sweep stamp (`Application("ja_uploads_last_sweep")` — the contract's
at-most-once-per-hour sweep would otherwise stay claimed by an earlier
upload case and the sweep cases (95/96) could not pass in one run).
Exit code is non-zero on any failure.

Cases 90–97 carry `seed_uploads`/`seed_files` (tracking rows and files
the claim/sweep cases start from; the in-process harnesses insert them
directly). Against a deployed adapter the runner POSTs
`{"uploads": [...], "files": [...]}` JSON to `--seed-uploads` after the
reset, before the case's first step; that endpoint must insert the rows
into the tracking table (`created_at` defaulting to now when a row omits
it) and create the files in the configured upload folders, then answer
2xx. Cases without seed data send nothing.

Upload cases are sent to the upload endpoint derived from `<base-url>`:
the file name's `json_adapter` part becomes `upload` (`.php`/`.asp`
extensions kept, `.NET`'s bare `json_adapter` becomes `/upload`).

## Deploying the fixture per adapter

What the deployed adapter needs is always the same: both connections from
`fixture.json` as real databases (each seeded with the schema above), the
fixture's paging/filter bounds, debug off, and an auth hook that reads the
fixture's auth header. Per adapter:

- **PHP**: copy `src/adapters/php/config.example.php` to `config.php` next to
  `json_adapter.php`; set `hosts.main` to the fixture database with
  `idempotency_table` named, `hosts.other` to the second database with no
  table, `paging`/`filters` from the fixture, `v3.manifest` pointing at
  `conformance/manifest.json` (the shared manifest, contract B.3.2 — no
  inline `v3.queries`), `uploads` from the fixture (each folder's `dir` a
  writable scratch directory, its `url` the fixture prefix), and the auth
  hook below. Serve with any PHP web server or `php -S`.
- **.NET**: set the `JsonAdapter` section (`Hosts`, `V3.Connections`,
  `V3.Manifest` pointing at `conformance/manifest.json`, `Paging`,
  `Filters`, `Uploads`) from the fixture in appsettings (each upload
  folder's `Dir` a writable scratch directory; no inline `V3.Queries`),
  and register the auth hook below as the `IJsonAdapterAuth` implementation.
- **JSP**: write a `jsonadapter.config` (JSONC or properties) with `hosts`
  from the fixture (DSN/JNDI, `idempotency_table` — note the JSP lookup
  scans every host's queries, so a manifest query's `connection` field
  decides the database), `queryManifest` pointing at
  `conformance/manifest.json`, `paging`/`filters` from the fixture,
  `uploads` from the fixture (each folder's `dir` a writable scratch
  directory), and `auth.hook` naming the hook below.
- **Classic ASP**: generate the config, never by hand:

  ```
  node conformance/generate-asp-config.mjs \
    "Provider=SQLOLEDB;Data Source=.;Initial Catalog=ja_conformance;Integrated Security=SSPI;" \
    "Provider=SQLOLEDB;Data Source=.;Initial Catalog=ja_conformance;Integrated Security=SSPI;" \
    queries.manifest.json manifest-only \
    > src/adapters/asp/config.asp
  cp conformance/manifest.json src/adapters/asp/queries.manifest.json
  ```

  The `manifest-only` mode (arguments four and five: the manifest path and
  the mode) emits no inline v3 queries and points `query_manifest` at the
  shared manifest beside `config.asp` — copy `conformance/manifest.json`
  there as shown, so the deployed ASP adapter reads the same file the
  in-process harnesses load. Without `manifest-only` the generator emits
  the inline declarations exactly as before. The `manifest-duplicate` mode
  additionally declares the fixture's `inline_queries` (case 140's
  duplicate probe) inline beside the manifest pointer, so an IIS run
  exercises the duplicate rule through the ASP manifest-loading path: the
  probe answers `500 server_error` and the configuration check reports it.
  Use `manifest-duplicate` for the IIS conformance deployment so case 140
  runs there too.

  Copy the adapter under src/adapters/asp/ to an IIS site, put the generated `config.asp`
  beside `json_adapter.asp` (it is the private, uncommitted deployment
  file), create the `ja_conformance` database and run
  `conformance/test/conformance-schema-sqlserver.sql` on it, allow the IIS
  app-pool identity write access, and add a reset endpoint (below). The
  generator takes the main connection string as its first argument and the
  `other` connection's as its second (same database by default; `other`
  carries no idempotency table in the fixture, which the generated config
  reflects). It also emits the paging dialect `offset_fetch` for SQL Server.
  The generated config carries the fixture's upload policy (`uploads`): each
  folder's `dir` is a starter path under `C:\ja-storage\<folder>` — point the
  deployed copy's folder dirs at writable directories outside the web root
  (and create them), grant the app-pool identity write access, and have the
  reset endpoint clear them between cases.

### The conformance auth hook

Every adapter's hook does the same thing with the fixture headers
(`X-Conformance-Auth`, `X-Conformance-Deny-Step`): `deny` → deny,
`unauthenticated` → unauthenticated, `allow-server` → allow supplying
`userId: 2`, `allow-server-bob-3` → allow supplying `userId: 3`,
`allow-bare` → allow supplying nothing (the old-style boolean form), and
absent/`allow` → allow. `none` is not a hook behaviour: it means no hook is
configured, which only the in-process harnesses exercise (a deployed adapter
either has its hook or refuses writes; the HTTP runner's `none` cases are
for deployments willing to run without one for the read case and expecting
the write case to be refused).

### A reset endpoint

The runner only needs something that re-runs the schema file and clears the
deployed adapter's upload folders. The simplest is a tiny page next to the
deployment that you delete afterwards, for example for Classic ASP a
`reset.asp` that opens the connection, executes
`conformance/test/conformance-schema-sqlserver.sql`, and deletes every file
in the configured upload folder dirs — or, on any adapter, point `--reset`
at a shell command (documented above). Do not leave a reset endpoint
deployed on a real site.

## Classic ASP notes

Classic ASP cannot run in CI; its static checks (`scripts/check-asp.py` and
the CI asp job) still cover the adapter sources. The generated `config.asp`
follows `src/adapters/asp/config.example.asp` exactly (same helper functions, copied into
the output) plus the conformance `JaAuthAllow`.

### Running the suite on a Windows machine (exact steps)

Verified end to end on Windows 11 Pro (64-bit) with IIS Express 10.0
(10.0.2001, amd64) and SQLite through the ch-werner SQLiteODBC driver
(0.99991) — no administrator rights needed, everything per-user under a
scratch directory outside the repository (e.g. `%TEMP%\ja-site`). With
SQL Server LocalDB instead, skip the ODBC/DSN steps, keep the generator's
`offset_fetch` dialect, and point the connection strings at the LocalDB
database; the reset page then executes
`conformance/test/conformance-schema-sqlserver.sql`.

1. Get IIS Express without installing system-wide: download
   `iisexpress_amd64_en-US.msi` from the IIS 10.0 Express download page
   (download id 48264) and admin-extract it per-user:
   `msiexec /a iisexpress_amd64_en-US.msi /qn TARGETDIR=%TEMP%\ja-site\iise`
   — use the extracted `IIS Express\iisexpress.exe` (the `WowOnly\` copy
   serves a 32-bit worker if your ODBC driver is 32-bit only).
2. Get a database ADO can reach. For SQLite: download `sqliteodbc.exe`
   (32-bit) and/or `sqliteodbc_w64.exe` (64-bit) from ch-werner.de,
   extract the NSIS payloads with 7-Zip (`7z x sqliteodbc.exe`), and
   register the ANSI driver DLLs (`sqlite3odbc.dll`) plus two user DSNs
   (`ja_main`, `ja_other`) in `HKCU\Software\ODBC` (and
   `HKCU\Software\WOW6432Node\ODBC` for the 32-bit worker) — the Unicode
   `sqliteodbcu.dll` failed to connect on the machine this was verified
   on; the ANSI DLL works through `Provider=MSDASQL;DSN=...`. Seed both
   databases with the fixture schema:
   `sqlite3.exe ja_main.db < conformance\test\conformance-schema.sql`
   (same file for `ja_other`).
3. Copy `src\adapters\asp\` to the scratch web root, generate the config with the DSN
   connection strings (for SQLite also set the paging dialect to
   `limit` in the *deployed copy* — the generator emits `offset_fetch`
   for SQL Server):
   `node conformance\generate-asp-config.mjs "Provider=MSDASQL;DSN=ja_main;" "Provider=MSDASQL;DSN=ja_other;" > site\asp\config.asp`
   The generated config carries the fixture's upload policy: point each
   folder's `dir` (`images`, `doc`, emitted under `C:\ja-storage\`) at a
   writable scratch directory outside the web root in the deployed copy
   and create both directories.
4. Add the reset page next to the deployment (delete it afterwards): a
   `reset.asp` that opens each DSN and executes the schema file's
   statements one by one (ODBC allows one statement per Execute; strip
   CRs and `--` comment lines when splitting), deletes every file in the
   configured upload folder dirs so uploads from earlier cases do not
   linger, clears the sweep stamp (`Application("ja_uploads_last_sweep")`
   — see above), and answers 200. Add a small `seed-uploads.asp` beside
   it for cases 90–97: it reads the runner's POSTed
   `{uploads, files}` JSON and inserts the tracking rows (with the
   row's `created_at`, else now) and creates the seeded files. Generate
   the config in `manifest-duplicate` mode (above) so case 140's
   duplicate probe runs on IIS too, and set the deployed copy's paging
   dialect to `limit` for SQLite.
5. Serve it: copy the shipped `AppServer\applicationhost.config` from
   the IIS Express extraction, point the site's `physicalPath` at the
   scratch `asp` folder, bind `127.0.0.1` on a free port (e.g. 18080),
   then start `iisexpress.exe /config:<that file> /site:<name>` and poll
   the endpoint with real requests until it answers (first requests can
   503 while the worker starts; after editing includes, restart IIS
   Express — it can serve a stale compiled template otherwise).
6. Run the suite (reset once per case, before its first step):

   ```
   node conformance/run-http.mjs http://127.0.0.1:18080/json_adapter.asp --reset http://127.0.0.1:18080/reset.asp --seed-uploads http://127.0.0.1:18080/seed-uploads.asp
   ```

7. Stop IIS Express when done. Installed tools may stay; remove the
   scratch site (it contains `config.asp` and `reset.asp`).

The first run of this procedure (2025 / 2026-12-12) found and fixed the
adapter bugs recorded in `CHANGELOG.md` under "3.2.0"; the suite
passed 69/69 against IIS Express + SQLite ODBC since. The second run
(2026-12-12, same machine and tooling, adapter now in `src/adapters/asp`
served through the shared manifest in `manifest-duplicate` mode) ran all
140 cases: 17 passed before any fix (153 failures), found the bugs now
recorded under "Unreleased" in `CHANGELOG.md`, and passes 140/140 since.
The upload cases (70–88) run the same way against `upload.asp`: the
generated config's upload folders point at writable scratch
directories, and the reset page clears them between cases. Upload
tracking, claiming, and the sweep (89–97) run with a `seed-uploads.asp`
endpoint beside `reset.asp` (see above). The body-read and batch-read
cases (98–114) run the same way against `json_adapter.asp` — they are
the IIS coverage for the ASP body-read change (the Method-POST auth
context, the JSON-typed paging fields, and the per-entry batch results),
since Classic ASP cannot run in CI; `scripts/check-asp.py` guards the
same behaviours statically. The keyset cases (115–130) run the same way
— they are the IIS coverage for the ASP keyset change (the
`after`-presence dispatch, the hand-rolled base64url cursor codec, the
portable condition bound through the extra-values channel, and
JaV3KeysetProblems in the configuration check). The request-id and
time-limit cases (131–137) run the same way; a real time limit cannot
be exercised through the ch-werner SQLite ODBC driver (it accepts
`CommandTimeout` but does not enforce it — verified by hand with a
13-second recursive-CTE statement under a 1-second limit), so the
timeout path stays pinned by each adapter's own tests and
`scripts/check-asp.py`.

## Adding a case

Add `conformance/cases/NN-topic.json` (next number), name the state it
needs, and write the request and the exact expected response. If the
contract is silent on what an adapter should do, do not guess: leave the
case out and record the disagreement in the pull request instead.
Violations the contract already decides are adapter bugs — fix the adapter
in the same change.
