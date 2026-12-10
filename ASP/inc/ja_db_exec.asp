<%
' ADO execution helpers (Command + Parameters only).

Function JaOpenConnection(hostDef)
    Dim connStr, conn
    connStr = ""
    If hostDef.Exists("connection_string") Then connStr = CStr(hostDef("connection_string"))
    If connStr = "" Then
        Err.Raise vbObjectError + 5401, "JaDb", "host connection_string is missing"
    End If
    Set conn = Server.CreateObject("ADODB.Connection")
    conn.Open connStr
    Set JaOpenConnection = conn
End Function

Function JaExecuteWrite(conn, sql, fragment, bindings)
    Dim res, finalSql, cmd, affected, body, data
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "client", ""

    finalSql = Replace(sql, "{filters}", fragment)
    Set cmd = JaBuildCommand(conn, finalSql, bindings, res)
    If res("error") <> "" Then
        Set JaExecuteWrite = res
        Exit Function
    End If

    On Error Resume Next
    cmd.Execute affected
    If Err.Number <> 0 Then
        res("error") = "execute failed: " & Err.Description
        res("client") = "server error"
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Set JaExecuteWrite = res
        Exit Function
    End If
    On Error GoTo 0

    Set data = Server.CreateObject("Scripting.Dictionary")
    data.Add "affected", CLng(affected)

    ' insert_id: best-effort (works for SQL Server/MySQL via @@IDENTITY/LAST_INSERT_ID()).
    ' We run a follow-up only when caller might need it; cheap and safe.
    On Error Resume Next
    Dim rsId
    Set rsId = conn.Execute("SELECT @@IDENTITY AS insert_id")
    If Err.Number = 0 Then
        If Not rsId.EOF Then
            Dim idVal
            idVal = rsId.Fields(0).Value
            If Not IsNull(idVal) And Not IsEmpty(idVal) Then
                If CStr(idVal) <> "" And CStr(idVal) <> "0" Then
                    data.Add "insert_id", CStr(idVal)
                End If
            End If
        End If
        rsId.Close
        Set rsId = Nothing
    Else
        Err.Clear
    End If
    On Error GoTo 0

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "code", 1
    body.Add "data", data
    res.Add "body", body

    Set cmd = Nothing
    Set JaExecuteWrite = res
End Function

Function JaExecuteRead(conn, sql, fragment, bindings)
    Dim res, finalSql, cmd, rs, rows, body
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "client", ""

    finalSql = Replace(sql, "{filters}", fragment)
    Set cmd = JaBuildCommand(conn, finalSql, bindings, res)
    If res("error") <> "" Then
        Set JaExecuteRead = res
        Exit Function
    End If

    On Error Resume Next
    Set rs = cmd.Execute
    If Err.Number <> 0 Then
        res("error") = "execute failed: " & Err.Description
        res("client") = "server error"
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Set JaExecuteRead = res
        Exit Function
    End If
    On Error GoTo 0

    rows = JaRecordsetToArray(rs)
    rs.Close
    Set rs = Nothing
    Set cmd = Nothing

    Set body = Server.CreateObject("Scripting.Dictionary")
    body.Add "code", 1
    body.Add "data", rows
    res.Add "body", body
    Set JaExecuteRead = res
End Function

Function JaBuildCommand(conn, sql, bindings, ByRef res)
    Dim cmd, expected, actual, i, v
    Set cmd = Server.CreateObject("ADODB.Command")
    Set cmd.ActiveConnection = conn
    cmd.CommandText = sql
    cmd.CommandType = 1 ' adCmdText

    expected = JaCountSubstring(sql, "?")
    actual = CInt(bindings("__count"))
    If expected <> actual Then
        res("error") = "statement needs " & expected & " bound values, got " & actual
        res("client") = "invalid parameter"
        Set JaBuildCommand = cmd
        Exit Function
    End If

    For i = 0 To actual - 1
        JaAssign v, bindings(CStr(i))
        cmd.Parameters.Append JaCreateParam(cmd, "p" & i, v)
    Next

    Set JaBuildCommand = cmd
End Function

Function JaCreateParam(cmd, name, value)
    Dim p, vType, s
    If IsNull(value) Or IsEmpty(value) Then
        ' adVarWChar (202), size 1, Null
        Set p = cmd.CreateParameter(name, 202, 1, 1, Null)
        Set JaCreateParam = p
        Exit Function
    End If

    vType = VarType(value)
    Select Case vType
        Case vbInteger, vbLong, vbByte
            Set p = cmd.CreateParameter(name, 3, 1, , CLng(value)) ' adInteger
        Case vbSingle, vbDouble, vbCurrency, vbDecimal
            Set p = cmd.CreateParameter(name, 5, 1, , CDbl(value)) ' adDouble
        Case vbBoolean
            Set p = cmd.CreateParameter(name, 11, 1, , CBool(value)) ' adBoolean
        Case vbDate
            Set p = cmd.CreateParameter(name, 7, 1, , CDate(value)) ' adDate
        Case Else
            s = CStr(value)
            Set p = cmd.CreateParameter(name, 202, 1, Len(s) + 1, s) ' adVarWChar
    End Select
    Set JaCreateParam = p
End Function

Function JaRecordsetToArray(rs)
    Dim rows(), rowCount, i, dict, fld, val
    rowCount = 0
    Do While Not rs.EOF
        ReDim Preserve rows(rowCount)
        Set dict = Server.CreateObject("Scripting.Dictionary")
        For i = 0 To rs.Fields.Count - 1
            Set fld = rs.Fields(i)
            JaAssign val, fld.Value
            If IsNull(val) Or IsEmpty(val) Then
                dict.Add LCase(fld.Name), Null
            Else
                dict.Add LCase(fld.Name), val
            End If
        Next
        Set rows(rowCount) = dict
        rowCount = rowCount + 1
        rs.MoveNext
    Loop
    If rowCount = 0 Then
        JaRecordsetToArray = Array()
    Else
        JaRecordsetToArray = rows
    End If
End Function
%>
