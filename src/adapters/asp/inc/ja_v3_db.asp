<%
' v3 query engine for the Classic ASP adapter: named-parameter binding,
' canonical filter operators, strict paging, and the v3 success/problem shapes.
' Contract: docs/backend-contract.md Part B (B.3-B.7).

Const JA_V3_MAX_PAGE = 10000

' Resolves a configured v3 query definition by name. v3 definitions live in
' config("queries") as Dictionaries created by JaV3QueryDef, plus any the
' shared query manifest declared (contract B.3.2), merged into that same
' Dictionary by JaV3LoadManifest — inline definitions keep their slot, so
' a name declared in both places resolves to the inline one HERE and the
' duplicate refusal lives in JaV3ManifestDuplicate (the engines ask it
' right after the lookup). Returns Nothing when the name is unknown.
Function JaV3FindQuery(config, name)
    Dim queries
    Set JaV3FindQuery = Nothing
    If CStr(name) = "" Then Exit Function
    JaV3LoadManifest config
    If Not config.Exists("queries") Then Exit Function
    Set queries = config("queries")
    If queries.Exists(CStr(name)) Then
        Set JaV3FindQuery = queries(CStr(name))
    End If
End Function

' The per-request manifest state lives on the request's own config
' Dictionary under these keys (never in Application state, which cannot
' hold objects at all — see JaV3LoadManifest):
'   "__manifest_broken": True/False, set by the loader every request.
'   "__manifest_duplicates": a Dictionary name -> True (plus "__count"),
'     set by the loader every request.
'   "__manifest_merged": a Dictionary name -> True of the manifest names
'     this loader already merged into config("queries") on this config.
'     The loader runs more than once per request (FindQuery, the config
'     check, keyset resolution), and the merged entries it added look
'     "inline" on re-entry — without this record every manifest query
'     would read as a duplicate from the second load on.
' JaV3FindQuery runs the loader before a lookup, and the engines ask
' JaV3ManifestDuplicate right after it, so both keys are present by the
' time either is read; the Exists tests below keep a config that never
' ran the loader (a direct check call) safe.
'
' True when the shared manifest (contract B.3.2) could not be read or
' parsed: the configuration check reports it, manifest queries stay
' unavailable, and inline ones keep serving.
Function JaV3ManifestBroken(config)
    Dim flagValue
    JaV3ManifestBroken = False
    If config Is Nothing Then Exit Function
    If Not IsObject(config) Then Exit Function
    If Not config.Exists("__manifest_broken") Then Exit Function
    flagValue = config("__manifest_broken")
    If flagValue = True Then JaV3ManifestBroken = True
End Function

' True when name is declared both inline and in the manifest (contract
' B.3.2): the configuration check reports it and a request for it answers
' 500. The duplicates set lives on this request's config (see above);
' reading a missing part of it must never create a key, so Exists comes
' first and the membership test is nested (VBScript And does not
' short-circuit).
Function JaV3ManifestDuplicate(config, name)
    Dim dups
    JaV3ManifestDuplicate = False
    If config Is Nothing Then Exit Function
    If Not IsObject(config) Then Exit Function
    If Not config.Exists("__manifest_duplicates") Then Exit Function
    JaAssign dups, config("__manifest_duplicates")
    If JaIsDict(dups) Then
        If dups.Exists(CStr(name)) Then
            JaV3ManifestDuplicate = True
        End If
    End If
End Function

' Loads the shared query manifest (contract B.3.2) into this request's
' config. Application state cannot hold objects on IIS (ASP 0197:
' apartment-threaded objects such as Scripting.Dictionary are refused,
' and a plain assignment without Set would evaluate the default
' property), so only plain values are cached there:
'   "ja_v3_manifest_text": the manifest's raw JSON text (String)
'   "ja_v3_manifest_path": the resolved file path it was read from
'   "ja_v3_manifest_mtime": its DateLastModified when read (Date)
' Each request stats the configured file (one FileSystemObject
' DateLastModified call): only when the path or mtime differs from the
' cache is the file re-read, and Application.Lock is taken only to
' replace the cached text. The text is parsed fresh into this request's
' own Dictionaries every request, the merge is computed per request,
' and the duplicate/broken state is kept on this request's config
' ("__manifest_duplicates" / "__manifest_broken"). Editing the
' manifest therefore takes effect on the next request, with no
' application recycle. A manifest-only name joins config("queries") as
' a Dictionary in exactly the shape JaV3QueryDef builds; a name also
' declared inline keeps the inline definition and is recorded as a
' duplicate. A missing or unparsable manifest sets the broken flag
' and merges nothing — inline queries keep serving. config(
' "query_manifest") names the file (a filesystem path; a relative path
' resolves under the web root through Server.MapPath). This is the
' single reading of the file: JaJsonParse does the JSON, and every
' field of the wrong shape reads as its absent default (a non-array
' list as Empty, a fractional timeout through JaV3TimeoutValue's
' whole-seconds rule), so the ordinary per-query rules report it and a
' request answers its existing 500. The optional param_types/row type
' hints are generator-only and ignored.
Sub JaV3LoadManifest(config)
    Dim pathValue, fullPath, textValue, cachedPath, cachedMtime
    Dim freshText, root, queriesObj, manifestQueries, inlineQueries
    Dim broken, merged, mergedNow, dups, entry, inlineName, manifestName
    Dim fileMtime, haveMtime, pathChanged, mtimeChanged, statOk
    If config Is Nothing Then Exit Sub
    If Not IsObject(config) Then Exit Sub

    pathValue = ""
    If config.Exists("query_manifest") Then
        pathValue = Trim(CStr(JaDictGet(config, "query_manifest", "")))
    End If

    ' Nothing configured: clear this request's manifest state (config
    ' may be a cached Application config in some hosts) and serve
    ' inline queries exactly as before.
    If pathValue = "" Then
        JaV3SetManifestState config, False, False
        Exit Sub
    End If
    fullPath = JaV3ManifestResolvedPath(pathValue)

    ' Stat the file (cheap, per request): its DateLastModified decides
    ' whether the cached text is still current. A file that cannot be
    ' statted counts as changed, so the read below reports it broken.
    haveMtime = False
    fileMtime = Empty
    statOk = JaV3ManifestFileMtime(fullPath, fileMtime)
    If statOk Then haveMtime = True

    ' Read the cached plain values (never objects). A missing key
    ' reads as Empty through the guarded reads below.
    On Error Resume Next
    JaAssign cachedPath, Application("ja_v3_manifest_path")
    If Err.Number <> 0 Then Err.Clear
    JaAssign cachedMtime, Application("ja_v3_manifest_mtime")
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0

    pathChanged = True
    If Not IsEmpty(cachedPath) Then
        If CStr(cachedPath) = fullPath Then pathChanged = False
    End If
    mtimeChanged = True
    If haveMtime Then
        If JaV3ManifestMtimesEqual(fileMtime, cachedMtime) Then mtimeChanged = False
    End If

    ' Fresh text: the cached text when path and mtime are unchanged,
    ' else a re-read. The lock is taken only to replace the cache.
    textValue = ""
    freshText = False
    If pathChanged Or mtimeChanged Then
        textValue = JaV3ReadManifestText(fullPath)
        freshText = True
    Else
        On Error Resume Next
        JaAssign textValue, Application("ja_v3_manifest_text")
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        If IsEmpty(textValue) Then
            ' The cache vanished between the stat and the read (another
            ' recycle): fall back to reading the file now.
            textValue = JaV3ReadManifestText(fullPath)
            freshText = True
        End If
    End If
    If freshText Then
        On Error Resume Next
        Application.Lock
        If Err.Number <> 0 Then
            Err.Clear
        Else
            Application("ja_v3_manifest_text") = CStr(textValue)
            If Err.Number <> 0 Then Err.Clear
            Application("ja_v3_manifest_path") = CStr(fullPath)
            If Err.Number <> 0 Then Err.Clear
            If haveMtime Then
                Application("ja_v3_manifest_mtime") = CDate(fileMtime)
            Else
                Application("ja_v3_manifest_mtime") = ""
            End If
            If Err.Number <> 0 Then Err.Clear
            Application.Unlock
            If Err.Number <> 0 Then Err.Clear
        End If
        On Error GoTo 0
    End If

    ' Parse this request's own Dictionaries from the (cached) text.
    broken = False
    Set manifestQueries = Server.CreateObject("Scripting.Dictionary")
    Set root = Nothing
    If textValue = "" Or IsEmpty(textValue) Then
        broken = True
    Else
        On Error Resume Next
        JaAssign root, JaJsonParse(CStr(textValue))
        If Err.Number <> 0 Then
            Err.Clear
            broken = True
        End If
        On Error GoTo 0
        If Not broken Then
            If Not JaIsDict(root) Then
                broken = True
            Else
                If Not root.Exists("queries") Then
                    broken = True
                End If
            End If
        End If
        If Not broken Then
            JaAssign queriesObj, JaDictGet(root, "queries", Nothing)
            If JaIsDict(queriesObj) Then
                Set manifestQueries = queriesObj
            Else
                broken = True
            End If
        End If
    End If
    If broken Then manifestQueries.RemoveAll

    ' Build this request's merge: inline definitions keep their slot;
    ' a manifest-only name joins; a name in both is a duplicate. Names
    ' an earlier load on this same config already merged from the
    ' manifest ("__manifest_merged") are manifest names, not inline
    ' ones, however this load is reached.
    Dim mergedBefore
    Set mergedBefore = Server.CreateObject("Scripting.Dictionary")
    If config.Exists("__manifest_merged") Then
        JaAssign mergedBefore, config("__manifest_merged")
        If Not JaIsDict(mergedBefore) Then
            Set mergedBefore = Server.CreateObject("Scripting.Dictionary")
        End If
    End If
    Set inlineQueries = Server.CreateObject("Scripting.Dictionary")
    If config.Exists("queries") Then
        Set inlineQueries = config("queries")
    End If
    Set merged = Server.CreateObject("Scripting.Dictionary")
    For Each inlineName In inlineQueries.Keys
        If Not mergedBefore.Exists(CStr(inlineName)) Then
            JaDictSet merged, CStr(inlineName), inlineQueries(inlineName)
        End If
    Next
    Set dups = Server.CreateObject("Scripting.Dictionary")
    dups.Add "__count", 0
    Set mergedNow = Server.CreateObject("Scripting.Dictionary")
    mergedNow.Add "__count", 0
    For Each manifestName In manifestQueries.Keys
        If merged.Exists(CStr(manifestName)) Then
            dups.Add CStr(manifestName), True
            dups("__count") = CLng(dups("__count")) + 1
        Else
            JaAssign entry, manifestQueries(manifestName)
            JaDictSet merged, CStr(manifestName), JaV3ManifestQueryDef(entry)
            JaDictSet mergedNow, CStr(manifestName), True
        End If
    Next

    ' Replay the merge into this request's config and restate the
    ' per-request manifest state on the config itself.
    If Not config.Exists("queries") Then
        config.Add "queries", Server.CreateObject("Scripting.Dictionary")
    End If
    Dim queries
    Set queries = config("queries")
    For Each inlineName In merged.Keys
        If Not queries.Exists(CStr(inlineName)) Then
            JaAssign entry, merged(inlineName)
            JaDictSet queries, CStr(inlineName), entry
        End If
    Next
    JaV3SetManifestDuplicates config, dups
    JaV3SetManifestState config, broken, True
    If config.Exists("__manifest_merged") Then config.Remove "__manifest_merged"
    JaDictSet config, "__manifest_merged", mergedNow
End Sub

' Resolves a manifest path to the file it names: a rooted (drive or
' UNC) path reads as written; any other path resolves under the web
' root through Server.MapPath (the same place config.asp lives).
Function JaV3ManifestResolvedPath(pathValue)
    Dim fullPath
    fullPath = CStr(pathValue)
    On Error Resume Next
    If InStr(2, pathValue, ":") = 0 Then
        If Left(pathValue, 1) <> "\" Then
            If Left(pathValue, 1) <> "/" Then
                fullPath = Server.MapPath(pathValue)
            End If
        End If
    End If
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0
    JaV3ManifestResolvedPath = CStr(fullPath)
End Function

' The manifest file's DateLastModified through one FileSystemObject
' call, into mtimeOut (a Date). False when the file cannot be statted
' (missing, unreadable): the caller treats that as changed and reports
' the manifest broken when the read below also fails.
Function JaV3ManifestFileMtime(fullPath, ByRef mtimeOut)
    Dim fso, folder, file
    JaV3ManifestFileMtime = False
    mtimeOut = Empty
    On Error Resume Next
    Set fso = Server.CreateObject("Scripting.FileSystemObject")
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    Set file = fso.GetFile(CStr(fullPath))
    If Err.Number <> 0 Then
        Err.Clear
        Set fso = Nothing
        On Error GoTo 0
        Exit Function
    End If
    mtimeOut = file.DateLastModified
    If Err.Number <> 0 Then
        Err.Clear
        Set file = Nothing
        Set fso = Nothing
        On Error GoTo 0
        Exit Function
    End If
    Set file = Nothing
    Set fso = Nothing
    On Error GoTo 0
    JaV3ManifestFileMtime = True
End Function

' True only when both values convert to a Date and are equal. The
' conversion happens in its own Resume Next block and the result is
' assigned after it is cleared, never in an If condition: an error
' inside `If CDate(a) = CDate(b) Then` runs the Then branch, so an
' unconvertible cached mtime ("") read as "unchanged" and a manifest
' that appeared later was never picked up until recycle.
Function JaV3ManifestMtimesEqual(fileMtime, cachedMtime)
    Dim leftDate, rightDate
    JaV3ManifestMtimesEqual = False
    If IsEmpty(fileMtime) Then Exit Function
    If IsEmpty(cachedMtime) Then Exit Function
    If IsNull(fileMtime) Then Exit Function
    If IsNull(cachedMtime) Then Exit Function
    On Error Resume Next
    leftDate = CDate(fileMtime)
    If Err.Number <> 0 Then Err.Clear
    rightDate = CDate(cachedMtime)
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0
    If VarType(leftDate) = vbDate Then
        If VarType(rightDate) = vbDate Then
            If leftDate = rightDate Then JaV3ManifestMtimesEqual = True
        End If
    End If
End Function

' Records this request's broken flag on its config (config state, never
' Application state). When hasValue is False the flag is cleared (no
' manifest configured); otherwise present is stored as a plain Boolean.
Sub JaV3SetManifestState(config, present, hasValue)
    If config Is Nothing Then Exit Sub
    If Not IsObject(config) Then Exit Sub
    If config.Exists("__manifest_broken") Then config.Remove "__manifest_broken"
    If hasValue Then
        If present Then
            config.Add "__manifest_broken", True
        Else
            config.Add "__manifest_broken", False
        End If
    End If
End Sub

' Records this request's duplicate-name set on its config. The set is a
' Dictionary (name -> True, plus "__count"), held on the request's own
' config only — Application state never carries it.
Sub JaV3SetManifestDuplicates(config, dups)
    If config Is Nothing Then Exit Sub
    If Not IsObject(config) Then Exit Sub
    If config.Exists("__manifest_duplicates") Then config.Remove "__manifest_duplicates"
    JaDictSet config, "__manifest_duplicates", dups
End Sub

' Reads a manifest file's text (the caller passes the resolved path;
' a relative path still resolves here so a direct call behaves the
' same). "" when the file cannot be read.
Function JaV3ReadManifestText(pathValue)
    Dim fullPath, stm, textValue
    JaV3ReadManifestText = ""
    On Error Resume Next
    fullPath = pathValue
    ' A rooted path reads as written; a relative one resolves under the
    ' web root (Server.MapPath), the same place config.asp itself lives.
    If InStr(2, pathValue, ":") = 0 Then
        If Left(pathValue, 1) <> "\" Then
            If Left(pathValue, 1) <> "/" Then
                fullPath = Server.MapPath(pathValue)
            End If
        End If
    End If
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    On Error Resume Next
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3 ' adModeReadWrite
    stm.Type = 2 ' adTypeText
    stm.Charset = "utf-8"
    stm.Open
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    stm.LoadFromFile fullPath
    If Err.Number <> 0 Then
        Err.Clear
        stm.Close
        On Error GoTo 0
        Exit Function
    End If
    textValue = stm.ReadText
    stm.Close
    Set stm = Nothing
    On Error GoTo 0
    JaV3ReadManifestText = CStr(textValue)
End Function

' One manifest query definition as a Dictionary in exactly the shape
' JaV3QueryDef/JaV3ArrayParams/JaV3ServerParams/JaV3Keyset/
' JaV3QueryTimeout build, so the engines read manifest and inline
' definitions identically. A definition that is not an object reads as
' every field absent (kind/sql/connection empty): the check reports it
' and a request answers the existing 500 for an invalid kind, never a
' guess. A field of the wrong shape reads as its absent default.
Function JaV3ManifestQueryDef(entry)
    Dim q
    Set q = Server.CreateObject("Scripting.Dictionary")
    q.Add "kind", ""
    q.Add "connection", ""
    q.Add "sql", ""
    q.Add "params", Empty
    q.Add "filters", Empty
    q.Add "array_params", Empty
    q.Add "server_params", Empty
    If JaIsDict(entry) Then
        JaDictSet q, "kind", CStr(JaDictGet(entry, "kind", ""))
        JaDictSet q, "connection", CStr(JaDictGet(entry, "connection", ""))
        JaDictSet q, "sql", CStr(JaDictGet(entry, "sql", ""))
        JaDictSet q, "params", JaV3ManifestStringList(JaDictGet(entry, "params", Empty))
        JaDictSet q, "filters", JaV3ManifestStringList(JaDictGet(entry, "filters", Empty))
        JaDictSet q, "array_params", JaV3ManifestStringList(JaDictGet(entry, "array_params", Empty))
        JaDictSet q, "server_params", JaV3ManifestStringList(JaDictGet(entry, "server_params", Empty))
        If entry.Exists("keyset") Then
            JaDictSet q, "keyset", JaV3ManifestKeyset(JaDictGet(entry, "keyset", Empty))
        End If
        If entry.Exists("timeout") Then
            JaDictSet q, "timeout", JaDictGet(entry, "timeout", Empty)
        End If
        ' connection_string is never read from the manifest: connections
        ' are named there, never secret-bearing (contract B.3.2).
    End If
    Set JaV3ManifestQueryDef = q
End Function

' A manifest string list as a VBScript array (Empty when the value is
' not an array — JaJsonParse reads JSON arrays as zero-based arrays,
' exactly the shape the inline helpers take).
Function JaV3ManifestStringList(value)
    Dim items(), i, count
    If Not IsArray(value) Then
        JaV3ManifestStringList = Empty
        Exit Function
    End If
    count = 0
    For i = LBound(value) To UBound(value)
        ReDim Preserve items(count)
        items(count) = CStr(value(i))
        count = count + 1
    Next
    ' An empty list must return a dimensioned empty array: an
    ' un-dimensioned dynamic array throws on UBound (Err 9), which is
    ' how "params": [] broke the configuration check on listUsers.
    If count = 0 Then
        JaV3ManifestStringList = Array()
    Else
        JaV3ManifestStringList = items
    End If
End Function

' A manifest keyset declaration as JaV3Keyset builds it: an array of
' {column, order} Dictionaries (JaV3KeysetColumn's shape). A non-array
' (or a non-object entry) reads as its broken shape — an empty array or
' an empty entry — so the check reports it and a keyset read refuses
' with its existing broken-keyset 500.
Function JaV3ManifestKeyset(value)
    Dim items(), i, count, entry, col
    If Not IsArray(value) Then
        JaV3ManifestKeyset = Array()
        Exit Function
    End If
    count = 0
    For i = LBound(value) To UBound(value)
        JaAssign entry, value(i)
        ReDim Preserve items(count)
        Set col = Server.CreateObject("Scripting.Dictionary")
        col.Add "column", ""
        col.Add "order", ""
        If JaIsDict(entry) Then
            JaDictSet col, "column", CStr(JaDictGet(entry, "column", ""))
            JaDictSet col, "order", CStr(JaDictGet(entry, "order", ""))
        End If
        JaAssign items(count), col
        count = count + 1
    Next
    If count = 0 Then
        JaV3ManifestKeyset = Array()
    Else
        JaV3ManifestKeyset = items
    End If
End Function

' Resolves the connection string a v3 query declares: the query may carry
' "connection_string" directly, or "connection" naming an entry in
' config("connections") — either a plain connection string or a
' JaV3ConnectionDef Dictionary { connection_string, idempotency_table }.
Function JaV3ConnectionString(config, queryDef)
    Dim connStr, connections, key, entry
    connStr = CStr(JaDictGet(queryDef, "connection_string", ""))
    If connStr <> "" Then
        JaV3ConnectionString = connStr
        Exit Function
    End If
    If config.Exists("connections") Then
        Set connections = config("connections")
        key = CStr(JaDictGet(queryDef, "connection", ""))
        If key <> "" Then
            If connections.Exists(key) Then
                JaAssign entry, connections(key)
                If JaIsDict(entry) Then
                    JaV3ConnectionString = CStr(JaDictGet(entry, "connection_string", ""))
                Else
                    JaV3ConnectionString = CStr(entry)
                End If
            End If
        End If
    End If
End Function

' Opens the connection a v3 query declares (see JaV3ConnectionString).
Function JaV3OpenConnection(config, queryDef)
    Dim connStr, conn
    connStr = JaV3ConnectionString(config, queryDef)
    If connStr = "" Then
        Err.Raise vbObjectError + 5401, "JaV3", "query has no connection configured"
    End If
    Set conn = Server.CreateObject("ADODB.Connection")
    conn.Open connStr
    Set JaV3OpenConnection = conn
End Function

' A configured time limit value as a positive whole-second Long, or 0 when
' unset/invalid (contract B.3.1). 0 means no limit; the configuration check
' reports an invalid configured value, the request path treats it as unset.
' Integers pass (CLng); a Double with a fractional part, a string or
' anything else is invalid (0). Booleans never count (CDbl(True) is -1, and
' CLng of a string reads digits the config never wrote).
Function JaV3TimeoutValue(value)
    Dim num
    JaV3TimeoutValue = 0
    If IsObject(value) Then Exit Function
    If IsNull(value) Then Exit Function
    If IsEmpty(value) Then Exit Function
    If VarType(value) = vbBoolean Then Exit Function
    On Error Resume Next
    If VarType(value) = vbString Then
        ' A string is never a configured limit: JaV3QueryTimeout takes the
        ' seconds as a number, so a string here is a config mistake.
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    num = CDbl(value)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    If num <> CLng(num) Then Exit Function
    If CLng(num) < 1 Then Exit Function
    JaV3TimeoutValue = CLng(num)
End Function

' The adapter-wide default time limit (contract B.3.1): the top-level
' config "query_timeout" entry (whole seconds), or 0 (unset) when absent
' or invalid.
Function JaV3DefaultTimeout(config)
    JaV3DefaultTimeout = 0
    If config Is Nothing Then Exit Function
    If Not config.Exists("query_timeout") Then Exit Function
    JaV3DefaultTimeout = JaV3TimeoutValue(config("query_timeout"))
End Function

' The effective per-statement time limit for one query (contract B.3.1).
' Named JaV3EffectiveTimeout, never JaV3QueryTimeout: config.asp defines
' the JaV3QueryTimeout(queryDef, seconds) builder helper, config.asp is
' included after this file, and VBScript keeps the last definition of a
' name — the builder shadowed this reader and every execution failed.
' the query's own "timeout" entry when it is a positive whole-second
' value, else the adapter-wide "query_timeout" default, else 0 (no limit).
Function JaV3EffectiveTimeout(config, queryDef)
    Dim own
    JaV3EffectiveTimeout = 0
    If queryDef Is Nothing Then Exit Function
    If queryDef.Exists("timeout") Then
        own = JaV3TimeoutValue(queryDef("timeout"))
        If own > 0 Then
            JaV3EffectiveTimeout = own
            Exit Function
        End If
    End If
    JaV3EffectiveTimeout = JaV3DefaultTimeout(config)
End Function

' Runs a v3 read (B.2.1) over GET. Returns the success body Dictionary, or a
' problem Dictionary (it carries a "status" key).
Function JaV3RunRead(config, name, paramsObj, filterObj, pageText, sizeText, totalText, hasAfter, afterText)
    Set JaV3RunRead = JaV3RunReadCore(config, name, paramsObj, filterObj, pageText, sizeText, totalText, "GET", "", hasAfter, afterText)
End Function

' The shared read core (B.2.1 GET and B.2.5 body read): the auth hook runs
' with the HTTP method the read arrived over, and a deferred shape error
' (from the body read's type checks) is refused right after the hook decides,
' before any parameter validation — exactly like the GET read's order.
Function JaV3RunReadCore(config, name, paramsObj, filterObj, pageText, sizeText, totalText, httpMethod, shapeError, hasAfter, afterText)
    Dim queryDef, authRes, sql, bindRes, filterRes, serverParams
    Dim pageApplied, sizeApplied, wantsPaging, wantTotal, totalValue
    Dim keysetColumns, sizeForKeyset

    Set queryDef = JaV3FindQuery(config, name)
    If queryDef Is Nothing Then
        Set JaV3RunReadCore = JaProblemBody(config, 404, "unknown_query", "Unknown query", "query " & CStr(name))
        Exit Function
    End If
    ' A name declared both inline and in the shared manifest is a
    ' configuration problem (contract B.3.2): 500, never a guess.
    If JaV3ManifestDuplicate(config, name) Then
        Set JaV3RunReadCore = JaProblemBody(config, 500, "server_error", "Server error", "query " & CStr(name) & " is declared both inline and in the query manifest")
        Exit Function
    End If
    If CStr(JaDictGet(queryDef, "kind", "")) <> "read" Then
        Set JaV3RunReadCore = JaProblemBody(config, 405, "wrong_method", "Wrong method", "query " & CStr(name) & " is not a read")
        Exit Function
    End If

    Set authRes = JaAuthCheckV3(config, httpMethod, "read", name)
    If Not authRes("ok") Then
        Set JaV3RunReadCore = JaProblemBody(config, authRes("status"), authRes("code"), authRes("title"), authRes("detail"))
        Exit Function
    End If

    ' A body read's shape/type refusal (B.2.5) lands here, after the hook
    ' decided and before parameter validation, like every other read refusal.
    If shapeError <> "" Then
        Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", shapeError)
        Exit Function
    End If

    Set serverParams = authRes("params")
    sql = JaRTrimSemicolon(CStr(JaDictGet(queryDef, "sql", "")))
    Set bindRes = JaV3BindParams(config, queryDef, paramsObj, sql, serverParams)
    If bindRes("status") <> 0 Then
        Set JaV3RunReadCore = JaProblemBody(config, bindRes("status"), bindRes("code"), bindRes("title"), bindRes("error"))
        Exit Function
    End If
    If bindRes("error") <> "" Then
        Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", bindRes("error"))
        Exit Function
    End If

    Set filterRes = JaV3BuildFilters(config, queryDef, filterObj)
    If filterRes("error") <> "" Then
        Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", filterRes("error"))
        Exit Function
    End If

    ' Keyset paging (contract B.6) is selected by the presence of `after`; it
    ' never mixes with page paging or a total, and it needs the query's
    ' declared keyset. wantsPaging (below) already refuses a bogus total
    ' inside its block, so the page/total exclusivity is checked here, right
    ' after the filters are built, before the paging block runs.
    If hasAfter Then
        If Trim(CStr(pageText)) <> "" Then
            Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "after cannot be combined with page")
            Exit Function
        End If
        If Trim(CStr(totalText)) <> "" Then
            Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "after cannot be combined with total")
            Exit Function
        End If
        If Not queryDef.Exists("keyset") Then
            Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "query " & CStr(name) & " does not declare a keyset")
            Exit Function
        End If
        keysetColumns = JaDictGet(queryDef, "keyset", Empty)
    End If

    ' Paging happens only when page is present (B.6).
    wantsPaging = (Trim(CStr(pageText)) <> "")
    pageApplied = 1
    sizeApplied = 0
    wantTotal = True
    totalValue = LCase(Trim(CStr(totalText)))
    ' total: "true" (the default) or "false", case-insensitive; any other
    ' value is refused (never guessed). Without page, total is ignored
    ' exactly as size is, so it is validated only inside the paging block.
    If wantsPaging Then
        If totalValue <> "" Then
            If totalValue = "true" Then
                wantTotal = True
            ElseIf totalValue = "false" Then
                wantTotal = False
            Else
                Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "total must be true or false")
                Exit Function
            End If
        End If
        Dim defaultSize, maxSize
        defaultSize = 20
        maxSize = 100
        If config.Exists("paging") Then
            If JaIsDict(config("paging")) Then
                defaultSize = JaIntParam(JaDictGet(config("paging"), "default_size", 20), 20)
                maxSize = JaIntParam(JaDictGet(config("paging"), "max_size", 100), 100)
            End If
        End If
        If defaultSize < 1 Then defaultSize = 1
        If maxSize < 1 Then maxSize = 1

        If Not JaV3StrictInt(pageText, pageApplied) Then
            Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "page must be an integer >= 1")
            Exit Function
        End If
        If pageApplied < 1 Then
            Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "page must be an integer >= 1")
            Exit Function
        End If
        ' The contract caps page at 10000 (the v2 bound).
        If pageApplied > JA_V3_MAX_PAGE Then pageApplied = JA_V3_MAX_PAGE
        If Trim(CStr(sizeText)) = "" Then
            sizeApplied = defaultSize
        Else
            If Not JaV3StrictInt(sizeText, sizeApplied) Then
                Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "size must be an integer >= 1")
                Exit Function
            End If
            If sizeApplied < 1 Then
                Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "size must be an integer >= 1")
                Exit Function
            End If
        End If
        If sizeApplied > maxSize Then sizeApplied = maxSize
    End If

    Dim conn, execRes
    On Error Resume Next
    Set conn = JaV3OpenConnection(config, queryDef)
    If Err.Number <> 0 Then
        Dim openErr
        openErr = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog config, "v3 read connection failed", openErr
        Set JaV3RunReadCore = JaProblemBody(config, 500, "server_error", "Server error", "database connection failed")
        Exit Function
    End If
    On Error GoTo 0

    If hasAfter Then
        ' Resolve and validate the declared keyset, then mint no cursor: a
        ' present-but-empty/Null `afterText` is the first page (no condition),
        ' a non-empty one is validated as a cursor before anything runs.
        Dim keysetRes, cursorRes, cursorDict
        Set keysetRes = JaV3KeysetColumnsOrError(queryDef)
        If keysetRes("error") <> "" Then
            JaLog config, "v3 keyset declaration broken", keysetRes("error")
            Set JaV3RunReadCore = JaProblemBody(config, 500, "server_error", "Server error", keysetRes("error"))
            Exit Function
        End If
        JaAssign keysetColumns, keysetRes("columns")
        sizeForKeyset = 20
        Dim keysetDefaultSize, keysetMaxSize
        keysetDefaultSize = 20
        keysetMaxSize = 100
        If config.Exists("paging") Then
            If JaIsDict(config("paging")) Then
                keysetDefaultSize = JaIntParam(JaDictGet(config("paging"), "default_size", 20), 20)
                keysetMaxSize = JaIntParam(JaDictGet(config("paging"), "max_size", 100), 100)
            End If
        End If
        If keysetDefaultSize < 1 Then keysetDefaultSize = 1
        If keysetMaxSize < 1 Then keysetMaxSize = 1
        If Trim(CStr(sizeText)) = "" Then
            sizeForKeyset = keysetDefaultSize
        Else
            If Not JaV3StrictInt(sizeText, sizeForKeyset) Then
                Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "size must be an integer >= 1")
                Exit Function
            End If
            If sizeForKeyset < 1 Then
                Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "size must be an integer >= 1")
                Exit Function
            End If
        End If
        If sizeForKeyset > keysetMaxSize Then sizeForKeyset = keysetMaxSize
        If Trim(CStr(afterText)) = "" Then
            Set cursorDict = Nothing
        Else
            Set cursorRes = JaV3CursorValues(CStr(afterText), UBound(keysetColumns) - LBound(keysetColumns) + 1)
            If Not cursorRes("ok") Then
                Set JaV3RunReadCore = JaProblemBody(config, 400, "bad_request", "Bad request", "after is not a valid cursor")
                Exit Function
            End If
            Set cursorDict = cursorRes("values")
        End If
        Set execRes = JaV3ExecuteKeyset(conn, sql, filterRes("fragment"), bindRes("bindings"), filterRes("values"), keysetColumns, cursorDict, sizeForKeyset, config, JaV3EffectiveTimeout(config, queryDef))
        conn.Close
        Set conn = Nothing
        If execRes("error") <> "" Then
            JaLog config, "v3 keyset read failed", execRes("error")
            If CInt(execRes("status")) = 504 Then
                Set JaV3RunReadCore = JaProblemBody(config, 504, "timeout", "Query timeout", execRes("error"))
            Else
                Set JaV3RunReadCore = JaProblemBody(config, CInt(execRes("status")), "server_error", "Server error", execRes("error"))
            End If
            Exit Function
        End If
        Set JaV3RunReadCore = execRes("body")
        Exit Function
    End If

    If wantsPaging Then
        Set execRes = JaV3ExecutePaged(conn, sql, filterRes("fragment"), bindRes("bindings"), filterRes("values"), pageApplied, sizeApplied, wantTotal, config, JaV3EffectiveTimeout(config, queryDef))
    Else
        Set execRes = JaV3ExecuteRead(conn, sql, filterRes("fragment"), bindRes("bindings"), filterRes("values"), JaV3EffectiveTimeout(config, queryDef))
    End If
    conn.Close
    Set conn = Nothing

    If execRes("error") <> "" Then
        JaLog config, "v3 read failed", execRes("error")
        If execRes.Exists("status") Then
            If CInt(execRes("status")) = 504 Then
                Set JaV3RunReadCore = JaProblemBody(config, 504, "timeout", "Query timeout", execRes("error"))
                Exit Function
            End If
        End If
        Set JaV3RunReadCore = JaProblemBody(config, 500, "server_error", "Server error", execRes("error"))
        Exit Function
    End If
    Set JaV3RunReadCore = execRes("body")
End Function

' True when a JSON value is an integer token (the ASP parser yields Long
' for in-range integers, Double for anything with a dot/exponent or out of
' range) — a body read's page/size must be one (B.2.5).
Function JaV3IsJsonInteger(value)
    Dim vt
    JaV3IsJsonInteger = False
    If IsObject(value) Then Exit Function
    If IsNull(value) Then Exit Function
    If IsArray(value) Then Exit Function
    vt = VarType(value)
    If vt = vbInteger Or vt = vbLong Or vt = vbByte Then
        JaV3IsJsonInteger = True
    End If
End Function

' POST body read (contract B.2.5): one read object with real JSON types,
' answered exactly like the same GET read, with the auth hook seeing method
' POST. Shape/type refusals are deferred into the core (after the hook
' decides); only a non-object entry or a missing name refuses here, before
' auth — like the GET dispatcher's name check. Returns the success body
' Dictionary, or a problem Dictionary (it carries a "status" key).
Function JaV3RunBodyRead(config, readObj)
    Dim nameValue, paramsObj, filterObj, pageText, sizeText, totalText, shapeError, k, v
    Dim hasAfter, afterText
    Set paramsObj = Server.CreateObject("Scripting.Dictionary")
    filterObj = Empty
    pageText = ""
    sizeText = ""
    totalText = ""
    shapeError = ""
    hasAfter = False
    afterText = ""

    If Not JaIsDict(readObj) Then
        Set JaV3RunBodyRead = JaProblemBody(config, 400, "bad_request", "Bad request", "read must be a JSON object")
        Exit Function
    End If

    ' Unknown fields inside a read entry are refused (B.2.5).
    For Each k In readObj.Keys
        If CStr(k) <> "name" Then
            If CStr(k) <> "params" Then
                If CStr(k) <> "filter" Then
                    If CStr(k) <> "page" Then
                        If CStr(k) <> "size" Then
                            If CStr(k) <> "total" Then
                                If CStr(k) <> "after" Then
                                    shapeError = "unknown read field " & CStr(k)
                                End If
                            End If
                        End If
                    End If
                End If
            End If
        End If
    Next

    If readObj.Exists("name") Then
        JaAssign v, readObj("name")
    Else
        v = Empty
    End If
    If IsObject(v) Then
        Set JaV3RunBodyRead = JaProblemBody(config, 400, "bad_request", "Bad request", "name is required")
        Exit Function
    End If
    If IsArray(v) Then
        Set JaV3RunBodyRead = JaProblemBody(config, 400, "bad_request", "Bad request", "name is required")
        Exit Function
    End If
    If VarType(v) <> vbString Then
        Set JaV3RunBodyRead = JaProblemBody(config, 400, "bad_request", "Bad request", "name is required")
        Exit Function
    End If
    nameValue = CStr(v)
    If nameValue = "" Then
        Set JaV3RunBodyRead = JaProblemBody(config, 400, "bad_request", "Bad request", "name is required")
        Exit Function
    End If

    If readObj.Exists("params") Then
        JaAssign v, readObj("params")
        If JaIsDict(v) Then
            Set paramsObj = v
        ElseIf shapeError = "" Then
            shapeError = "params must be a JSON object"
        End If
    End If
    If readObj.Exists("filter") Then
        JaAssign v, readObj("filter")
        If IsArray(v) Then
            filterObj = v
        ElseIf shapeError = "" Then
            shapeError = "filter must be a JSON array"
        End If
    End If

    ' Paging keeps its real JSON types (B.2.5): page/size are numbers and
    ' total is a boolean; refused values are deferred past the hook. Without
    ' page, size/total are ignored exactly as on GET — types included.
    If readObj.Exists("page") Then
        JaAssign v, readObj("page")
        If JaV3IsJsonInteger(v) Then
            pageText = CStr(v)
        ElseIf shapeError = "" Then
            shapeError = "page must be an integer"
        End If
        If readObj.Exists("size") Then
            JaAssign v, readObj("size")
            If JaV3IsJsonInteger(v) Then
                sizeText = CStr(v)
            ElseIf shapeError = "" Then
                shapeError = "size must be an integer"
            End If
        End If
        If readObj.Exists("total") Then
            JaAssign v, readObj("total")
            If VarType(v) = vbBoolean Then
                If v = True Then
                    totalText = "true"
                Else
                    totalText = "false"
                End If
            ElseIf shapeError = "" Then
                shapeError = "total must be a JSON boolean"
            End If
        End If
    End If

    ' Keyset paging (contract B.2.5/B.6): `after` is null (first page) or a
    ' cursor string; size beside it keeps its JSON type. The exclusivity
    ' against page/total is refused by the core.
    If readObj.Exists("after") Then
        hasAfter = True
        JaAssign v, readObj("after")
        If IsNull(v) Or IsEmpty(v) Then
            afterText = ""
        ElseIf VarType(v) = vbString Then
            afterText = CStr(v)
        ElseIf shapeError = "" Then
            shapeError = "after must be a string or null"
        End If
        If Trim(pageText) = "" Then
            If readObj.Exists("size") Then
                JaAssign v, readObj("size")
                If JaV3IsJsonInteger(v) Then
                    sizeText = CStr(v)
                ElseIf shapeError = "" Then
                    shapeError = "size must be an integer"
                End If
            End If
        End If
    End If

    Set JaV3RunBodyRead = JaV3RunReadCore(config, nameValue, paramsObj, filterObj, pageText, sizeText, totalText, "POST", shapeError, hasAfter, afterText)
End Function

' POST batch read (contract B.2.6): 1 to 20 entries, each run on its own in
' order with no transaction across entries; one entry failing does not stop
' the others. The body is { "results": [ { "status": n, "body": ... } ] }.
' Only a malformed envelope (not an array, 0 or more than 20 entries, an
' entry that is not an object) is a 400 for the whole request.
Function JaV3RunBatchReads(config, readsValue)
    Dim count, i, entry, entryRes, results, one, resultsArr
    If Not IsArray(readsValue) Then
        Set JaV3RunBatchReads = JaProblemBody(config, 400, "bad_request", "Bad request", "reads must be a JSON array")
        Exit Function
    End If
    count = UBound(readsValue) - LBound(readsValue) + 1
    If count < 1 Or count > 20 Then
        Set JaV3RunBatchReads = JaProblemBody(config, 400, "bad_request", "Bad request", "reads must hold 1 to 20 entries")
        Exit Function
    End If
    For i = 0 To count - 1
        JaAssign entry, readsValue(LBound(readsValue) + i)
        If Not JaIsDict(entry) Then
            Set JaV3RunBatchReads = JaProblemBody(config, 400, "bad_request", "Bad request", "each reads entry must be a JSON object")
            Exit Function
        End If
    Next

    Set results = Server.CreateObject("Scripting.Dictionary")
    ReDim resultsArr(count - 1)
    For i = 0 To count - 1
        JaAssign entry, readsValue(LBound(readsValue) + i)
        Set entryRes = JaV3RunBodyRead(config, entry)
        Set one = Server.CreateObject("Scripting.Dictionary")
        If entryRes.Exists("status") Then
            one.Add "status", CInt(entryRes("status"))
        Else
            one.Add "status", 200
        End If
        JaDictSet one, "body", entryRes
        Set resultsArr(i) = one
    Next
    results.Add "results", resultsArr
    Set JaV3RunBatchReads = results
End Function

' The configured idempotency table for a v3 query's connection (contract
' B.2.4): a query may carry its own "idempotency_table", else the named
' connection's JaV3ConnectionDef entry may. Returns "" when none is
' configured (a keyed request is then refused with 400).
Function JaV3IdempotencyTable(config, queryDef)
    Dim own, connections, key, entry
    JaV3IdempotencyTable = ""
    own = CStr(JaDictGet(queryDef, "idempotency_table", ""))
    If own <> "" Then
        JaV3IdempotencyTable = own
        Exit Function
    End If
    If config.Exists("connections") Then
        Set connections = config("connections")
        key = CStr(JaDictGet(queryDef, "connection", ""))
        If key <> "" Then
            If connections.Exists(key) Then
                JaAssign entry, connections(key)
                If JaIsDict(entry) Then
                    JaV3IdempotencyTable = CStr(JaDictGet(entry, "idempotency_table", ""))
                End If
            End If
        End If
    End If
End Function

' True when a configured idempotency table name is a plain or
' schema-qualified identifier (contract B.2.4); anything else is 500.
Function JaV3IdempotencyTableValid(tableValue)
    Dim s, parts, i, part, j, ch, lenPart
    JaV3IdempotencyTableValid = False
    s = CStr(tableValue)
    If s = "" Then Exit Function
    parts = Split(s, ".")
    For i = 0 To UBound(parts)
        part = CStr(parts(i))
        lenPart = Len(part)
        If lenPart < 1 Then Exit Function
        ch = Mid(part, 1, 1)
        If Not JaV3IsNameStart(ch) Then Exit Function
        For j = 2 To lenPart
            ch = Mid(part, j, 1)
            If Not JaV3IsNameChar(ch) Then Exit Function
        Next
    Next
    JaV3IdempotencyTableValid = True
End Function

' The configured idempotency table for a keyed request, or a problem
' Dictionary: none configured is 400 bad_request (the caller asked for a
' guarantee the server cannot give), an invalid identifier is 500.
Function JaV3IdempotencyTableOrProblem(config, queryDef)
    Dim tableValue
    Set JaV3IdempotencyTableOrProblem = Nothing
    tableValue = JaV3IdempotencyTable(config, queryDef)
    If tableValue = "" Then
        Set JaV3IdempotencyTableOrProblem = JaProblemBody(config, 400, "bad_request", "Bad request", "Idempotency-Key sent but no idempotency table is configured for this connection")
        Exit Function
    End If
    If Not JaV3IdempotencyTableValid(tableValue) Then
        Set JaV3IdempotencyTableOrProblem = JaProblemBody(config, 500, "server_error", "Server error", "configured idempotency table name is not a valid identifier")
    End If
End Function

' --- upload tracking (contract B.9) ----------------------------------------
' The tracking configuration lives in the uploads dictionary: a "tracking"
' sub-dictionary { connection, table, ttl_hours } when present, else the
' flat "tracking_connection" / "tracking_table" / "tracking_ttl_hours"
' entries. The table is created by the site; the adapter never creates it.

' The configured tracking connection name, or "" when tracking is not
' configured (no connection, table or sub-dictionary entry).
Function JaUploadTrackingConnection(config)
    Dim uploads, tracking
    JaUploadTrackingConnection = ""
    If Not config.Exists("uploads") Then Exit Function
    Set uploads = config("uploads")
    If Not JaIsDict(uploads) Then Exit Function
    If uploads.Exists("tracking") Then
        JaAssign tracking, uploads("tracking")
        If JaIsDict(tracking) Then
            JaUploadTrackingConnection = CStr(JaDictGet(tracking, "connection", ""))
            Exit Function
        End If
    End If
    JaUploadTrackingConnection = CStr(JaDictGet(uploads, "tracking_connection", ""))
End Function

' The configured tracking table name, or "" when tracking is not configured.
Function JaUploadTrackingTable(config)
    Dim uploads, tracking
    JaUploadTrackingTable = ""
    If Not config.Exists("uploads") Then Exit Function
    Set uploads = config("uploads")
    If Not JaIsDict(uploads) Then Exit Function
    If uploads.Exists("tracking") Then
        JaAssign tracking, uploads("tracking")
        If JaIsDict(tracking) Then
            JaUploadTrackingTable = CStr(JaDictGet(tracking, "table", ""))
            Exit Function
        End If
    End If
    JaUploadTrackingTable = CStr(JaDictGet(uploads, "tracking_table", ""))
End Function

' The configured tracking time-to-live in hours: the configured value when
' it is a positive number, else the contract default of 24 (the
' configuration check reports a non-positive value; VBScript has no way to
' distinguish an unset key from a bad one here without extra plumbing, and
' a bad value must never fail uploads or writes).
Function JaUploadTrackingTtlHours(config)
    Dim uploads, tracking, rawValue, ttlValue
    JaUploadTrackingTtlHours = 24
    If Not config.Exists("uploads") Then Exit Function
    Set uploads = config("uploads")
    If Not JaIsDict(uploads) Then Exit Function
    rawValue = Empty
    If uploads.Exists("tracking") Then
        JaAssign tracking, uploads("tracking")
        If JaIsDict(tracking) Then
            If tracking.Exists("ttl_hours") Then rawValue = tracking("ttl_hours")
        End If
    End If
    If IsEmpty(rawValue) Then
        rawValue = JaDictGet(uploads, "tracking_ttl_hours", Empty)
    End If
    If IsEmpty(rawValue) Or IsNull(rawValue) Then Exit Function
    On Error Resume Next
    ttlValue = CDbl(rawValue)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    If ttlValue > 0 Then JaUploadTrackingTtlHours = ttlValue
End Function

' True when upload tracking is configured (a connection and a table named).
Function JaUploadTrackingConfigured(config)
    JaUploadTrackingConfigured = False
    If JaUploadTrackingConnection(config) <> "" Then
        If JaUploadTrackingTable(config) <> "" Then
            JaUploadTrackingConfigured = True
        End If
    End If
End Function

' The tracking connection string for a named connection: the connections
' map entry (a plain string, or a JaV3ConnectionDef Dictionary), exactly as
' JaV3ConnectionString resolves a query's connection. "" when the name is
' not configured.
Function JaUploadTrackingConnectionString(config, connectionName)
    Dim connections, entry
    JaUploadTrackingConnectionString = ""
    If CStr(connectionName) = "" Then Exit Function
    If Not config.Exists("connections") Then Exit Function
    Set connections = config("connections")
    If Not connections.Exists(CStr(connectionName)) Then Exit Function
    JaAssign entry, connections(CStr(connectionName))
    If JaIsDict(entry) Then
        JaUploadTrackingConnectionString = CStr(JaDictGet(entry, "connection_string", ""))
    Else
        JaUploadTrackingConnectionString = CStr(entry)
    End If
End Function

' The configured tracking table for a write on a query's connection
' (contract B.9.2): returns { ok, table } or a problem Dictionary body.
' No tracking configured, or tracking on another connection, refuses the
' claim with 400 bad_request; an invalid identifier is 500 server_error,
' like the idempotency table.
Function JaUploadsTableFor(config, queryDef)
    Dim res, connectionName, tableValue
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "ok", False
    res.Add "table", ""
    Set res("problem") = Nothing
    If Not JaUploadTrackingConfigured(config) Then
        Set res("problem") = JaProblemBody(config, 400, "bad_request", "Bad request", "uploads sent but upload tracking is not configured for this connection")
        Set JaUploadsTableFor = res
        Exit Function
    End If
    connectionName = CStr(JaDictGet(queryDef, "connection", ""))
    If connectionName = "" Then
        connectionName = CStr(JaDictGet(queryDef, "connection_string", ""))
    End If
    If connectionName <> JaUploadTrackingConnection(config) Then
        Set res("problem") = JaProblemBody(config, 400, "bad_request", "Bad request", "uploads sent but upload tracking is not configured for this connection")
        Set JaUploadsTableFor = res
        Exit Function
    End If
    tableValue = JaUploadTrackingTable(config)
    If Not JaV3IdempotencyTableValid(tableValue) Then
        Set res("problem") = JaProblemBody(config, 500, "server_error", "Server error", "configured uploads tracking table name is not a valid identifier")
        Set JaUploadsTableFor = res
        Exit Function
    End If
    res("ok") = True
    res("table") = tableValue
    Set JaUploadsTableFor = res
End Function

' Batch variant of JaUploadsTableFor on the shared connection key.
Function JaUploadsTableForKey(config, connectionKeyValue)
    Dim res
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "ok", False
    res.Add "table", ""
    Set res("problem") = Nothing
    Dim trackingConnection
    trackingConnection = JaUploadTrackingConnection(config)
    If Not JaUploadTrackingConfigured(config) Then
        Set res("problem") = JaProblemBody(config, 400, "bad_request", "Bad request", "uploads sent but upload tracking is not configured for this connection")
        Set JaUploadsTableForKey = res
        Exit Function
    End If
    If Left(CStr(connectionKeyValue), 5) <> "name:" Then
        Set res("problem") = JaProblemBody(config, 400, "bad_request", "Bad request", "uploads sent but upload tracking is not configured for this connection")
        Set JaUploadsTableForKey = res
        Exit Function
    End If
    If Mid(CStr(connectionKeyValue), 6) <> trackingConnection Then
        Set res("problem") = JaProblemBody(config, 400, "bad_request", "Bad request", "uploads sent but upload tracking is not configured for this connection")
        Set JaUploadsTableForKey = res
        Exit Function
    End If
    Dim tableValue
    tableValue = JaUploadTrackingTable(config)
    If Not JaV3IdempotencyTableValid(tableValue) Then
        Set res("problem") = JaProblemBody(config, 500, "server_error", "Server error", "configured uploads tracking table name is not a valid identifier")
        Set JaUploadsTableForKey = res
        Exit Function
    End If
    res("ok") = True
    res("table") = tableValue
    Set JaUploadsTableForKey = res
End Function

' The `uploads` field of a v3 write/batch body (contract B.9.2): 1 to 50
' non-empty string paths, duplicates collapsed. Returns { ok, paths } where
' paths is a VBScript array (Nothing while ok is False; the caller answers
' 400 bad_request). The caller gates on the field being present with a
' Dictionary Exists test, never a read.
Function JaV3ParseUploadsClaim(value)
    Dim res, paths, i, item, count, found
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "ok", False
    Set res("paths") = Nothing
    If IsNull(value) Or IsEmpty(value) Then
        res("ok") = True
        Set JaV3ParseUploadsClaim = res
        Exit Function
    End If
    If Not IsArray(value) Then
        Set JaV3ParseUploadsClaim = res
        Exit Function
    End If
    count = UBound(value) - LBound(value) + 1
    If count < 1 Or count > 50 Then
        Set JaV3ParseUploadsClaim = res
        Exit Function
    End If
    ReDim paths(49)
    Dim kept
    kept = 0
    For i = LBound(value) To UBound(value)
        JaAssign item, value(i)
        If VarType(item) <> vbString Then
            Set JaV3ParseUploadsClaim = res
            Exit Function
        End If
        If CStr(item) = "" Then
            Set JaV3ParseUploadsClaim = res
            Exit Function
        End If
        found = False
        Dim j
        For j = 0 To kept - 1
            If paths(j) = CStr(item) Then found = True
        Next
        If Not found Then
            paths(kept) = CStr(item)
            kept = kept + 1
        End If
    Next
    If kept = 0 Then
        Set JaV3ParseUploadsClaim = res
        Exit Function
    End If
    ReDim Preserve paths(kept - 1)
    res("ok") = True
    res.Add "count", kept
    ' The key was seeded Nothing above, so assign (Add would raise
    ' "already exists" and fail every claim under GoTo 0).
    res("paths") = paths
    Set JaV3ParseUploadsClaim = res
End Function

' Marks the named rows claimed inside the caller's transaction (contract
' B.9.2) on conn. One UPDATE over the deduplicated paths must affect
' exactly as many rows as there are paths: an unknown or already-claimed
' path affects fewer. Returns { ok, affected, error }: ok False with
' error "" means the claim failed verification (409 upload_unclaimed); a
' non-empty error means the database itself failed (500 server_error).
Function JaV3ClaimUploads(conn, tableValue, paths, pathCount)
    Dim res, cmd, sqlText, i, affected
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "ok", False
    res.Add "affected", 0
    res.Add "error", ""
    sqlText = "UPDATE " & tableValue & " SET claimed = 1 WHERE claimed = 0 AND path IN ("
    For i = 0 To CLng(pathCount) - 1
        If i > 0 Then sqlText = sqlText & ", "
        sqlText = sqlText & "?"
    Next
    sqlText = sqlText & ")"
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = sqlText
    For i = 0 To CLng(pathCount) - 1
        cmd.Parameters.Append JaCreateParam(cmd, "u" & CStr(i), CStr(paths(i)))
    Next
    On Error Resume Next
    ' Plain Execute with the affected count out (the form the write
    ' engines use): the adExecuteNoRecords option fails through
    ' MSDASQL/ODBC with "invalid length reference" on this UPDATE.
    cmd.Execute affected
    If Err.Number <> 0 Then
        res("error") = Err.Description
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Set JaV3ClaimUploads = res
        Exit Function
    End If
    On Error GoTo 0
    Set cmd = Nothing
    res("affected") = CLng(affected)
    If CLng(affected) = CLng(pathCount) Then res("ok") = True
    Set JaV3ClaimUploads = res
End Function

' Adds one "uploads" fingerprint element to a fingerprint step (contract
' B.9): the deduplicated paths array is stored as sent (order preserved),
' so the same key with different paths is a mismatch and a replay never
' claims twice. JaDictSet, never JaAssign (a Dictionary item is a snapshot).
Sub JaV3FingerprintAddUploads(ByVal step, ByVal paths)
    JaDictSet step, "uploads", paths
End Sub

' The request fingerprint steps of one validated write (contract B.2.4):
' the query name, the client parameters as sent, the expectation when
' present, and the server values actually bound. The stored fingerprint is
' JaV3CanonicalText of the steps array (see JaV3Fingerprint).
Function JaV3FingerprintStep(nameValue, paramsObj, serverParams, queryDef, expectObj, hasExpect)
    Dim step, serverNames, i, serverName
    Set step = Server.CreateObject("Scripting.Dictionary")
    step.Add "name", CStr(nameValue)
    If paramsObj Is Nothing Then
        step.Add "params", Server.CreateObject("Scripting.Dictionary")
    Else
        ' JaDictSet, not JaAssign: a Dictionary item passed ByRef is a
        ' temporary copy, so the assignment would be lost and every
        ' fingerprint would encode Empty (contract B.2.4).
        JaDictSet step, "params", paramsObj
    End If
    If hasExpect Then
        JaDictSet step, "expect", expectObj
    Else
        step.Add "expect", Null
    End If
    Set serverNames = Server.CreateObject("Scripting.Dictionary")
    If Not serverParams Is Nothing Then
        If JaIsDict(serverParams) Then
            Dim declared
            declared = JaDictGet(queryDef, "server_params", Empty)
            If IsArray(declared) Then
                For i = 0 To UBound(declared)
                    serverName = CStr(declared(i))
                    If serverParams.Exists(serverName) Then
                        JaDictSet serverNames, serverName, serverParams(serverName)
                    End If
                Next
            End If
        End If
    End If
    step.Add "server", serverNames
    Set JaV3FingerprintStep = step
End Function

' Appends the canonical tagged encoding of a value: scalars carry a type tag
' ("n:" null, "b:" boolean, "d:" number, "s:" string) so values of different
' JSON types never collide; objects sort their keys; arrays keep order.
Function JaV3CanonicalAppend(value, outText)
    Dim v, text, kind, i, keys, sorted, j, tmp, swapped
    JaAssign v, value
    If IsNull(v) Or IsEmpty(v) Then
        outText = outText & "n:;"
        Exit Function
    End If
    If IsObject(v) Then
        If JaIsDict(v) Then
            Dim kd
            Set kd = v
            outText = outText & "{"
            If kd.Count > 0 Then
                ReDim keys(kd.Count - 1)
                i = 0
                Dim k
                For Each k In kd.Keys
                    keys(i) = CStr(k)
                    i = i + 1
                Next
                ' Bubble sort (n is tiny: parameter names).
                For i = 0 To UBound(keys) - 1
                    For j = i + 1 To UBound(keys)
                        If StrComp(CStr(keys(j)), CStr(keys(i)), vbBinaryCompare) < 0 Then
                            tmp = keys(i)
                            keys(i) = keys(j)
                            keys(j) = tmp
                        End If
                    Next
                Next
                For i = 0 To UBound(keys)
                    Dim entryVal
                    JaAssign entryVal, kd(CStr(keys(i)))
                    outText = outText & CStr(Len(CStr(keys(i)))) & ":" & CStr(keys(i)) & "="
                    JaV3CanonicalAppend entryVal, outText
                    outText = outText & ";"
                Next
            End If
            outText = outText & "}"
        Else
            outText = outText & "n:;"
        End If
        Exit Function
    End If
    If IsArray(v) Then
        outText = outText & "["
        If UBound(v) >= LBound(v) Then
            For i = LBound(v) To UBound(v)
                JaV3CanonicalAppend v(i), outText
                outText = outText & ";"
            Next
        End If
        outText = outText & "]"
        Exit Function
    End If
    kind = VarType(v)
    If kind = vbBoolean Then
        If v Then
            outText = outText & "b:1;"
        Else
            outText = outText & "b:0;"
        End If
        Exit Function
    End If
    If kind = vbString Then
        text = CStr(v)
        outText = outText & "s:" & CStr(Len(text)) & ":" & text & ";"
        Exit Function
    End If
    ' Numbers: the JSON reader yields Double for every number; format with
    ' enough digits that distinct values stay distinct, and normalize
    ' integral values (JaParseNumber already stores integral literals as
    ' Long where it can).
    On Error Resume Next
    Dim dblVal
    dblVal = CDbl(v)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        text = CStr(v)
        outText = outText & "s:" & CStr(Len(text)) & ":" & text & ";"
        Exit Function
    End If
    On Error GoTo 0
    If dblVal = CLng(dblVal) Then
        outText = outText & "d:" & CStr(CLng(dblVal)) & ";"
    Else
        outText = outText & "d:" & CStr(dblVal) & ";"
    End If
End Function

' The canonical text of a steps array (fingerprint input; opaque, stored
' verbatim in the fingerprint column -- contract B.2.4 allows canonical text
' when no hash function is reliably available, and Classic ASP has none).
Function JaV3CanonicalText(stepsArray)
    Dim text
    text = ""
    JaV3CanonicalAppend stepsArray, text
    JaV3CanonicalText = text
End Function

' The created_at value for a new key row: "YYYY-MM-DD HH:MM:SS" text, the
' same shape the other adapters write. Classic ASP has no reliable UTC
' clock (Now() is the server's local time), so this is LOCAL time; sites
' must compare cleanup windows against the same clock (see src/adapters/asp/README.md).
Function JaV3IdempotencyCreatedAt()
    Dim d
    d = Now()
    JaV3IdempotencyCreatedAt = Year(d) & "-" & Right("0" & Month(d), 2) & "-" & Right("0" & Day(d), 2) & _
        " " & Right("0" & Hour(d), 2) & ":" & Right("0" & Minute(d), 2) & ":" & Right("0" & Second(d), 2)
End Function

' Inserts the key row (body NULL) on conn, inside the caller's transaction.
' Returns True on success. On failure it returns False and sets errorText
' to the insert's own error: the caller rolls back (which has an error of
' its own, usually empty) before resolving by lookup, so the text must be
' captured here, before any RollbackTrans can shadow it.
Function JaV3InsertIdempotencyKey(conn, tableValue, keyValue, fingerprint, ByRef errorText)
    Dim cmd
    JaV3InsertIdempotencyKey = False
    errorText = ""
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = "INSERT INTO " & tableValue & " (idempotency_key, fingerprint, response_body, created_at) VALUES (?, ?, NULL, ?)"
    cmd.Parameters.Append JaCreateParam(cmd, "k", keyValue)
    cmd.Parameters.Append JaCreateParam(cmd, "f", fingerprint)
    cmd.Parameters.Append JaCreateParam(cmd, "c", JaV3IdempotencyCreatedAt())
    On Error Resume Next
    cmd.Execute
    If Err.Number <> 0 Then
        errorText = Err.Description
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    Set cmd = Nothing
    JaV3InsertIdempotencyKey = True
End Function

' Stores the success body in the key row. Returns True on success.
Function JaV3StoreIdempotencyBody(conn, tableValue, keyValue, bodyText)
    Dim cmd
    JaV3StoreIdempotencyBody = False
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = "UPDATE " & tableValue & " SET response_body = ? WHERE idempotency_key = ?"
    cmd.Parameters.Append JaCreateParam(cmd, "b", bodyText)
    cmd.Parameters.Append JaCreateParam(cmd, "k", keyValue)
    On Error Resume Next
    cmd.Execute
    If Err.Number <> 0 Then
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    Set cmd = Nothing
    JaV3StoreIdempotencyBody = True
End Function

' Reads the stored row for a key on conn (outside any transaction):
' { fingerprint, body } or Nothing when there is no row or the table cannot
' be read.
Function JaV3LookupIdempotency(conn, tableValue, keyValue)
    Dim cmd, rs, res
    Set JaV3LookupIdempotency = Nothing
    Set cmd = Server.CreateObject("ADODB.Command")
    cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    cmd.CommandText = "SELECT fingerprint, response_body FROM " & tableValue & " WHERE idempotency_key = ?"
    cmd.Parameters.Append JaCreateParam(cmd, "k", keyValue)
    On Error Resume Next
    Set rs = cmd.Execute
    If Err.Number <> 0 Then
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    Set res = Server.CreateObject("Scripting.Dictionary")
    If rs.EOF Then
        res.Add "found", False
        res.Add "fingerprint", ""
        res.Add "body", ""
    Else
        ' Read each field ONCE into a local: through MSDASQL a long field's
        ' Value can be read only once per row -- a second read raises the
        ' multi-step OLE DB error (-2147217887). Testing IsNull(field) and
        ' then reading CStr(field) again made every idempotency replay (and
        ' mismatch) answer 500 instead of resolving.
        Dim fpVal, bodyVal
        JaAssign fpVal, rs.Fields(0).Value
        JaAssign bodyVal, rs.Fields(1).Value
        res.Add "found", True
        If IsNull(fpVal) Or IsEmpty(fpVal) Then
            res.Add "fingerprint", ""
        Else
            res.Add "fingerprint", CStr(fpVal)
        End If
        If IsNull(bodyVal) Or IsEmpty(bodyVal) Then
            res.Add "body", ""
        Else
            res.Add "body", CStr(bodyVal)
        End If
    End If
    rs.Close
    Set rs = Nothing
    Set cmd = Nothing
    Set JaV3LookupIdempotency = res
End Function

' Resolves a keyed request whose key insert failed, by looking the key up
' (contract B.2.4). The caller's transaction has already rolled back.
' Returns { kind, body }: "replay" (body is the stored success Dictionary,
' carrying "__replayed"), "mismatch", "in_progress", or "original" (the
' insert failed for another reason; originalError carries its text).
Function JaV3ResolveIdempotency(conn, tableValue, keyValue, fingerprint, originalError)
    Dim res, row, parsed
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "kind", "original"
    res.Add "originalError", CStr(originalError)
    Set res("body") = Nothing
    Set row = JaV3LookupIdempotency(conn, tableValue, keyValue)
    If row Is Nothing Then
        Set JaV3ResolveIdempotency = res
        Exit Function
    End If
    If Not row("found") Then
        Set JaV3ResolveIdempotency = res
        Exit Function
    End If
    If CStr(row("fingerprint")) <> CStr(fingerprint) Then
        res("kind") = "mismatch"
        Set JaV3ResolveIdempotency = res
        Exit Function
    End If
    If CStr(row("body")) = "" Then
        res("kind") = "in_progress"
        Set JaV3ResolveIdempotency = res
        Exit Function
    End If
    On Error Resume Next
    JaAssign parsed, JaJsonParse(CStr(row("body")))
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        res("kind") = "in_progress"
        Set JaV3ResolveIdempotency = res
        Exit Function
    End If
    On Error GoTo 0
    If Not JaIsDict(parsed) Then
        res("kind") = "in_progress"
        Set JaV3ResolveIdempotency = res
        Exit Function
    End If
    parsed.Add "__replayed", True
    res("kind") = "replay"
    Set res("body") = parsed
    Set JaV3ResolveIdempotency = res
End Function

' Runs a v3 write (B.2.2). Returns the success body or a problem Dictionary.
Function JaV3RunWrite(config, name, paramsObj, uploadsPresent, uploadsPaths, uploadsCount)
    Dim queryDef, authRes, sql, bindRes, conn, execRes, serverParams

    Set queryDef = JaV3FindQuery(config, name)
    If queryDef Is Nothing Then
        Set JaV3RunWrite = JaProblemBody(config, 404, "unknown_query", "Unknown query", "query " & CStr(name))
        Exit Function
    End If
    ' A name declared both inline and in the shared manifest is a
    ' configuration problem (contract B.3.2): 500, never a guess.
    If JaV3ManifestDuplicate(config, name) Then
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "query " & CStr(name) & " is declared both inline and in the query manifest")
        Exit Function
    End If
    If CStr(JaDictGet(queryDef, "kind", "")) <> "write" Then
        Set JaV3RunWrite = JaProblemBody(config, 405, "wrong_method", "Wrong method", "query " & CStr(name) & " is not a write")
        Exit Function
    End If

    sql = CStr(JaDictGet(queryDef, "sql", ""))
    If InStr(1, sql, "{filters}", vbBinaryCompare) > 0 Then
        ' Writes take no client filters; the marker would reach the database
        ' as literal text. Refuse it as the configuration error it is.
        JaLog config, "v3 write has a filters marker", CStr(name)
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "write query must not contain a {filters} marker")
        Exit Function
    End If

    Set authRes = JaAuthCheckV3(config, "POST", "write", name)
    If Not authRes("ok") Then
        Set JaV3RunWrite = JaProblemBody(config, authRes("status"), authRes("code"), authRes("title"), authRes("detail"))
        Exit Function
    End If

    Set serverParams = authRes("params")
    sql = JaRTrimSemicolon(CStr(JaDictGet(queryDef, "sql", "")))
    Set bindRes = JaV3BindParams(config, queryDef, paramsObj, sql, serverParams)
    If bindRes("status") <> 0 Then
        Set JaV3RunWrite = JaProblemBody(config, bindRes("status"), bindRes("code"), bindRes("title"), bindRes("error"))
        Exit Function
    End If
    If bindRes("error") <> "" Then
        Set JaV3RunWrite = JaProblemBody(config, 400, "bad_request", "Bad request", bindRes("error"))
        Exit Function
    End If

    ' Upload claiming (contract B.9): resolved after auth and parameter
    ' validation, before anything runs — absent tracking or tracking on
    ' another connection refuses the request (400 bad_request).
    Dim uploadsTable, uploadsGate
    uploadsTable = ""
    uploadsCount = CLng(uploadsCount)
    If uploadsPresent Then
        Set uploadsGate = JaUploadsTableFor(config, queryDef)
        If Not uploadsGate("ok") Then
            Set JaV3RunWrite = uploadsGate("problem")
            Exit Function
        End If
        uploadsTable = CStr(uploadsGate("table"))
    End If

    ' Idempotency (contract B.2.4): auth and validation already ran above,
    ' so a replay reaches here only for an allowed caller. A keyed request
    ' whose connection has no table configured is refused before anything
    ' runs.
    Dim idemPresent, idemTable, idemProblem, fingerprint, fpSteps
    idemPresent = JaIdempotencyKeyPresent()
    If idemPresent Then
        Set idemProblem = JaV3IdempotencyTableOrProblem(config, queryDef)
        If Not idemProblem Is Nothing Then
            Set JaV3RunWrite = idemProblem
            Exit Function
        End If
        idemTable = JaV3IdempotencyTable(config, queryDef)
        ReDim fpSteps(0)
        Set fpSteps(0) = JaV3FingerprintStep(name, paramsObj, serverParams, queryDef, Nothing, False)
        If uploadsPresent Then
            ' The fingerprint covers `uploads`, so the same key with
            ' different paths is a mismatch and a replay never claims twice
            ' (contract B.9).
            JaV3FingerprintAddUploads fpSteps(0), uploadsPaths
        End If
        fingerprint = JaV3CanonicalText(fpSteps)
    End If

    On Error Resume Next
    Set conn = JaV3OpenConnection(config, queryDef)
    If Err.Number <> 0 Then
        Dim openErr
        openErr = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog config, "v3 write connection failed", openErr
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "database connection failed")
        Exit Function
    End If
    On Error GoTo 0

    If Not idemPresent Then
        If Not uploadsPresent Then
            Set execRes = JaV3ExecuteWrite(conn, sql, bindRes("bindings"), config, JaV3EffectiveTimeout(config, queryDef))
            conn.Close
            Set conn = Nothing

            If execRes("error") <> "" Then
                JaLog config, "v3 write failed", execRes("error")
                If execRes.Exists("status") Then
                    If CInt(execRes("status")) = 504 Then
                        Set JaV3RunWrite = JaProblemBody(config, 504, "timeout", "Query timeout", execRes("error"))
                        Exit Function
                    End If
                End If
                Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", execRes("error"))
                Exit Function
            End If
            Set JaV3RunWrite = execRes("body")
            Exit Function
        End If

        ' Claiming write without a key: still transactional, so the write
        ' and its claims commit or roll back together (contract B.9).
        On Error Resume Next
        conn.BeginTrans
        If Err.Number <> 0 Then
            Dim claimBeginErr
            claimBeginErr = Err.Description
            Err.Clear
            On Error GoTo 0
            JaLog config, "v3 claiming write begin transaction failed", claimBeginErr
            conn.Close
            Set conn = Nothing
            Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "database connection failed")
            Exit Function
        End If
        On Error GoTo 0

        Set execRes = JaV3ExecuteWrite(conn, sql, bindRes("bindings"), config, JaV3EffectiveTimeout(config, queryDef))
        Dim claimWriteBody, claimRes
        If execRes("error") <> "" Then
            On Error Resume Next
            conn.RollbackTrans
            Err.Clear
            On Error GoTo 0
            conn.Close
            Set conn = Nothing
            JaLog config, "v3 claiming write failed", CStr(execRes("error"))
            If execRes.Exists("status") Then
                If CInt(execRes("status")) = 504 Then
                    Set JaV3RunWrite = JaProblemBody(config, 504, "timeout", "Query timeout", CStr(execRes("error")))
                    Exit Function
                End If
            End If
            Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", CStr(execRes("error")))
            Exit Function
        End If
        Set claimWriteBody = execRes("body")

        Set claimRes = JaV3ClaimUploads(conn, uploadsTable, uploadsPaths, uploadsCount)
        If Not claimRes("ok") Then
            On Error Resume Next
            conn.RollbackTrans
            Err.Clear
            On Error GoTo 0
            conn.Close
            Set conn = Nothing
            If CStr(claimRes("error")) <> "" Then
                JaLog config, "v3 claiming write claim failed", CStr(claimRes("error"))
                Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", CStr(claimRes("error")))
            Else
                Set JaV3RunWrite = JaProblemBody(config, 409, "upload_unclaimed", "Upload not claimable", "an uploads path is unknown or already claimed")
            End If
            Exit Function
        End If

        On Error Resume Next
        conn.CommitTrans
        If Err.Number <> 0 Then
            Dim claimCommitErr
            claimCommitErr = Err.Description
            Err.Clear
            conn.RollbackTrans
            If Err.Number <> 0 Then Err.Clear
            On Error GoTo 0
            JaLog config, "v3 claiming write commit failed", claimCommitErr
            conn.Close
            Set conn = Nothing
            Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "commit failed: " & claimCommitErr)
            Exit Function
        End If
        On Error GoTo 0
        conn.Close
        Set conn = Nothing
        Set JaV3RunWrite = claimWriteBody
        Exit Function
    End If

    ' Keyed write: one transaction on this connection -- insert the key row,
    ' run the write, store the success body, commit. Any failure rolls back,
    ' so a failed request leaves no key behind.
    Dim writeRes, writeBody, resolveRes, inTrans
    inTrans = False
    On Error Resume Next
    conn.BeginTrans
    If Err.Number <> 0 Then
        Dim beginErr
        beginErr = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog config, "v3 write begin transaction failed", beginErr
        conn.Close
        Set conn = Nothing
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "database connection failed")
        Exit Function
    End If
    On Error GoTo 0
    inTrans = True

    Dim insertErrText
    If Not JaV3InsertIdempotencyKey(conn, idemTable, JaIdempotencyKey(), fingerprint, insertErrText) Then
        On Error Resume Next
        conn.RollbackTrans
        Err.Clear
        On Error GoTo 0
        inTrans = False
        Set resolveRes = JaV3ResolveIdempotency(conn, idemTable, JaIdempotencyKey(), fingerprint, insertErrText)
        conn.Close
        Set conn = Nothing
        If CStr(resolveRes("kind")) = "replay" Then
            Set JaV3RunWrite = resolveRes("body")
        ElseIf CStr(resolveRes("kind")) = "mismatch" Then
            Set JaV3RunWrite = JaProblemBody(config, 409, "idempotency_mismatch", "Idempotency mismatch", "Idempotency-Key was already used for a different request")
        ElseIf CStr(resolveRes("kind")) = "in_progress" Then
            Set JaV3RunWrite = JaProblemBody(config, 409, "idempotency_in_progress", "Idempotency in progress", "another request with this Idempotency-Key is still running")
        Else
            Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "key insert failed: " & CStr(resolveRes("originalError")))
        End If
        Exit Function
    End If

    Set writeRes = JaV3ExecuteWrite(conn, sql, bindRes("bindings"), config, JaV3EffectiveTimeout(config, queryDef))
    If CStr(writeRes("error")) <> "" Then
        On Error Resume Next
        conn.RollbackTrans
        Err.Clear
        On Error GoTo 0
        inTrans = False
        conn.Close
        Set conn = Nothing
        JaLog config, "v3 write failed", CStr(writeRes("error"))
        If writeRes.Exists("status") Then
            If CInt(writeRes("status")) = 504 Then
                Set JaV3RunWrite = JaProblemBody(config, 504, "timeout", "Query timeout", CStr(writeRes("error")))
                Exit Function
            End If
        End If
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", CStr(writeRes("error")))
        Exit Function
    End If
    Set writeBody = writeRes("body")

    If uploadsPresent Then
        Dim keyedClaimRes
        Set keyedClaimRes = JaV3ClaimUploads(conn, uploadsTable, uploadsPaths, uploadsCount)
        If Not keyedClaimRes("ok") Then
            On Error Resume Next
            conn.RollbackTrans
            Err.Clear
            On Error GoTo 0
            inTrans = False
            conn.Close
            Set conn = Nothing
            If CStr(keyedClaimRes("error")) <> "" Then
                JaLog config, "v3 keyed write claim failed", CStr(keyedClaimRes("error"))
                Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", CStr(keyedClaimRes("error")))
            Else
                Set JaV3RunWrite = JaProblemBody(config, 409, "upload_unclaimed", "Upload not claimable", "an uploads path is unknown or already claimed")
            End If
            Exit Function
        End If
    End If

    If Not JaV3StoreIdempotencyBody(conn, idemTable, JaIdempotencyKey(), JaJsonStringify(writeBody)) Then
        On Error Resume Next
        conn.RollbackTrans
        Err.Clear
        On Error GoTo 0
        inTrans = False
        conn.Close
        Set conn = Nothing
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "storing the idempotency response failed")
        Exit Function
    End If

    On Error Resume Next
    conn.CommitTrans
    If Err.Number <> 0 Then
        Dim commitErr
        commitErr = Err.Description
        Err.Clear
        conn.RollbackTrans
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        JaLog config, "v3 write commit failed", commitErr
        conn.Close
        Set conn = Nothing
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", "commit failed: " & commitErr)
        Exit Function
    End If
    On Error GoTo 0
    inTrans = False
    conn.Close
    Set conn = Nothing
    Set JaV3RunWrite = writeBody
End Function

' First top-level single-write body key that is neither "name", "params" nor
' the claiming field "uploads", or "" when only those are present.
Function JaV3SingleUnexpectedField(payload)
    Dim k
    JaV3SingleUnexpectedField = ""
    For Each k In payload.Keys
        If CStr(k) <> "name" Then
            If CStr(k) <> "params" Then
                If CStr(k) <> "uploads" Then
                    JaV3SingleUnexpectedField = CStr(k)
                    Exit Function
                End If
            End If
        End If
    Next
End Function

' First top-level body key that is neither "batch" nor the refused
' name/params pair (checked by the caller), or "" when only "batch" is present.
Function JaV3BatchUnexpectedField(payload)
    Dim k
    JaV3BatchUnexpectedField = ""
    For Each k In payload.Keys
        If CStr(k) <> "batch" Then
            If CStr(k) <> "name" Then
                If CStr(k) <> "params" Then
                    If CStr(k) <> "uploads" Then
                        JaV3BatchUnexpectedField = CStr(k)
                        Exit Function
                    End If
                End If
            End If
        End If
    Next
End Function

' Runs a v3 batch write (B.2.3): 1 to 50 write steps in ONE ADO transaction
' (BeginTrans / CommitTrans / RollbackTrans on the shared connection), all or
' nothing. The auth hook runs for every step and every step's parameters are
' validated before the transaction starts; then the steps run in order. Any
' database error, a failed expect.affected, or a missing referenced insert id
' rolls the whole batch back; refusals carry "step" (the zero-based failing
' step index). Statement errors while reading results roll back too: no path
' leaves a transaction open. Statements that commit implicitly (e.g. MySQL
' DDL) cannot be rolled back and must not be batched when atomicity matters.
'
' Prepared steps live in one Dictionary keyed by string index:
'   "count"        -> step count
'   "sql_<i>"      -> trimmed SQL text
'   "bindings_<i>" -> JaV3BindParams bindings Dictionary (with "__refs_<name>"
'                     -> earlier step index for each $insertId reference)
'   "expect_<i>"   -> expected affected count (-1 when absent)
'   "name_<i>"     -> query name (for diagnostics)
Function JaV3RunBatch(config, batchValue, uploadsPresent, uploadsPaths, uploadsCount)
    Dim prepared, stepCount, i, step, nameValue, queryDef, authRes, serverParams
    Dim bindRes, paramsObj, expectVal, sqlText, expectAffected
    Dim sharedKey, connKey, conn, results, res, inTrans, failed, failStatus, failCode, failTitle, failDetail, failStep
    Dim idemPresent, idemTable, idemProblem, batchFingerprint, fpArray, fpCount

    Set prepared = Server.CreateObject("Scripting.Dictionary")
    prepared.Add "count", 0

    ' ---- Phase 1: resolve, authorize and validate every step (nothing runs) -
    If Not IsArray(batchValue) Then
        Set JaV3RunBatch = JaProblemBody(config, 400, "bad_request", "Bad request", "batch must be a JSON array")
        Exit Function
    End If
    stepCount = UBound(batchValue) - LBound(batchValue) + 1
    If stepCount < 1 Or stepCount > 50 Then
        Set JaV3RunBatch = JaProblemBody(config, 400, "bad_request", "Bad request", "batch must hold 1 to 50 steps")
        Exit Function
    End If

    sharedKey = ""
    For i = 0 To stepCount - 1
        JaAssign step, batchValue(LBound(batchValue) + i)
        If Not JaIsDict(step) Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "batch step must be a JSON object", i)
            Exit Function
        End If
        nameValue = JaToString(JaDictGet(step, "name", ""))
        If nameValue = "" Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "name is required", i)
            Exit Function
        End If
        ' Unexpected step fields are refused before anything runs.
        Dim sk
        For Each sk In step.Keys
            If CStr(sk) <> "name" Then
                If CStr(sk) <> "params" Then
                    If CStr(sk) <> "expect" Then
                        Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "unexpected step field " & CStr(sk), i)
                        Exit Function
                    End If
                End If
            End If
        Next

        Set queryDef = JaV3FindQuery(config, nameValue)
        If queryDef Is Nothing Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 404, "unknown_query", "Unknown query", "query " & nameValue, i)
            Exit Function
        End If
        ' A name declared both inline and in the shared manifest is a
        ' configuration problem (contract B.3.2), step-indexed like every
        ' other batch failure tied to one step (500, never a guess).
        If JaV3ManifestDuplicate(config, nameValue) Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 500, "server_error", "Server error", "query " & nameValue & " is declared both inline and in the query manifest", i)
            Exit Function
        End If
        If CStr(JaDictGet(queryDef, "kind", "")) <> "write" Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "query " & nameValue & " is not a write", i)
            Exit Function
        End If
        sqlText = CStr(JaDictGet(queryDef, "sql", ""))
        If InStr(1, sqlText, "{filters}", vbBinaryCompare) > 0 Then
            JaLog config, "v3 batch write has a filters marker", nameValue
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 500, "server_error", "Server error", "write query must not contain a {filters} marker", i)
            Exit Function
        End If

        ' All steps must share one connection: compare the connection identity
        ' (the connection_string when present, else the connections-map name).
        connKey = JaV3ConnectionKey(config, queryDef)
        If i = 0 Then
            sharedKey = connKey
        ElseIf connKey <> sharedKey Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "all batch steps must use the same connection", i)
            Exit Function
        End If

        Set authRes = JaAuthCheckV3(config, "POST", "write", nameValue)
        If Not authRes("ok") Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, authRes("status"), authRes("code"), authRes("title"), authRes("detail"), i)
            Exit Function
        End If
        Set serverParams = authRes("params")

        JaAssign paramsObj, JaDictGet(step, "params", Nothing)
        ' An omitted "params" key (Nothing) means no parameters, exactly like
        ' the single-write path, which hands Nothing straight to the binder.
        ' (IsEmpty(Nothing) is False, so Nothing needs its own test here.)
        If IsObject(paramsObj) Then
            If Not paramsObj Is Nothing Then
                If Not JaIsDict(paramsObj) Then
                    Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "params must be an object", i)
                    Exit Function
                End If
            End If
        Else
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "params must be an object", i)
            Exit Function
        End If

        ' expect.affected (optional): a non-negative integer. VBScript has no
        ' short-circuit, so the shape checks nest instead of combining.
        expectAffected = -1
        If step.Exists("expect") Then
            Dim expectObj, affectedVal
            JaAssign expectObj, step("expect")
            If Not JaIsDict(expectObj) Then
                Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "expect must be an object with affected", i)
                Exit Function
            End If
            If expectObj.Count <> 1 Then
                Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "expect must be an object with affected", i)
                Exit Function
            End If
            If Not expectObj.Exists("affected") Then
                Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "expect must be an object with affected", i)
                Exit Function
            End If
            JaAssign affectedVal, expectObj("affected")
            If Not JaV3ExpectAffectedValid(affectedVal) Then
                Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", "expect.affected must be a non-negative integer", i)
                Exit Function
            End If
            expectAffected = CLng(affectedVal)
        End If

        sqlText = JaRTrimSemicolon(sqlText)
        Set bindRes = JaV3BindParamsBatch(config, queryDef, paramsObj, sqlText, serverParams, i)
        If bindRes("status") <> 0 Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, bindRes("status"), bindRes("code"), bindRes("title"), bindRes("error"), i)
            Exit Function
        End If
        If bindRes("error") <> "" Then
            Set JaV3RunBatch = JaProblemBodyWithStep(config, 400, "bad_request", "Bad request", bindRes("error"), i)
            Exit Function
        End If

        prepared.Add "sql_" & CStr(i), sqlText
        prepared.Add "bindings_" & CStr(i), bindRes("bindings")
        prepared.Add "expect_" & CStr(i), expectAffected
        prepared.Add "timeout_" & CStr(i), CLng(JaV3EffectiveTimeout(config, queryDef))
        prepared.Add "name_" & CStr(i), nameValue
        ' Fingerprint step (contract B.2.4): the client's own step shape,
        ' with $insertId references and expect as sent.
        If step.Exists("expect") Then
            Dim expectForFp
            JaAssign expectForFp, step("expect")
            prepared.Add "fp_" & CStr(i), JaV3FingerprintStep(nameValue, paramsObj, serverParams, queryDef, expectForFp, True)
        Else
            prepared.Add "fp_" & CStr(i), JaV3FingerprintStep(nameValue, paramsObj, serverParams, queryDef, Nothing, False)
        End If
        prepared("count") = i + 1
    Next

    ' Upload claiming (contract B.9): resolved for the batch's shared
    ' connection before anything runs.
    uploadsCount = CLng(uploadsCount)
    Dim batchUploadsTable, batchUploadsGate
    batchUploadsTable = ""
    If uploadsPresent Then
        Set batchUploadsGate = JaUploadsTableForKey(config, sharedKey)
        If Not batchUploadsGate("ok") Then
            Set JaV3RunBatch = batchUploadsGate("problem")
            Exit Function
        End If
        batchUploadsTable = CStr(batchUploadsGate("table"))
    End If

    ' Idempotency (contract B.2.4): every step authorized and validated above,
    ' so a replay reaches here only for an allowed caller. No table
    ' configured for the batch's connection refuses before anything runs.
    idemPresent = JaIdempotencyKeyPresent()
    If idemPresent Then
        Set idemProblem = JaV3IdempotencyTableOrProblem(config, JaV3FindQuery(config, CStr(prepared("name_0"))))
        If Not idemProblem Is Nothing Then
            Set JaV3RunBatch = idemProblem
            Exit Function
        End If
        idemTable = JaV3IdempotencyTable(config, JaV3FindQuery(config, CStr(prepared("name_0"))))
        fpCount = CLng(prepared("count"))
        ReDim fpArray(fpCount - 1)
        Dim fpIndex
        For fpIndex = 0 To fpCount - 1
            Set fpArray(fpIndex) = prepared("fp_" & CStr(fpIndex))
        Next
        If uploadsPresent Then
            ' The fingerprint covers `uploads` (contract B.9): one extra
            ' step Dictionary holding the deduplicated paths.
            Dim uploadsFpStep
            Set uploadsFpStep = Server.CreateObject("Scripting.Dictionary")
            JaV3FingerprintAddUploads uploadsFpStep, uploadsPaths
            ReDim Preserve fpArray(fpCount)
            Set fpArray(fpCount) = uploadsFpStep
        End If
        batchFingerprint = JaV3CanonicalText(fpArray)
    End If

    ' ---- Phase 2: one transaction on the shared connection ------------------
    On Error Resume Next
    Set conn = JaV3OpenConnection(config, JaV3FindQuery(config, CStr(prepared("name_0"))))
    If Err.Number <> 0 Then
        Dim openErr
        openErr = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog config, "v3 batch connection failed", openErr
        Set JaV3RunBatch = JaProblemBody(config, 500, "server_error", "Server error", "database connection failed")
        Exit Function
    End If
    On Error GoTo 0

    Set results = Server.CreateObject("Scripting.Dictionary")
    results.Add "__count", 0
    inTrans = False
    failed = False
    failStatus = 500
    failCode = "server_error"
    failTitle = "Server error"
    failDetail = ""
    failStep = -1

    On Error Resume Next
    conn.BeginTrans
    If Err.Number <> 0 Then
        failDetail = "begin transaction failed: " & Err.Description
        Err.Clear
        failed = True
    Else
        inTrans = True
    End If
    On Error GoTo 0

    ' Keyed batch: the key row is the first touch inside this same
    ' transaction (contract B.2.4). A duplicate rolls back and is resolved
    ' by lookup after the rollback, never by driver error codes alone.
    Dim batchResolve
    If Not failed Then
        If idemPresent Then
            Dim batchInsertErrText
            If Not JaV3InsertIdempotencyKey(conn, idemTable, JaIdempotencyKey(), batchFingerprint, batchInsertErrText) Then
                On Error Resume Next
                conn.RollbackTrans
                Err.Clear
                On Error GoTo 0
                inTrans = False
                Set batchResolve = JaV3ResolveIdempotency(conn, idemTable, JaIdempotencyKey(), batchFingerprint, batchInsertErrText)
                conn.Close
                Set conn = Nothing
                If CStr(batchResolve("kind")) = "replay" Then
                    Set JaV3RunBatch = batchResolve("body")
                ElseIf CStr(batchResolve("kind")) = "mismatch" Then
                    Set JaV3RunBatch = JaProblemBody(config, 409, "idempotency_mismatch", "Idempotency mismatch", "Idempotency-Key was already used for a different request")
                ElseIf CStr(batchResolve("kind")) = "in_progress" Then
                    Set JaV3RunBatch = JaProblemBody(config, 409, "idempotency_in_progress", "Idempotency in progress", "another request with this Idempotency-Key is still running")
                Else
                    Set JaV3RunBatch = JaProblemBody(config, 500, "server_error", "Server error", "key insert failed: " & CStr(batchResolve("originalError")))
                End If
                Exit Function
            End If
        End If
        For i = 0 To stepCount - 1
            Set res = JaV3ExecuteBatchStep(conn, CStr(prepared("sql_" & CStr(i))), prepared("bindings_" & CStr(i)), results, i, config, CLng(prepared("expect_" & CStr(i))), CLng(prepared("timeout_" & CStr(i))))
            If res("error") <> "" Then
                JaLog config, "v3 batch step failed", "step " & CStr(i) & ": " & CStr(res("error"))
                failStatus = CInt(res("status"))
                failCode = CStr(res("code"))
                failTitle = CStr(res("title"))
                failDetail = CStr(res("error"))
                failStep = i
                failed = True
                Exit For
            End If
            results.Add CStr(i), res("body")
            results("__count") = i + 1
        Next
    End If

    If failed Then
        If inTrans Then
            On Error Resume Next
            conn.RollbackTrans
            If Err.Number <> 0 Then
                JaLog config, "v3 batch rollback failed", Err.Description
                Err.Clear
            End If
            On Error GoTo 0
            inTrans = False
        End If
        conn.Close
        Set conn = Nothing
        Dim problemStep
        If failStep >= 0 Then
            problemStep = failStep
        Else
            problemStep = Empty
        End If
        Set JaV3RunBatch = JaProblemBodyWithStep(config, failStatus, failCode, failTitle, failDetail, problemStep)
        Exit Function
    End If

    ' Claiming (contract B.9): the rows are marked claimed inside this same
    ' transaction, after the steps. An unknown or already-claimed path rolls
    ' the whole batch back — not tied to one step, so no step index.
    If uploadsPresent Then
        Dim batchClaimRes
        Set batchClaimRes = JaV3ClaimUploads(conn, batchUploadsTable, uploadsPaths, uploadsCount)
        If Not batchClaimRes("ok") Then
            If inTrans Then
                On Error Resume Next
                conn.RollbackTrans
                If Err.Number <> 0 Then
                    JaLog config, "v3 batch rollback failed", Err.Description
                    Err.Clear
                End If
                On Error GoTo 0
                inTrans = False
            End If
            conn.Close
            Set conn = Nothing
            If CStr(batchClaimRes("error")) <> "" Then
                JaLog config, "v3 batch claim failed", CStr(batchClaimRes("error"))
                Set JaV3RunBatch = JaProblemBody(config, 500, "server_error", "Server error", CStr(batchClaimRes("error")))
            Else
                Set JaV3RunBatch = JaProblemBody(config, 409, "upload_unclaimed", "Upload not claimable", "an uploads path is unknown or already claimed")
            End If
            Exit Function
        End If
    End If

    If idemPresent Then
        Dim storeBody, storeArr, storeJson
        Set storeBody = Server.CreateObject("Scripting.Dictionary")
        ReDim storeArr(stepCount - 1)
        Dim storeIndex
        For storeIndex = 0 To stepCount - 1
            Set storeArr(storeIndex) = results(CStr(storeIndex))
        Next
        storeBody.Add "results", storeArr
        storeJson = JaJsonStringify(storeBody)
        If Not JaV3StoreIdempotencyBody(conn, idemTable, JaIdempotencyKey(), storeJson) Then
            On Error Resume Next
            conn.RollbackTrans
            Err.Clear
            On Error GoTo 0
            inTrans = False
            conn.Close
            Set conn = Nothing
            Set JaV3RunBatch = JaProblemBody(config, 500, "server_error", "Server error", "storing the idempotency response failed")
            Exit Function
        End If
    End If

    ' Commit. A commit failure still rolls back before answering, so no path
    ' leaves the transaction open.
    On Error Resume Next
    conn.CommitTrans
    If Err.Number <> 0 Then
        Dim commitErr
        commitErr = Err.Description
        Err.Clear
        conn.RollbackTrans
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        JaLog config, "v3 batch commit failed", commitErr
        conn.Close
        Set conn = Nothing
        Set JaV3RunBatch = JaProblemBody(config, 500, "server_error", "Server error", "commit failed: " & commitErr)
        Exit Function
    End If
    On Error GoTo 0
    inTrans = False
    conn.Close
    Set conn = Nothing

    Dim outBody, arr, j
    Set outBody = Server.CreateObject("Scripting.Dictionary")
    ReDim arr(stepCount - 1)
    For j = 0 To stepCount - 1
        Set arr(j) = results(CStr(j))
    Next
    outBody.Add "results", arr
    Set JaV3RunBatch = outBody
End Function

' The connection identity of a v3 query: its direct connection_string when
' present, else its "connection" name. Batch steps must all share it.
Function JaV3ConnectionKey(config, queryDef)
    Dim connStr, key
    connStr = CStr(JaDictGet(queryDef, "connection_string", ""))
    If connStr <> "" Then
        JaV3ConnectionKey = "str:" & connStr
        Exit Function
    End If
    key = CStr(JaDictGet(queryDef, "connection", ""))
    JaV3ConnectionKey = "name:" & key
End Function

' expect.affected must be a non-negative integer (Double from the JSON reader
' counts only when integral).
Function JaV3ExpectAffectedValid(value)
    Dim n
    JaV3ExpectAffectedValid = False
    If IsNull(value) Or IsEmpty(value) Then Exit Function
    If IsObject(value) Then Exit Function
    If IsArray(value) Then Exit Function
    On Error Resume Next
    n = CLng(value)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    If CDbl(value) <> CDbl(n) Then Exit Function
    If n < 0 Then Exit Function
    JaV3ExpectAffectedValid = True
End Function

' Executes ONE prepared batch step inside the open transaction. $insertId
' references are substituted into a COPY of the bindings (the prepared
' bindings stay untouched), a missing referenced insert id is 409 batch_failed,
' and a mismatched expect.affected is 409 batch_failed. Returns
' { error, status, code, title, body } where body is the step result
' { affected [, insertId] }.
Function JaV3ExecuteBatchStep(conn, sql, bindings, results, stepIndex, config, expectAffected, timeoutSeconds)
    Dim res, execBindings, refName, refIndex, resultBody, execRes
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "status", 500
    res.Add "code", "server_error"
    res.Add "title", "Server error"

    Set execBindings = Server.CreateObject("Scripting.Dictionary")
    Dim bk, copiedValue
    For Each bk In bindings.Keys
        ' A temp variable first: a Dictionary item cannot be a ByRef argument.
        ' Shallow copy on purpose: the array-elements Dictionaries are only
        ' read by JaV3BuildCommand, never mutated.
        JaAssign copiedValue, bindings(bk)
        execBindings.Add CStr(bk), copiedValue
    Next

    ' Substitute each "__refs_<name>" with the referenced step's insertId.
    For Each bk In bindings.Keys
        If Left(CStr(bk), 7) = "__refs_" Then
            refName = Mid(CStr(bk), 8)
            refIndex = CLng(bindings(bk))
            If refIndex < 0 Then
                res("error") = "parameter " & refName & " references step " & CStr(refIndex) & ", which is not earlier"
                res("status") = 409
                res("code") = "batch_failed"
                res("title") = "Batch failed"
                Set JaV3ExecuteBatchStep = res
                Exit Function
            End If
            If refIndex >= CInt(results("__count")) Then
                res("error") = "parameter " & refName & " references step " & CStr(refIndex) & ", which reported no insert id"
                res("status") = 409
                res("code") = "batch_failed"
                res("title") = "Batch failed"
                Set JaV3ExecuteBatchStep = res
                Exit Function
            End If
            Dim refBody
            Set refBody = results(CStr(refIndex))
            If Not refBody.Exists("insertId") Then
                res("error") = "parameter " & refName & " references step " & CStr(refIndex) & ", which reported no insert id"
                res("status") = 409
                res("code") = "batch_failed"
                res("title") = "Batch failed"
                Set JaV3ExecuteBatchStep = res
                Exit Function
            End If
            execBindings.Add ":" & refName, refBody("insertId")
        End If
    Next

    Set execRes = JaV3ExecuteWrite(conn, sql, execBindings, config, timeoutSeconds)
    If execRes("error") <> "" Then
        res("error") = execRes("error")
        If execRes.Exists("status") Then res("status") = execRes("status")
        If execRes.Exists("code") Then res("code") = execRes("code")
        If execRes.Exists("title") Then res("title") = execRes("title")
        Set JaV3ExecuteBatchStep = res
        Exit Function
    End If
    Set resultBody = execRes("body")

    ' A step reports insertId only when it itself inserted: JaV3ExecuteWrite
    ' applies the INSERT/REPLACE gate (contract B.2.2/B.2.3) for single writes
    ' and batch steps alike, so a non-insert step never carries a stale
    ' connection-scoped id here.

    If expectAffected >= 0 Then
        If CLng(resultBody("affected")) <> expectAffected Then
            res("error") = "step " & CStr(stepIndex) & " affected " & CStr(resultBody("affected")) & " rows, expected " & CStr(expectAffected)
            res("status") = 409
            res("code") = "batch_failed"
            res("title") = "Batch failed"
            Set JaV3ExecuteBatchStep = res
            Exit Function
        End If
    End If

    res.Add "body", resultBody
    Set JaV3ExecuteBatchStep = res
End Function

' Batch variant of JaV3BindParams (B.2.3): a `{ "$insertId": k }` object is
' the one object allowed as a scalar parameter value. It is recorded under
' "__refs_<name>" -> k in the bindings and bound NOWHERE (the placeholder gets
' its value at execution time from JaV3ExecuteBatchStep); a reference to a
' later step, to the step itself, or beyond the batch is refused (400) before
' anything runs, as is a reference for an array parameter. Every other rule is
' JaV3BindParams verbatim.
Function JaV3BindParamsBatch(config, queryDef, paramsObj, sql, serverParams, stepIndex)
    Set JaV3BindParamsBatch = JaV3BindParams2(config, queryDef, paramsObj, sql, serverParams, True, stepIndex)
End Function

' Validates and binds named parameters (B.4). Client names come from the
' query's "params" list and the request; server names come from the query's
' "server_params" list and the auth hook's supplied values only. A client-sent
' server name is refused (400); a declared server name the hook did not supply
' (or supplied as a non-scalar) is refused (403, the query never runs); an
' overlap between the two declarations is a configuration error (500). Every
' declared client name must be present, and unknown keys are refused.
'
' A name in the query's "array_params" list (declared with JaV3ArrayParams)
' must arrive as a JSON array of scalars; JaV3BuildCommand expands each :name
' occurrence into one ? per element, fed from the "__array_<name>" Dictionary
' (__count + "0".."n-1" elements) stored in bindings. An empty list, more
' than filters.max_in_values elements, a non-scalar element, a scalar sent
' for an array parameter, or an array sent for a scalar parameter is refused
' (400). An array_params name outside "params" (or in "server_params") is a
' configuration error (500); server parameters stay scalar.
'
' When allowRefs is True (batch steps, B.2.3) a scalar value may instead be a
' `{ "$insertId": k }` object naming an earlier step; it is recorded under
' "__refs_<name>" in bindings and not bound (JaV3ExecuteBatchStep substitutes
' the referenced step's insert id into a copy at execution time).
'
' Returns { error, status, code, title, bindings } where bindings maps
' ":name" -> value (or the elements Dictionary for an array parameter);
' status/code/title are set only for the 403/500 refusals.
Function JaV3BindParams(config, queryDef, paramsObj, sql, serverParams)
    Set JaV3BindParams = JaV3BindParams2(config, queryDef, paramsObj, sql, serverParams, False, -1)
End Function

Function JaV3BindParams2(config, queryDef, paramsObj, sql, serverParams, allowRefs, stepIndex)
    Dim res, declared, serverDeclared, arrayDeclared, supplied, i, keyName, valueRaw, bindings, placeholderNames
    Dim maxIn, elements
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "status", 0
    res.Add "code", "bad_request"
    res.Add "title", "Bad request"
    Set bindings = Server.CreateObject("Scripting.Dictionary")

    declared = JaDictGet(queryDef, "params", Empty)
    If Not IsArray(declared) Then declared = Array()
    serverDeclared = JaDictGet(queryDef, "server_params", Empty)
    If Not IsArray(serverDeclared) Then serverDeclared = Array()
    arrayDeclared = JaDictGet(queryDef, "array_params", Empty)
    If Not IsArray(arrayDeclared) Then arrayDeclared = Array()

    For i = 0 To UBound(serverDeclared)
        If JaV3NameInList(CStr(serverDeclared(i)), declared) Then
            res("error") = "server parameter " & CStr(serverDeclared(i)) & " is also declared as a client parameter"
            res("status") = 500
            res("code") = "server_error"
            res("title") = "Server error"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
    Next

    For i = 0 To UBound(arrayDeclared)
        If Not JaV3NameInList(CStr(arrayDeclared(i)), declared) Or JaV3NameInList(CStr(arrayDeclared(i)), serverDeclared) Then
            res("error") = "array parameter " & CStr(arrayDeclared(i)) & " is not a declared client parameter"
            res("status") = 500
            res("code") = "server_error"
            res("title") = "Server error"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
    Next

    If paramsObj Is Nothing Then
        Set supplied = Server.CreateObject("Scripting.Dictionary")
    ElseIf JaIsDict(paramsObj) Then
        Set supplied = paramsObj
    Else
        res("error") = "params must be an object"
        res.Add "bindings", bindings
        Set JaV3BindParams2 = res
        Exit Function
    End If

    Dim k
    For Each k In supplied.Keys
        If JaV3NameInList(CStr(k), serverDeclared) Then
            res("error") = "server-supplied parameter must not be sent: " & CStr(k)
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
        If Not JaV3NameInList(CStr(k), declared) Then
            res("error") = "unknown parameter: " & CStr(k)
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
        JaAssign valueRaw, supplied(k)
        If JaV3NameInList(CStr(k), arrayDeclared) Then
            ' A $insertId reference is valid only for scalar parameters.
            If allowRefs And JaIsDict(valueRaw) Then
                res("error") = "parameter " & CStr(k) & " is an array parameter and cannot carry a $insertId reference"
                res.Add "bindings", bindings
                Set JaV3BindParams2 = res
                Exit Function
            End If
            ' An array parameter: a JSON array of scalars, bounded by the
            ' same filters.max_in_values as the in/notin filters. Stored as
            ' an elements Dictionary; JaV3BuildCommand expands each :name
            ' occurrence into one ? per element.
            If Not IsArray(valueRaw) Then
                res("error") = "parameter " & CStr(k) & " must be an array"
                res.Add "bindings", bindings
                Set JaV3BindParams2 = res
                Exit Function
            End If
            Set elements = Server.CreateObject("Scripting.Dictionary")
            elements.Add "__count", 0
            If Not JaCollectScalarArray(valueRaw, elements) Then
                res("error") = "parameter " & CStr(k) & " elements must be scalar"
                res.Add "bindings", bindings
                Set JaV3BindParams2 = res
                Exit Function
            End If
            maxIn = 100
            If config.Exists("filters") Then
                If JaIsDict(config("filters")) Then
                    maxIn = JaIntParam(JaDictGet(config("filters"), "max_in_values", 100), 100)
                    If maxIn < 1 Then maxIn = 1
                End If
            End If
            If CInt(elements("__count")) < 1 Or CInt(elements("__count")) > maxIn Then
                res("error") = "parameter " & CStr(k) & " must hold 1 to " & maxIn & " values"
                res.Add "bindings", bindings
                Set JaV3BindParams2 = res
                Exit Function
            End If
            bindings.Add "__array_" & CStr(k), elements
        ElseIf allowRefs And JaIsDict(valueRaw) Then
            ' Batch $insertId reference (B.2.3): recorded, not bound. The
            ' referenced step must be earlier; anything else is refused now.
            Dim refIndex
            refIndex = JaV3InsertRefIndex(valueRaw)
            If refIndex < 0 Then
                res("error") = "parameter " & CStr(k) & " is not a valid $insertId reference"
                res.Add "bindings", bindings
                Set JaV3BindParams2 = res
                Exit Function
            End If
            If refIndex >= stepIndex Then
                res("error") = "parameter " & CStr(k) & " references step " & CStr(refIndex) & ", which is not earlier"
                res.Add "bindings", bindings
                Set JaV3BindParams2 = res
                Exit Function
            End If
            bindings.Add "__refs_" & CStr(k), refIndex
        ElseIf Not JaIsScalar(valueRaw) Then
            res("error") = "parameter " & CStr(k) & " must be a scalar"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        Else
            bindings.Add ":" & CStr(k), valueRaw
        End If
    Next

    For i = 0 To UBound(declared)
        keyName = CStr(declared(i))
        If Not supplied.Exists(keyName) Then
            res("error") = "missing declared parameter: " & keyName
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
    Next

    ' Server parameters bind only from the hook: a declared name with no
    ' supplied scalar never runs the query (403 forbidden).
    For i = 0 To UBound(serverDeclared)
        keyName = CStr(serverDeclared(i))
        ' Nested Ifs: VBScript does not short-circuit Or, and JaIsDict on a
        ' non-object value must never be evaluated.
        If serverParams Is Nothing Then
            res("error") = "missing server parameter: " & keyName
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
        If Not JaIsDict(serverParams) Then
            res("error") = "missing server parameter: " & keyName
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
        If Not serverParams.Exists(keyName) Then
            res("error") = "missing server parameter: " & keyName
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
        JaAssign valueRaw, serverParams(keyName)
        If Not JaIsScalar(valueRaw) Then
            res("error") = "server parameter " & keyName & " must be a scalar"
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
        bindings.Add ":" & keyName, valueRaw
    Next

    Set placeholderNames = JaV3SqlPlaceholders(sql)
    For i = 0 To CInt(placeholderNames("__count")) - 1
        keyName = CStr(placeholderNames(CStr(i)))
        If Not JaV3NameInList(keyName, declared) And Not JaV3NameInList(keyName, serverDeclared) Then
            res("error") = "sql placeholder :" & keyName & " is not a declared parameter"
            res.Add "bindings", bindings
            Set JaV3BindParams2 = res
            Exit Function
        End If
    Next

    res.Add "bindings", bindings
    Set JaV3BindParams2 = res
End Function

' The first SQL keyword of a statement, lowercased, after leading whitespace
' and comments (-- line comments, # line comments, C-style block comments).
' Returns "" when no keyword is found. Used by the batch insert-id rule
' (contract B.2.3): only INSERT/REPLACE steps may report a connection-scoped
' insert id.
Function JaV3SqlFirstKeyword(sql)
    Dim s, i, ch, startPos, endPos
    JaV3SqlFirstKeyword = ""
    s = CStr(sql)
    i = 1
    Do While i <= Len(s)
        ch = Mid(s, i, 1)
        If ch = " " Or ch = vbTab Or ch = vbCr Or ch = vbLf Then
            i = i + 1
        ElseIf ch = "#" Then
            i = i + 1
            Do While i <= Len(s) And Mid(s, i, 1) <> vbLf
                i = i + 1
            Loop
        ElseIf ch = "-" And i < Len(s) And Mid(s, i + 1, 1) = "-" Then
            i = i + 2
            Do While i <= Len(s) And Mid(s, i, 1) <> vbLf
                i = i + 1
            Loop
        ElseIf ch = "/" And i < Len(s) And Mid(s, i + 1, 1) = "*" Then
            endPos = InStr(i + 2, s, "*/")
            If endPos = 0 Then Exit Function
            i = endPos + 2
        Else
            Exit Do
        End If
    Loop
    startPos = i
    Do While i <= Len(s)
        ch = Mid(s, i, 1)
        If (ch >= "a" And ch <= "z") Or (ch >= "A" And ch <= "Z") Or ch = "_" Then
            i = i + 1
        Else
            Exit Do
        End If
    Loop
    If i > startPos Then
        JaV3SqlFirstKeyword = LCase(Mid(s, startPos, i - startPos))
    End If
End Function

' The step index of a `{ "$insertId": k }` object, or -1 when it is not
' exactly that shape (the one object a batch step parameter may carry).
Function JaV3InsertRefIndex(value)
    Dim k, raw
    JaV3InsertRefIndex = -1
    If Not JaIsDict(value) Then Exit Function
    If value.Count <> 1 Then Exit Function
    If Not value.Exists("$insertId") Then Exit Function
    JaAssign raw, value("$insertId")
    If IsNull(raw) Or IsEmpty(raw) Then Exit Function
    If IsObject(raw) Then Exit Function
    If IsArray(raw) Then Exit Function
    On Error Resume Next
    k = CLng(raw)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    If CDbl(raw) <> CDbl(k) Then Exit Function
    If k < 0 Then Exit Function
    JaV3InsertRefIndex = k
End Function

Function JaV3NameInList(nameValue, list)
    Dim i
    JaV3NameInList = False
    If Not IsArray(list) Then Exit Function
    For i = LBound(list) To UBound(list)
        If CStr(list(i)) = CStr(nameValue) Then
            JaV3NameInList = True
            Exit Function
        End If
    Next
End Function

' Collects distinct :name placeholders from SQL text (in order), as a
' Dictionary with "__count".
Function JaV3SqlPlaceholders(sql)
    Dim out, i, ch, nameBuf, inName, s, nxt, prevCh
    Set out = Server.CreateObject("Scripting.Dictionary")
    out.Add "__count", 0
    s = CStr(sql)
    nameBuf = ""
    inName = False
    prevCh = ""
    For i = 1 To Len(s)
        ch = Mid(s, i, 1)
        If inName Then
            If JaV3IsNameChar(ch) Then
                nameBuf = nameBuf & ch
            Else
                JaV3AddPlaceholder out, nameBuf
                nameBuf = ""
                inName = False
            End If
        ElseIf ch = ":" And i < Len(s) And prevCh <> ":" Then
            ' A :: cast is not a placeholder.
            nxt = Mid(s, i + 1, 1)
            If JaV3IsNameStart(nxt) Then inName = True
        End If
        prevCh = ch
    Next
    If inName Then JaV3AddPlaceholder out, nameBuf
    Set JaV3SqlPlaceholders = out
End Function

Function JaV3IsNameStart(ch)
    JaV3IsNameStart = ((ch >= "A" And ch <= "Z") Or (ch >= "a" And ch <= "z") Or ch = "_")
End Function

Function JaV3IsNameChar(ch)
    JaV3IsNameChar = (JaV3IsNameStart(ch) Or (ch >= "0" And ch <= "9"))
End Function

Sub JaV3AddPlaceholder(ByRef out, ByVal nameValue)
    If nameValue = "" Then Exit Sub
    If out.Exists(nameValue) Then Exit Sub
    ' Indexed key for ordered access; a name can never be a bare digit
    ' (placeholders start with a letter or underscore), so no collision.
    out.Add CStr(out("__count")), nameValue
    out.Add nameValue, nameValue
    out("__count") = CInt(out("__count")) + 1
End Sub

' Validates filter objects against the query allowlist and builds an AND
' fragment (or "1 = 1") plus bound values (B.5).
' Returns { error, fragment, values }.
Function JaV3BuildFilters(config, queryDef, filterObj)
    Dim res, allowed, values, parts, i, filter, col, opName, valueRaw
    Dim arrValues, count, maxIn, clause, j, markerCount

    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "fragment", "1 = 1"
    Set values = Server.CreateObject("Scripting.Dictionary")
    values.Add "__count", 0
    res.Add "values", values
    Set parts = Server.CreateObject("Scripting.Dictionary")
    parts.Add "__count", 0

    allowed = JaDictGet(queryDef, "filters", Empty)

    If IsEmpty(filterObj) Or IsNull(filterObj) Then
        Set JaV3BuildFilters = res
        Exit Function
    End If
    If Not IsArray(filterObj) Then
        res("error") = "filter must be an array"
        Set JaV3BuildFilters = res
        Exit Function
    End If
    If UBound(filterObj) - LBound(filterObj) + 1 = 0 Then
        Set JaV3BuildFilters = res
        Exit Function
    End If

    If Not IsArray(allowed) Then
        res("error") = "query does not accept filters"
        Set JaV3BuildFilters = res
        Exit Function
    End If
    markerCount = JaCountSubstring(CStr(JaDictGet(queryDef, "sql", "")), "{filters}")
    If markerCount <> 1 Then
        res("error") = "query does not accept filters"
        Set JaV3BuildFilters = res
        Exit Function
    End If

    maxIn = 100
    If config.Exists("filters") Then
        If JaIsDict(config("filters")) Then
            maxIn = JaIntParam(JaDictGet(config("filters"), "max_in_values", 100), 100)
            If maxIn < 1 Then maxIn = 1
        End If
    End If

    For i = LBound(filterObj) To UBound(filterObj)
        JaAssign filter, filterObj(i)
        If Not JaIsDict(filter) Then
            res("error") = "filter entry is not an object"
            Set JaV3BuildFilters = res
            Exit Function
        End If
        col = JaToString(JaDictGet(filter, "column", ""))
        ' Canonical lowercase op only: the contract is case-sensitive, so
        ' "EQ" is an unknown operator, never normalized.
        opName = JaToString(JaDictGet(filter, "op", ""))
        JaAssign valueRaw, JaDictGet(filter, "value", Empty)

        If col = "" Or opName = "" Then
            res("error") = "column or op missing"
            Set JaV3BuildFilters = res
            Exit Function
        End If
        If Not JaIsAllowedColumn(col, allowed) Or Not JaColumnNameValid(col) Then
            res("error") = "column " & col & " not allowed"
            Set JaV3BuildFilters = res
            Exit Function
        End If

        Set arrValues = Server.CreateObject("Scripting.Dictionary")
        arrValues.Add "__count", 0

        Select Case opName
            Case "eq", "ne", "lt", "lte", "gt", "gte", "like"
                If Not JaIsScalar(valueRaw) Then
                    res("error") = "filter value must be scalar"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                arrValues.Add "0", valueRaw
                arrValues("__count") = 1
                clause = col & " " & JaV3Operator(opName) & " ?"
            Case "in", "notin"
                If Not IsArray(valueRaw) Then
                    res("error") = "in/notin expects an array"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                If Not JaCollectScalarArray(valueRaw, arrValues) Then
                    res("error") = "filter values must be scalar"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                count = CInt(arrValues("__count"))
                If count < 1 Or count > maxIn Then
                    res("error") = "in/notin list must hold 1 to " & maxIn & " values"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                clause = col & " " & JaV3Operator(opName) & " (" & JaPlaceholders(count) & ")"
            Case "between"
                If Not IsArray(valueRaw) Then
                    res("error") = "between expects an array of 2"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                If Not JaCollectScalarArray(valueRaw, arrValues) Then
                    res("error") = "filter values must be scalar"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                If CInt(arrValues("__count")) <> 2 Then
                    res("error") = "between expects exactly 2 values"
                    Set JaV3BuildFilters = res
                    Exit Function
                End If
                clause = col & " BETWEEN ? AND ?"
            Case Else
                res("error") = "unknown operator: " & opName
                Set JaV3BuildFilters = res
                Exit Function
        End Select

        parts.Add CStr(parts("__count")), clause
        parts("__count") = CInt(parts("__count")) + 1
        For j = 0 To CInt(arrValues("__count")) - 1
            values.Add CStr(values("__count")), arrValues(CStr(j))
            values("__count") = CInt(values("__count")) + 1
        Next
    Next

    If CInt(parts("__count")) > 0 Then
        res("fragment") = JaJoinParts(parts, " AND ")
    End If
    Set JaV3BuildFilters = res
End Function

Function JaV3Operator(opName)
    Select Case LCase(CStr(opName))
        Case "eq": JaV3Operator = "="
        Case "ne": JaV3Operator = "<>"
        Case "lt": JaV3Operator = "<"
        Case "lte": JaV3Operator = "<="
        Case "gt": JaV3Operator = ">"
        Case "gte": JaV3Operator = ">="
        Case "like": JaV3Operator = "LIKE"
        Case "in": JaV3Operator = "IN"
        Case "notin": JaV3Operator = "NOT IN"
        Case Else: JaV3Operator = ""
    End Select
End Function

' Strict integer parse for page/size (B.6): digits only. Returns False when
' the text is not a plain non-negative integer.
Function JaV3StrictInt(textValue, ByRef outValue)
    Dim s, re
    JaV3StrictInt = False
    s = Trim(CStr(textValue))
    Set re = New RegExp
    re.Pattern = "^[0-9]+$"
    re.Global = False
    If Not re.Test(s) Then Exit Function
    On Error Resume Next
    outValue = CLng(s)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    JaV3StrictInt = True
End Function

' Builds an ADODB.Command from a SQL template. Walks the template left to
' right: a :name placeholder becomes ? with its bound value appended, and the
' {filters} marker becomes the filter fragment with its values appended in
' order. extraValues (if any) are appended last. This keeps ADO parameter order
' identical to the placeholder order in the final statement.
Function JaV3BuildCommand(conn, sql, paramBindings, filterValues, extraValues, ByRef res, timeoutSeconds)
    Dim cmd, finalSql, i, ch, nameBuf, inName, s, count, prevCh
    Set cmd = Server.CreateObject("ADODB.Command")
    Set cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText
    ' The per-statement time limit (contract B.3.1): CommandTimeout is in
    ' whole seconds, exactly the configured shape. 0 leaves the ADO
    ' default (30) untouched, which is exactly today's behaviour.
    If CLng(timeoutSeconds) > 0 Then
        On Error Resume Next
        cmd.CommandTimeout = CLng(timeoutSeconds)
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
    End If

    s = CStr(sql)
    finalSql = ""
    nameBuf = ""
    inName = False
    prevCh = ""
    i = 1
    Do While i <= Len(s)
        If Mid(s, i, 9) = "{filters}" Then
            If inName Then
                JaV3AppendNamedParam cmd, paramBindings, nameBuf, res
                finalSql = finalSql & JaV3ArrayPlaceholders(paramBindings, nameBuf)
                nameBuf = ""
                inName = False
            End If
            finalSql = finalSql & CStr(filterValues("__fragment"))
            For count = 0 To CInt(filterValues("__count")) - 1
                cmd.Parameters.Append JaCreateParam(cmd, "f" & count, filterValues(CStr(count)))
            Next
            i = i + 9
            prevCh = "}"
        Else
            ch = Mid(s, i, 1)
            If inName Then
                If JaV3IsNameChar(ch) Then
                    nameBuf = nameBuf & ch
                    i = i + 1
                Else
                    ' The terminating character is consumed in the next pass.
                    JaV3AppendNamedParam cmd, paramBindings, nameBuf, res
                    finalSql = finalSql & JaV3ArrayPlaceholders(paramBindings, nameBuf)
                    nameBuf = ""
                    inName = False
                End If
            ElseIf ch = ":" And i < Len(s) And prevCh <> ":" Then
                If JaV3IsNameStart(Mid(s, i + 1, 1)) Then
                    inName = True
                Else
                    finalSql = finalSql & ch
                End If
                i = i + 1
            Else
                finalSql = finalSql & ch
                i = i + 1
            End If
            prevCh = ch
        End If
    Loop
    If inName Then
        JaV3AppendNamedParam cmd, paramBindings, nameBuf, res
        finalSql = finalSql & JaV3ArrayPlaceholders(paramBindings, nameBuf)
    End If

    If res("error") = "" Then
        For count = 0 To CInt(extraValues("__count")) - 1
            cmd.Parameters.Append JaCreateParam(cmd, "x" & count, extraValues(CStr(count)))
        Next
        cmd.CommandText = finalSql
    End If
    Set JaV3BuildCommand = cmd
End Function

Sub JaV3AppendNamedParam(ByVal cmd, ByVal paramBindings, ByVal nameValue, ByRef res)
    Dim v, elements, j, elem
    If res("error") <> "" Then Exit Sub
    ' An array parameter binds from its "__array_<name>" elements Dictionary:
    ' the caller emits one ? per element, in order, never concatenated.
    If paramBindings.Exists("__array_" & nameValue) Then
        Set elements = paramBindings("__array_" & nameValue)
        For j = 0 To CInt(elements("__count")) - 1
            JaAssign elem, elements(CStr(j))
            cmd.Parameters.Append JaCreateParam(cmd, "p" & CStr(cmd.Parameters.Count) & "_" & nameValue & "_" & CStr(j), elem)
        Next
        Exit Sub
    End If
    If Not paramBindings.Exists(":" & nameValue) Then
        res("error") = "unbound placeholder :" & nameValue
        Exit Sub
    End If
    JaAssign v, paramBindings(":" & nameValue)
    ' ADO parameter names must be unique even when :name occurs twice.
    cmd.Parameters.Append JaCreateParam(cmd, "p" & CStr(cmd.Parameters.Count) & "_" & nameValue, v)
End Sub

' The ? placeholders for one array-parameter occurrence: one per element,
' comma-separated, matching the values JaV3AppendNamedParam binds in order.
Function JaV3ArrayPlaceholders(paramBindings, nameValue)
    Dim elements, n, j, s
    JaV3ArrayPlaceholders = "?"
    If Not paramBindings.Exists("__array_" & nameValue) Then Exit Function
    Set elements = paramBindings("__array_" & nameValue)
    n = CInt(elements("__count"))
    If n < 1 Then Exit Function
    s = ""
    For j = 0 To n - 1
        If j > 0 Then s = s & ", "
        s = s & "?"
    Next
    JaV3ArrayPlaceholders = s
End Function

' Prepares the filter values Dictionary for JaV3BuildCommand: adds the
' fragment text under "__fragment".
Function JaV3FilterValues(fragment, values)
    Dim out, i
    Set out = Server.CreateObject("Scripting.Dictionary")
    out.Add "__fragment", CStr(fragment)
    out.Add "__count", CInt(values("__count"))
    For i = 0 To CInt(values("__count")) - 1
        out.Add CStr(i), values(CStr(i))
    Next
    Set JaV3FilterValues = out
End Function

' ----------------------------------------------------------------------
' Keyset (cursor) paging (contract B.6). The cursor is base64url of the small
' JSON object { "v": 1, "values": [...] } — minted by JaV3MintCursor, checked
' by JaV3CursorValues. Classic ASP has no base64 built in, so the two helpers
' below hand-roll it: encode from the JSON text's UTF-8 bytes (ADODB.Stream),
' decode by table (a value of -1 marks a character outside the alphabet).
' ----------------------------------------------------------------------

' The alphabet index of one base64url character, or -1 outside A-Za-z0-9-_.
Function JaV3B64UrlValue(ch)
    Dim code
    JaV3B64UrlValue = -1
    code = AscW(ch)
    If code >= 65 And code <= 90 Then
        JaV3B64UrlValue = code - 65
    ElseIf code >= 97 And code <= 122 Then
        JaV3B64UrlValue = code - 71
    ElseIf code >= 48 And code <= 57 Then
        JaV3B64UrlValue = code + 4
    ElseIf ch = "-" Then
        JaV3B64UrlValue = 62
    ElseIf ch = "_" Then
        JaV3B64UrlValue = 63
    End If
End Function

' The base64url alphabet character of an index 0 to 63.
Function JaV3B64UrlChar(indexValue)
    If indexValue < 26 Then
        JaV3B64UrlChar = Chr(65 + indexValue)
    ElseIf indexValue < 52 Then
        JaV3B64UrlChar = Chr(71 + indexValue)
    ElseIf indexValue < 62 Then
        JaV3B64UrlChar = Chr(indexValue - 4)
    ElseIf indexValue = 62 Then
        JaV3B64UrlChar = "-"
    Else
        JaV3B64UrlChar = "_"
    End If
End Function

' The UTF-8 bytes of textValue as a zero-based Variant array of
' numbers 0..255 (surrogate pairs and lone surrogates read as their
' U+FFFD replacement, never an error). Hand-rolled because an
' ADODB.Stream binary read's byte elements cannot be read back in
' VBScript (Err 13), and JaJsonStringify already emits \uXXXX escapes
' for anything outside ASCII, so cursor JSON is plain ASCII here.
Function JaV3Utf8Bytes(textValue)
    Dim out(), n, i, cp, hi, lo
    n = 0
    For i = 1 To Len(textValue)
        cp = AscW(Mid(textValue, i, 1))
        ' AscW returns a signed Integer: code units U+8000..U+FFFF (all
        ' Hangul, and every surrogate half) come back negative and would
        ' otherwise read as below 128, emitting a negative "byte".
        If cp < 0 Then cp = cp + 65536
        If cp >= 55296 And cp <= 56319 Then
            ' High surrogate: pair it with the following low one, else U+FFFD.
            hi = cp
            cp = 65533
            If i < Len(textValue) Then
                lo = AscW(Mid(textValue, i + 1, 1))
                If lo < 0 Then lo = lo + 65536
                If lo >= 56320 And lo <= 57343 Then
                    cp = 65536 + (hi - 55296) * 1024 + (lo - 56320)
                    i = i + 1
                End If
            End If
        ElseIf cp >= 56320 And cp <= 57343 Then
            cp = 65533
        End If
        If cp < 128 Then
            ReDim Preserve out(n)
            out(n) = cp
            n = n + 1
        ElseIf cp < 2048 Then
            ReDim Preserve out(n + 1)
            out(n) = 192 + (cp \ 64)
            out(n + 1) = 128 + (cp Mod 64)
            n = n + 2
        ElseIf cp < 65536 Then
            ReDim Preserve out(n + 2)
            out(n) = 224 + (cp \ 4096)
            out(n + 1) = 128 + ((cp \ 64) Mod 64)
            out(n + 2) = 128 + (cp Mod 64)
            n = n + 3
        Else
            ReDim Preserve out(n + 3)
            out(n) = 240 + (cp \ 262144)
            out(n + 1) = 128 + ((cp \ 4096) Mod 64)
            out(n + 2) = 128 + ((cp \ 64) Mod 64)
            out(n + 3) = 128 + (cp Mod 64)
            n = n + 4
        End If
    Next
    If n = 0 Then
        JaV3Utf8Bytes = Array()
    Else
        JaV3Utf8Bytes = out
    End If
End Function

' Encodes text (the cursor JSON) as unpadded base64url over its UTF-8 bytes:
' a non-ASCII column value must survive the round trip exactly.
Function JaV3Base64UrlEncode(textValue)
    Dim bytes, total, groups, g, b1, b2, b3, outText
    JaV3Base64UrlEncode = ""
    ' UTF-8 bytes by hand (JaV3Utf8Bytes): ADODB.Stream.Read's byte
    ' SAFEARRAY elements cannot be read back in VBScript (Err 13 on
    ' every element access), which broke every minted cursor.
    bytes = JaV3Utf8Bytes(CStr(textValue))
    If Not IsArray(bytes) Then Exit Function
    total = UBound(bytes) - LBound(bytes) + 1
    If total < 1 Then Exit Function
    groups = (total + 2) \ 3
    outText = ""
    For g = 0 To groups - 1
        b1 = 0
        b2 = 0
        b3 = 0
        If g * 3 < total Then b1 = CInt(bytes(g * 3))
        If g * 3 + 1 < total Then b2 = CInt(bytes(g * 3 + 1))
        If g * 3 + 2 < total Then b3 = CInt(bytes(g * 3 + 2))
        outText = outText & JaV3B64UrlChar((b1 \ 4) And 63)
        outText = outText & JaV3B64UrlChar(((b1 And 3) * 16 + (b2 \ 16)) And 63)
        If g * 3 + 1 < total Then
            outText = outText & JaV3B64UrlChar(((b2 And 15) * 4 + (b3 \ 64)) And 63)
        End If
        If g * 3 + 2 < total Then
            outText = outText & JaV3B64UrlChar(b3 And 63)
        End If
    Next
    JaV3Base64UrlEncode = outText
End Function

' Decodes an unpadded base64url cursor back to its JSON text. Returns "" on
' any malformed input (the caller refuses it as 400 bad_request): a character
' outside the alphabet (padding included — minted cursors carry none), a
' length of 1 mod 4, or a UTF-8 decode failure.
Function JaV3Base64UrlDecode(cursorText)
    Dim s, total, groups
    Dim bytes(), byteCount, g, idx, v1, v2, v3, v4, b1, b2, b3
    Dim haveLow, i, ch
    JaV3Base64UrlDecode = ""
    s = Trim(CStr(cursorText))
    total = Len(s)
    If total < 1 Then Exit Function
    If (total Mod 4) = 1 Then Exit Function
    For i = 1 To total
        ch = Mid(s, i, 1)
        If JaV3B64UrlValue(ch) < 0 Then Exit Function
    Next
    groups = (total + 3) \ 4
    ' Bytes collected by hand, decoded by JaV3Utf8Text: an ADODB.Stream
    ' round trip cannot be trusted here (its binary read elements are
    ' unreadable in VBScript, and WriteText/ReadText reshapes bytes).
    byteCount = 0
    For g = 0 To groups - 1
        idx = g * 4
        v1 = JaV3B64UrlValue(Mid(s, idx + 1, 1))
        v2 = JaV3B64UrlValue(Mid(s, idx + 2, 1))
        v3 = 0
        v4 = 0
        haveLow = False
        If idx + 3 <= total Then v3 = JaV3B64UrlValue(Mid(s, idx + 3, 1))
        If idx + 4 <= total Then
            v4 = JaV3B64UrlValue(Mid(s, idx + 4, 1))
            haveLow = True
        End If
        b1 = v1 * 4 + (v2 \ 16)
        ReDim Preserve bytes(byteCount)
        bytes(byteCount) = b1 And 255
        byteCount = byteCount + 1
        ' The tail group: 2 characters carry 1 byte, 3 characters carry 2.
        If idx + 3 <= total Then
            b2 = (v2 And 15) * 16 + (v3 \ 4)
            ReDim Preserve bytes(byteCount)
            bytes(byteCount) = b2 And 255
            byteCount = byteCount + 1
        End If
        If haveLow Then
            b3 = (v3 And 3) * 64 + v4
            ReDim Preserve bytes(byteCount)
            bytes(byteCount) = b3 And 255
            byteCount = byteCount + 1
        End If
    Next
    JaV3Base64UrlDecode = JaV3Utf8Text(bytes)
End Function

' The text for a UTF-8 byte array (numbers 0..255), or "" when the
' bytes are not valid UTF-8 (an overlong form, a truncated sequence
' or a surrogate half included) — the inverse of JaV3Utf8Bytes.
Function JaV3Utf8Text(bytes)
    Dim outText, i, n, b0, cp
    JaV3Utf8Text = ""
    If Not IsArray(bytes) Then Exit Function
    n = UBound(bytes) - LBound(bytes) + 1
    If n < 1 Then Exit Function
    outText = ""
    i = LBound(bytes)
    Do While i <= UBound(bytes)
        b0 = CLng(bytes(i))
        If b0 < 128 Then
            outText = outText & Chr(b0)
            i = i + 1
        ElseIf b0 >= 194 And b0 <= 223 Then
            If i + 1 > UBound(bytes) Then Exit Function
            If Not JaV3Utf8Cont(bytes(i + 1)) Then Exit Function
            cp = (b0 And 31) * 64 + (CLng(bytes(i + 1)) And 63)
            outText = outText & ChrW(cp)
            i = i + 2
        ElseIf b0 >= 224 And b0 <= 239 Then
            If i + 2 > UBound(bytes) Then Exit Function
            If Not JaV3Utf8Cont(bytes(i + 1)) Then Exit Function
            If Not JaV3Utf8Cont(bytes(i + 2)) Then Exit Function
            cp = (b0 And 15) * 4096 + (CLng(bytes(i + 1)) And 63) * 64 + (CLng(bytes(i + 2)) And 63)
            If cp < 2048 Then Exit Function
            If cp >= 55296 And cp <= 57343 Then Exit Function
            outText = outText & ChrW(cp)
            i = i + 3
        ElseIf b0 >= 240 And b0 <= 244 Then
            If i + 3 > UBound(bytes) Then Exit Function
            If Not JaV3Utf8Cont(bytes(i + 1)) Then Exit Function
            If Not JaV3Utf8Cont(bytes(i + 2)) Then Exit Function
            If Not JaV3Utf8Cont(bytes(i + 3)) Then Exit Function
            cp = (b0 And 7) * 262144 + (CLng(bytes(i + 1)) And 63) * 4096 + (CLng(bytes(i + 2)) And 63) * 64 + (CLng(bytes(i + 3)) And 63)
            If cp < 65536 Then Exit Function
            If cp > 1114111 Then Exit Function
            cp = cp - 65536
            outText = outText & ChrW(55296 + (cp \ 1024)) & ChrW(56320 + (cp Mod 1024))
            i = i + 4
        Else
            Exit Function
        End If
    Loop
    JaV3Utf8Text = outText
End Function

Function JaV3Utf8Cont(byteValue)
    Dim b
    JaV3Utf8Cont = False
    b = CLng(byteValue)
    If b >= 128 And b <= 191 Then JaV3Utf8Cont = True
End Function

' Decodes and validates a received keyset cursor (contract B.6): base64url of
' { "v": 1, "values": [...] } with exactly arity scalar values. Returns a
' Dictionary { ok, values } where values is an array; anything else is
' { ok: False } and the caller answers 400 bad_request. Strings, numbers and
' booleans pass; null, objects and arrays never do.
Function JaV3CursorValues(cursorText, arity)
    Dim res, jsonText, parsed, valuesArr, count, i, item, vt
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "ok", False
    Set valuesArr = Server.CreateObject("Scripting.Dictionary")
    valuesArr.Add "__count", 0
    res.Add "values", valuesArr
    jsonText = JaV3Base64UrlDecode(cursorText)
    If jsonText = "" Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    On Error Resume Next
    JaAssign parsed, JaJsonParse(jsonText)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Set JaV3CursorValues = res
        Exit Function
    End If
    On Error GoTo 0
    If Not JaIsDict(parsed) Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If parsed.Count <> 2 Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If Not parsed.Exists("v") Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If Not parsed.Exists("values") Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    Dim versionValue, rawValues
    JaAssign versionValue, parsed("v")
    If IsNull(versionValue) Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If IsObject(versionValue) Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If IsArray(versionValue) Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If VarType(versionValue) = vbString Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    If CDbl(versionValue) <> 1 Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    JaAssign rawValues, parsed("values")
    If Not IsArray(rawValues) Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    count = UBound(rawValues) - LBound(rawValues) + 1
    If count <> CLng(arity) Then
        Set JaV3CursorValues = res
        Exit Function
    End If
    For i = LBound(rawValues) To UBound(rawValues)
        JaAssign item, rawValues(i)
        If Not JaIsScalar(item) Then
            Set JaV3CursorValues = res
            Exit Function
        End If
        If IsNull(item) Then
            Set JaV3CursorValues = res
            Exit Function
        End If
        vt = VarType(item)
        If vt <> vbString Then
            If vt <> vbBoolean Then
                If vt <> vbInteger Then
                    If vt <> vbLong Then
                        If vt <> vbDouble Then
                            If vt <> vbSingle Then
                                Set JaV3CursorValues = res
                                Exit Function
                            End If
                        End If
                    End If
                End If
            End If
        End If
        valuesArr(CStr(valuesArr("__count"))) = item
        valuesArr("__count") = CLng(valuesArr("__count")) + 1
    Next
    res("ok") = True
    Set JaV3CursorValues = res
End Function

' Mints the opaque cursor of one row Dictionary: base64url of
' { "v": 1, "values": [...] } with the row's keyset values. Returns ""
' (with errorText set) when a keyset column is missing from the row or NULL
' in it — a configuration error (500), never a guessed page position.
Function JaV3MintCursor(columns, row, ByRef errorText)
    Dim payload, valuesArr, i, entry, columnName, value, jsonText
    JaV3MintCursor = ""
    errorText = ""
    Set payload = Server.CreateObject("Scripting.Dictionary")
    payload.Add "v", 1
    If IsArray(columns) Then
        If UBound(columns) >= LBound(columns) Then
            ReDim valuesArr(UBound(columns) - LBound(columns))
            For i = LBound(columns) To UBound(columns)
                JaAssign entry, columns(i)
                columnName = CStr(JaDictGet(entry, "column", ""))
                If Not row.Exists(columnName) Then
                    errorText = "keyset column " & columnName & " is missing from the result row"
                    Set JaV3MintCursor = ""
                    Exit Function
                End If
                JaAssign value, row(columnName)
                If IsNull(value) Then
                    errorText = "keyset column " & columnName & " is NULL in a result row"
                    Set JaV3MintCursor = ""
                    Exit Function
                End If
                If Not JaIsScalar(value) Then
                    errorText = "keyset column " & columnName & " is not a scalar in a result row"
                    Set JaV3MintCursor = ""
                    Exit Function
                End If
                valuesArr(i - LBound(columns)) = value
            Next
        Else
            valuesArr = Array()
        End If
    Else
        valuesArr = Array()
    End If
    payload.Add "values", valuesArr
    jsonText = JaJsonStringify(payload)
    JaV3MintCursor = JaV3Base64UrlEncode(jsonText)
    If JaV3MintCursor = "" Then
        errorText = "cursor encoding failed"
    End If
End Function

' The keyset columns a query declares, validated the way JaV3KeysetProblems
' (the configuration check, below) validates them: 1 to 3 {column, order}
' entries, identifier-pattern columns, none repeated, order asc|desc.
' Returns { error, columns } where columns is the declared array; a broken
' declaration is a configuration error (500) on a keyset read so SQL is
' never built from a bad column.
Function JaV3KeysetColumnsOrError(queryDef)
    Dim res, declared, i, entry, columnName, orderName, j, otherEntry, otherName
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    declared = JaDictGet(queryDef, "keyset", Empty)
    If Not IsArray(declared) Then
        res("error") = "keyset must declare 1 to 3 columns"
        Set JaV3KeysetColumnsOrError = res
        Exit Function
    End If
    If UBound(declared) - LBound(declared) + 1 < 1 Then
        res("error") = "keyset must declare 1 to 3 columns"
        Set JaV3KeysetColumnsOrError = res
        Exit Function
    End If
    If UBound(declared) - LBound(declared) + 1 > 3 Then
        res("error") = "keyset must declare 1 to 3 columns"
        Set JaV3KeysetColumnsOrError = res
        Exit Function
    End If
    For i = LBound(declared) To UBound(declared)
        JaAssign entry, declared(i)
        If Not JaIsDict(entry) Then
            res("error") = "each keyset entry must be an object with a column and an order"
            Set JaV3KeysetColumnsOrError = res
            Exit Function
        End If
        columnName = CStr(JaDictGet(entry, "column", ""))
        If Not JaColumnNameValid(columnName) Then
            res("error") = "keyset column is not a valid identifier"
            Set JaV3KeysetColumnsOrError = res
            Exit Function
        End If
        For j = LBound(declared) To i - 1
            JaAssign otherEntry, declared(j)
            otherName = CStr(JaDictGet(otherEntry, "column", ""))
            If otherName = columnName Then
                res("error") = "keyset column " & columnName & " is repeated"
                Set JaV3KeysetColumnsOrError = res
                Exit Function
            End If
        Next
        orderName = CStr(JaDictGet(entry, "order", ""))
        If orderName <> "asc" Then
            If orderName <> "desc" Then
                res("error") = "keyset column " & columnName & " must declare order asc or desc"
                Set JaV3KeysetColumnsOrError = res
                Exit Function
            End If
        End If
    Next
    res.Add "columns", declared
    Set JaV3KeysetColumnsOrError = res
End Function

' True when an ADO execution failure reports a command stopped by its
' CommandTimeout (contract B.3.1) — and only these signals, nothing more:
' ADO error -2 (SQL Server timeout expired, what CommandTimeout surfaces
' as), and the provider wording "timeout expired" / "execution timeout"
' in the error description. SQL Server error 105 is deliberately NOT
' matched: it is "Unclosed quotation mark after the character string",
' a syntax error. The OLE DB failure HRESULT is not matched either
' (every failure carries it). Anything else keeps the generic 500.
' timeoutSeconds is the statement's configured limit; 0 (unset) never
' matches, so an unlimited statement can never become a false 504.
Function JaV3IsTimeoutError(conn, errNumber, errDescription, timeoutSeconds)
    Dim descLow
    JaV3IsTimeoutError = False
    If CLng(timeoutSeconds) <= 0 Then Exit Function
    If CLng(errNumber) = -2 Then
        JaV3IsTimeoutError = True
        Exit Function
    End If
    descLow = LCase(CStr(errDescription))
    If InStr(descLow, "timeout expired") > 0 Then
        JaV3IsTimeoutError = True
        Exit Function
    End If
    If InStr(descLow, "execution timeout") > 0 Then
        JaV3IsTimeoutError = True
        Exit Function
    End If
End Function

' Executes a plain v3 read: { "data": rows }.
Function JaV3ExecuteRead(conn, sql, fragment, paramBindings, filterValues, timeoutSeconds)
    Dim res, cmd, rs, rows, body, fv, extra
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "status", 500
    res.Add "code", "server_error"
    res.Add "title", "Server error"

    Set fv = JaV3FilterValues(fragment, filterValues)
    Set extra = Server.CreateObject("Scripting.Dictionary")
    extra.Add "__count", 0
    Set cmd = JaV3BuildCommand(conn, sql, paramBindings, fv, extra, res, timeoutSeconds)
    If res("error") <> "" Then
        Set JaV3ExecuteRead = res
        Exit Function
    End If

    On Error Resume Next
    Set rs = cmd.Execute
    Dim execErrNum, execErrDesc
    execErrNum = Err.Number
    execErrDesc = Err.Description
    If execErrNum <> 0 Then
        Err.Clear
        res("error") = "execute failed: " & execErrDesc
        If JaV3IsTimeoutError(conn, execErrNum, execErrDesc, CLng(timeoutSeconds)) Then
            res("status") = 504
            res("code") = "timeout"
            res("title") = "Query timeout"
            res("error") = res("error") & " (query timeout after " & CStr(CLng(timeoutSeconds)) & "s)"
        End If
        Set cmd = Nothing
        On Error GoTo 0
        Set JaV3ExecuteRead = res
        Exit Function
    End If
    On Error GoTo 0

    rows = JaRecordsetToArray(rs)
    rs.Close
    Set rs = Nothing
    Set cmd = Nothing

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "data", rows
    res.Add "body", body
    Set JaV3ExecuteRead = res
End Function

' Executes one keyset page (contract B.6). The filtered SQL is wrapped
' exactly as page paging wraps it, plus the portable row-value condition
' (c1 > ?) OR (c1 = ? AND c2 > ?) (with < for desc columns), the keyset
' ORDER BY, and a size + 1 row limit in the configured paging dialect. All
' cursor values are bound (appended after the configured SQL's own values,
' exactly where their placeholders sit). No COUNT ever runs and no OFFSET
' grows with depth. Returns { error, body } or { error, status, ... }:
' a malformed cursor is the caller's 400 (status 400 here), a missing/NULL
' keyset column in a row is this function's 500 (status 500 here).
Function JaV3ExecuteKeyset(conn, sql, fragment, paramBindings, filterValues, columns, cursorValues, pageSize, config, timeoutSeconds)
    Dim res, dialect, cmdPage, rsPage, rows, rowCount, hasMore, nextCursor, cursorError
    Dim fv, extra, pageSql, condition, orderBy, i, j, entry, columnName, orderName
    Dim term, cmp, cursorDict
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "status", 0

    dialect = "limit"
    If config.Exists("paging") Then
        If JaIsDict(config("paging")) Then
            dialect = LCase(JaToString(JaDictGet(config("paging"), "dialect", "limit")))
        End If
    End If

    condition = ""
    Set fv = JaV3FilterValues(fragment, filterValues)
    Set extra = Server.CreateObject("Scripting.Dictionary")
    extra.Add "__count", 0
    If Not cursorValues Is Nothing Then
        Set cursorDict = cursorValues
        Dim terms, termCount
        Set terms = Server.CreateObject("Scripting.Dictionary")
        terms.Add "__count", 0
        termCount = 0
        For i = LBound(columns) To UBound(columns)
            JaAssign entry, columns(i)
            columnName = CStr(JaDictGet(entry, "column", ""))
            orderName = CStr(JaDictGet(entry, "order", "asc"))
            If orderName = "desc" Then
                cmp = "<"
            Else
                cmp = ">"
            End If
            term = "("
            For j = LBound(columns) To i - 1
                JaAssign entry, columns(j)
                term = term & CStr(JaDictGet(entry, "column", "")) & " = ? AND "
                extra.Add CStr(extra("__count")), cursorDict(CStr(j - LBound(columns)))
                extra("__count") = CLng(extra("__count")) + 1
            Next
            JaAssign entry, columns(i)
            term = term & columnName & " " & cmp & " ?)"
            extra.Add CStr(extra("__count")), cursorDict(CStr(i - LBound(columns)))
            extra("__count") = CLng(extra("__count")) + 1
            terms.Add CStr(termCount), term
            termCount = termCount + 1
            terms("__count") = termCount
        Next
        condition = " WHERE " & JaJoinParts(terms, " OR ")
    End If

    orderBy = ""
    For i = LBound(columns) To UBound(columns)
        JaAssign entry, columns(i)
        columnName = CStr(JaDictGet(entry, "column", ""))
        orderName = CStr(JaDictGet(entry, "order", "asc"))
        If orderBy <> "" Then orderBy = orderBy & ", "
        orderBy = orderBy & columnName & " " & UCase(orderName)
    Next

    Dim limitIndex
    limitIndex = CLng(extra("__count"))
    If dialect = "offset_fetch" Then
        ' OFFSET 0 ROWS FETCH NEXT ? ROWS ONLY carries the size only.
        pageSql = "SELECT * FROM (" & sql & ") AS ja_page" & condition & " ORDER BY " & orderBy & " OFFSET 0 ROWS FETCH NEXT ? ROWS ONLY"
    Else
        pageSql = "SELECT * FROM (" & sql & ") AS ja_page" & condition & " ORDER BY " & orderBy & " LIMIT ?"
    End If
    extra.Add CStr(limitIndex), CLng(pageSize) + 1
    extra("__count") = limitIndex + 1

    Set cmdPage = JaV3BuildCommand(conn, pageSql, paramBindings, fv, extra, res, timeoutSeconds)
    If res("error") <> "" Then
        res("status") = 500
        Set JaV3ExecuteKeyset = res
        Exit Function
    End If

    On Error Resume Next
    Set rsPage = cmdPage.Execute
    Dim keysetErrNum, keysetErrDesc
    keysetErrNum = Err.Number
    keysetErrDesc = Err.Description
    If keysetErrNum <> 0 Then
        Err.Clear
        res("error") = "keyset query failed: " & keysetErrDesc
        res("status") = 500
        If JaV3IsTimeoutError(conn, keysetErrNum, keysetErrDesc, CLng(timeoutSeconds)) Then
            res("status") = 504
            res("error") = res("error") & " (query timeout after " & CStr(CLng(timeoutSeconds)) & "s)"
        End If
        Set cmdPage = Nothing
        On Error GoTo 0
        Set JaV3ExecuteKeyset = res
        Exit Function
    End If
    On Error GoTo 0

    rows = JaRecordsetToArray(rsPage)
    rsPage.Close
    Set rsPage = Nothing
    Set cmdPage = Nothing

    rowCount = 0
    If IsArray(rows) Then rowCount = UBound(rows) - LBound(rows) + 1
    hasMore = False
    If CLng(rowCount) > CLng(pageSize) Then
        hasMore = True
        Dim trimmedRows(), trimIndex
        ReDim trimmedRows(CLng(pageSize) - 1)
        For trimIndex = 0 To CLng(pageSize) - 1
            Set trimmedRows(trimIndex) = rows(LBound(rows) + trimIndex)
        Next
        rows = trimmedRows
    End If

    nextCursor = Null
    If hasMore Then
        Dim lastRow
        Set lastRow = rows(UBound(rows))
        nextCursor = JaV3MintCursor(columns, lastRow, cursorError)
        If cursorError <> "" Then
            res("error") = cursorError
            res("status") = 500
            Set JaV3ExecuteKeyset = res
            Exit Function
        End If
    End If

    Dim body, pageObj
    Set pageObj = Server.CreateObject("Scripting.Dictionary")
    pageObj.Add "size", CLng(pageSize)
    pageObj.Add "hasMore", hasMore
    If IsNull(nextCursor) Then
        pageObj.Add "next", Null
    Else
        pageObj.Add "next", CStr(nextCursor)
    End If

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "data", rows
    body.Add "page", pageObj
    res.Add "body", body
    Set JaV3ExecuteKeyset = res
End Function

' ----------------------------------------------------------------------
' The v3 configuration check (docs/backend-contract.md Part B,
' "configuration check"): validates every v3 query definition ahead of
' requests and returns the complete list of problems — one plain sentence
' per problem, prefixed with the query name — instead of reporting the
' first failure at request time. The request path is unchanged:
' JaV3BindParams / JaV3BuildFilters keep refusing the same broken query
' with the same 500; this routine only reports the same problems earlier,
' once per application start on the first v3 request (JaV3CheckConfigOnce
' below, logged with JaLog).
'
' The helpers here are the single reading of the placeholder tokens
' (JaV3SqlPlaceholders, which already ignores :: casts), the filter column
' identifier (JaColumnNameValid) and the idempotency table identifier
' (JaV3IdempotencyTableValid); the request path calls them too, so the two
' cannot drift.
' ----------------------------------------------------------------------

' True when a declared parameter name collides with a name the engines
' generate: the filter bindings (ja_f0, ja_f1, …, plus their BETWEEN/IN
' splits ja_f0a/ja_f0b/ja_f0_0), the paging bindings (ja_limit, ja_offset)
' and the array-expansion bindings (ja_a1_0, …) and the keyset cursor
' bindings (ja_k0_1, …). ASP numbers its bindings
' positionally (?), so the generated names never overwrite a binding here
' the way they could in the named-binding adapters; the collision rule is
' still reported, because the contract applies it in every adapter.
Function JaV3ParamNameReserved(nameValue)
    Dim s, rest, ch, hasDigit, tail, i
    JaV3ParamNameReserved = False
    s = CStr(nameValue)
    If s = "ja_limit" Then
        JaV3ParamNameReserved = True
        Exit Function
    End If
    If s = "ja_offset" Then
        JaV3ParamNameReserved = True
        Exit Function
    End If
    ' ja_f<digits>[a|b|_<digits>]
    If Left(s, 4) = "ja_f" Then
        rest = Mid(s, 5)
        hasDigit = False
        i = 1
        Do While i <= Len(rest)
            ch = Mid(rest, i, 1)
            If ch >= "0" And ch <= "9" Then
                hasDigit = True
                i = i + 1
            Else
                Exit Do
            End If
        Loop
        If hasDigit Then
            tail = Mid(rest, i)
            If tail = "" Then
                JaV3ParamNameReserved = True
                Exit Function
            End If
            If tail = "a" Or tail = "b" Then
                JaV3ParamNameReserved = True
                Exit Function
            End If
            If Left(tail, 1) = "_" Then
                If Len(tail) > 1 Then
                    Dim tailRest, j
                    tailRest = Mid(tail, 2)
                    Dim tailDigits
                    tailDigits = True
                    For j = 1 To Len(tailRest)
                        ch = Mid(tailRest, j, 1)
                        If Not (ch >= "0" And ch <= "9") Then tailDigits = False
                    Next
                    If tailDigits Then
                        JaV3ParamNameReserved = True
                        Exit Function
                    End If
                End If
            End If
        End If
    End If
    ' ja_a<digits>_<digits> and ja_k<digits>_<digits> (keyset cursor bindings)
    If Left(s, 4) = "ja_a" Or Left(s, 4) = "ja_k" Then
        rest = Mid(s, 5)
        hasDigit = False
        i = 1
        Do While i <= Len(rest)
            ch = Mid(rest, i, 1)
            If ch >= "0" And ch <= "9" Then
                hasDigit = True
                i = i + 1
            Else
                Exit Do
            End If
        Loop
        If hasDigit Then
            If Mid(rest, i, 1) = "_" Then
                If Len(rest) > i Then
                    Dim aTail, k
                    aTail = Mid(rest, i + 1)
                    Dim aDigits
                    aDigits = True
                    For k = 1 To Len(aTail)
                        ch = Mid(aTail, k, 1)
                        If Not (ch >= "0" And ch <= "9") Then aDigits = False
                    Next
                    If aDigits Then
                        JaV3ParamNameReserved = True
                        Exit Function
                    End If
                End If
            End If
        End If
    End If
End Function

' Appends one problem sentence to the problems Dictionary (kept as
' "__count" + "0".."n-1", the shape the other helpers in this file use).
Sub JaV3AddProblem(problems, sentence)
    Dim idx
    idx = CLng(problems("__count"))
    problems.Add CStr(idx), sentence
    problems("__count") = idx + 1
End Sub

' True when the connection a query names exists: a direct
' "connection_string" on the query, or a "connection" name present in
' config("connections") (the same resolution JaV3ConnectionString uses;
' JaV3ConnectionString uses; JaV3OpenConnection raises otherwise).
' The configuration problems of one query's "keyset" declaration (contract
' B.3/B.6): a read-only declaration of 1 to 3 {column, order} entries, each
' column matching the filter identifier pattern (JaColumnNameValid), none
' repeated, order asc|desc. The columns must be NOT NULL and together
' identify a row uniquely (end with a unique key) — a schema requirement
' documented wherever a keyset is declared. JaV3KeysetColumnsOrError applies
' the same rules at request time, so the two cannot drift. Returns a
' Dictionary { "__count": n, "0": sentence, ... } (no query-name prefix).
Function JaV3KeysetProblems(queryDef, kindValue)
    Dim problems, declared, count, i, entry, columnName, orderName, j, otherEntry, otherName, pk
    Set problems = Server.CreateObject("Scripting.Dictionary")
    problems.Add "__count", 0
    If Not queryDef.Exists("keyset") Then
        Set JaV3KeysetProblems = problems
        Exit Function
    End If
    If kindValue = "write" Then
        JaV3AddProblem problems, "a write query must not declare a keyset."
        Set JaV3KeysetProblems = problems
        Exit Function
    End If
    declared = JaDictGet(queryDef, "keyset", Empty)
    If Not IsArray(declared) Then
        JaV3AddProblem problems, "the keyset must declare 1 to 3 columns."
        Set JaV3KeysetProblems = problems
        Exit Function
    End If
    count = UBound(declared) - LBound(declared) + 1
    If count < 1 Then
        JaV3AddProblem problems, "the keyset must declare 1 to 3 columns."
        Set JaV3KeysetProblems = problems
        Exit Function
    End If
    If count > 3 Then
        JaV3AddProblem problems, "the keyset must declare 1 to 3 columns."
        Set JaV3KeysetProblems = problems
        Exit Function
    End If
    For i = LBound(declared) To UBound(declared)
        JaAssign entry, declared(i)
        If Not JaIsDict(entry) Then
            JaV3AddProblem problems, "each keyset entry must be an object with a column and an order."
        Else
            columnName = CStr(JaDictGet(entry, "column", ""))
            If Not JaColumnNameValid(columnName) Then
                JaV3AddProblem problems, "a keyset column is not a valid identifier."
            Else
                For j = LBound(declared) To i - 1
                    JaAssign otherEntry, declared(j)
                    If JaIsDict(otherEntry) Then
                        otherName = CStr(JaDictGet(otherEntry, "column", ""))
                        If otherName = columnName Then
                            JaV3AddProblem problems, "keyset column " & columnName & " is repeated."
                        End If
                    End If
                Next
                orderName = CStr(JaDictGet(entry, "order", ""))
                If orderName <> "asc" Then
                    If orderName <> "desc" Then
                        JaV3AddProblem problems, "keyset column " & columnName & " must declare order asc or desc."
                    End If
                End If
            End If
        End If
    Next
    Set JaV3KeysetProblems = problems
End Function

Function JaV3ConnectionExists(config, queryDef)
    Dim connections, key
    JaV3ConnectionExists = False
    If CStr(JaDictGet(queryDef, "connection_string", "")) <> "" Then
        JaV3ConnectionExists = True
        Exit Function
    End If
    key = CStr(JaDictGet(queryDef, "connection", ""))
    If key = "" Then Exit Function
    If config.Exists("connections") Then
        Set connections = config("connections")
        JaV3ConnectionExists = connections.Exists(key)
    End If
End Function

' The idempotency table name configured for a connection entry (a plain
' connection string carries none; a JaV3ConnectionDef Dictionary may).
Function JaV3ConnectionTable(entry)
    JaV3ConnectionTable = ""
    If JaIsDict(entry) Then
        JaV3ConnectionTable = CStr(JaDictGet(entry, "idempotency_table", ""))
    End If
End Function

' Validates every v3 query definition in config and returns a Dictionary
' { "__count": n, "0": sentence, … } — one plain sentence per problem,
' prefixed with the query name ("<name>: <sentence>"); connection problems
' name the connection instead ("connection <name>: …"); the paging dialect
' problem carries no prefix. An empty count means the configuration is
' valid. Never raises: a malformed definition is reported, not thrown.
Function JaV3CheckConfig(config)
    Dim problems, connections, dialect, queries, qname, queryDef
    Dim kind, sql, hasSql, declared, serverDeclared, arrayDeclared, filters
    Dim markerCount, placeholders, i, j, paramName, keysetProblems, kp
    Set problems = Server.CreateObject("Scripting.Dictionary")
    problems.Add "__count", 0

    ' A configured idempotency table name must be a plain or
    ' schema-qualified identifier (the rule JaV3IdempotencyTableOrProblem
    ' applies at request time); an unset one is fine (keyed writes then
    ' refuse 400).
    If config.Exists("connections") Then
        Set connections = config("connections")
        Dim connName, connEntry, connTable
        For Each connName In connections.Keys
            JaAssign connEntry, connections(connName)
            connTable = JaV3ConnectionTable(connEntry)
            ' Empty means no table configured (fine); anything else must be
            ' a valid identifier (nested Ifs: VBScript has no short-circuit).
            If connTable <> "" Then
                If Not JaV3IdempotencyTableValid(connTable) Then
                    JaV3AddProblem problems, "connection " & CStr(connName) & ": the configured idempotency table name is not a valid identifier."
                End If
            End If
        Next
    End If

    ' The shared query manifest (contract B.3.2): a missing or unparsable
    ' manifest is reported (inline queries are still checked and still
    ' serve); a name declared in both places is reported once per name and
    ' skipped in the per-query loop below (its inline definition is checked
    ' there as the inline one, so it is not double-reported). Manifest
    ' queries are merged into config("queries") by JaV3LoadManifest, so the
    ' loop below checks them with the same rules. The loader runs first
    ' here (cheap after the first request: it stats the file and parses
    ' the cached text), so the check sees the merged set even when it is
    ' the first v3 touch of the application, and reads the duplicate set
    ' and broken flag from this request's own config.
    JaV3LoadManifest config
    If JaV3ManifestBroken(config) Then
        Dim manifestPathValue
        manifestPathValue = ""
        If config.Exists("query_manifest") Then
            manifestPathValue = CStr(JaDictGet(config, "query_manifest", ""))
        End If
        JaV3AddProblem problems, "the configured query manifest (" & manifestPathValue & ") could not be read or parsed."
    End If
    Dim manifestDups, manifestDupCount
    Set manifestDups = Nothing
    If config.Exists("__manifest_duplicates") Then
        JaAssign manifestDups, config("__manifest_duplicates")
    End If
    If JaIsDict(manifestDups) Then
        manifestDupCount = CLng(manifestDups("__count"))
        Dim manifestDupName
        For Each manifestDupName In manifestDups.Keys
            If CStr(manifestDupName) <> "__count" Then
                JaV3AddProblem problems, CStr(manifestDupName) & ": the query is declared both inline and in the query manifest."
            End If
        Next
    End If

    ' Upload tracking (contract B.9.1): the configured table name must be a
    ' plain or schema-qualified identifier (the rule JaUploadsTableFor
    ' applies at request time), its connection must exist, and
    ' tracking_ttl_hours must be a positive number when set. Unset tracking
    ' is fine.
    If JaUploadTrackingConfigured(config) Then
        Dim trackingTable
        trackingTable = JaUploadTrackingTable(config)
        If Not JaV3IdempotencyTableValid(trackingTable) Then
            JaV3AddProblem problems, "the configured uploads tracking table name is not a valid identifier."
        End If
        Dim trackingConnName, trackingConnStr
        trackingConnName = JaUploadTrackingConnection(config)
        trackingConnStr = JaUploadTrackingConnectionString(config, trackingConnName)
        If trackingConnStr = "" Then
            JaV3AddProblem problems, "the uploads tracking connection it names does not exist."
        End If
        Dim trackingTtlRaw, trackingTtlValue
        trackingTtlRaw = JaUploadTrackingTtlHours(config)
        On Error Resume Next
        trackingTtlValue = CDbl(trackingTtlRaw)
        If Err.Number <> 0 Then
            Err.Clear
            JaV3AddProblem problems, "the configured uploads tracking ttl_hours must be a positive number."
        ElseIf trackingTtlValue <= 0 Then
            JaV3AddProblem problems, "the configured uploads tracking ttl_hours must be a positive number."
        End If
        On Error GoTo 0
    End If

    ' Query time limits (contract B.3.1): the adapter-wide default
    ' (query_timeout) and every per-query "timeout" must be positive
    ' integers in whole seconds when set. JaV3TimeoutValue is the single
    ' reading: 0 means unset OR invalid, so validity is tested against
    ' presence -- a present entry whose value reads 0 is invalid.
    If config.Exists("query_timeout") Then
        If JaV3TimeoutValue(config("query_timeout")) = 0 Then
            JaV3AddProblem problems, "the configured default query timeout (query_timeout) must be a positive integer in whole seconds."
        End If
    End If

    ' The paging dialect (paging.dialect here and in .NET; the other
    ' adapters page with LIMIT/OFFSET only) must name a known dialect. An
    ' unknown value falls back to LIMIT at request time in .NET, so this
    ' only reports it.
    dialect = ""
    If config.Exists("paging") Then
        If JaIsDict(config("paging")) Then
            dialect = LCase(JaToString(JaDictGet(config("paging"), "dialect", "")))
        End If
    End If
    If dialect <> "" Then
        If dialect <> "limit" Then
            If dialect <> "offset_fetch" Then
                JaV3AddProblem problems, "the configured paging dialect """ & dialect & """ is not valid; use ""limit"" or ""offset_fetch""."
            End If
        End If
    End If

    If config.Exists("queries") Then
        Set queries = config("queries")
        For Each qname In queries.Keys
            JaAssign queryDef, queries(qname)
            ' Nested Ifs throughout: VBScript evaluates both sides of And/Or,
            ' so a member call must never ride on the same line (the static
            ' check in scripts/check-asp.py guards this for the whole tree).
            ' A manifest duplicate was already reported above; its inline
            ' definition is kept here, so skip it (no double report).
            If JaV3ManifestDuplicate(config, qname) Then
                ' duplicate: reported once above, not checked again here
            ElseIf Not JaIsDict(queryDef) Then
                JaV3AddProblem problems, CStr(qname) & ": the query definition is not an object."
            Else
                If queryDef.Exists("timeout") Then
                    If JaV3TimeoutValue(queryDef("timeout")) = 0 Then
                        JaV3AddProblem problems, CStr(qname) & ": timeout must be a positive integer in whole seconds."
                    End If
                End If
                kind = CStr(JaDictGet(queryDef, "kind", ""))
                If kind <> "read" Then
                    If kind <> "write" Then
                        JaV3AddProblem problems, CStr(qname) & ": kind must be read or write."
                    End If
                End If
                sql = CStr(JaDictGet(queryDef, "sql", ""))
                hasSql = (Trim(sql) <> "")
                If Not hasSql Then
                    JaV3AddProblem problems, CStr(qname) & ": sql is missing or empty."
                End If
                If Not JaV3ConnectionExists(config, queryDef) Then
                    JaV3AddProblem problems, CStr(qname) & ": the connection it names does not exist."
                End If

                declared = JaDictGet(queryDef, "params", Empty)
                If Not IsArray(declared) Then declared = Array()
                serverDeclared = JaDictGet(queryDef, "server_params", Empty)
                If Not IsArray(serverDeclared) Then serverDeclared = Array()
                arrayDeclared = JaDictGet(queryDef, "array_params", Empty)
                If Not IsArray(arrayDeclared) Then arrayDeclared = Array()
                filters = JaDictGet(queryDef, "filters", Empty)
                If Not IsArray(filters) Then filters = Array()

                For i = 0 To UBound(serverDeclared)
                    If JaV3NameInList(CStr(serverDeclared(i)), declared) Then
                        JaV3AddProblem problems, CStr(qname) & ": server parameter " & CStr(serverDeclared(i)) & " is also declared as a client parameter."
                    End If
                Next
                For i = 0 To UBound(arrayDeclared)
                    If Not JaV3NameInList(CStr(arrayDeclared(i)), declared) Then
                        JaV3AddProblem problems, CStr(qname) & ": array parameter " & CStr(arrayDeclared(i)) & " is not a declared client parameter."
                    Else
                        If JaV3NameInList(CStr(arrayDeclared(i)), serverDeclared) Then
                            JaV3AddProblem problems, CStr(qname) & ": array parameter " & CStr(arrayDeclared(i)) & " is also declared as a server parameter."
                        End If
                    End If
                Next
                For i = 0 To UBound(declared)
                    paramName = CStr(declared(i))
                    If JaV3ParamNameReserved(paramName) Then
                        JaV3AddProblem problems, CStr(qname) & ": parameter " & paramName & " collides with a name the engine generates."
                    End If
                Next
                For i = 0 To UBound(serverDeclared)
                    paramName = CStr(serverDeclared(i))
                    If JaV3ParamNameReserved(paramName) Then
                        JaV3AddProblem problems, CStr(qname) & ": parameter " & paramName & " collides with a name the engine generates."
                    End If
                Next

                markerCount = 0
                If hasSql Then
                    markerCount = CLng(JaCountSubstring(sql, "{filters}"))
                End If
                If kind = "write" Then
                    If markerCount > 0 Then
                        JaV3AddProblem problems, CStr(qname) & ": a write query must not contain a {filters} marker."
                    End If
                End If
                If kind = "read" Then
                    If UBound(filters) >= LBound(filters) Then
                        If markerCount <> 1 Then
                            JaV3AddProblem problems, CStr(qname) & ": a read that lists filter columns must contain exactly one {filters} marker."
                        End If
                    End If
                    If markerCount > 0 Then
                        If UBound(filters) < LBound(filters) Then
                            JaV3AddProblem problems, CStr(qname) & ": a read with a {filters} marker must list at least one filter column."
                        End If
                    End If
                End If
                For i = LBound(filters) To UBound(filters)
                    If Not JaColumnNameValid(CStr(filters(i))) Then
                        JaV3AddProblem problems, CStr(qname) & ": filter column " & CStr(filters(i)) & " is not a valid identifier."
                    End If
                Next
                Set keysetProblems = JaV3KeysetProblems(queryDef, kind)
                For kp = 0 To CLng(keysetProblems("__count")) - 1
                    JaV3AddProblem problems, CStr(qname) & ": " & CStr(keysetProblems(CStr(kp)))
                Next

                If hasSql Then
                    Set placeholders = JaV3SqlPlaceholders(sql)
                    For i = 0 To CLng(placeholders("__count")) - 1
                        paramName = CStr(placeholders(CStr(i)))
                        If Not JaV3NameInList(paramName, declared) Then
                            If Not JaV3NameInList(paramName, serverDeclared) Then
                                JaV3AddProblem problems, CStr(qname) & ": placeholder :" & paramName & " is not declared."
                            End If
                        End If
                    Next
                    For i = LBound(declared) To UBound(declared)
                        paramName = CStr(declared(i))
                        If Not placeholders.Exists(paramName) Then
                            JaV3AddProblem problems, CStr(qname) & ": declared parameter " & paramName & " is not used in the sql."
                        End If
                    Next
                    For i = LBound(serverDeclared) To UBound(serverDeclared)
                        paramName = CStr(serverDeclared(i))
                        If Not placeholders.Exists(paramName) Then
                            JaV3AddProblem problems, CStr(qname) & ": declared parameter " & paramName & " is not used in the sql."
                        End If
                    Next
                End If
            End If
        Next
    End If

    Set JaV3CheckConfig = problems
End Function

' Runs the configuration check once per application start and logs each
' problem with JaLog. Called on the first v3 request (JaHandleQueryV3);
' the Application-scoped flag keeps every later request free of the cost.
' A recycle of the application pool clears the flag and the check runs
' again on the next first request. Never raises: a failed check itself is
' logged and the request proceeds exactly as before.
Sub JaV3CheckConfigOnce(config)
    Dim flagValue, checked, problems, i, checkErr
    On Error Resume Next
    ' Fast path: read the flag without the lock first. Once the first
    ' request has run the check the flag is set for this application
    ' lifetime, so every later v3 request returns here without ever taking
    ' the global Application lock. An Err on the unlocked read falls
    ' through to the locked section below, which re-reads under the lock.
    flagValue = Application("ja_v3_config_checked")
    If Err.Number <> 0 Then
        Err.Clear
    End If
    On Error GoTo 0
    If flagValue = True Then Exit Sub
    On Error Resume Next
    ' The flag was unset (or unreadable): take the lock only now, so two
    ' first requests racing after a recycle do not both run the check. The
    ' flag is re-read under the lock before anything runs.
    Application.Lock
    If Err.Number <> 0 Then
        Err.Clear
        Application.Unlock
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        Exit Sub
    End If
    flagValue = Application("ja_v3_config_checked")
    If Err.Number <> 0 Then
        Err.Clear
        Application.Unlock
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        Exit Sub
    End If
    If flagValue = True Then
        Application.Unlock
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        Exit Sub
    End If
    Application("ja_v3_config_checked") = True
    If Err.Number <> 0 Then
        Err.Clear
        Application.Unlock
        If Err.Number <> 0 Then Err.Clear
        On Error GoTo 0
        Exit Sub
    End If
    checked = True
    Application.Unlock
    If Err.Number <> 0 Then Err.Clear
    On Error GoTo 0
    ' Only the request that found the flag unset (checked under the lock
    ' above) continues here; every later request returned already.
    If Not checked Then Exit Sub

    On Error Resume Next
    Set problems = JaV3CheckConfig(config)
    checkErr = Err.Number
    If checkErr <> 0 Then
        Dim checkDetail
        checkDetail = Err.Description
        Err.Clear
        On Error GoTo 0
        JaLog config, "v3 configuration check failed", checkDetail
        Exit Sub
    End If
    On Error GoTo 0
    If problems Is Nothing Then Exit Sub
    For i = 0 To CLng(problems("__count")) - 1
        JaLog config, "v3 configuration problem", CStr(problems(CStr(i)))
    Next
End Sub

' True when the connection's DBMS Name property (the signal the existing
' SQL Server detector reads) names one of the databases that give a
' consistent snapshot without read locks -- MySQL/MariaDB, PostgreSQL or
' SQLite. Detection needs no new setting and must stay narrow: the DBMS
' Name value only, never a substring search over the whole connection
' string. Unreadable properties, or any other database (SQL Server
' included), keep the default isolation level -- it is never raised,
' because REPEATABLE READ there takes shared locks on everything the COUNT
' reads and would block writers. (The paging.dialect setting says nothing
' about the DBMS: PostgreSQL and DB2 accept OFFSET ... FETCH too.)
Function JaDbmsNameIsSnapshotDb(conn)
    Dim dbmsName
    JaDbmsNameIsSnapshotDb = False
    dbmsName = ""
    On Error Resume Next
    dbmsName = LCase(CStr(conn.Properties("DBMS Name").Value))
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        Exit Function
    End If
    On Error GoTo 0
    If InStr(dbmsName, "mysql") > 0 Then JaDbmsNameIsSnapshotDb = True
    If InStr(dbmsName, "maria") > 0 Then JaDbmsNameIsSnapshotDb = True
    If InStr(dbmsName, "postgres") > 0 Then JaDbmsNameIsSnapshotDb = True
    If InStr(dbmsName, "sqlite") > 0 Then JaDbmsNameIsSnapshotDb = True
End Function

' ADO IsolationLevelEnum (adXact*): adXactReadUncommitted = 256,
' adXactReadCommitted = 4096, adXactRepeatableRead = 65536,
' adXactSerializable = 1048576. Any other value (a small integer such as 6)
' raises an error when assigned; a failed assignment is handled by the
' caller (clear and continue at the default level), never fatal.
Const JA_ADACT_REPEATABLE_READ = 65536

' Executes a paged v3 read. With a total requested (the default, B.6):
' { "data": rows, "page": { page, size, total } }, the COUNT and the page
' query inside one ADO transaction on this connection, committed or rolled
' back on every path. With total=false: no COUNT runs, size + 1 rows are
' fetched, at most size returned, and the envelope is
' { page, size, hasMore } with no total field.
Function JaV3ExecutePaged(conn, sql, fragment, paramBindings, filterValues, pageNum, pageSize, wantTotal, config, timeoutSeconds)
    Dim res, countSql, cmdCount, rsCount, total, dialect
    Dim cmdPage, rsPage, rows, body, pageObj, offset, fv, extra, pagingExtra, pageSql
    Dim inTrans, transErr, hasMore, fetchSize, rowCount, beginErr

    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "status", 500
    res.Add "code", "server_error"
    res.Add "title", "Server error"
    Set fv = JaV3FilterValues(fragment, filterValues)

    dialect = "limit"
    If config.Exists("paging") Then
        If JaIsDict(config("paging")) Then
            dialect = LCase(JaToString(JaDictGet(config("paging"), "dialect", "limit")))
        End If
    End If

    offset = (pageNum - 1) * pageSize

    ' With a total requested, COUNT and page run in one transaction on this
    ' connection (B.6), ended on every path: commit after both succeed, roll
    ' back on any failure. Snapshot isolation is requested only where the
    ' DBMS Name says MySQL/MariaDB, PostgreSQL or SQLite; every other
    ' database keeps its default level (never raised).
    inTrans = False
    hasMore = False
    fetchSize = pageSize
    If wantTotal Then
        ' Setting the isolation level and beginning the transaction are two
        ' separate error-prone steps, each checked immediately (nothing may
        ' sit between a call and its Err check under On Error Resume Next):
        ' a failed level assignment clears and continues at the default
        ' level -- the read must still work -- while only a BeginTrans
        ' failure fails the read.
        On Error Resume Next
        If JaDbmsNameIsSnapshotDb(conn) Then conn.IsolationLevel = JA_ADACT_REPEATABLE_READ
        If Err.Number <> 0 Then Err.Clear
        conn.BeginTrans
        If Err.Number <> 0 Then
            beginErr = Err.Description
            Err.Clear
            On Error GoTo 0
            res("error") = "begin transaction failed: " & beginErr
            Set JaV3ExecutePaged = res
            Exit Function
        End If
        On Error GoTo 0
        inTrans = True
    Else
        fetchSize = pageSize + 1
    End If

    If wantTotal Then
        countSql = "SELECT COUNT(*) FROM (" & sql & ") AS ja_count"
        Set extra = Server.CreateObject("Scripting.Dictionary")
        extra.Add "__count", 0
        ' The fragment marker inside the count template is replaced by the walk.
        Set cmdCount = JaV3BuildCommand(conn, countSql, paramBindings, fv, extra, res, timeoutSeconds)
        If res("error") <> "" Then
            If inTrans Then
                On Error Resume Next
                conn.RollbackTrans
                Err.Clear
                On Error GoTo 0
            End If
            Set JaV3ExecutePaged = res
            Exit Function
        End If

        On Error Resume Next
        Set rsCount = cmdCount.Execute
        Dim countErrNum, countErrDesc
        countErrNum = Err.Number
        countErrDesc = Err.Description
        If countErrNum <> 0 Then
            res("error") = "count failed: " & countErrDesc
            If JaV3IsTimeoutError(conn, countErrNum, countErrDesc, CLng(timeoutSeconds)) Then
                res("status") = 504
                res("code") = "timeout"
                res("title") = "Query timeout"
                res("error") = res("error") & " (query timeout after " & CStr(CLng(timeoutSeconds)) & "s)"
            End If
            Err.Clear
            Set cmdCount = Nothing
            If inTrans Then
                conn.RollbackTrans
                Err.Clear
                inTrans = False
            End If
            On Error GoTo 0
            Set JaV3ExecutePaged = res
            Exit Function
        End If
        On Error GoTo 0
        total = 0
        If Not rsCount.EOF Then total = CLng(rsCount.Fields(0).Value)
        rsCount.Close
        Set rsCount = Nothing
        Set cmdCount = Nothing
    End If

    Set pagingExtra = Server.CreateObject("Scripting.Dictionary")
    If dialect = "offset_fetch" Then
        ' OFFSET ? ROWS FETCH NEXT ? ROWS ONLY takes offset then size.
        pageSql = "SELECT * FROM (" & sql & ") AS ja_page ORDER BY (SELECT NULL) OFFSET ? ROWS FETCH NEXT ? ROWS ONLY"
        pagingExtra.Add "0", offset
        pagingExtra.Add "1", fetchSize
    Else
        ' LIMIT ? OFFSET ? takes size then offset.
        pageSql = "SELECT * FROM (" & sql & ") AS ja_page LIMIT ? OFFSET ?"
        pagingExtra.Add "0", fetchSize
        pagingExtra.Add "1", offset
    End If
    pagingExtra.Add "__count", 2

    Set cmdPage = JaV3BuildCommand(conn, pageSql, paramBindings, fv, pagingExtra, res, timeoutSeconds)
    If res("error") <> "" Then
        If inTrans Then
            On Error Resume Next
            conn.RollbackTrans
            Err.Clear
            On Error GoTo 0
            inTrans = False
        End If
        Set JaV3ExecutePaged = res
        Exit Function
    End If

    On Error Resume Next
    Set rsPage = cmdPage.Execute
    Dim pageErrNum, pageErrDesc
    pageErrNum = Err.Number
    pageErrDesc = Err.Description
    If pageErrNum <> 0 Then
        res("error") = "page query failed: " & pageErrDesc
        If JaV3IsTimeoutError(conn, pageErrNum, pageErrDesc, CLng(timeoutSeconds)) Then
            res("status") = 504
            res("code") = "timeout"
            res("title") = "Query timeout"
            res("error") = res("error") & " (query timeout after " & CStr(CLng(timeoutSeconds)) & "s)"
        End If
        Err.Clear
        Set cmdPage = Nothing
        If inTrans Then
            conn.RollbackTrans
            Err.Clear
            inTrans = False
        End If
        On Error GoTo 0
        Set JaV3ExecutePaged = res
        Exit Function
    End If
    On Error GoTo 0

    rows = JaRecordsetToArray(rsPage)
    rsPage.Close
    Set rsPage = Nothing
    Set cmdPage = Nothing

    If Not wantTotal Then
        rowCount = 0
        If IsArray(rows) Then rowCount = UBound(rows) + 1
        If CLng(rowCount) > CLng(pageSize) Then
            hasMore = True
            ' Drop the extra (size + 1)th row: at most size rows return.
            Dim trimmed(), i
            ReDim trimmed(pageSize - 1)
            For i = 0 To pageSize - 1
                Set trimmed(i) = rows(i)
            Next
            rows = trimmed
        End If
    End If

    If inTrans Then
        On Error Resume Next
        conn.CommitTrans
        transErr = ""
        If Err.Number <> 0 Then
            transErr = Err.Description
            Err.Clear
            conn.RollbackTrans
            Err.Clear
        End If
        On Error GoTo 0
        inTrans = False
        If transErr <> "" Then
            res("error") = "commit failed: " & transErr
            Set JaV3ExecutePaged = res
            Exit Function
        End If
    End If

    Set pageObj = Server.CreateObject("Scripting.Dictionary")
    pageObj.Add "page", CLng(pageNum)
    pageObj.Add "size", CLng(pageSize)
    If wantTotal Then
        pageObj.Add "total", CLng(total)
    Else
        pageObj.Add "hasMore", hasMore
    End If

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "data", rows
    body.Add "page", pageObj
    res.Add "body", body
    Set JaV3ExecutePaged = res
End Function

' Executes a v3 write: { "affected": n } (+ "insertId" only for an
' INSERT/REPLACE whose id the database reported, contract B.2.2/B.2.3).
Function JaV3ExecuteWrite(conn, sql, paramBindings, config, timeoutSeconds)
    Dim res, cmd, affected, body, idVal, fv, extra, isSqlServer, rsWrite, finalSql, firstKeyword, isInsert
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "status", 500
    res.Add "code", "server_error"
    res.Add "title", "Server error"

    Set fv = Server.CreateObject("Scripting.Dictionary")
    fv.Add "__fragment", ""
    fv.Add "__count", 0
    Set extra = Server.CreateObject("Scripting.Dictionary")
    extra.Add "__count", 0

    isSqlServer = JaIsSqlServerConnection(conn, config)
    ' A write reports insertId only when it itself inserted (contract
    ' B.2.2/B.2.3): the @@IDENTITY / last_insert_rowid() follow-up below is
    ' connection-scoped and would otherwise report a stale id from an earlier
    ' statement on a pooled connection, so read it only for INSERT/REPLACE
    ' (first SQL keyword). SQL Server's appended SCOPE_IDENTITY() batch stays
    ' harmless for non-inserts (it returns Null there) and still feeds
    ' JaAffectedValue's -1 fallback, so only the insertId report is gated.
    firstKeyword = JaV3SqlFirstKeyword(sql)
    isInsert = False
    If firstKeyword = "insert" Then isInsert = True
    If firstKeyword = "replace" Then isInsert = True
    finalSql = CStr(sql)
    If isSqlServer Then
        ' Same batch as the write: a separate SCOPE_IDENTITY() statement is
        ' another scope and returns NULL, and @@IDENTITY can report a
        ' trigger's insert into another table.
        finalSql = finalSql & "; SELECT SCOPE_IDENTITY() AS insert_id"
    End If
    Set cmd = JaV3BuildCommand(conn, finalSql, paramBindings, fv, extra, res, timeoutSeconds)
    If res("error") <> "" Then
        Set JaV3ExecuteWrite = res
        Exit Function
    End If

    On Error Resume Next
    If isSqlServer Then
        Set rsWrite = cmd.Execute(affected)
    Else
        cmd.Execute affected
    End If
    Dim writeErrNum, writeErrDesc
    writeErrNum = Err.Number
    writeErrDesc = Err.Description
    If writeErrNum <> 0 Then
        res("error") = "execute failed: " & writeErrDesc
        If JaV3IsTimeoutError(conn, writeErrNum, writeErrDesc, CLng(timeoutSeconds)) Then
            res("status") = 504
            res("code") = "timeout"
            res("title") = "Query timeout"
            res("error") = res("error") & " (query timeout after " & CStr(CLng(timeoutSeconds)) & "s)"
        End If
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Set JaV3ExecuteWrite = res
        Exit Function
    End If
    On Error GoTo 0

    idVal = Null
    If isInsert Then
        If isSqlServer Then
            On Error Resume Next
            idVal = JaFindInsertId(rsWrite)
            If Err.Number <> 0 Then Err.Clear
            If Not rsWrite Is Nothing Then
                If rsWrite.State <> 0 Then rsWrite.Close
                Set rsWrite = Nothing
            End If
            On Error GoTo 0
        Else
            On Error Resume Next
            Dim rsId
            ' SQLite reads last_insert_rowid() here (@@IDENTITY is T-SQL only
            ' and errors there); every other driver keeps @@IDENTITY.
            Set rsId = conn.Execute(JaInsertIdSql(conn))
            If Err.Number = 0 Then
                If Not rsId.EOF Then
                    idVal = rsId.Fields(0).Value
                End If
                rsId.Close
                Set rsId = Nothing
            Else
                Err.Clear
            End If
            On Error GoTo 0
        End If
    ElseIf isSqlServer Then
        ' Non-insert on SQL Server: still read the appended SCOPE_IDENTITY()
        ' resultset (it is Null for a non-insert) so JaAffectedValue keeps
        ' its fallback; the insertId report below is gated on isInsert.
        On Error Resume Next
        idVal = JaFindInsertId(rsWrite)
        If Err.Number <> 0 Then Err.Clear
        If Not rsWrite Is Nothing Then
            If rsWrite.State <> 0 Then rsWrite.Close
            Set rsWrite = Nothing
        End If
        On Error GoTo 0
    End If
    ' Non-insert elsewhere: the connection-scoped follow-up is skipped
    ' entirely (no stale id, and no wasted round trip).

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "affected", JaAffectedValue(affected, idVal, isSqlServer)
    If isInsert Then
        If Not IsNull(idVal) And Not IsEmpty(idVal) Then
            If CStr(idVal) <> "" And CStr(idVal) <> "0" Then
                On Error Resume Next
                body.Add "insertId", CLng(idVal)
                If Err.Number <> 0 Then
                    Err.Clear
                    body.Add "insertId", CStr(idVal)
                End If
                On Error GoTo 0
            End If
        End If
    End If

    Set cmd = Nothing
    res.Add "body", body
    Set JaV3ExecuteWrite = res
End Function
%>
