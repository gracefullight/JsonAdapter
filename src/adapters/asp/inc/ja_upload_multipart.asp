<%
' Multipart/form-data parser for Classic ASP.
' Parses the raw request body (byte array from Request.BinaryRead) using
' ADODB.Stream. No third-party upload component required.
'
' Returns a Dictionary:
'   parts("error") = "" on success, or message
'   parts("file")  = Dictionary { filename, bytes } (first file field named "file")
'   parts("<name>") = Dictionary { value } for text fields

Function JaParseMultipart(bodyBytes, boundary)
    Dim result
    Set result = Server.CreateObject("Scripting.Dictionary")
    result.Add "error", ""

    On Error Resume Next

    Dim bodyIso
    bodyIso = JaBytesToIso8859(bodyBytes)
    If Err.Number <> 0 Then
        result("error") = "failed to read upload body: " & Err.Description
        Err.Clear
        On Error GoTo 0
        Set JaParseMultipart = result
        Exit Function
    End If

    Dim delim, closeDelim
    delim = "--" & boundary
    closeDelim = delim & "--"

    Dim pos, nextPos, partBlock, headerEnd, headerText, contentIso
    pos = InStr(1, bodyIso, delim, vbBinaryCompare)
    If pos = 0 Then
        result("error") = "multipart boundary not found"
        On Error GoTo 0
        Set JaParseMultipart = result
        Exit Function
    End If

    Do
        pos = pos + Len(delim)
        ' skip CRLF after boundary
        If Mid(bodyIso, pos, 2) = vbCrLf Then pos = pos + 2

        If Mid(bodyIso, pos - Len(delim), Len(closeDelim)) = closeDelim Then Exit Do

        nextPos = InStr(pos, bodyIso, delim, vbBinaryCompare)
        If nextPos = 0 Then Exit Do

        partBlock = Mid(bodyIso, pos, nextPos - pos)
        ' trim trailing CRLF before next boundary
        If Len(partBlock) >= 2 Then
            If Right(partBlock, 2) = vbCrLf Then
                partBlock = Left(partBlock, Len(partBlock) - 2)
            End If
        End If

        headerEnd = InStr(1, partBlock, vbCrLf & vbCrLf, vbBinaryCompare)
        If headerEnd > 0 Then
            headerText = Left(partBlock, headerEnd - 1)
            contentIso = Mid(partBlock, headerEnd + 4)

            Dim fieldName, fileName, contentType
            fieldName = JaMultipartHeaderParam(headerText, "name")
            fileName = JaMultipartFilename(headerText)
            contentType = JaMultipartContentType(headerText)

            If fieldName <> "" Then
                If fileName <> "" Then
                    Dim fileDict
                    Set fileDict = Server.CreateObject("Scripting.Dictionary")
                    fileDict.Add "filename", fileName
                    fileDict.Add "content_type", contentType
                    fileDict.Add "bytes", JaIso8859ToBytes(contentIso)
                    If result.Exists("file") Then result.Remove "file"
                    result.Add "file", fileDict
                Else
                    Dim textDict
                    Set textDict = Server.CreateObject("Scripting.Dictionary")
                    textDict.Add "value", JaIso8859ToUtf8String(contentIso)
                    If result.Exists(fieldName) Then result.Remove fieldName
                    result.Add fieldName, textDict
                End If
            End If
        End If

        pos = nextPos
        ' stop if closing delimiter
        If Mid(bodyIso, pos, Len(closeDelim)) = closeDelim Then Exit Do
    Loop

    On Error GoTo 0
    Set JaParseMultipart = result
End Function

Function JaMultipartBoundary(contentType)
    Dim re, m, value
    JaMultipartBoundary = ""
    If CStr(contentType) = "" Then Exit Function
    Set re = New RegExp
    ' No character classes here by design: VBScript RegExp has no POSIX
    ' [:space:] class (the old pattern's [^;[:space:]] never matched a
    ' real boundary -- curl's and every browser's contain letters the
    ' bogus class excludes -- so every upload was refused). Take
    ' everything up to the next parameter separator instead.
    re.Pattern = "boundary=([^;]+)"
    re.IgnoreCase = True
    re.Global = False
    If re.Test(contentType) Then
        Set m = re.Execute(contentType)
        value = Trim(CStr(m(0).SubMatches(0)))
        ' Strip surrounding quotes when the boundary is quoted.
        If Len(value) >= 2 Then
            If Left(value, 1) = """" And Right(value, 1) = """" Then
                value = Mid(value, 2, Len(value) - 2)
            End If
        End If
        JaMultipartBoundary = value
    End If
End Function

Function JaMultipartHeaderParam(headerText, paramName)
    Dim re, m, pattern
    JaMultipartHeaderParam = ""
    pattern = paramName & "=""([^""]*)"""
    Set re = New RegExp
    re.Pattern = pattern
    re.IgnoreCase = True
    re.Global = False
    If re.Test(headerText) Then
        Set m = re.Execute(headerText)
        JaMultipartHeaderParam = CStr(m(0).SubMatches(0))
    End If
End Function

Function JaMultipartFilename(headerText)
    Dim re, m
    JaMultipartFilename = ""
    Set re = New RegExp
    re.Pattern = "filename=""([^""]*)"""
    re.IgnoreCase = True
    re.Global = False
    If re.Test(headerText) Then
        Set m = re.Execute(headerText)
        JaMultipartFilename = CStr(m(0).SubMatches(0))
        ' strip any path component (IE used to send full paths)
        JaMultipartFilename = JaBasename(JaMultipartFilename)
    End If
End Function

Function JaMultipartContentType(headerText)
    Dim re, m
    JaMultipartContentType = ""
    Set re = New RegExp
    re.Pattern = "Content-Type:\s*([^\r\n;]+)"
    re.IgnoreCase = True
    re.Global = False
    If re.Test(headerText) Then
        Set m = re.Execute(headerText)
        JaMultipartContentType = LCase(Trim(CStr(m(0).SubMatches(0))))
    End If
End Function

Function JaBasename(path)
    Dim p
    p = CStr(path)
    p = Replace(p, "/", "\")
    If InStr(p, "\") > 0 Then
        JaBasename = Mid(p, InStrRev(p, "\") + 1)
    Else
        JaBasename = p
    End If
End Function

' Convert a VBScript byte array (from BinaryRead) to a string form for
' parsing, and back — through charset windows-1252 both ways (the
' charset ADODB.Stream actually maps with; its "iso-8859-1" is the
' same mapping on read but lossy on write: byte 0x89 read as U+2030
' writes back as '?' under iso-8859-1, corrupting every PNG). The
' round trip is byte-exact except bytes 0x81/8D/8F/90/9D, which
' windows-1252 leaves undefined (they read as '?'). Boundary/header
' parsing only touches ASCII, where every mapping agrees. Callers
' that need numeric byte values from the string form must map the
' 0x80-0x9F specials back (JaByteValueFrom1252Char).
Function JaBytesToIso8859(bytes)
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1 ' binary
    stm.Open
    stm.Write bytes
    stm.Position = 0
    stm.Type = 2 ' text
    stm.Charset = "windows-1252"
    JaBytesToIso8859 = stm.ReadText
    stm.Close
    Set stm = Nothing
End Function

Function JaIso8859ToBytes(str)
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 2 ' text
    stm.Charset = "windows-1252"
    stm.Open
    stm.WriteText str
    stm.Position = 0
    stm.Type = 1 ' binary
    JaIso8859ToBytes = stm.Read
    stm.Close
    Set stm = Nothing
End Function

Function JaIso8859ToUtf8String(str)
    ' Text fields in multipart are typically UTF-8; convert via bytes roundtrip.
    On Error Resume Next
    Dim bytes, stm
    bytes = JaIso8859ToBytes(str)
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    stm.Position = 0
    stm.Type = 2
    stm.Charset = "utf-8"
    JaIso8859ToUtf8String = stm.ReadText
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        Err.Clear
        JaIso8859ToUtf8String = str
    End If
    On Error GoTo 0
End Function

Function JaBytesLen(bytes)
    On Error Resume Next
    Dim stm
    Set stm = Server.CreateObject("ADODB.Stream")
    stm.Mode = 3
    stm.Type = 1
    stm.Open
    stm.Write bytes
    JaBytesLen = CLng(stm.Size)
    stm.Close
    Set stm = Nothing
    If Err.Number <> 0 Then
        Err.Clear
        JaBytesLen = 0
    End If
    On Error GoTo 0
End Function
%>
