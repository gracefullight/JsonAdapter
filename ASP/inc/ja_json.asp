<%
' Minimal JSON reader/writer for the JsonAdapter Classic ASP adapter.
'
' This file is original to this adapter and released under the repository
' license (Apache-2.0). It is intentionally small and documented because
' Classic ASP has no built-in JSON support.
'
' Reader:
'   - Objects -> Scripting.Dictionary (string keys)
'   - Arrays  -> VBScript zero-based arrays
'   - Strings -> VBScript String
'   - Numbers -> Double/Long
'   - Booleans -> True/False
'   - null    -> Null
'   Malformed JSON raises Err 5101 (source "JaJson").
'
' Writer:
'   - Dictionary -> JSON object
'   - VBScript array -> JSON array
'   - String/Number/Boolean/Null/Empty -> JSON scalar
'   Unknown objects fall back to string coercion.

Sub JaJsonRaise(msg)
    Err.Raise vbObjectError + 5101, "JaJson", msg
End Sub

Function JaJsonParse(text)
    Dim p, idx, value
    p = Trim(CStr(text))
    If p = "" Then
        JaJsonRaise "JSON input is empty"
    End If
    idx = 1
    JaSkipWs p, idx
    JaAssign value, JaParseValue(p, idx)
    JaSkipWs p, idx
    If idx <= Len(p) Then
        JaJsonRaise "unexpected trailing content in JSON"
    End If
    JaAssign JaJsonParse, value
End Function

Sub JaSkipWs(s, idx)
    Do While idx <= Len(s)
        Dim ch
        ch = Mid(s, idx, 1)
        If ch = " " Or ch = vbTab Or ch = vbCr Or ch = vbLf Then
            idx = idx + 1
        Else
            Exit Do
        End If
    Loop
End Sub

Function JaParseValue(s, idx)
    Dim ch
    JaSkipWs s, idx
    If idx > Len(s) Then
        JaJsonRaise "unexpected end of JSON"
    End If
    ch = Mid(s, idx, 1)
    Select Case ch
        Case "{"
            Set JaParseValue = JaParseObject(s, idx)
        Case "["
            JaParseValue = JaParseArray(s, idx)
        Case """"
            JaParseValue = JaParseString(s, idx)
        Case "t"
            JaParseValue = JaParseLiteral(s, idx, "true", True)
        Case "f"
            JaParseValue = JaParseLiteral(s, idx, "false", False)
        Case "n"
            JaParseValue = JaParseLiteral(s, idx, "null", Null)
        Case Else
            If ch = "-" Or (ch >= "0" And ch <= "9") Then
                JaParseValue = JaParseNumber(s, idx)
            Else
                JaJsonRaise "unexpected character in JSON: " & ch
            End If
    End Select
End Function

Function JaParseObject(s, idx)
    Dim obj, key, sep
    Set obj = Server.CreateObject("Scripting.Dictionary")
    idx = idx + 1 ' skip {
    JaSkipWs s, idx
    If idx <= Len(s) And Mid(s, idx, 1) = "}" Then
        idx = idx + 1
        Set JaParseObject = obj
        Exit Function
    End If

    Do
        JaSkipWs s, idx
        If idx > Len(s) Or Mid(s, idx, 1) <> """" Then
            JaJsonRaise "expected string key in JSON object"
        End If
        key = JaParseString(s, idx)
        JaSkipWs s, idx
        If idx > Len(s) Or Mid(s, idx, 1) <> ":" Then
            JaJsonRaise "expected ':' after JSON object key"
        End If
        idx = idx + 1
        Dim val
        JaAssign val, JaParseValue(s, idx)
        If obj.Exists(key) Then obj.Remove key
        obj.Add key, val

        JaSkipWs s, idx
        If idx > Len(s) Then
            JaJsonRaise "unterminated JSON object"
        End If
        sep = Mid(s, idx, 1)
        If sep = "," Then
            idx = idx + 1
            ' allow next member
        ElseIf sep = "}" Then
            idx = idx + 1
            Exit Do
        Else
            JaJsonRaise "expected ',' or '}' in JSON object"
        End If
    Loop

    Set JaParseObject = obj
End Function

Function JaParseArray(s, idx)
    Dim items(), count, sep
    count = 0
    idx = idx + 1 ' skip [
    JaSkipWs s, idx
    If idx <= Len(s) And Mid(s, idx, 1) = "]" Then
        idx = idx + 1
        JaParseArray = Array()
        Exit Function
    End If

    Do
        Dim val
        JaAssign val, JaParseValue(s, idx)
        ReDim Preserve items(count)
        JaAssign items(count), val
        count = count + 1

        JaSkipWs s, idx
        If idx > Len(s) Then
            JaJsonRaise "unterminated JSON array"
        End If
        sep = Mid(s, idx, 1)
        If sep = "," Then
            idx = idx + 1
        ElseIf sep = "]" Then
            idx = idx + 1
            Exit Do
        Else
            JaJsonRaise "expected ',' or ']' in JSON array"
        End If
    Loop

    JaParseArray = items
End Function

Function JaParseString(s, idx)
    Dim out, ch, code, hexStr
    out = ""
    idx = idx + 1 ' skip opening quote
    Do While idx <= Len(s)
        ch = Mid(s, idx, 1)
        If ch = """" Then
            idx = idx + 1
            JaParseString = out
            Exit Function
        End If
        If ch = "\" Then
            idx = idx + 1
            If idx > Len(s) Then
                JaJsonRaise "unterminated escape in JSON string"
            End If
            ch = Mid(s, idx, 1)
            Select Case ch
                Case """": out = out & """"
                Case "\": out = out & "\"
                Case "/": out = out & "/"
                Case "b": out = out & Chr(8)
                Case "f": out = out & Chr(12)
                Case "n": out = out & vbLf
                Case "r": out = out & vbCr
                Case "t": out = out & vbTab
                Case "u"
                    If idx + 4 > Len(s) Then
                        JaJsonRaise "invalid unicode escape in JSON string"
                    End If
                    hexStr = Mid(s, idx + 1, 4)
                    If Not JaIsHex4(hexStr) Then
                        JaJsonRaise "invalid unicode escape in JSON string"
                    End If
                    code = CLng("&H" & hexStr)
                    out = out & ChrW(code)
                    idx = idx + 4
                Case Else
                    JaJsonRaise "invalid escape in JSON string"
            End Select
            idx = idx + 1
        Else
            If AscW(ch) < 32 Then
                JaJsonRaise "control character in JSON string"
            End If
            out = out & ch
            idx = idx + 1
        End If
    Loop
    JaJsonRaise "unterminated JSON string"
End Function

Function JaIsHex4(s)
    Dim i, c
    If Len(s) <> 4 Then
        JaIsHex4 = False
        Exit Function
    End If
    For i = 1 To 4
        c = Mid(s, i, 1)
        If Not ((c >= "0" And c <= "9") Or (c >= "a" And c <= "f") Or (c >= "A" And c <= "F")) Then
            JaIsHex4 = False
            Exit Function
        End If
    Next
    JaIsHex4 = True
End Function

Function JaParseLiteral(s, idx, literal, value)
    If Mid(s, idx, Len(literal)) = literal Then
        idx = idx + Len(literal)
        JaAssign JaParseLiteral, value
    Else
        JaJsonRaise "invalid JSON literal"
    End If
End Function

Function JaParseNumber(s, idx)
    Dim startPos, ch, hasDot, hasExp
    startPos = idx
    hasDot = False
    hasExp = False
    If Mid(s, idx, 1) = "-" Then idx = idx + 1
    If idx > Len(s) Then JaJsonRaise "invalid JSON number"
    If Mid(s, idx, 1) = "0" Then
        idx = idx + 1
    ElseIf Mid(s, idx, 1) >= "1" And Mid(s, idx, 1) <= "9" Then
        Do While idx <= Len(s) And Mid(s, idx, 1) >= "0" And Mid(s, idx, 1) <= "9"
            idx = idx + 1
        Loop
    Else
        JaJsonRaise "invalid JSON number"
    End If
    If idx <= Len(s) And Mid(s, idx, 1) = "." Then
        hasDot = True
        idx = idx + 1
        If idx > Len(s) Or Mid(s, idx, 1) < "0" Or Mid(s, idx, 1) > "9" Then
            JaJsonRaise "invalid JSON number"
        End If
        Do While idx <= Len(s) And Mid(s, idx, 1) >= "0" And Mid(s, idx, 1) <= "9"
            idx = idx + 1
        Loop
    End If
    If idx <= Len(s) Then
        ch = Mid(s, idx, 1)
        If ch = "e" Or ch = "E" Then
            hasExp = True
            idx = idx + 1
            If idx <= Len(s) Then
                ch = Mid(s, idx, 1)
                If ch = "+" Or ch = "-" Then idx = idx + 1
            End If
            If idx > Len(s) Or Mid(s, idx, 1) < "0" Or Mid(s, idx, 1) > "9" Then
                JaJsonRaise "invalid JSON number"
            End If
            Do While idx <= Len(s) And Mid(s, idx, 1) >= "0" And Mid(s, idx, 1) <= "9"
                idx = idx + 1
            Loop
        End If
    End If
    Dim numStr
    numStr = Mid(s, startPos, idx - startPos)
    On Error Resume Next
    If hasDot Or hasExp Then
        JaParseNumber = CDbl(numStr)
    Else
        Dim dblVal
        dblVal = CDbl(numStr)
        If Err.Number <> 0 Then
            Err.Clear
            JaParseNumber = CDbl(numStr)
        ElseIf dblVal >= -2147483648.0 And dblVal <= 2147483647.0 And InStr(numStr, ".") = 0 Then
            JaParseNumber = CLng(dblVal)
        Else
            JaParseNumber = dblVal
        End If
    End If
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        JaJsonRaise "invalid JSON number"
    End If
    On Error GoTo 0
End Function

' Assigns value or object reference to a variable (VBScript needs Set for objects).
Sub JaAssign(ByRef target, ByVal value)
    If IsObject(value) Then
        Set target = value
    Else
        target = value
    End If
End Sub

' ---------- JSON stringifier ----------

Function JaJsonStringify(value)
    JaJsonStringify = JaStringifyValue(value)
End Function

Function JaStringifyValue(value)
    Dim vType
    vType = VarType(value)

    If IsObject(value) Then
        If value Is Nothing Then
            JaStringifyValue = "null"
            Exit Function
        End If
        If TypeName(value) = "Dictionary" Then
            JaStringifyValue = JaStringifyObject(value)
            Exit Function
        End If
        ' Unknown object: stringify its default/string value.
        On Error Resume Next
        JaStringifyValue = JaStringifyString(CStr(value))
        If Err.Number <> 0 Then
            Err.Clear
            JaStringifyValue = "null"
        End If
        On Error GoTo 0
        Exit Function
    End If

    If IsNull(value) Or IsEmpty(value) Then
        JaStringifyValue = "null"
        Exit Function
    End If

    If IsArray(value) Then
        JaStringifyValue = JaStringifyArray(value)
        Exit Function
    End If

    Select Case vType
        Case vbBoolean
            If value Then
                JaStringifyValue = "true"
            Else
                JaStringifyValue = "false"
            End If
        Case vbInteger, vbLong, vbByte
            JaStringifyValue = CStr(value)
        Case vbSingle, vbDouble, vbCurrency, vbDecimal
            JaStringifyValue = JaStringifyNumber(value)
        Case vbString
            JaStringifyValue = JaStringifyString(CStr(value))
        Case Else
            ' Dates and other scalars: emit as string for safety.
            JaStringifyValue = JaStringifyString(CStr(value))
    End Select
End Function

Function JaStringifyObject(dict)
    Dim keys, i, k, out, first
    keys = dict.Keys
    out = "{"
    first = True
    For i = 0 To UBound(keys)
        k = CStr(keys(i))
        If Not first Then out = out & ","
        out = out & JaStringifyString(k) & ":" & JaStringifyValue(dict.Item(keys(i)))
        first = False
    Next
    out = out & "}"
    JaStringifyObject = out
End Function

Function JaStringifyArray(arr)
    Dim i, out, first, lowerBound, upperBound
    out = "["
    first = True
    On Error Resume Next
    lowerBound = LBound(arr)
    upperBound = UBound(arr)
    If Err.Number <> 0 Then
        Err.Clear
        On Error GoTo 0
        JaStringifyArray = "[]"
        Exit Function
    End If
    On Error GoTo 0
    For i = lowerBound To upperBound
        If Not first Then out = out & ","
        out = out & JaStringifyValue(arr(i))
        first = False
    Next
    out = out & "]"
    JaStringifyArray = out
End Function

Function JaStringifyString(s)
    Dim i, ch, code, out
    out = """"
    For i = 1 To Len(s)
        ch = Mid(s, i, 1)
        code = AscW(ch)
        Select Case code
            Case 34: out = out & "\"""
            Case 92: out = out & "\\"
            Case 8: out = out & "\b"
            Case 9: out = out & "\t"
            Case 10: out = out & "\n"
            Case 12: out = out & "\f"
            Case 13: out = out & "\r"
            Case Else
                If code < 32 Then
                    out = out & "\u" & Right("000" & Hex(code), 4)
                Else
                    out = out & ch
                End If
        End Select
    Next
    out = out & """"
    JaStringifyString = out
End Function

Function JaStringifyNumber(n)
    Dim s
    s = CStr(n)
    ' VBScript can use comma as decimal separator in some locales; normalize.
    s = Replace(s, ",", ".")
    JaStringifyNumber = s
End Function
%>
