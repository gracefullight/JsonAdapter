<%
' Filter building and execution helpers.

Function JaSignOperator(signValue)
    Dim s
    s = LCase(CStr(signValue))
    Select Case s
        Case "eq": JaSignOperator = "="
        Case "ne": JaSignOperator = "<>"
        Case "lt": JaSignOperator = "<"
        Case "le": JaSignOperator = "<="
        Case "gt": JaSignOperator = ">"
        Case "ge": JaSignOperator = ">="
        Case "like": JaSignOperator = "LIKE"
        Case "in": JaSignOperator = "IN"
        Case "i": JaSignOperator = "IN"
        Case "notin": JaSignOperator = "NOT IN"
        Case "ni": JaSignOperator = "NOT IN"
        Case "btw": JaSignOperator = "BETWEEN"
        Case "between": JaSignOperator = "BETWEEN"
        Case Else: JaSignOperator = ""
    End Select
End Function

Function JaIsAllowedColumn(columnName, allowed)
    Dim i
    JaIsAllowedColumn = False
    If Not IsArray(allowed) Then Exit Function
    For i = 0 To UBound(allowed)
        If CStr(allowed(i)) = CStr(columnName) Then
            JaIsAllowedColumn = True
            Exit Function
        End If
    Next
End Function

Function JaColumnNameValid(columnName)
    Dim re
    Set re = New RegExp
    re.Pattern = "^[A-Za-z_][A-Za-z0-9_.]*$"
    re.Global = False
    JaColumnNameValid = re.Test(CStr(columnName))
End Function

Function JaBuildFilters(queryDef, filtersDict, config)
    Dim res, values, parts, i, filter, col, signVal, op, allowed, maxIn
    Dim valueRaw, fmt, arrValues, count
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "fragment", "1 = 1"
    Set values = Server.CreateObject("Scripting.Dictionary")
    values.Add "__count", 0
    res.Add "values", values
    Set parts = Server.CreateObject("Scripting.Dictionary")
    parts.Add "__count", 0

    maxIn = 100
    If config.Exists("filters") Then
        If config("filters").Exists("max_in_values") Then
            maxIn = CInt(config("filters")("max_in_values"))
            If maxIn < 1 Then maxIn = 1
        End If
    End If

    allowed = Empty
    If queryDef.Exists("filters") Then allowed = queryDef("filters")

    For i = 0 To CInt(filtersDict.Count) - 1
        If Not filtersDict.Exists(CStr(i)) Then
            res("error") = "filter entry missing"
            Set JaBuildFilters = res
            Exit Function
        End If
        JaAssign filter, filtersDict(CStr(i))
        If Not JaIsDict(filter) Then
            res("error") = "filter entry is not an object"
            Set JaBuildFilters = res
            Exit Function
        End If

        col = JaToString(JaDictGet(filter, "column", ""))
        signVal = JaToString(JaDictGet(filter, "sign", ""))
        JaAssign valueRaw, JaDictGet(filter, "value", "")
        fmt = JaToString(JaDictGet(filter, "format", ""))

        If col = "" Or signVal = "" Then
            res("error") = "column or sign missing"
            Set JaBuildFilters = res
            Exit Function
        End If
        If Not JaIsAllowedColumn(col, allowed) Or Not JaColumnNameValid(col) Then
            res("error") = "column " & col & " not allowed"
            Set JaBuildFilters = res
            Exit Function
        End If

        op = JaSignOperator(signVal)
        If op = "" Then
            res("error") = "sign " & signVal & " not allowed"
            Set JaBuildFilters = res
            Exit Function
        End If

        Set arrValues = Server.CreateObject("Scripting.Dictionary")
        arrValues.Add "__count", 0

        If op = "BETWEEN" Then
            If Not JaIsArrayLike(valueRaw) Then
                res("error") = "BETWEEN needs exactly 2 values"
                Set JaBuildFilters = res
                Exit Function
            End If
            If Not JaCollectScalarArray(valueRaw, arrValues) Then
                res("error") = "filter values must be scalar"
                Set JaBuildFilters = res
                Exit Function
            End If
            If CInt(arrValues("__count")) <> 2 Then
                res("error") = "BETWEEN needs exactly 2 values"
                Set JaBuildFilters = res
                Exit Function
            End If
        ElseIf op = "IN" Or op = "NOT IN" Then
            If Not JaIsArrayLike(valueRaw) Then
                res("error") = "IN list must hold 1 to " & maxIn & " values"
                Set JaBuildFilters = res
                Exit Function
            End If
            If Not JaCollectScalarArray(valueRaw, arrValues) Then
                res("error") = "filter values must be scalar"
                Set JaBuildFilters = res
                Exit Function
            End If
            count = CInt(arrValues("__count"))
            If count < 1 Or count > maxIn Then
                res("error") = "IN list must hold 1 to " & maxIn & " values"
                Set JaBuildFilters = res
                Exit Function
            End If
        Else
            If Not JaIsScalar(valueRaw) Then
                res("error") = "value must be scalar"
                Set JaBuildFilters = res
                Exit Function
            End If
            arrValues.Add "0", valueRaw
            arrValues("__count") = 1
        End If

        JaApplyDateFormat arrValues, fmt

        Dim clause, n, j
        n = CInt(arrValues("__count"))
        If op = "BETWEEN" Then
            clause = col & " BETWEEN ? AND ?"
        ElseIf op = "IN" Or op = "NOT IN" Then
            clause = col & " " & op & " (" & JaPlaceholders(n) & ")"
        Else
            clause = col & " " & op & " ?"
        End If

        parts.Add CStr(parts("__count")), clause
        parts("__count") = CInt(parts("__count")) + 1

        For j = 0 To n - 1
            values.Add CStr(values("__count")), arrValues(CStr(j))
            values("__count") = CInt(values("__count")) + 1
        Next
    Next

    If CInt(parts("__count")) = 0 Then
        res("fragment") = "1 = 1"
    Else
        res("fragment") = JaJoinParts(parts, " AND ")
    End If

    Set JaBuildFilters = res
End Function

Function JaIsArrayLike(v)
    JaIsArrayLike = False
    If IsArray(v) Then
        JaIsArrayLike = True
    ElseIf JaIsDict(v) Then
        ' numeric-key dict from querystring
        Dim k, allNum
        allNum = True
        For Each k In v.Keys
            If Not JaIsNumericToken(CStr(k)) Then
                allNum = False
                Exit For
            End If
        Next
        JaIsArrayLike = allNum
    End If
End Function

Function JaCollectScalarArray(raw, outDict)
    Dim i, v
    JaCollectScalarArray = False
    If IsArray(raw) Then
        For i = LBound(raw) To UBound(raw)
            JaAssign v, raw(i)
            If Not JaIsScalar(v) Then Exit Function
            outDict.Add CStr(outDict("__count")), v
            outDict("__count") = CInt(outDict("__count")) + 1
        Next
        JaCollectScalarArray = True
        Exit Function
    End If
    If JaIsDict(raw) Then
        Dim maxIdx, k
        maxIdx = -1
        For Each k In raw.Keys
            If JaIsNumericToken(CStr(k)) Then
                If CLng(k) > maxIdx Then maxIdx = CLng(k)
            End If
        Next
        For i = 0 To maxIdx
            If raw.Exists(CStr(i)) Then
                JaAssign v, raw(CStr(i))
            Else
                v = Null
            End If
            If Not JaIsScalar(v) Then Exit Function
            outDict.Add CStr(outDict("__count")), v
            outDict("__count") = CInt(outDict("__count")) + 1
        Next
        JaCollectScalarArray = True
        Exit Function
    End If
End Function

Sub JaApplyDateFormat(arrValues, fmt)
    If UCase(CStr(fmt)) <> "DATE" Then Exit Sub
    Dim i, v, dt
    For i = 0 To CInt(arrValues("__count")) - 1
        JaAssign v, arrValues(CStr(i))
        If IsDate(v) Then
            arrValues.Remove CStr(i)
            arrValues.Add CStr(i), JaFormatDateYmd(CDate(v))
        ElseIf IsStringLike(v) Then
            If CStr(v) <> "" And IsDate(CStr(v)) Then
                dt = CDate(CStr(v))
                arrValues.Remove CStr(i)
                arrValues.Add CStr(i), JaFormatDateYmd(dt)
            End If
        End If
    Next
End Sub

Function IsStringLike(v)
    IsStringLike = (VarType(v) = vbString)
End Function

Function JaFormatDateYmd(d)
    JaFormatDateYmd = Year(d) & "-" & Right("0" & Month(d), 2) & "-" & Right("0" & Day(d), 2)
End Function

Function JaPlaceholders(n)
    Dim i, s
    s = ""
    For i = 0 To n - 1
        If i > 0 Then s = s & ", "
        s = s & "?"
    Next
    JaPlaceholders = s
End Function

Function JaJoinParts(parts, sep)
    Dim i, s
    s = ""
    For i = 0 To CInt(parts("__count")) - 1
        If i > 0 Then s = s & sep
        s = s & CStr(parts(CStr(i)))
    Next
    JaJoinParts = s
End Function
%>
