<%
' Request parsing for the JsonAdapter Classic ASP adapter.
' Supports:
'   - GET: query string in jQuery $.param bracket notation
'   - POST/PUT/DELETE: JSON body (UTF-8), read via BinaryRead/ADODB.Stream
'
' The parser builds nested Dictionaries/Arrays for bracket keys like:
'   ja_param[]=1
'   ja_filter[0][column]=age
'   ja_paging[page]=2

Function JaParseRequest(method)
    Dim m
    m = UCase(CStr(method))
    If m = "GET" Then
        Set JaParseRequest = JaParseQueryString(CStr(Request.ServerVariables("QUERY_STRING")))
    Else
        Set JaParseRequest = JaParseJsonBody()
    End If
End Function

Function JaParseJsonBody()
    Dim raw, parsed
    raw = JaReadRequestBodyUtf8()
    If Trim(raw) = "" Then
        Err.Raise vbObjectError + 5301, "JaRequest", "request body is empty"
    End If
    Set parsed = JaEnsureDict(JaJsonParse(raw))
    Set JaParseJsonBody = parsed
End Function

Function JaEnsureDict(value)
    ' The top-level JSON payload must be an object.
    If JaIsDict(value) Then
        Set JaEnsureDict = value
    Else
        Err.Raise vbObjectError + 5302, "JaRequest", "request body is not a JSON object"
    End If
End Function

' ---------- Query string parser ($.param style) ----------

Function JaParseQueryString(qs)
    Dim root, pairs, i, pair, eqPos, rawKey, rawVal, key, val, normalized
    Set root = Server.CreateObject("Scripting.Dictionary")

    If CStr(qs) = "" Then
        Set JaParseQueryString = root
        Exit Function
    End If

    pairs = Split(qs, "&")
    For i = 0 To UBound(pairs)
        pair = pairs(i)
        If pair <> "" Then
            eqPos = InStr(pair, "=")
            If eqPos > 0 Then
                rawKey = Left(pair, eqPos - 1)
                rawVal = Mid(pair, eqPos + 1)
            Else
                rawKey = pair
                rawVal = ""
            End If
            key = JaUrlDecode(rawKey)
            val = JaUrlDecode(rawVal)
            JaQsSet root, key, val
        End If
    Next

    JaAssign normalized, JaNormalizeQsValue(root)
    If JaIsDict(normalized) Then
        Set JaParseQueryString = normalized
    ElseIf IsArray(normalized) Then
        ' Should not happen for a root object, but keep a safe container.
        Dim wrap
        Set wrap = Server.CreateObject("Scripting.Dictionary")
        wrap.Add "value", normalized
        Set JaParseQueryString = wrap
    Else
        Set JaParseQueryString = root
    End If
End Function

Sub JaQsSet(root, key, value)
    Dim tokens, lastIndex
    tokens = JaParseBracketTokens(key)
    If UBound(tokens) < 0 Then Exit Sub
    lastIndex = UBound(tokens)

    Dim cur
    Set cur = root

    Dim i, tok, nextTok
    For i = 0 To lastIndex - 1
        tok = CStr(tokens(i))
        nextTok = CStr(tokens(i + 1))

        If tok = "" Then
            ' [] means append; intermediate [] creates a list element (dict or array)
            Dim idx
            idx = JaNextListIndex(cur)
            If nextTok = "" Or IsNumeric(nextTok) Then
                ' next is array-ish
                If Not JaHasKey(cur, CStr(idx)) Then
                    cur.Add CStr(idx), JaNewArrayContainer()
                End If
                Set cur = JaAsContainer(cur, CStr(idx), (nextTok = "" Or IsNumeric(nextTok)))
            Else
                If Not JaHasKey(cur, CStr(idx)) Then
                    cur.Add CStr(idx), Server.CreateObject("Scripting.Dictionary")
                End If
                Set cur = cur(CStr(idx))
            End If
        Else
            If nextTok = "" Or JaIsNumericToken(nextTok) Then
                If Not cur.Exists(tok) Then
                    cur.Add tok, Server.CreateObject("Scripting.Dictionary")
                End If
                ' ensure container is a dictionary (array container stored as dict with numeric keys)
                If Not JaIsDict(cur(tok)) Then
                    cur.Remove tok
                    cur.Add tok, Server.CreateObject("Scripting.Dictionary")
                End If
                Set cur = cur(tok)
            Else
                If Not cur.Exists(tok) Then
                    cur.Add tok, Server.CreateObject("Scripting.Dictionary")
                End If
                If Not JaIsDict(cur(tok)) Then
                    cur.Remove tok
                    cur.Add tok, Server.CreateObject("Scripting.Dictionary")
                End If
                Set cur = cur(tok)
            End If
        End If
    Next

    Dim lastTok
    lastTok = CStr(tokens(lastIndex))
    If lastTok = "" Then
        Dim arrIdx
        arrIdx = JaNextListIndex(cur)
        cur.Add CStr(arrIdx), value
    Else
        If cur.Exists(lastTok) Then
            ' Duplicate scalar key: promote to list (rare, but safe)
            Dim existing
            JaAssign existing, cur(lastTok)
            If JaIsDict(existing) Then
                ' keep as dict; overwrite scalar not expected
                cur.Remove lastTok
                cur.Add lastTok, value
            Else
                cur.Remove lastTok
                cur.Add lastTok, value
            End If
        Else
            cur.Add lastTok, value
        End If
    End If
End Sub

Function JaParseBracketTokens(key)
    Dim tokens(), count, pos, lb, rb, name
    count = 0
    pos = 1
    lb = InStr(pos, key, "[")
    If lb = 0 Then
        ReDim tokens(0)
        tokens(0) = key
        JaParseBracketTokens = tokens
        Exit Function
    End If

    name = Left(key, lb - 1)
    ReDim tokens(0)
    tokens(0) = name
    count = 1
    pos = lb

    Do While pos <= Len(key)
        If Mid(key, pos, 1) <> "[" Then Exit Do
        rb = InStr(pos, key, "]")
        If rb = 0 Then
            ' malformed; treat rest as literal
            ReDim Preserve tokens(count)
            tokens(count) = Mid(key, pos)
            JaParseBracketTokens = tokens
            Exit Function
        End If
        ReDim Preserve tokens(count)
        tokens(count) = Mid(key, pos + 1, rb - pos - 1)
        count = count + 1
        pos = rb + 1
    Loop

    JaParseBracketTokens = tokens
End Function

Function JaIsNumericToken(tok)
    Dim re
    Set re = New RegExp
    re.Pattern = "^[0-9]+$"
    re.Global = False
    JaIsNumericToken = re.Test(CStr(tok))
End Function

Function JaHasKey(dict, key)
    JaHasKey = dict.Exists(key)
End Function

Function JaNewArrayContainer()
    ' Arrays are represented as Dictionaries with numeric string keys.
    Set JaNewArrayContainer = Server.CreateObject("Scripting.Dictionary")
End Function

Function JaAsContainer(parent, key, wantArray)
    Set JaAsContainer = parent(key)
End Function

Function JaNextListIndex(dict)
    Dim k, maxIdx, n
    maxIdx = -1
    For Each k In dict.Keys
        If JaIsNumericToken(CStr(k)) Then
            n = CLng(k)
            If n > maxIdx Then maxIdx = n
        End If
    Next
    JaNextListIndex = maxIdx + 1
End Function

' Convert a numeric-key Dictionary to a VBScript array (0-based, dense).
Function JaDictToArrayIfList(value)
    If Not JaIsDict(value) Then
        JaDictToArrayIfList = value
        Exit Function
    End If

    Dim k, maxIdx, n, i, arr(), allNumeric
    allNumeric = True
    maxIdx = -1

    If value.Count = 0 Then
        ' Empty dict: could be object or empty list; treat as empty array when used as list
        JaDictToArrayIfList = Array()
        Exit Function
    End If

    For Each k In value.Keys
        If Not JaIsNumericToken(CStr(k)) Then
            allNumeric = False
            Exit For
        End If
        n = CLng(k)
        If n > maxIdx Then maxIdx = n
    Next

    If Not allNumeric Then
        Set JaDictToArrayIfList = value
        Exit Function
    End If

    ReDim arr(maxIdx)
    For i = 0 To maxIdx
        If value.Exists(CStr(i)) Then
            JaAssign arr(i), value(CStr(i))
        Else
            arr(i) = Null
        End If
    Next
    JaDictToArrayIfList = arr
End Function

' Deep-normalize query-string parse result: convert numeric-key dicts to arrays
' where they represent lists (ja_param[], ja_filter[0]...).
Function JaNormalizeQsValue(value)
    Dim i, k, arr, normalized
    If JaIsDict(value) Then
        ' First normalize children
        For Each k In value.Keys
            Dim child
            JaAssign child, value(k)
            Dim normChild
            JaAssign normChild, JaNormalizeQsValue(child)
            If IsObject(normChild) Then
                If Not (child Is normChild) Then
                    value.Remove k
                    value.Add k, normChild
                End If
            Else
                ' replace if different (arrays/scalars)
                If JaIsArrayValue(normChild) Then
                    value.Remove k
                    value.Add k, normChild
                Else
                    ' scalar: only replace when changed type/container
                    If Not (IsObject(child)) Then
                        ' no-op for same scalar
                    End If
                End If
            End If
        Next
        ' Then convert dict-as-list to array when all numeric keys
        Dim converted
        JaAssign converted, JaDictToArrayIfList(value)
        JaAssign JaNormalizeQsValue, converted
        Exit Function
    End If

    If IsArray(value) Then
        For i = LBound(value) To UBound(value)
            Dim v
            JaAssign v, value(i)
            JaAssign normalized, JaNormalizeQsValue(v)
            JaArraySet value, i, normalized
        Next
        JaNormalizeQsValue = value
        Exit Function
    End If

    JaAssign JaNormalizeQsValue, value
End Function

Sub JaArraySet(ByRef arr, ByVal idx, ByVal val)
    If IsObject(val) Then
        Set arr(idx) = val
    Else
        arr(idx) = val
    End If
End Sub

' Minimal URL decode (UTF-8 percent-encoding, + as space).
Function JaUrlDecode(s)
    Dim i, ch, out, hexVal, b1, b2, b3, codePoint
    i = 1
    out = ""
    Do While i <= Len(s)
        ch = Mid(s, i, 1)
        If ch = "+" Then
            out = out & " "
            i = i + 1
        ElseIf ch = "%" And i + 2 <= Len(s) Then
            b1 = CInt("&H" & Mid(s, i + 1, 2))
            If b1 < 128 Then
                out = out & Chr(b1)
                i = i + 3
            ElseIf b1 >= 194 And b1 <= 223 And i + 5 <= Len(s) And Mid(s, i + 3, 1) = "%" Then
                b2 = CInt("&H" & Mid(s, i + 4, 2))
                codePoint = ((b1 And &H1F) * 64) + (b2 And &H3F)
                out = out & ChrW(codePoint)
                i = i + 6
            ElseIf b1 >= 224 And b1 <= 239 And i + 8 <= Len(s) And Mid(s, i + 3, 1) = "%" And Mid(s, i + 6, 1) = "%" Then
                b2 = CInt("&H" & Mid(s, i + 4, 2))
                b3 = CInt("&H" & Mid(s, i + 7, 2))
                codePoint = ((b1 And &HF) * 4096) + ((b2 And &H3F) * 64) + (b3 And &H3F)
                out = out & ChrW(codePoint)
                i = i + 9
            Else
                ' Fallback: decode single byte
                out = out & Chr(b1)
                i = i + 3
            End If
        Else
            out = out & ch
            i = i + 1
        End If
    Loop
    JaUrlDecode = out
End Function
%>
