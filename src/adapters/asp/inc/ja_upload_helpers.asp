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

' Largest max_size across the configured upload type groups, 0 when none sets one.
Function JaMaxConfiguredUploadSize(config)
    Dim uploads, typesDict, key, size, largest
    JaMaxConfiguredUploadSize = 0
    Set uploads = JaDictGetDict(config, "uploads")
    Set typesDict = JaDictGetDict(uploads, "types")
    largest = 0
    For Each key In typesDict.Keys
        size = CLng(JaDictGet(typesDict(key), "max_size", 0))
        If size > largest Then largest = size
    Next
    JaMaxConfiguredUploadSize = largest
End Function

' Upper bound for a multipart upload body before it is read into memory:
' the largest configured max_size plus an allowance for multipart boundaries,
' part headers and the small text fields. 0 when no type sets max_size.
Function JaMaxUploadBodyBytes(config)
    Dim maxSize
    maxSize = JaMaxConfiguredUploadSize(config)
    If maxSize <= 0 Then
        JaMaxUploadBodyBytes = 0
    Else
        JaMaxUploadBodyBytes = maxSize + 65536
    End If
End Function

' Hex of a byte array (CAPICOM.Utilities and similar COM sources), or "".
Function JaByteArrayToHex(bytes)
    Dim i, hx
    JaByteArrayToHex = ""
    On Error Resume Next
    hx = ""
    For i = 0 To UBound(bytes)
        hx = hx & Right("0" & Hex(bytes(i)), 2)
    Next
    If Err.Number <> 0 Then
        Err.Clear
        hx = ""
    End If
    On Error GoTo 0
    JaByteArrayToHex = hx
End Function

' Hex from a cryptographic source, or "" when none is available.
' Tried in order: CAPICOM.Utilities (the Windows CSPRNG), then the .NET
' RNGCryptoServiceProvider when mscorlib is registered for COM interop.
Function JaCryptoRandomHex(byteCount)
    Dim s, capiBytes, netBytes, util, rng, hx, allZero, i
    s = ""
    On Error Resume Next

    Set util = CreateObject("CAPICOM.Utilities")
    If Err.Number = 0 Then
        capiBytes = util.GetRandom(byteCount)
        If Err.Number = 0 Then s = JaByteArrayToHex(capiBytes)
    End If
    Err.Clear
    Set util = Nothing

    If Len(s) < byteCount * 2 Then
        Set rng = CreateObject("System.Security.Cryptography.RNGCryptoServiceProvider")
        If Err.Number = 0 Then
            ReDim netBytes(byteCount - 1)
            rng.GetBytes netBytes
            If Err.Number = 0 Then
                ' Interop can leave the buffer zeroed instead of raising; only
                ' accept it when at least one byte is non-zero.
                hx = ""
                allZero = True
                For i = 0 To UBound(netBytes)
                    hx = hx & Right("0" & Hex(netBytes(i)), 2)
                    If netBytes(i) <> 0 Then allZero = False
                Next
                If Not allZero Then s = hx
            End If
        End If
        Err.Clear
        Set rng = Nothing
    End If

    On Error GoTo 0
    JaCryptoRandomHex = s
End Function

Function JaRandomHex(byteCount, config)
    ' Server-generated upload name. Prefer a cryptographic source, then
    ' Scriptlet.TypeLib GUIDs, and only then Rnd() (logged: not unique-safe).
    ' Callers keep the file-exists collision check.
    Dim s, i, guid
    s = JaCryptoRandomHex(byteCount)

    On Error Resume Next
    For i = 1 To 4
        If Len(s) >= byteCount * 2 Then Exit For
        guid = CreateObject("Scriptlet.TypeLib").Guid
        If Err.Number <> 0 Then
            Err.Clear
            guid = ""
        End If
        s = s & Replace(Replace(Replace(guid, "{", ""), "}", ""), "-", "")
    Next
    On Error GoTo 0

    s = LCase(s)
    If Len(s) < (byteCount * 2) Then
        JaLog config, "weak random fallback", "no CSPRNG or Scriptlet.TypeLib; using Rnd()"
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
    ' Single bytes read with AscB(MidB(head, i, 1)) over LenB(bytes):
    ' the byte array's elements cannot be read back by index in
    ' VBScript (Err 13), but MidB/AscB on the array itself work on IIS,
    ' so byte inspection needs no string form and no charset at all —
    ' every byte value 0..255 reads back exactly, charset-undefined
    ' bytes included. The prefix is sliced once before the loop:
    ' MidB(bytes, i, 1) would re-convert the whole upload on every
    ' iteration (seconds of CPU on a few-MB file).
    On Error Resume Next
    Dim i, limit, hexStr, total, head
    total = LenB(bytes)
    If Err.Number <> 0 Then
        Err.Clear
        JaBytesToHexPrefix = ""
        Exit Function
    End If
    limit = CLng(n)
    If total < limit Then limit = total
    head = MidB(bytes, 1, limit)
    hexStr = ""
    For i = 1 To limit
        hexStr = hexStr & Right("0" & Hex(AscB(MidB(head, i, 1))), 2)
    Next
    If Err.Number <> 0 Then
        Err.Clear
        JaBytesToHexPrefix = ""
    Else
        JaBytesToHexPrefix = hexStr
    End If
    On Error GoTo 0
End Function

Function JaLooksLikeText(bytes)
    ' Same MidB/AscB route as JaBytesToHexPrefix above, with the prefix
    ' sliced once before the loop (MidB on the whole upload per byte
    ' would re-convert it up to 512 times per request).
    On Error Resume Next
    Dim i, limit, b, nonPrintable, total, head
    total = LenB(bytes)
    If Err.Number <> 0 Then
        Err.Clear
        JaLooksLikeText = False
        Exit Function
    End If
    limit = total
    If limit > 512 Then limit = 512
    head = MidB(bytes, 1, limit)
    nonPrintable = 0
    JaLooksLikeText = False
    For i = 1 To limit
        b = AscB(MidB(head, i, 1))
        If b = 0 Then Exit Function
        ' allow tab(9), LF(10), CR(13), and printable ASCII/UTF-8 lead bytes
        If b < 7 Or (b > 13 And b < 32) Then
            nonPrintable = nonPrintable + 1
        End If
    Next
    If Err.Number <> 0 Then
        Err.Clear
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
