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
' Returns { error, status, code, title, bindings } where bindings maps
' ":name" -> value (or the elements Dictionary for an array parameter);
' status/code/title are set only for the 403/500 refusals.
Function JaV3BindParams(config, queryDef, paramsObj, sql, serverParams)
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
            Set JaV3BindParams = res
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
            Set JaV3BindParams = res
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
        Set JaV3BindParams = res
        Exit Function
    End If

    Dim k
    For Each k In supplied.Keys
        If JaV3NameInList(CStr(k), serverDeclared) Then
            res("error") = "server-supplied parameter must not be sent: " & CStr(k)
            res.Add "bindings", bindings
            Set JaV3BindParams = res
            Exit Function
        End If
        If Not JaV3NameInList(CStr(k), declared) Then
            res("error") = "unknown parameter: " & CStr(k)
            res.Add "bindings", bindings
            Set JaV3BindParams = res
            Exit Function
        End If
        JaAssign valueRaw, supplied(k)
        If JaV3NameInList(CStr(k), arrayDeclared) Then
            ' An array parameter: a JSON array of scalars, bounded by the
            ' same filters.max_in_values as the in/notin filters. Stored as
            ' an elements Dictionary; JaV3BuildCommand expands each :name
            ' occurrence into one ? per element.
            If Not IsArray(valueRaw) Then
                res("error") = "parameter " & CStr(k) & " must be an array"
                res.Add "bindings", bindings
                Set JaV3BindParams = res
                Exit Function
            End If
            Set elements = Server.CreateObject("Scripting.Dictionary")
            elements.Add "__count", 0
            If Not JaCollectScalarArray(valueRaw, elements) Then
                res("error") = "parameter " & CStr(k) & " elements must be scalar"
                res.Add "bindings", bindings
                Set JaV3BindParams = res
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
                Set JaV3BindParams = res
                Exit Function
            End If
            bindings.Add "__array_" & CStr(k), elements
        ElseIf Not JaIsScalar(valueRaw) Then
            res("error") = "parameter " & CStr(k) & " must be a scalar"
            res.Add "bindings", bindings
            Set JaV3BindParams = res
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
            Set JaV3BindParams = res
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
            Set JaV3BindParams = res
            Exit Function
        End If
        If Not JaIsDict(serverParams) Then
            res("error") = "missing server parameter: " & keyName
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams = res
            Exit Function
        End If
        If Not serverParams.Exists(keyName) Then
            res("error") = "missing server parameter: " & keyName
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams = res
            Exit Function
        End If
        JaAssign valueRaw, serverParams(keyName)
        If Not JaIsScalar(valueRaw) Then
            res("error") = "server parameter " & keyName & " must be a scalar"
            res("status") = 403
            res("code") = "forbidden"
            res("title") = "Forbidden"
            res.Add "bindings", bindings
            Set JaV3BindParams = res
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
            Set JaV3BindParams = res
            Exit Function
        End If
    Next

    res.Add "bindings", bindings
    Set JaV3BindParams = res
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
