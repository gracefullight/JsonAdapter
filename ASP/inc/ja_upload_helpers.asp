<%
' Upload helper functions: filesystem, naming, MIME sniffing, image dimensions.

Function JaArrayContainsValue(arr, needle)
    Dim i
    JaArrayContainsValue = False
    If IsEmpty(arr) Or IsNull(arr) Then Exit Function
    If Not IsArray(arr) Then Exit Function
    For i = 0 To UBound(arr)
        If LCase(CStr(arr(i))) = LCase(CStr(needle)) Then
            JaArrayContainsValue = True
            Exit Function
        End If
    Next
End Function

Function JaFileExtension(name)
    Dim p
    p = CStr(name)
    If InStrRev(p, ".") = 0 Then
        JaFileExtension = ""
    Else
        JaFileExtension = Mid(p, InStrRev(p, ".") + 1)
    End If
End Function

Function JaFolderExists(path)
    Dim fso
    Set fso = Server.CreateObject("Scripting.FileSystemObject")
    JaFolderExists = fso.FolderExists(CStr(path))
    Set fso = Nothing
End Function

Function JaPathJoin(dirPath, fileName)
    If Right(dirPath, 1) = "\" Or Right(dirPath, 1) = "/" Then
        JaPathJoin = dirPath & fileName
    Else
        JaPathJoin = dirPath & "\" & fileName
    End If
End Function

Function JaRandomHex(byteCount)
    ' Best-effort server-generated name. VBScript has no CSPRNG; we mix
    ' Scriptlet.TypeLib GUIDs (when available) with Timer/Randomize.
    Dim s, i, guid
    s = ""
    On Error Resume Next
    For i = 1 To 4
        guid = CreateObject("Scriptlet.TypeLib").Guid
        If Err.Number <> 0 Then
            Err.Clear
            guid = ""
        End If
        s = s & Replace(Replace(Replace(guid, "{", ""), "}", ""), "-", "")
    Next
    On Error GoTo 0

    s = LCase(Replace(s, "-", ""))
    If Len(s) < (byteCount * 2) Then
        Randomize Timer
        Do While Len(s) < (byteCount * 2)
            s = s & Right("0" & Hex(Int(Rnd() * 256)), 2)
        Loop
    End If

    JaRandomHex = Left(s, byteCount * 2)
End Function

Function JaSaveBytesToFile(bytes, path)
    On Error Resume Next
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    stm.SaveToFile path, 2 ' adSaveCreateOverWrite
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        JaSaveBytesToFile = Err.Description
        Err.Clear
    Else
        JaSaveBytesToFile = ""
    End If
    On Error GoTo 0
End Function

Function JaReadFileBytes(path)
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.LoadFromFile path
    JaReadFileBytes = stm.Read
    stm.Close
    Set stm = Nothing
End Function

' --- Magic-bytes MIME detection ---
' Returns a MIME type string or "" when unknown.
Function JaDetectMime(bytes)
    Dim b
    b = JaBytesToHexPrefix(bytes, 16)
    JaDetectMime = ""

    If Len(b) < 8 Then Exit Function

    ' PNG: 89 50 4E 47 0D 0A 1A 0A
    If Left(b, 16) = "89504E470D0A1A0A" Then
        JaDetectMime = "image/png"
        Exit Function
    End If
    ' JPEG: FF D8 FF
    If Left(b, 6) = "FFD8FF" Then
        JaDetectMime = "image/jpeg"
        Exit Function
    End If
    ' GIF87a / GIF89a
    If Left(b, 12) = "474946383761" Or Left(b, 12) = "474946383961" Then
        JaDetectMime = "image/gif"
        Exit Function
    End If
    ' PDF: %PDF
    If Left(b, 8) = "25504446" Then
        JaDetectMime = "application/pdf"
        Exit Function
    End If
    ' WEBP: RIFF....WEBP
    If Len(b) >= 24 Then
        If Left(b, 8) = "52494646" And Mid(b, 17, 8) = "57454250" Then
            JaDetectMime = "image/webp"
            Exit Function
        End If
    End If

    ' Plain text / CSV heuristic: no NUL bytes in prefix and bytes look printable-ish.
    If JaLooksLikeText(bytes) Then
        ' Distinguish csv vs plain text by extension is not possible here;
        ' return text/plain, and allow text/csv policy to also accept text/plain?
        ' Better: detect as text/plain; caller checks allowed list. We also return
        ' text/csv when content has commas/newlines typical? Keep simple: report
        ' text/plain for generic text; report text/csv if it parses as CSV-ish.
        If JaLooksLikeCsv(bytes) Then
            JaDetectMime = "text/csv"
        Else
            JaDetectMime = "text/plain"
        End If
        Exit Function
    End If
End Function

Function JaBytesToHexPrefix(bytes, n)
    On Error Resume Next
    Dim stm, b, i, limit, hexStr
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    stm.Position = 0
    limit = n
    If CLng(stm.Size) < limit Then limit = CLng(stm.Size)
    hexStr = ""
    For i = 0 To limit - 1
        stm.Position = i
        b = AscB(stm.Read(1))
        hexStr = hexStr & Right("0" & Hex(b), 2)
    Next
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        Err.Clear
        JaBytesToHexPrefix = ""
    Else
        JaBytesToHexPrefix = hexStr
    End If
    On Error GoTo 0
End Function

Function JaLooksLikeText(bytes)
    On Error Resume Next
    Dim stm, i, limit, b, nonPrintable
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    limit = CLng(stm.Size)
    If limit > 512 Then limit = 512
    nonPrintable = 0
    For i = 0 To limit - 1
        stm.Position = i
        b = AscB(stm.Read(1))
        If b = 0 Then
            stm.Close
            Set stm = Nothing
            JaLooksLikeText = False
            Exit Function
        End If
        ' allow tab(9), LF(10), CR(13), and printable ASCII/UTF-8 lead bytes
        If b < 7 Or (b > 13 And b < 32) Then
            nonPrintable = nonPrintable + 1
        End If
    Next
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        Err.Clear
        JaLooksLikeText = False
        Exit Function
    End If
    On Error GoTo 0
    JaLooksLikeText = (nonPrintable = 0)
End Function

Function JaLooksLikeCsv(bytes)
    ' Simple heuristic: contains comma and newline, and looks like text.
    On Error Resume Next
    Dim stm, txt
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    stm.Position = 0
    stm.Type = 2
    stm.Charset = "utf-8"
    txt = stm.ReadText
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        Err.Clear
        JaLooksLikeCsv = False
        Exit Function
    End If
    On Error GoTo 0
    JaLooksLikeCsv = (InStr(txt, ",") > 0 And (InStr(txt, vbLf) > 0 Or InStr(txt, vbCr) > 0))
End Function
%>
