<%
' v3 query engine for the Classic ASP adapter: named-parameter binding,
' canonical filter operators, strict paging, and the v3 success/problem shapes.
' Contract: docs/backend-contract.md Part B (B.3-B.7).

Const JA_V3_MAX_PAGE = 10000

' Resolves a configured v3 query definition by name. v3 definitions live in
' config("queries") as Dictionaries created by JaV3QueryDef. Returns Nothing
' when the name is unknown.
Function JaV3FindQuery(config, name)
    Dim queries
    Set JaV3FindQuery = Nothing
    If CStr(name) = "" Then Exit Function
    If Not config.Exists("queries") Then Exit Function
    Set queries = config("queries")
    If queries.Exists(CStr(name)) Then
        Set JaV3FindQuery = queries(CStr(name))
    End If
End Function

' Opens the connection a v3 query declares. The query may carry
' "connection_string" directly, or "connection" naming an entry in
' config("connections") (name -> connection string).
Function JaV3OpenConnection(config, queryDef)
    Dim connStr, connections, conn
    connStr = CStr(JaDictGet(queryDef, "connection_string", ""))
    If connStr = "" Then
        If config.Exists("connections") Then
            Set connections = config("connections")
            Dim key
            key = CStr(JaDictGet(queryDef, "connection", ""))
            If key <> "" And connections.Exists(key) Then
                connStr = CStr(connections(key))
            End If
        End If
    End If
    If connStr = "" Then
        Err.Raise vbObjectError + 5401, "JaV3", "query has no connection configured"
    End If
    Set conn = Server.CreateObject("ADODB.Connection")
    conn.Open connStr
    Set JaV3OpenConnection = conn
End Function

' Runs a v3 read (B.2.1). Returns the success body Dictionary, or a problem
' Dictionary (it carries a "status" key).
Function JaV3RunRead(config, name, paramsObj, filterObj, pageText, sizeText)
    Dim queryDef, authRes, sql, bindRes, filterRes, serverParams
    Dim pageApplied, sizeApplied, wantsPaging

    Set queryDef = JaV3FindQuery(config, name)
    If queryDef Is Nothing Then
        Set JaV3RunRead = JaProblemBody(config, 404, "unknown_query", "Unknown query", "query " & CStr(name))
        Exit Function
    End If
    If CStr(JaDictGet(queryDef, "kind", "")) <> "read" Then
        Set JaV3RunRead = JaProblemBody(config, 405, "wrong_method", "Wrong method", "query " & CStr(name) & " is not a read")
        Exit Function
    End If

    Set authRes = JaAuthCheckV3(config, "GET", "read", name)
    If Not authRes("ok") Then
        Set JaV3RunRead = JaProblemBody(config, authRes("status"), authRes("code"), authRes("title"), authRes("detail"))
        Exit Function
    End If

    Set serverParams = authRes("params")
    sql = JaRTrimSemicolon(CStr(JaDictGet(queryDef, "sql", "")))
    Set bindRes = JaV3BindParams(config, queryDef, paramsObj, sql, serverParams)
    If bindRes("status") <> 0 Then
        Set JaV3RunRead = JaProblemBody(config, bindRes("status"), bindRes("code"), bindRes("title"), bindRes("error"))
        Exit Function
    End If
    If bindRes("error") <> "" Then
        Set JaV3RunRead = JaProblemBody(config, 400, "bad_request", "Bad request", bindRes("error"))
        Exit Function
    End If

    Set filterRes = JaV3BuildFilters(config, queryDef, filterObj)
    If filterRes("error") <> "" Then
        Set JaV3RunRead = JaProblemBody(config, 400, "bad_request", "Bad request", filterRes("error"))
        Exit Function
    End If

    ' Paging happens only when page is present (B.6).
    wantsPaging = (Trim(CStr(pageText)) <> "")
    pageApplied = 1
    sizeApplied = 0
    If wantsPaging Then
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
            Set JaV3RunRead = JaProblemBody(config, 400, "bad_request", "Bad request", "page must be an integer >= 1")
            Exit Function
        End If
        If pageApplied < 1 Then
            Set JaV3RunRead = JaProblemBody(config, 400, "bad_request", "Bad request", "page must be an integer >= 1")
            Exit Function
        End If
        ' The contract caps page at 10000 (the v2 bound).
        If pageApplied > JA_V3_MAX_PAGE Then pageApplied = JA_V3_MAX_PAGE
        If Trim(CStr(sizeText)) = "" Then
            sizeApplied = defaultSize
        Else
            If Not JaV3StrictInt(sizeText, sizeApplied) Then
                Set JaV3RunRead = JaProblemBody(config, 400, "bad_request", "Bad request", "size must be an integer >= 1")
                Exit Function
            End If
            If sizeApplied < 1 Then
                Set JaV3RunRead = JaProblemBody(config, 400, "bad_request", "Bad request", "size must be an integer >= 1")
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
        Set JaV3RunRead = JaProblemBody(config, 500, "server_error", "Server error", "database connection failed")
        Exit Function
    End If
    On Error GoTo 0

    If wantsPaging Then
        Set execRes = JaV3ExecutePaged(conn, sql, filterRes("fragment"), bindRes("bindings"), filterRes("values"), pageApplied, sizeApplied, config)
    Else
        Set execRes = JaV3ExecuteRead(conn, sql, filterRes("fragment"), bindRes("bindings"), filterRes("values"))
    End If
    conn.Close
    Set conn = Nothing

    If execRes("error") <> "" Then
        JaLog config, "v3 read failed", execRes("error")
        Set JaV3RunRead = JaProblemBody(config, 500, "server_error", "Server error", execRes("error"))
        Exit Function
    End If
    Set JaV3RunRead = execRes("body")
End Function

' Runs a v3 write (B.2.2). Returns the success body or a problem Dictionary.
Function JaV3RunWrite(config, name, paramsObj)
    Dim queryDef, authRes, sql, bindRes, conn, execRes, serverParams

    Set queryDef = JaV3FindQuery(config, name)
    If queryDef Is Nothing Then
        Set JaV3RunWrite = JaProblemBody(config, 404, "unknown_query", "Unknown query", "query " & CStr(name))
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

    Set execRes = JaV3ExecuteWrite(conn, sql, bindRes("bindings"), config)
    conn.Close
    Set conn = Nothing

    If execRes("error") <> "" Then
        JaLog config, "v3 write failed", execRes("error")
        Set JaV3RunWrite = JaProblemBody(config, 500, "server_error", "Server error", execRes("error"))
        Exit Function
    End If
    Set JaV3RunWrite = execRes("body")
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
                    JaV3BatchUnexpectedField = CStr(k)
                    Exit Function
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
Function JaV3RunBatch(config, batchValue)
    Dim prepared, stepCount, i, step, nameValue, queryDef, authRes, serverParams
    Dim bindRes, paramsObj, expectVal, sqlText, expectAffected
    Dim sharedKey, connKey, conn, results, res, inTrans, failed, failStatus, failCode, failTitle, failDetail, failStep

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
        prepared.Add "name_" & CStr(i), nameValue
        prepared("count") = i + 1
    Next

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

    If Not failed Then
        For i = 0 To stepCount - 1
            Set res = JaV3ExecuteBatchStep(conn, CStr(prepared("sql_" & CStr(i))), prepared("bindings_" & CStr(i)), results, i, config, CLng(prepared("expect_" & CStr(i))))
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
Function JaV3ExecuteBatchStep(conn, sql, bindings, results, stepIndex, config, expectAffected)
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

    Set execRes = JaV3ExecuteWrite(conn, sql, execBindings, config)
    If execRes("error") <> "" Then
        res("error") = execRes("error")
        Set JaV3ExecuteBatchStep = res
        Exit Function
    End If
    Set resultBody = execRes("body")

    ' A step reports insertId only when it itself inserted. The @@IDENTITY
    ' fallback is connection-scoped, so inside a batch it would report an
    ' earlier step's id after an UPDATE/DELETE; drop it unless this step's
    ' statement is an INSERT/REPLACE (contract B.2.3). SQL Server's
    ' SCOPE_IDENTITY path already returns Null for non-inserts, so removing
    ' a reported id there changes nothing.
    Dim firstKeyword
    firstKeyword = JaV3SqlFirstKeyword(sql)
    If firstKeyword <> "insert" Then
        If firstKeyword <> "replace" Then
            If resultBody.Exists("insertId") Then resultBody.Remove "insertId"
        End If
    End If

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
Function JaV3BuildCommand(conn, sql, paramBindings, filterValues, extraValues, ByRef res)
    Dim cmd, finalSql, i, ch, nameBuf, inName, s, count, prevCh
    Set cmd = Server.CreateObject("ADODB.Command")
    Set cmd.ActiveConnection = conn
    cmd.CommandType = 1 ' adCmdText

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

' Executes a plain v3 read: { "data": rows }.
Function JaV3ExecuteRead(conn, sql, fragment, paramBindings, filterValues)
    Dim res, cmd, rs, rows, body, fv, extra
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""

    Set fv = JaV3FilterValues(fragment, filterValues)
    Set extra = Server.CreateObject("Scripting.Dictionary")
    extra.Add "__count", 0
    Set cmd = JaV3BuildCommand(conn, sql, paramBindings, fv, extra, res)
    If res("error") <> "" Then
        Set JaV3ExecuteRead = res
        Exit Function
    End If

    On Error Resume Next
    Set rs = cmd.Execute
    If Err.Number <> 0 Then
        res("error") = "execute failed: " & Err.Description
        Err.Clear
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

' Executes a paged v3 read: { "data": rows, "page": { page, size, total } }.
Function JaV3ExecutePaged(conn, sql, fragment, paramBindings, filterValues, pageNum, pageSize, config)
    Dim res, countSql, cmdCount, rsCount, total, dialect
    Dim cmdPage, rsPage, rows, body, pageObj, offset, fv, extra, pagingExtra, pageSql

    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    Set fv = JaV3FilterValues(fragment, filterValues)

    countSql = "SELECT COUNT(*) FROM (" & sql & ") AS ja_count"
    Set extra = Server.CreateObject("Scripting.Dictionary")
    extra.Add "__count", 0
    ' The fragment marker inside the count template is replaced by the walk.
    Set cmdCount = JaV3BuildCommand(conn, countSql, paramBindings, fv, extra, res)
    If res("error") <> "" Then
        Set JaV3ExecutePaged = res
        Exit Function
    End If

    On Error Resume Next
    Set rsCount = cmdCount.Execute
    If Err.Number <> 0 Then
        res("error") = "count failed: " & Err.Description
        Err.Clear
        Set cmdCount = Nothing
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

    dialect = "limit"
    If config.Exists("paging") Then
        If JaIsDict(config("paging")) Then
            dialect = LCase(JaToString(JaDictGet(config("paging"), "dialect", "limit")))
        End If
    End If

    offset = (pageNum - 1) * pageSize
    Set pagingExtra = Server.CreateObject("Scripting.Dictionary")
    If dialect = "offset_fetch" Then
        ' OFFSET ? ROWS FETCH NEXT ? ROWS ONLY takes offset then size.
        pageSql = "SELECT * FROM (" & sql & ") AS ja_page ORDER BY (SELECT NULL) OFFSET ? ROWS FETCH NEXT ? ROWS ONLY"
        pagingExtra.Add "0", offset
        pagingExtra.Add "1", pageSize
    Else
        ' LIMIT ? OFFSET ? takes size then offset.
        pageSql = "SELECT * FROM (" & sql & ") AS ja_page LIMIT ? OFFSET ?"
        pagingExtra.Add "0", pageSize
        pagingExtra.Add "1", offset
    End If
    pagingExtra.Add "__count", 2

    Set cmdPage = JaV3BuildCommand(conn, pageSql, paramBindings, fv, pagingExtra, res)
    If res("error") <> "" Then
        Set JaV3ExecutePaged = res
        Exit Function
    End If

    On Error Resume Next
    Set rsPage = cmdPage.Execute
    If Err.Number <> 0 Then
        res("error") = "page query failed: " & Err.Description
        Err.Clear
        Set cmdPage = Nothing
        On Error GoTo 0
        Set JaV3ExecutePaged = res
        Exit Function
    End If
    On Error GoTo 0

    rows = JaRecordsetToArray(rsPage)
    rsPage.Close
    Set rsPage = Nothing
    Set cmdPage = Nothing

    Set pageObj = Server.CreateObject("Scripting.Dictionary")
    pageObj.Add "page", CLng(pageNum)
    pageObj.Add "size", CLng(pageSize)
    pageObj.Add "total", CLng(total)

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "data", rows
    body.Add "page", pageObj
    res.Add "body", body
    Set JaV3ExecutePaged = res
End Function

' Executes a v3 write: { "affected": n } (+ "insertId" when reported).
Function JaV3ExecuteWrite(conn, sql, paramBindings, config)
    Dim res, cmd, affected, body, idVal, fv, extra, isSqlServer, rsWrite, finalSql
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""

    Set fv = Server.CreateObject("Scripting.Dictionary")
    fv.Add "__fragment", ""
    fv.Add "__count", 0
    Set extra = Server.CreateObject("Scripting.Dictionary")
    extra.Add "__count", 0

    isSqlServer = JaIsSqlServerConnection(conn, config)
    finalSql = CStr(sql)
    If isSqlServer Then
        ' Same batch as the write: a separate SCOPE_IDENTITY() statement is
        ' another scope and returns NULL, and @@IDENTITY can report a
        ' trigger's insert into another table.
        finalSql = finalSql & "; SELECT SCOPE_IDENTITY() AS insert_id"
    End If
    Set cmd = JaV3BuildCommand(conn, finalSql, paramBindings, fv, extra, res)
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
    If Err.Number <> 0 Then
        res("error") = "execute failed: " & Err.Description
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Set JaV3ExecuteWrite = res
        Exit Function
    End If
    On Error GoTo 0

    idVal = Null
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
        Set rsId = conn.Execute("SELECT @@IDENTITY AS insert_id")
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

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "affected", JaAffectedValue(affected, idVal, isSqlServer)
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

    Set cmd = Nothing
    res.Add "body", body
    Set JaV3ExecuteWrite = res
End Function
%>
