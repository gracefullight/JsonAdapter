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

' The byte value (0..255) a windows-1252 string char came from:
' identity below 128 and from 128's neighbours the 1252 table and
' latin1 agree except the 0x80-0x9F specials, which map back here.
Function JaByteValueFrom1252Char(charCode)
    JaByteValueFrom1252Char = 63
    Select Case charCode
        Case 8364: JaByteValueFrom1252Char = 128
        Case 8218: JaByteValueFrom1252Char = 130
        Case 402: JaByteValueFrom1252Char = 131
        Case 8222: JaByteValueFrom1252Char = 132
        Case 8230: JaByteValueFrom1252Char = 133
        Case 8224: JaByteValueFrom1252Char = 134
        Case 8225: JaByteValueFrom1252Char = 135
        Case 710: JaByteValueFrom1252Char = 136
        Case 8240: JaByteValueFrom1252Char = 137
        Case 352: JaByteValueFrom1252Char = 138
        Case 8249: JaByteValueFrom1252Char = 139
        Case 338: JaByteValueFrom1252Char = 140
        Case 381: JaByteValueFrom1252Char = 142
        Case 8216: JaByteValueFrom1252Char = 145
        Case 8217: JaByteValueFrom1252Char = 146
        Case 8220: JaByteValueFrom1252Char = 147
        Case 8221: JaByteValueFrom1252Char = 148
        Case 8226: JaByteValueFrom1252Char = 149
        Case 8211: JaByteValueFrom1252Char = 150
        Case 8212: JaByteValueFrom1252Char = 151
        Case 732: JaByteValueFrom1252Char = 152
        Case 8482: JaByteValueFrom1252Char = 153
        Case 353: JaByteValueFrom1252Char = 154
        Case 8250: JaByteValueFrom1252Char = 155
        Case 339: JaByteValueFrom1252Char = 156
        Case 382: JaByteValueFrom1252Char = 158
        Case 376: JaByteValueFrom1252Char = 159
        Case Else:
            If charCode >= 0 And charCode <= 255 Then JaByteValueFrom1252Char = charCode
    End Select
End Function

Function JaBytesToHexPrefix(bytes, n)
    ' Via the iso-8859-1 string form (each char code == byte value):
    ' ADODB.Stream.Read's byte-array elements cannot be read back in
    ' VBScript (Err 13), and AscB on a Read(1) array throws as well, so
    ' the old byte-at-a-time stream read always failed and MIME
    ' detection saw no bytes at all.
    On Error Resume Next
    Dim iso, i, limit, hexStr
    iso = JaBytesToIso8859(bytes)
    If Err.Number <> 0 Then
        Err.Clear
        JaBytesToHexPrefix = ""
        Exit Function
    End If
    limit = CLng(n)
    If Len(iso) < limit Then limit = Len(iso)
    hexStr = ""
    For i = 1 To limit
        hexStr = hexStr & Right("0" & Hex(JaByteValueFrom1252Char(AscW(Mid(iso, i, 1)))), 2)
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
    ' Same iso-8859-1 route as JaBytesToHexPrefix above.
    On Error Resume Next
    Dim iso, i, limit, b, nonPrintable
    iso = JaBytesToIso8859(bytes)
    If Err.Number <> 0 Then
        Err.Clear
        JaLooksLikeText = False
        Exit Function
    End If
    limit = Len(iso)
    If limit > 512 Then limit = 512
    nonPrintable = 0
    JaLooksLikeText = False
    For i = 1 To limit
        b = JaByteValueFrom1252Char(AscW(Mid(iso, i, 1)))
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
