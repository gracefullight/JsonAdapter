# Classic ASP adapter (unverified)

This is the Classic ASP (VBScript) implementation of the JsonAdapter backend contract ([../docs/backend-contract.md](../docs/backend-contract.md)) for IIS.

**This adapter is unverified.** Classic ASP cannot run in GitHub Actions in this repository, so it has not been executed in CI and has no automated test suite here. Review it and run the manual checklist below in a real IIS/Classic ASP environment before using it.

## Files

| Path | What it is |
| --- | --- |
| `json_adapter.asp` | Query endpoint (GET/POST/PUT/DELETE) |
| `upload.asp` | Upload endpoint (multipart POST) |
| `config.example.asp` | Documented configuration; copy to `config.asp` |
| `inc/ja_json.asp` | Small documented JSON reader/writer (VBScript, no external dependency) |
| `inc/ja_http.asp` | JSON responses, headers, logging, auth gate |
| `inc/ja_request.asp` | `$.param` query-string parsing and JSON body parsing (UTF-8 via `ADODB.Stream`) |
| `inc/ja_db.asp` / `ja_db_*.asp` | Allowlisted query execution, filter validation, parameter binding, paging |
| `inc/ja_upload*.asp` | Multipart parsing and server-side upload policy |

## Setup (IIS)

1. Enable Classic ASP in IIS (Windows Features / IIS role service: **ASP**). Also enable **ISAPI Extensions** as required by your IIS version.
2. Deploy this `ASP/` folder (or its contents) to the directory where the built JsonAdapter script is served. The client calls `<script dir>/json_adapter.asp` and `<script dir>/upload.asp`.
3. Copy `config.example.asp` to `config.asp` and fill in the connection string and the query allowlist. Keep `config.asp` private (it contains credentials); do not commit it.
4. Point `auth.enabled` / `JaAuthAllow` at your session and same-origin check. While auth is not configured, the adapter refuses every write (`setDBFunc`) and every upload; reads still run unauthenticated. Configure the hook when a query must not be exposed to anonymous users.
5. Configure the ADO provider/connection string for your database (SQL Server `SQLOLEDB`/`MSOLEDBSQL`, Access Jet/ACE, MySQL ODBC/OLE DB, etc.). The adapter binds every value through `ADODB.Command` parameters and never concatenates values into SQL.
6. Set `paging.dialect` to `"limit"` (MySQL/PostgreSQL/SQLite) or `"offset_fetch"` (SQL Server 2012+).
7. IIS request limits: raise **Maximum allowed content length** (Request Filtering) and Classic ASP limits (`AspMaxRequestEntityAllowed`, `maxRequestLength`) to at least the largest configured upload `max_size`.
8. Upload folders: create the configured upload directories outside the web root when possible. If an upload directory must be under the web root, disable script/execute permission on it (IIS Handler Permissions / Execute: None) and allow only static reads as needed. Grant the IIS app pool identity write access only to those upload directories.
9. Ensure `ADODB.Stream` is available (standard on Windows/IIS). The adapter uses it for UTF-8 request body decoding and multipart/file handling.
10. Set `debug = False` in production. Debug mode exposes internal detail in error bodies; details are otherwise logged server-side only.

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
- [ ] Auth hook receives request context (method/is_write/server/headers) as expected.
- [ ] GET cannot run a write type / write-marked query.
- [ ] POST/PUT/DELETE cannot run a read query.
- [ ] Unsupported method is refused (HTTP 405, JSON error body).
- [ ] Paging object (`ja_paging[page]=1&ja_paging[size]=100`) caps size to `max_size` and returns page envelope.
- [ ] Paging serves the requested page (`page=2`).
- [ ] `ja_paging=true` / `"true"` / `"1"` returns page 1 at default size.
- [ ] `ja_paging=false` / `"false"` / `"0"` / empty / missing returns no paging envelope.
- [ ] Paging counts filtered rows.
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
- [ ] Upload error shape is consistent (`{code:0,message:"upload refused"}` etc.).

### Transport / response checks

- [ ] GET query-string payload with `$.param` bracket shapes parses correctly (`ja_param[]`, `ja_filter[0][...]`, `ja_paging[page]/[size]`).
- [ ] POST/PUT/DELETE JSON body parses as UTF-8.
- [ ] Responses include `Content-Type: application/json; charset=utf-8`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`.
- [ ] Handled refusals return HTTP 200 with JSON `{code:0,...}` body.

## Known limitations / manual verification notes

- This adapter was authored from the PHP reference and contract but has **not been run** in this environment. A real IIS + Classic ASP + ADO runtime is required.
- VBScript has no native CSPRNG; stored upload names use a GUID/randomized best-effort generator. For stronger guarantees, replace `JaRandomHex` with a COM CSPRNG source available in your environment.
- MIME detection is magic-bytes based for the configured types (PNG/JPEG/GIF/WEBP/PDF and text heuristics). Extend `JaDetectMime` if you add types.
- Paging `dialect="offset_fetch"` uses SQL Server 2012+ syntax. Use `"limit"` for MySQL/PostgreSQL/SQLite.
- `insert_id` is best-effort (`SELECT @@IDENTITY`); confirm behavior for your database driver or replace with a provider-specific query in `JaExecuteWrite`.
- The multipart parser reads the whole request into memory; keep IIS request limits and `max_size` conservative.
