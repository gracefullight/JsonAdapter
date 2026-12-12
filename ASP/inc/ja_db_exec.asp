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

' True when the open ADO connection talks to SQL Server. Detection needs no
' new setting: the provider/connection string SQLOLEDB, MSOLEDBSQL, SQLNCLI
' or the ODBC driver name identify SQL Server, and the existing
' paging.dialect "offset_fetch" (documented as SQL Server 2012+) is the
' fallback for DSN connections whose provider stays opaque (MSDASQL).
Function JaIsSqlServerConnection(conn, config)
    Dim probe, dialect
    JaIsSqlServerConnection = False
    probe = ""
    On Error Resume Next
    probe = LCase(CStr(conn.Provider) & " " & CStr(conn.ConnectionString))
    Err.Clear
    On Error GoTo 0
    If InStr(probe, "sqloledb") > 0 Then JaIsSqlServerConnection = True
    If InStr(probe, "msoledb") > 0 Then JaIsSqlServerConnection = True
    If InStr(probe, "sqlncli") > 0 Then JaIsSqlServerConnection = True
    If InStr(probe, "sqlsrv") > 0 Then JaIsSqlServerConnection = True
    If InStr(probe, "sql server") > 0 Then JaIsSqlServerConnection = True
    If InStr(probe, "sqlclient") > 0 Then JaIsSqlServerConnection = True
    If InStr(probe, "microsoft.sqlserver") > 0 Then JaIsSqlServerConnection = True
    If JaIsSqlServerConnection Then Exit Function
    If Not config Is Nothing Then
        If config.Exists("paging") Then
            If JaIsDict(config("paging")) Then
                dialect = LCase(JaToString(JaDictGet(config("paging"), "dialect", "limit")))
                If dialect = "offset_fetch" Then JaIsSqlServerConnection = True
            End If
        End If
    End If
End Function

' Walks the recordsets of a multi-statement batch and returns the first
' "insert_id" column value found (Null when the batch produced none).
' SCOPE_IDENTITY() is appended to the write itself, so it comes back as a
' later recordset of the same batch/scope.
Function JaFindInsertId(rs)
    Dim i, dummy
    JaFindInsertId = Null
    On Error Resume Next
    Do While Not rs Is Nothing
        If rs.State = 0 Then Exit Do
        If Not rs.EOF Then
            For i = 0 To rs.Fields.Count - 1
                If LCase(CStr(rs.Fields(i).Name)) = "insert_id" Then
                    JaFindInsertId = rs.Fields(i).Value
                    Err.Clear
                    On Error GoTo 0
                    Exit Function
                End If
            Next
        End If
        Set rs = rs.NextRecordset(dummy)
        If Err.Number <> 0 Then
            Err.Clear
            Exit Do
        End If
    Loop
    On Error GoTo 0
End Function

' Records-affected for a write. Drivers executing a multi-statement batch
' with a trailing SELECT may report no usable count (-1/empty); an insert
' that produced an identity affected at least the inserted row.
Function JaAffectedValue(affected, insertIdVal, isSqlServer)
    Dim n
    JaAffectedValue = 0
    On Error Resume Next
    n = CLng(affected)
    If Err.Number <> 0 Then
        Err.Clear
        n = -2
    End If
    On Error GoTo 0
    If n >= 0 Then
        JaAffectedValue = n
        Exit Function
    End If
    If isSqlServer Then
        If Not IsNull(insertIdVal) And Not IsEmpty(insertIdVal) Then
            If CStr(insertIdVal) <> "" And CStr(insertIdVal) <> "0" Then
                JaAffectedValue = 1
            End If
        End If
    End If
End Function

Function JaExecuteWrite(conn, sql, fragment, bindings, config)
    Dim res, finalSql, cmd, affected, body, data, isSqlServer, rsWrite, idVal
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "client", ""

    finalSql = Replace(sql, "{filters}", fragment)
    isSqlServer = JaIsSqlServerConnection(conn, config)
    If isSqlServer Then
        ' @@IDENTITY is session-wide and is clobbered by inserts from
        ' triggers in other tables; SCOPE_IDENTITY() only reports this
        ' scope. It must run in the SAME batch as the write (a follow-up
        ' statement is another scope and returns NULL), so append it and
        ' read the insert_id recordset ADO returns for the batch.
        finalSql = finalSql & "; SELECT SCOPE_IDENTITY() AS insert_id"
    End If
    Set cmd = JaBuildCommand(conn, finalSql, bindings, res)
    If res("error") <> "" Then
        Set JaExecuteWrite = res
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
        res("client") = "server error"
        Err.Clear
        Set cmd = Nothing
        On Error GoTo 0
        Set JaExecuteWrite = res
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
        ' Legacy best-effort follow-up for MySQL and other drivers: keep the
        ' pre-existing @@IDENTITY behaviour exactly as it was.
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

    Set data = Server.CreateObject("Scripting.Dictionary")
    data.Add "affected", JaAffectedValue(affected, idVal, isSqlServer)
    If Not IsNull(idVal) And Not IsEmpty(idVal) Then
        If CStr(idVal) <> "" And CStr(idVal) <> "0" Then
            data.Add "insert_id", CStr(idVal)
        End If
    End If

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
                dict.Add CStr(fld.Name), Null
            Else
                dict.Add CStr(fld.Name), val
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
