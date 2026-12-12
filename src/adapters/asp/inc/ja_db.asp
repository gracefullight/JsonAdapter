<%
' Query engine for the JsonAdapter Classic ASP adapter.
' - Allowlisted queries per host
' - Bound parameters via ADODB.Command (never string-concatenated values)
' - Validated filters behind a {filters} marker
' - Bounded paging
' Contract: docs/backend-contract.md

Const JA_MAX_PAGE = 10000

Function JaHandleQuery(config, method, payload)
    On Error Resume Next

    Dim result
    Dim m, jaType, isWrite, hostKey, hostDef, name, queryDef
    Dim sql, rawFilters, normFilters, markerCount
    Dim filterBuild, fragment, filterValues, paramsResult, merged

    m = UCase(CStr(method))
    Set result = Server.CreateObject("Scripting.Dictionary")

    If Not (m = "GET" Or m = "POST" Or m = "PUT" Or m = "DELETE") Then
        result.Add "status", 405
        result.Add "body", JaErrorBody(config, "method not allowed", "method " & m)
        Set JaHandleQuery = result
        Exit Function
    End If

    jaType = JaToString(JaPayloadGet(payload, "ja_type", ""))
    If Not (jaType = "getDBFunc" Or jaType = "getDBCust" Or jaType = "setDBFunc") Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "bad request", "ja_type " & jaType)
        Set JaHandleQuery = result
        Exit Function
    End If

    isWrite = (jaType = "setDBFunc" And m <> "GET")
    If Not JaAuthAllowed(config, m, isWrite) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "unauthorized", "auth denied " & m & " " & jaType)
        Set JaHandleQuery = result
        Exit Function
    End If

    hostKey = JaToString(JaPayloadGet(payload, "ja_host", ""))
    If hostKey = "" Then hostKey = JaToString(JaDictGet(config, "default_host", ""))
    If hostKey = "" Or Not config("hosts").Exists(hostKey) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "unknown host", "ja_host " & JaToString(JaPayloadGet(payload, "ja_host", "")))
        Set JaHandleQuery = result
        Exit Function
    End If
    Set hostDef = config("hosts")(hostKey)

    name = JaToString(JaPayloadGet(payload, "ja_name", ""))
    If name = "" Or Not hostDef("queries").Exists(name) Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "unknown query", "ja_name " & name)
        Set JaHandleQuery = result
        Exit Function
    End If
    Set queryDef = hostDef("queries")(name)

    Dim methodErr
    methodErr = JaCheckMethodType(m, jaType, queryDef, name)
    If methodErr <> "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "query type not allowed", methodErr)
        Set JaHandleQuery = result
        Exit Function
    End If

    sql = JaRTrimSemicolon(CStr(queryDef("sql")))

    JaAssign rawFilters, JaPayloadGet(payload, "ja_filter", Null)
    Set normFilters = JaNormalizeFilters(rawFilters)
    If normFilters("error") <> "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "invalid filter", normFilters("error"))
        Set JaHandleQuery = result
        Exit Function
    End If

    markerCount = JaCountSubstring(sql, "{filters}")
    If markerCount > 1 Then
        result.Add "status", 500
        result.Add "body", JaErrorBody(config, "server error", "query " & name & " has more than one {filters} marker")
        Set JaHandleQuery = result
        Exit Function
    End If
    If CInt(normFilters("count")) > 0 And markerCount = 0 Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "invalid filter", "query " & name & " does not accept filters")
        Set JaHandleQuery = result
        Exit Function
    End If

    Set filterBuild = JaBuildFilters(queryDef, normFilters("items"), config)
    If filterBuild("error") <> "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "invalid filter", filterBuild("error"))
        Set JaHandleQuery = result
        Exit Function
    End If
    fragment = CStr(filterBuild("fragment"))
    Set filterValues = filterBuild("values")

    Set paramsResult = JaNormalizeParams(JaPayloadGet(payload, "ja_param", Empty))
    If paramsResult("error") <> "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, "invalid parameter", paramsResult("error"))
        Set JaHandleQuery = result
        Exit Function
    End If

    Set merged = JaMergeBindings(sql, paramsResult("items"), filterValues)

    Dim conn, execRes
    Set conn = JaOpenConnection(hostDef)
    If Err.Number <> 0 Then
        Dim openErr
        openErr = Err.Description
        Err.Clear
        On Error GoTo 0
        result.Add "status", 500
        result.Add "body", JaErrorBody(config, "server error", "database connection failed: " & openErr)
        Set JaHandleQuery = result
        Exit Function
    End If

    If isWrite Then
        Set execRes = JaExecuteWrite(conn, sql, fragment, merged, config)
        conn.Close
        Set conn = Nothing
        JaResultFromExec result, config, execRes
        Set JaHandleQuery = result
        Exit Function
    End If

    Dim pagingValue
    JaAssign pagingValue, JaPayloadGet(payload, "ja_paging", Null)
    If m <> "GET" Or Not JaPagingRequested(pagingValue) Then
        Set execRes = JaExecuteRead(conn, sql, fragment, merged)
        conn.Close
        Set conn = Nothing
        JaResultFromExec result, config, execRes
        Set JaHandleQuery = result
        Exit Function
    End If

    Set execRes = JaExecutePaged(conn, config, payload, sql, fragment, merged)
    conn.Close
    Set conn = Nothing
    JaResultFromExec result, config, execRes
    Set JaHandleQuery = result
End Function

Sub JaResultFromExec(ByRef result, ByVal config, ByVal execRes)
    If execRes("error") <> "" Then
        result.Add "status", 200
        result.Add "body", JaErrorBody(config, execRes("client"), execRes("error"))
    Else
        result.Add "status", 200
        result.Add "body", execRes("body")
    End If
End Sub

Function JaPayloadGet(payload, key, defaultValue)
    If payload Is Nothing Then
        JaAssign JaPayloadGet, defaultValue
        Exit Function
    End If
    If payload.Exists(key) Then
        JaAssign JaPayloadGet, payload(key)
    Else
        JaAssign JaPayloadGet, defaultValue
    End If
End Function

Function JaCheckMethodType(method, jaType, queryDef, name)
    Dim isWriteQuery, isCustom
    isWriteQuery = False
    isCustom = False
    If queryDef.Exists("write") Then isWriteQuery = (queryDef("write") = True)
    If queryDef.Exists("custom") Then isCustom = (queryDef("custom") = True)

    If method = "GET" Then
        If jaType = "setDBFunc" Or isWriteQuery Then
            JaCheckMethodType = "GET cannot run " & jaType & " query " & name
            Exit Function
        End If
        If jaType = "getDBCust" And Not isCustom Then
            JaCheckMethodType = "getDBCust refused for " & name
            Exit Function
        End If
        JaCheckMethodType = ""
        Exit Function
    End If

    If jaType <> "setDBFunc" Then
        JaCheckMethodType = method & " needs setDBFunc, got " & jaType
        Exit Function
    End If
    If Not isWriteQuery Then
        JaCheckMethodType = "query " & name & " is not marked as a write"
        Exit Function
    End If
    JaCheckMethodType = ""
End Function

Function JaRTrimSemicolon(s)
    Dim out
    out = CStr(s)
    Do While Len(out) > 0
        Dim lastCh
        lastCh = Right(out, 1)
        If lastCh = ";" Or lastCh = " " Or lastCh = vbTab Or lastCh = vbCr Or lastCh = vbLf Then
            out = Left(out, Len(out) - 1)
        Else
            Exit Do
        End If
    Loop
    JaRTrimSemicolon = out
End Function

Function JaCountSubstring(s, needle)
    Dim count, pos
    count = 0
    pos = 1
    Do
        pos = InStr(pos, s, needle)
        If pos = 0 Then Exit Do
        count = count + 1
        pos = pos + Len(needle)
    Loop
    JaCountSubstring = count
End Function
%>
