<%
' Paging decision and paged query execution.

Function JaPagingRequested(value)
    If IsObject(value) Then
        If value Is Nothing Then
            JaPagingRequested = False
        Else
            ' Dictionary/object or other object => paging requested.
            JaPagingRequested = True
        End If
        Exit Function
    End If

    If IsArray(value) Then
        JaPagingRequested = True
        Exit Function
    End If

    If IsNull(value) Or IsEmpty(value) Then
        JaPagingRequested = False
        Exit Function
    End If

    If VarType(value) = vbBoolean Then
        JaPagingRequested = CBool(value)
        Exit Function
    End If

    Dim s
    s = LCase(Trim(CStr(value)))
    If s = "true" Or s = "1" Then
        JaPagingRequested = True
        Exit Function
    End If
    If s = "false" Or s = "0" Or s = "" Then
        JaPagingRequested = False
        Exit Function
    End If

    ' Numeric non-zero (e.g. JSON number 1) -> treat as true; 0 -> false.
    If IsNumeric(s) Then
        JaPagingRequested = (CDbl(s) <> 0)
        Exit Function
    End If

    JaPagingRequested = False
End Function

Function JaIntParam(value, defaultValue)
    If IsEmpty(value) Or IsNull(value) Then
        JaIntParam = defaultValue
        Exit Function
    End If
    If VarType(value) = vbInteger Or VarType(value) = vbLong Or VarType(value) = vbByte Then
        JaIntParam = CLng(value)
        Exit Function
    End If
    If VarType(value) = vbDouble Or VarType(value) = vbSingle Or VarType(value) = vbCurrency Or VarType(value) = vbDecimal Then
        JaIntParam = CLng(value)
        Exit Function
    End If
    Dim s
    s = Trim(CStr(value))
    Dim re
    Set re = New RegExp
    re.Pattern = "^[0-9]+$"
    re.Global = False
    If re.Test(s) Then
        On Error Resume Next
        JaIntParam = CLng(s)
        If Err.Number <> 0 Then
            Err.Clear
            JaIntParam = defaultValue
        End If
        On Error GoTo 0
    Else
        JaIntParam = defaultValue
    End If
End Function

Function JaExecutePaged(conn, config, payload, sql, fragment, bindings)
    Dim res, pagingCfg, defaultSize, maxSize, requested, sizeVal, pageVal
    Dim withFilters, countSql, cmdCount, rsCount, total
    Dim pageSql, pageBindings, cmdPage, rsPage, rows, body, pageObj

    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "client", ""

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

    JaAssign requested, JaPayloadGet(payload, "ja_paging", Null)
    If JaIsDict(requested) Then
        sizeVal = JaIntParam(JaDictGet(requested, "size", defaultSize), defaultSize)
        pageVal = JaIntParam(JaDictGet(requested, "page", 1), 1)
    Else
        sizeVal = defaultSize
        pageVal = 1
    End If

    If sizeVal < 1 Then sizeVal = 1
    If sizeVal > maxSize Then sizeVal = maxSize
    If pageVal < 1 Then pageVal = 1
    If pageVal > JA_MAX_PAGE Then pageVal = JA_MAX_PAGE

    Dim offset
    offset = (pageVal - 1) * sizeVal

    withFilters = Replace(sql, "{filters}", fragment)

    countSql = "SELECT COUNT(*) FROM (" & withFilters & ") AS ja_count"
    Set cmdCount = JaBuildCommand(conn, countSql, bindings, res)
    If res("error") <> "" Then
        Set JaExecutePaged = res
        Exit Function
    End If

    On Error Resume Next
    Set rsCount = cmdCount.Execute
    If Err.Number <> 0 Then
        res("error") = "count failed: " & Err.Description
        res("client") = "server error"
        Err.Clear
        Set cmdCount = Nothing
        On Error GoTo 0
        Set JaExecutePaged = res
        Exit Function
    End If
    On Error GoTo 0

    total = 0
    If Not rsCount.EOF Then
        total = CLng(rsCount.Fields(0).Value)
    End If
    rsCount.Close
    Set rsCount = Nothing
    Set cmdCount = Nothing

    Dim dialect
    dialect = "limit"
    If config.Exists("paging") Then
        If JaIsDict(config("paging")) Then
            dialect = LCase(JaToString(JaDictGet(config("paging"), "dialect", "limit")))
        End If
    End If

    Set pageBindings = JaCloneBindings(bindings)
    If dialect = "offset_fetch" Then
        ' SQL Server 2012+ style.
        pageSql = "SELECT * FROM (" & withFilters & ") AS ja_page ORDER BY (SELECT NULL) OFFSET ? ROWS FETCH NEXT ? ROWS ONLY"
        JaAppendBinding pageBindings, offset
        JaAppendBinding pageBindings, sizeVal
    Else
        ' MySQL/PostgreSQL/SQLite style (default).
        pageSql = "SELECT * FROM (" & withFilters & ") AS ja_page LIMIT ? OFFSET ?"
        JaAppendBinding pageBindings, sizeVal
        JaAppendBinding pageBindings, offset
    End If

    Set cmdPage = JaBuildCommand(conn, pageSql, pageBindings, res)
    If res("error") <> "" Then
        Set JaExecutePaged = res
        Exit Function
    End If

    On Error Resume Next
    Set rsPage = cmdPage.Execute
    If Err.Number <> 0 Then
        res("error") = "page query failed: " & Err.Description
        res("client") = "server error"
        Err.Clear
        Set cmdPage = Nothing
        On Error GoTo 0
        Set JaExecutePaged = res
        Exit Function
    End If
    On Error GoTo 0

    rows = JaRecordsetToArray(rsPage)
    rsPage.Close
    Set rsPage = Nothing
    Set cmdPage = Nothing

    Set pageObj = Server.CreateObject("Scripting.Dictionary")
    pageObj.Add "page", CLng(pageVal)
    pageObj.Add "size", CLng(sizeVal)
    pageObj.Add "total", CLng(total)
    pageObj.Add "total_pages", CLng(JaCeilDiv(total, sizeVal))

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "code", 1
    body.Add "data", rows
    body.Add "page", pageObj
    res.Add "body", body
    Set JaExecutePaged = res
End Function

Function JaCloneBindings(bindings)
    Dim copy, i, n
    Set copy = Server.CreateObject("Scripting.Dictionary")
    n = CInt(bindings("__count"))
    For i = 0 To n - 1
        copy.Add CStr(i), bindings(CStr(i))
    Next
    copy.Add "__count", n
    Set JaCloneBindings = copy
End Function

Sub JaAppendBinding(ByRef bindings, ByVal value)
    Dim n
    n = CInt(bindings("__count"))
    bindings.Add CStr(n), value
    bindings("__count") = n + 1
End Sub

Function JaCeilDiv(total, size)
    If size <= 0 Then
        JaCeilDiv = 0
        Exit Function
    End If
    If total <= 0 Then
        JaCeilDiv = 0
        Exit Function
    End If
    Dim q
    q = total \ size
    If (total Mod size) <> 0 Then q = q + 1
    JaCeilDiv = q
End Function
%>
