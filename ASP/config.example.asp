<%
' JsonAdapter Classic ASP adapter configuration.
'
' Copy this file to config.asp (keep it private) and adjust it. Setup and the
' auth hook are described in README.md; the full contract lives in
' ../docs/backend-contract.md.
'
' This adapter is UNVERIFIED: Classic ASP cannot run in GitHub Actions, so it
' has not been executed in CI. Review and test it in your IIS environment.

Function JaConfig()
    Dim cfg, auth, paging, filters, hosts, mainHost, mainQueries, uploads, folders, docFolder, types, imageType, docType

    Set cfg = Server.CreateObject("Scripting.Dictionary")

    ' true adds a "detail" field to error responses so setup problems are
    ' visible. Development only: production keeps details in the log.
    cfg.Add "debug", False

    ' Absolute path to a log file, or "" to use Server.MapPath("ja_adapter.log").
    cfg.Add "log", ""

    ' Host used when a request carries no ja_host (1.x pages never sent it).
    cfg.Add "default_host", "main"

    ' Authentication hook the integrating site implements. It receives a
    ' Dictionary with: method, is_write, server (Request.ServerVariables),
    ' headers (Dictionary). Return True to allow the request.
    '
    ' While "enabled" is False the adapter refuses every write and every
    ' upload; reads still run, unauthenticated - configure the hook if a query
    ' must not be exposed to anonymous users. When enabled, the hook also
    ' guards reads.
    Set auth = Server.CreateObject("Scripting.Dictionary")
    auth.Add "enabled", False
    cfg.Add "auth", auth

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

    ' Databases and their allowlisted queries. SQL uses ? placeholders;
    ' every value is bound through ADODB.Command Parameters, never concatenated.
    ' A query that accepts dynamic conditions contains the {filters} marker
    ' exactly once - filters sent to a query without the marker are refused.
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
    cfg.Add "uploads", uploads

    Set JaConfig = cfg
End Function

Function JaQueryDef(sql, isWrite, isCustom, filterColumns)
    Dim q
    Set q = Server.CreateObject("Scripting.Dictionary")
    q.Add "sql", sql
    q.Add "write", isWrite
    q.Add "custom", isCustom
    q.Add "filters", filterColumns
    Set JaQueryDef = q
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
'     If Session("user") = "" Then Exit Function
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
