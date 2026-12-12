<%
' Filter/param/paging helpers for the Classic ASP query engine.

Function JaNormalizeFilters(raw)
    Dim res, items, i
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    res.Add "count", 0
    Set items = Server.CreateObject("Scripting.Dictionary") ' numeric-key list
    res.Add "items", items

    If IsNull(raw) Or IsEmpty(raw) Then
        Set JaNormalizeFilters = res
        Exit Function
    End If

    If IsArray(raw) Then
        For i = LBound(raw) To UBound(raw)
            items.Add CStr(i), raw(i)
        Next
        res("count") = UBound(raw) - LBound(raw) + 1
        Set JaNormalizeFilters = res
        Exit Function
    End If

    If JaIsDict(raw) Then
        ' Could be a list encoded as dict with numeric keys
        Dim k, maxIdx, allNumeric
        allNumeric = True
        maxIdx = -1
        For Each k In raw.Keys
            If Not JaIsNumericToken(CStr(k)) Then
                allNumeric = False
                Exit For
            End If
            If CLng(k) > maxIdx Then maxIdx = CLng(k)
        Next
        If Not allNumeric Then
            res("error") = "ja_filter must be an array"
            Set JaNormalizeFilters = res
            Exit Function
        End If
        Dim j
        For j = 0 To maxIdx
            If raw.Exists(CStr(j)) Then
                items.Add CStr(j), raw(CStr(j))
            Else
                items.Add CStr(j), Null
            End If
        Next
        res("count") = maxIdx + 1
        Set JaNormalizeFilters = res
        Exit Function
    End If

    res("error") = "ja_filter must be an array"
    Set JaNormalizeFilters = res
End Function

Function JaNormalizeParams(raw)
    Dim res, items, count, i, p
    Set res = Server.CreateObject("Scripting.Dictionary")
    res.Add "error", ""
    Set items = Server.CreateObject("Scripting.Dictionary")
    res.Add "items", items
    count = 0

    If IsEmpty(raw) Or IsNull(raw) Then
        ' Missing ja_param is treated as empty list (matches PHP: ?? []).
        res.Add "count", 0
        Set JaNormalizeParams = res
        Exit Function
    End If

    If Not IsArray(raw) Then
        If JaIsDict(raw) Then
            Dim asArr
            asArr = JaDictValuesAsArray(raw)
            If Not IsNull(asArr) Then
                raw = asArr
            Else
                ' Flat object: bind values in key order (Dictionary preserves order).
                Dim keyObj
                For Each keyObj In raw.Keys
                    Dim innerObj
                    JaAssign innerObj, raw(keyObj)
                    If IsArray(innerObj) Or JaIsDict(innerObj) Then
                        res("error") = "ja_param is nested too deep"
                        Set JaNormalizeParams = res
                        Exit Function
                    End If
                    items.Add CStr(count), innerObj
                    count = count + 1
                Next
                res.Add "count", count
                Set JaNormalizeParams = res
                Exit Function
            End If
        Else
            res("error") = "ja_param must be an array"
            Set JaNormalizeParams = res
            Exit Function
        End If
    End If

    For i = LBound(raw) To UBound(raw)
        JaAssign p, raw(i)
        If JaIsScalar(p) Then
            items.Add CStr(count), p
            count = count + 1
        ElseIf JaIsDict(p) Then
            Dim key
            For Each key In p.Keys
                Dim inner
                JaAssign inner, p(key)
                If IsArray(inner) Or JaIsDict(inner) Then
                    res("error") = "ja_param is nested too deep"
                    Set JaNormalizeParams = res
                    Exit Function
                End If
                items.Add CStr(count), inner
                count = count + 1
            Next
        ElseIf IsArray(p) Then
            res("error") = "ja_param is nested too deep"
            Set JaNormalizeParams = res
            Exit Function
        Else
            res("error") = "ja_param element is not scalar or a flat object"
            Set JaNormalizeParams = res
            Exit Function
        End If
    Next

    res.Add "count", count
    Set JaNormalizeParams = res
End Function

Function JaDictValuesAsArray(dict)
    Dim k, allNumeric, maxIdx, arr, i
    allNumeric = True
    maxIdx = -1
    For Each k In dict.Keys
        If Not JaIsNumericToken(CStr(k)) Then
            allNumeric = False
            Exit For
        End If
        If CLng(k) > maxIdx Then maxIdx = CLng(k)
    Next
    If Not allNumeric Then
        JaDictValuesAsArray = Null
        Exit Function
    End If
    If maxIdx < 0 Then
        JaDictValuesAsArray = Array()
        Exit Function
    End If
    ReDim arr(maxIdx)
    For i = 0 To maxIdx
        If dict.Exists(CStr(i)) Then
            JaAssign arr(i), dict(CStr(i))
        Else
            arr(i) = Null
        End If
    Next
    JaDictValuesAsArray = arr
End Function

Function JaIsScalar(v)
    If IsObject(v) Then
        JaIsScalar = False
    ElseIf IsArray(v) Then
        JaIsScalar = False
    Else
        JaIsScalar = True
    End If
End Function

Function JaMergeBindings(originalSql, paramsDict, filterValues)
    ' Textual placeholder order: params before {filters}, then filter values, then rest.
    Dim markerPos, beforeCount, merged, i, pCount, fCount
    markerPos = InStr(originalSql, "{filters}")
    If markerPos = 0 Then
        beforeCount = 0
    Else
        beforeCount = JaCountSubstring(Left(originalSql, markerPos - 1), "?")
    End If

    ' Never read a missing Dictionary key to test for it: the read itself
    ' auto-creates the key with Empty, which then inflates paramsDict.Count
    ' by one (JaNormalizeParams does not carry __count in items; only its
    ' result dictionary has "count"). A phantom __count made every v2
    ' parameter count read one too high ("got 2" for one value).
    If paramsDict.Exists("__count") Then
        pCount = CInt(paramsDict("__count"))
    Else
        pCount = CInt(paramsDict.Count)
    End If
    If filterValues.Exists("__count") Then
        fCount = CInt(filterValues("__count"))
    Else
        fCount = 0
    End If

    Set merged = Server.CreateObject("Scripting.Dictionary")

    Dim idx
    idx = 0
    For i = 0 To beforeCount - 1
        If i < pCount Then
            merged.Add CStr(idx), paramsDict(CStr(i))
            idx = idx + 1
        End If
    Next
    For i = 0 To fCount - 1
        merged.Add CStr(idx), filterValues(CStr(i))
        idx = idx + 1
    Next
    For i = beforeCount To pCount - 1
        merged.Add CStr(idx), paramsDict(CStr(i))
        idx = idx + 1
    Next

    merged.Add "__count", idx
    Set JaMergeBindings = merged
End Function
%>
