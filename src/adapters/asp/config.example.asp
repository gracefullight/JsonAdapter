<%
' JsonAdapter Classic ASP adapter configuration.
'
' Copy this file to config.asp (keep it private) and adjust it. Setup and the
' auth hook are described in README.md; the full contract lives in
' ../../../docs/backend-contract.md.
'
' Classic ASP cannot run in GitHub Actions, so this adapter is verified
' only by the static checks (scripts/check-asp.py) and by manual runs
' against the shared conformance suite on a Windows/IIS machine (see
' ../../../conformance/README.md). Test it in your IIS environment.

Function JaConfig()
    Dim cfg, auth, paging, filters, hosts, mainHost, mainQueries, uploads, folders, docFolder, types, imageType, docType
    Dim connections, queries3

    Set cfg = Server.CreateObject("Scripting.Dictionary")

    ' true adds a "detail" field to error responses so setup problems are
    ' visible. Development only: production keeps details in the log.
    cfg.Add "debug", False

    ' Absolute path to a log file OUTSIDE the web root, or "" for no log file.
    ' The default writes nothing: a log inside the web root (the old
    ' Server.MapPath("ja_adapter.log") default) could be downloaded from IIS.
    ' A relative path, or one that resolves under the web root, is refused
    ' (nothing is written). Keep the file in e.g. C:\inetpub\logs\ or App_Data.
    cfg.Add "log", ""

    ' Host used when a request carries no ja_host (1.x pages never sent it).
    ' v2 only: v3 requests have no host field.
    cfg.Add "default_host", "main"

    ' Authentication hook the integrating site implements. It receives a
    ' Dictionary with: method, is_write (v2/v3 context), operation ("read",
    ' "write" or "upload", v3 only), name (query name for v3 read/write, Null
    ' for upload), server (Request.ServerVariables), headers (Dictionary).
    '
    ' Return value:
    '   v2: True to allow the request; anything else refuses it.
    '   v3: three-value convention - True = allow, False = deny (403),
    '       Null = unauthenticated (401). A hook that raises is treated as
    '       deny (403) and logged. Return Null when the caller has no
    '       authenticated identity. To supply server parameter values
    '       (JaV3QueryDef's server_params) alongside an allow, return
    '       JaAuthAllowWithParams(values) instead of True; a plain True
    '       supplies nothing, so a query declaring server parameters is
    '       refused with 403 until the hook supplies them.
    '
    ' While "enabled" is False the adapter refuses every write and every
    ' upload; reads still run, unauthenticated - configure the hook if a query
    ' must not be exposed to anonymous users. When enabled, the hook also
    ' guards reads.
    Set auth = Server.CreateObject("Scripting.Dictionary")
    auth.Add "enabled", False
    cfg.Add "auth", auth

    ' Default query time limit in whole seconds for every v3 query
    ' (contract B.3.1), applied as Command.CommandTimeout on every query
    ' statement. A query's own timeout (JaV3QueryTimeout below) overrides
    ' it. Unset (or commented out) means no limit, exactly as before. A
    ' value that is not a positive whole number is reported by the
    ' configuration check and treated as unset at request time.
    ' cfg.Add "query_timeout", 30

    ' Shared query manifest (contract B.3.2): path to one neutral JSON file
    ' whose "queries" object holds the v3 definitions (kind/connection/sql/
    ' params/server_params/array_params/filters/keyset/timeout) every
    ' adapter can load. Connections are named in the file -- no secrets
    ' belong there; this config keeps the connection strings, upload and
    ' idempotency settings. Absent (the default) reads no manifest, exactly
    ' as before. Inline queries below keep working alongside it; a name
    ' declared in both places is a configuration problem (the check reports
    ' it, that query answers 500), and a missing or unparsable manifest is
    ' reported by the check and makes only the manifest queries
    ' unavailable. A relative path resolves under the web root. The adapter
    ' stats the file per request and re-reads it only when it changed
    ' (only the raw text is cached in Application state -- plain values,
    ' never objects, which IIS refuses there), so an edited manifest takes
    ' effect on the next request. The JSON Schema lives at
    ' ../../../docs/query-manifest.schema.json.
    ' cfg.Add "query_manifest", "C:\inetpub\app\queries.manifest.json"

    ' Read paging bounds.
    ' dialect: "limit" (MySQL/PostgreSQL/SQLite, default) or "offset_fetch" (SQL Server 2012+).
    Set paging = Server.CreateObject("Scripting.Dictionary")
    paging.Add "default_size", 20
    paging.Add "max_size", 100
    paging.Add "dialect", "limit"
    cfg.Add "paging", paging

    ' Longest value list an in/notin filter may carry.
    Set filters = Server.CreateObject("Scripting.Dictionary")
    filters.Add "max_in_values", 100
    cfg.Add "filters", filters

    ' ------------------------------------------------------------------
    ' v2: databases and their allowlisted queries. SQL uses ? placeholders;
    ' every value is bound through ADODB.Command Parameters, never
    ' concatenated. A query that accepts dynamic conditions contains the
    ' {filters} marker exactly once - filters sent to a query without the
    ' marker are refused.
    ' ------------------------------------------------------------------
    Set hosts = Server.CreateObject("Scripting.Dictionary")

    Set mainHost = Server.CreateObject("Scripting.Dictionary")
    ' Use a connection string or a named DSN configured in IIS/ODBC.
    ' Example (SQL Server): "Provider=SQLOLEDB;Data Source=localhost;Initial Catalog=app;User ID=app;Password=change-me;"
    ' Example (Access/Jet):  "Provider=Microsoft.Jet.OLEDB.4.0;Data Source=C:\data\app.mdb;"
    mainHost.Add "connection_string", "Provider=SQLOLEDB;Data Source=localhost;Initial Catalog=app;User ID=app;Password=change-me;"

    Set mainQueries = Server.CreateObject("Scripting.Dictionary")

    mainQueries.Add "getUser", JaQueryDef("SELECT id, name, age FROM users WHERE id = ?", False, False, Array("id", "name", "age"))
    mainQueries.Add "searchUsers", JaQueryDef("SELECT id, name, age FROM users WHERE {filters}", False, False, Array("name", "age", "created_at"))
    mainQueries.Add "insertUser", JaQueryDef("INSERT INTO users (name, age) VALUES (?, ?)", True, False, Empty)
    mainQueries.Add "updateUser", JaQueryDef("UPDATE users SET name = ? WHERE {filters}", True, False, Array("id", "name"))
    mainQueries.Add "deleteUser", JaQueryDef("DELETE FROM users WHERE {filters}", True, False, Array("id"))
    ' opt-in custom query (ja_type=getDBCust); off by default
    mainQueries.Add "monthlyReport", JaQueryDef("SELECT name, age FROM users WHERE age > ?", False, True, Empty)

    mainHost.Add "queries", mainQueries
    hosts.Add "main", mainHost
    cfg.Add "hosts", hosts

    ' ------------------------------------------------------------------
    ' v3 (JsonAdapter 3.0): selected by the X-JA-Version: 3 header.
    ' Requests have no host: each query names its connection.
    ' ------------------------------------------------------------------

    ' Named database connections for v3 queries. A query may instead carry
    ' "connection_string" directly. A plain connection string keeps working
    ' unchanged; wrap it in JaV3ConnectionDef(connStr, table) to also name
    ' the idempotency table for v3 keyed writes on that connection
    ' (contract B.2.4). The site creates the table -- the adapter never
    ' creates or cleans it -- and a keyed write whose connection names no
    ' table is refused with 400; an invalid identifier here is 500.
    '     CREATE TABLE ja_idempotency_keys (
    '       idempotency_key NVARCHAR(128) NOT NULL PRIMARY KEY,
    '       fingerprint NVARCHAR(MAX) NOT NULL,
    '       response_body NVARCHAR(MAX) NULL,
    '       created_at VARCHAR(19) NOT NULL
    '     );
    ' ASP stores the canonical fingerprint TEXT (there is no reliable hash
    ' function in Classic ASP), which grows with the request -- the column
    ' must hold it whole. A short or fixed-length (padded) fingerprint
    ' column truncates or pads the text, so every repeat fingerprints
    ' differently and answers 409 idempotency_mismatch instead of replaying.
    ' created_at is "YYYY-MM-DD HH:MM:SS" LOCAL server time (Classic ASP has
    ' no reliable UTC clock); compare cleanup windows against the same
    ' clock, e.g. DELETE FROM ja_idempotency_keys
    ' WHERE created_at < DateAdd('d', -7, Now()) formatted the same way.
    Set connections = Server.CreateObject("Scripting.Dictionary")
    connections.Add "main", "Provider=SQLOLEDB;Data Source=localhost;Initial Catalog=app;User ID=app;Password=change-me;"
    ' connections.Add "main", JaV3ConnectionDef("Provider=SQLOLEDB;Data Source=localhost;Initial Catalog=app;User ID=app;Password=change-me;", "ja_idempotency_keys")
    cfg.Add "connections", connections

    ' v3 query allowlist: name -> JaV3QueryDef(kind, connection, sql, params, filters).
    '   kind     : "read" (GET) or "write" (POST JSON body)
    '   sql      : fixed SQL with :name placeholders only
    '   params   : allowed client parameter names; each must be sent exactly once
    '   filters  : allowed filter columns for reads; SQL needs one {filters}
    '              marker directly after WHERE (Empty when no filters)
    ' Server parameters (values only from the auth hook, via
    ' JaAuthAllowWithParams; a client sending one is refused 400 and a declared
    ' one the hook did not supply is refused 403) are declared by wrapping the
    ' definition in JaV3ServerParams(def, Array("userId")) - see getOwnUserV3.
    ' Array parameters (names from params sent as a JSON array of scalars;
    ' each :name occurrence expands into one bound ? per element) are declared
    ' by wrapping the definition in JaV3ArrayParams(def, Array("ids")) - see
    ' getUsersByIdsV3.
    Set queries3 = Server.CreateObject("Scripting.Dictionary")

    ' Read query without filters: GET ?name=getUserV3&params={"id":7}
    queries3.Add "getUserV3", JaV3QueryDef( _
        "read", "main", _
        "SELECT id, name, age FROM users WHERE id = :id", _
        Array("id"), Empty)

    ' Read query with an array parameter: the client sends
    ' params={"ids":[1,2]} and :ids expands into one bound ? per element.
    queries3.Add "getUsersByIdsV3", JaV3ArrayParams(JaV3QueryDef( _
        "read", "main", _
        "SELECT id, name, age FROM users WHERE id IN (:ids)", _
        Array("ids"), Empty), Array("ids"))

    ' Write query with an array parameter: params={"ids":[1,2]}.
    queries3.Add "deactivateUsersV3", JaV3ArrayParams(JaV3QueryDef( _
        "write", "main", _
        "UPDATE users SET age = 0 WHERE id IN (:ids)", _
        Array("ids"), Empty), Array("ids"))

    ' Read query with filters and paging:
    ' GET ?name=listUsersV3&params={"status":"active"}&filter=[{"column":"age","op":"gte","value":18}]&page=1&size=20
    queries3.Add "listUsersV3", JaV3QueryDef( _
        "read", "main", _
        "SELECT id, name, age, status FROM users WHERE status = :status AND {filters}", _
        Array("status"), Array("name", "age", "created_at"))

    ' Read query with keyset (cursor) paging (contract B.6): the client sends
    ' after= for the first page and after=<page.next> for later pages; the
    ' columns must be NOT NULL and together unique (here created_at, then
    ' the primary key id).
    queries3.Add "listUsersKeysetV3", JaV3Keyset(JaV3QueryDef( _
        "read", "main", _
        "SELECT id, name, age, created_at FROM users WHERE {filters}", _
        Array(), Array("id", "name", "age", "status", "created_at")), _
        Array(JaV3KeysetColumn("created_at", "desc"), JaV3KeysetColumn("id", "desc")))

    ' Write query: POST {"name":"updateUserV3","params":{"name":"Grace","id":7}}
    queries3.Add "updateUserV3", JaV3QueryDef( _
        "write", "main", _
        "UPDATE users SET name = :name WHERE id = :id", _
        Array("name", "id"), Empty)

    ' Write query that inserts and reports insertId.
    queries3.Add "insertUserV3", JaV3QueryDef( _
        "write", "main", _
        "INSERT INTO users (name, age) VALUES (:name, :age)", _
        Array("name", "age"), Empty)

    ' Read whose owner id comes only from the auth hook: JaV3ServerParams
    ' declares the server parameters; the client sends no userId, and the hook
    ' supplies it via JaAuthAllowWithParams.
    queries3.Add "getOwnUserV3", JaV3ServerParams(JaV3QueryDef( _
        "read", "main", _
        "SELECT id, name, age FROM users WHERE id = :userId AND {filters}", _
        Array(), Empty), Array("userId"))

    cfg.Add "queries", queries3

    ' Uploads: the policy lives here; client claims are ignored.
    Set uploads = Server.CreateObject("Scripting.Dictionary")

    ' folder name the client sends => server directory (+ optional public url).
    ' Keep dir outside the web root, or disable script execution in it.
    Set folders = Server.CreateObject("Scripting.Dictionary")
    Set docFolder = Server.CreateObject("Scripting.Dictionary")
    docFolder.Add "dir", "C:\inetpub\storage\uploads\doc"
    docFolder.Add "url", "/storage/uploads/doc"
    folders.Add "doc", docFolder
    uploads.Add "folders", folders

    ' type hint used when the client sends no type
    uploads.Add "default_type", "document"

    ' rule groups keyed by the client type hint
    Set types = Server.CreateObject("Scripting.Dictionary")

    Set imageType = Server.CreateObject("Scripting.Dictionary")
    imageType.Add "extensions", Array("jpg", "jpeg", "png", "gif", "webp")
    imageType.Add "mime_types", Array("image/jpeg", "image/png", "image/gif", "image/webp")
    imageType.Add "max_size", 10485760
    imageType.Add "max_width", 4000
    imageType.Add "max_height", 4000
    types.Add "image", imageType

    Set docType = Server.CreateObject("Scripting.Dictionary")
    docType.Add "extensions", Array("pdf", "txt", "csv")
    docType.Add "mime_types", Array("application/pdf", "text/plain", "text/csv")
    docType.Add "max_size", 20971520
    types.Add "document", docType

    uploads.Add "types", types

    ' Upload tracking for v3 (contract B.9): opt-in. The site creates the
    ' table in the named connection's database; a successful v3 upload then
    ' inserts its row (path, unclaimed, now) before answering 201, the
    ' response gains a "path" field ("<folder>/<file>") a later write/batch
    ' claims with its top-level "uploads" array, and each v3 upload
    ' opportunistically sweeps unclaimed files older than the TTL (sweep
    ' interval and per-sweep bound are fixed by the contract). Without these
    ' entries nothing changes: no "path" field, and a write carrying
    ' "uploads" is refused with 400.
    '     CREATE TABLE ja_uploads (
    '       path NVARCHAR(512) NOT NULL PRIMARY KEY,
    '       claimed BIT NOT NULL DEFAULT 0,
    '       created_at VARCHAR(19) NOT NULL
    '     );
    ' created_at is "YYYY-MM-DD HH:MM:SS" LOCAL server time (Classic ASP has
    ' no reliable UTC clock; the sweep compares against the same clock).
    '     uploads.Add "tracking_connection", "main"
    '     uploads.Add "tracking_table", "ja_uploads"
    '     uploads.Add "tracking_ttl_hours", 24
    cfg.Add "uploads", uploads

    Set JaConfig = cfg
End Function

' v2 query definition.
Function JaQueryDef(sql, isWrite, isCustom, filterColumns)
    Dim q
    Set q = Server.CreateObject("Scripting.Dictionary")
    q.Add "sql", sql
    q.Add "write", isWrite
    q.Add "custom", isCustom
    q.Add "filters", filterColumns
    Set JaQueryDef = q
End Function

' v3 query definition (docs/backend-contract.md B.3).
Function JaV3QueryDef(kind, connection, sql, params, filterColumns)
    Dim q
    Set q = Server.CreateObject("Scripting.Dictionary")
    q.Add "kind", kind
    q.Add "connection", connection
    q.Add "sql", sql
    q.Add "params", params
    q.Add "filters", filterColumns
    q.Add "array_params", Empty
    q.Add "server_params", Empty
    Set JaV3QueryDef = q
End Function

' A v3 named connection with its idempotency table (contract B.2.4):
' JaV3ConnectionDef(connStr, table) returns a Dictionary the connections map
' accepts beside a plain connection string, which keeps working unchanged:
'   connections.Add "main", JaV3ConnectionDef("Provider=...", "ja_idempotency_keys")
' The table is created by the site (see the CREATE TABLE example above); a
' v3 query may instead carry its own "idempotency_table" entry.
Function JaV3ConnectionDef(connectionString, idempotencyTable)
    Dim c
    Set c = Server.CreateObject("Scripting.Dictionary")
    c.Add "connection_string", CStr(connectionString)
    c.Add "idempotency_table", CStr(idempotencyTable)
    Set JaV3ConnectionDef = c
End Function

' Declares the array parameters of a v3 query (contract B.4): names from the
' query's params that the client sends as a JSON array of scalars. Each :name
' occurrence in the SQL expands into one bound ? per element, for reads and
' writes and when the name appears twice. Chains onto a JaV3QueryDef result
' and returns it, so existing five-argument JaV3QueryDef calls keep working
' unchanged:
'   queries.Add "getUsersByIdsV3", JaV3ArrayParams(JaV3QueryDef(...), Array("ids"))
' An empty list, more than filters.max_in_values elements, a non-scalar
' element, a scalar sent here, or an array sent for a scalar parameter is
' refused with 400 bad_request; server parameters stay scalar.
Function JaV3ArrayParams(queryDef, arrayParams)
    If JaIsDict(queryDef) Then
        If queryDef.Exists("array_params") Then queryDef.Remove "array_params"
        queryDef.Add "array_params", arrayParams
    End If
    Set JaV3ArrayParams = queryDef
End Function

' Declares the server parameters of a v3 query (contract B.4): names whose
' values come only from the auth hook (JaAuthAllowWithParams), never from the
' client. Chains onto a JaV3QueryDef result and returns it, so existing
' five-argument JaV3QueryDef calls keep working unchanged:
'   queries.Add "getOwnUserV3", JaV3ServerParams(JaV3QueryDef(...), Array("userId"))
' Declares the per-statement time limit of a v3 query in whole seconds
' (contract B.3.1): the limit is applied as Command.CommandTimeout on every
' statement the query runs (a paged read's COUNT and page query each get it;
' every batch step gets its own query's limit). Chains onto a JaV3QueryDef
' result and returns it, so existing five-argument JaV3QueryDef calls keep
' working unchanged:
'   queries.Add "listUsersV3", JaV3QueryTimeout(JaV3QueryDef(...), 10)
' Unset means the config's top-level "query_timeout" default applies, and
' both unset means no limit. A statement stopped by the limit answers
' 504 timeout where ADO reports it distinguishably (else 500).
Function JaV3QueryTimeout(queryDef, timeoutSeconds)
    If JaIsDict(queryDef) Then
        If queryDef.Exists("timeout") Then queryDef.Remove "timeout"
        queryDef.Add "timeout", timeoutSeconds
    End If
    Set JaV3QueryTimeout = queryDef
End Function

Function JaV3ServerParams(queryDef, serverParams)
    If JaIsDict(queryDef) Then
        If queryDef.Exists("server_params") Then queryDef.Remove "server_params"
        queryDef.Add "server_params", serverParams
    End If
    Set JaV3ServerParams = queryDef
End Function

' One keyset column (contract B.6): a { column, order } Dictionary where
' order is "asc" or "desc", for JaV3Keyset below.
Function JaV3KeysetColumn(column, orderValue)
    Dim c
    Set c = Server.CreateObject("Scripting.Dictionary")
    c.Add "column", CStr(column)
    c.Add "order", CStr(orderValue)
    Set JaV3KeysetColumn = c
End Function

' Declares the keyset (cursor) paging columns of a v3 read (contract B.6):
' an ordered list of 1 to 3 JaV3KeysetColumn entries. The client selects
' keyset paging with `after` (empty for the first page, then the page.next
' cursor). The columns MUST be NOT NULL and together identify a row
' uniquely — end with a unique key (for example the primary key). Chains
' onto a JaV3QueryDef result and returns it, so existing five-argument
' JaV3QueryDef calls keep working unchanged:
'   queries.Add "listUsersKeyset", JaV3Keyset(JaV3QueryDef(...), _
'       Array(JaV3KeysetColumn("created_at", "desc"), JaV3KeysetColumn("id", "desc")))
Function JaV3Keyset(queryDef, keysetColumns)
    If JaIsDict(queryDef) Then
        If queryDef.Exists("keyset") Then queryDef.Remove "keyset"
        queryDef.Add "keyset", keysetColumns
    End If
    Set JaV3Keyset = queryDef
End Function

' Example auth hook. Copy into config.asp and set auth("enabled") = True when
' you wire it up. It receives a Dictionary context.
'
' Function JaAuthAllow(context)
'     Dim allowedOrigins, origin, referer, parts, scheme, hostName, port
'     JaAuthAllow = False
'
'     ' Require a signed-in session.
'     If IsEmpty(Session("user")) Then Exit Function
'     If Session("user") = "" Then
'         ' v3 distinguishes "no identity" (401) from "denied" (403):
'         ' return Null when the request is anonymous.
'         JaAuthAllow = Null
'         Exit Function
'     End If
'
'     ' Reads: allow any signed-in user (tighten as needed).
'     If Not context("is_write") Then
'         JaAuthAllow = True
'         Exit Function
'     End If
'
'     ' Writes: same-origin check. Compare the exact origin (scheme + host +
'     ' port), never a prefix. A prefix check would let
'     ' https://your-site.example.evil.com through.
'     allowedOrigins = Array("https://your-site.example")
'
'     origin = ""
'     If context("headers").Exists("Origin") Then origin = CStr(context("headers")("Origin"))
'
'     If origin = "" Then
'         referer = ""
'         If context("headers").Exists("Referer") Then referer = CStr(context("headers")("Referer"))
'         origin = JaOriginFromUrl(referer) ' see inc/ja_http.asp
'     End If
'
'     If origin = "" Then Exit Function ' No Origin and no Referer: refuse the write.
'     JaAuthAllow = JaArrayContains(allowedOrigins, origin)
' End Function
%>
